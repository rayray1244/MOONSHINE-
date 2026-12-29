// MOONSHINE v0.13.0, 2026-12-29. Adapted from Larp More Better (larp-more-better) v0.9.1 (8e9044a),
// GPL-3.0-or-later (built on larp-frontier by CuddlyBlanket). See ATTRIBUTION.md and LICENSE.

//! Expands the title's per-frame audio command client ring from 2 to 8 slots
//! (`LARP_AUDIO_RING_8=1`, on by default), eliminating main-thread waits on the
//! audio mixer thread at high frame rates. Every relied-on instruction sequence
//! (20 sites) is verified before patching; any partial patch is atomically rolled
//! back via `larp_loader::patch`.

use std::alloc::Layout;
use std::cell::UnsafeCell;
use std::ffi::c_void;
use std::ptr::{null, null_mut};
use std::sync::OnceLock;
use std::sync::atomic::{
    AtomicBool, AtomicI32, AtomicPtr, AtomicU8, AtomicU16, AtomicU32, AtomicU64, AtomicUsize,
    Ordering::{Acquire, Relaxed, Release, SeqCst},
    fence,
};
use std::time::Instant;

#[cfg(not(test))]
use std::alloc::{alloc, dealloc};
#[cfg(test)]
use tests::{alloc, dealloc};

const ON_BY_DEFAULT: bool = true;

const SLOTS: usize = 8;
const TITLE_SLOTS: usize = 2;
const ADDED_SLOTS: usize = SLOTS - TITLE_SLOTS;
const SLOT_MASK: u32 = SLOTS as u32 - 1;
const FRAME_SLOT_BYTES: u32 = 0x1_0000;
const FRAME_SLOT_DATA: Layout = match Layout::from_size_align(FRAME_SLOT_BYTES as usize, 16) {
    Ok(layout) => layout,
    Err(_) => panic!("the slot size and alignment make a layout"),
};
const UNLOCKED: [u32; 8] = [0, u32::MAX, 0x7F, 0, 0, 0, 0, 1_000];
const SEMAPHORE_FIRST: i32 = 1;
const SEMAPHORE_MOST: i32 = 0x7FFF;
const SEMAPHORE_ACCESS: u32 = 0x10_0002;
const MIN_AGE_MIXES: u32 = 3;
const FIRST_ACTIVE: i32 = 1;
const NO_CLIENT: u32 = u32::MAX;
const FOREVER: u32 = u32::MAX;
const LONG_WAIT_US: u64 = 100;
const LINE_EVERY_MS: u64 = 5_000;

const COMMAND_BYTES_SHIFT: u32 = 22;
const SMALLEST_HEADER: u32 = 1 << COMMAND_BYTES_SHIFT;
const COMMAND_KIND: u32 = 7;

const MIXER: u32 = 0xA92_4088;
const FRAME_CONTEXT: u32 = 0x9F1_3F20;
const CLIENTS: u32 = 0x9AE_9950;
const CLIENT_COUNT: u32 = 0x9AE_9958;
const MIXER_COMPLETED: usize = 0x1548;
const MIXER_STARTED: usize = 0x1555;
const FRAME_CLIENT_NAME: usize = 0x1128;
const FRAME_CLIENT_INDEX: usize = 0x112C;

const CREATE_FRAME_CLIENT: u32 = 0x5CC_ABB0;
const WAIT_FOR_SLOT: u32 = 0x3A_80B0;
const SUBMIT: u32 = 0x3E_1500;
const ACTIVE_SLOT: u32 = 0x4DC_BC10;
const CONSUME: u32 = 0x43A_6B40;
const TEARDOWN_CALL: u32 = 0x43A_F57B;
const TEARDOWN_CALL_CODE: [u8; 5] = [0xE8, 0xB0, 0x06, 0x00, 0x00];

const FIND_CLIENT: u32 = 0x4E5_2B80;
const CREATE_CLIENT: u32 = 0x1D1_B800;
const HEADER_FIELDS: u32 = 0x5A5_8558;
const DESCRIPTOR_FIELDS: u32 = 0x4E5_2B30;
const SEMAPHORE_ARGUMENTS: u32 = 0x166_2437;
const CREATE_SEMAPHORE_IMPORT: u32 = 0x679_3AC8;
const CLOSE_HANDLE: u32 = 0x153_4710;
const WAIT_HANDLE: u32 = 0x22_5110;
const RELEASE_SEMAPHORE: u32 = 0x4DA_A220;
const RUN_COMMAND: u32 = 0x4EE_D290;
const SET_CURRENT_CLIENT: u32 = 0x3A_80E0;
const TEARDOWN: u32 = 0x43A_FC30;

const RELIED_ON: [(u32, &[u8]); 14] = [
    (0x43A_6BE6, &[0x83, 0xC1, 0x03, 0x39, 0xC8, 0x72, 0x75]),
    (0x43A_6C9F, &[0x83, 0xC1, 0x03, 0x39, 0xC8, 0x72, 0x75]),
    (0x3E_155C, &[0x83, 0xE2, 0xFE]),
    (FIND_CLIENT, &[0x0F, 0xB7, 0x15, 0xD1, 0x6D, 0xC9, 0x04]),
    (
        CREATE_CLIENT,
        &[0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x28],
    ),
    (
        HEADER_FIELDS,
        &[
            0x31, 0xDB, 0xBD, 0xE8, 0x03, 0x00, 0x00, 0xB8, 0x7F, 0x00, 0x00, 0x00, 0x48, 0x89,
            0xCE, 0x48, 0x89, 0x41, 0x10, 0x48, 0xBF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF,
            0xFF, 0x48, 0x89, 0x79, 0x08, 0x89, 0x59, 0x18, 0x89, 0x69, 0x24, 0x88, 0x59, 0x28,
            0x89, 0x59, 0x2C, 0x89, 0x59, 0x30, 0xB9, 0x01, 0x00, 0x00, 0x00,
        ],
    ),
    (
        DESCRIPTOR_FIELDS,
        &[
            0x8B, 0x44, 0x24, 0x28, 0x48, 0x89, 0x51, 0x08, 0x44, 0x89, 0x41, 0x10, 0xC7, 0x41,
            0x18, 0x00, 0x00, 0x00, 0x00, 0x4C, 0x89, 0x09, 0x89, 0x41, 0x20, 0xC3,
        ],
    ),
    (
        SEMAPHORE_ARGUMENTS,
        &[
            0x31, 0xC9, 0x41, 0xB8, 0xFF, 0x7F, 0x00, 0x00, 0x45, 0x31, 0xC9, 0xC7, 0x44, 0x24,
            0x28, 0x02, 0x00, 0x10, 0x00, 0xC7, 0x44, 0x24, 0x20, 0x00, 0x00, 0x00, 0x00, 0x89,
            0xF2, 0xFF, 0x15, 0x6E, 0x16, 0x13, 0x05,
        ],
    ),
    (CLOSE_HANDLE, &[0x48, 0xFF, 0x25, 0xC9, 0xF2, 0x25, 0x05]),
    (WAIT_HANDLE, &[0x48, 0x83, 0xEC, 0x28, 0x83, 0xFA, 0xFF]),
    (RELEASE_SEMAPHORE, &[0xE9, 0x0B, 0xD1, 0x25, 0xFB]),
    (
        RUN_COMMAND,
        &[0x8B, 0x02, 0x41, 0x89, 0xC0, 0x41, 0x83, 0xE0, 0x07],
    ),
    (
        SET_CURRENT_CLIENT + 0xC,
        &[0x89, 0x88, 0xDC, 0x10, 0x00, 0x00],
    ),
    (
        TEARDOWN,
        &[
            0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x20, 0x80, 0xB9, 0x55, 0x15, 0x00, 0x00, 0x01,
        ],
    ),
];

struct SavedPatch {
    addr: usize,
    orig: Vec<u8>,
}

impl SavedPatch {
    unsafe fn restore(&self) -> Result<(), String> {
        // SAFETY: `self.addr` is mapped title code of length `self.orig.len()`,
        // restored before any title thread starts.
        let cur = unsafe { std::slice::from_raw_parts(self.addr as *const u8, self.orig.len()) }.to_vec();
        unsafe { larp_loader::patch(self.addr, &cur, &self.orig) }
            .map_err(|e| format!("rollback failed at {:#x}: {e}", self.addr))
    }
}

static ENABLED: AtomicBool = AtomicBool::new(false);
static TITLE: AtomicUsize = AtomicUsize::new(0);
static RING: Ring = Ring::new();
static PRODUCED: Produced = Produced::new();
static MIXED: Mixed = Mixed::new();
static ENTRY_MISMATCH_FALLBACKS: AtomicU64 = AtomicU64::new(0);
static ATTACH_REFUSALS: AtomicU64 = AtomicU64::new(0);

macro_rules! title {
    ($rva:expr, fn($($argument:ty),*) $(-> $answer:ty)?) => {
        std::mem::transmute::<usize, unsafe extern "system" fn($($argument),*) $(-> $answer)?>(address($rva))
    };
}

fn address(rva: u32) -> usize {
    TITLE.load(Relaxed) + rva as usize
}

type CreateSemaphore =
    unsafe extern "system" fn(*const c_void, i32, i32, *const u16, u32, u32) -> *mut c_void;

#[repr(C)]
struct Header {
    semaphore: AtomicPtr<c_void>,
    lock: UnsafeCell<[u32; 8]>,
    ready: AtomicU8,
    stamp: AtomicU32,
    sequence: AtomicU32,
}

impl Header {
    const fn new() -> Self {
        Self {
            semaphore: AtomicPtr::new(null_mut()),
            lock: UnsafeCell::new([0; 8]),
            ready: AtomicU8::new(0),
            stamp: AtomicU32::new(0),
            sequence: AtomicU32::new(0),
        }
    }

    unsafe fn open(&self) -> bool {
        unsafe {
            let create = &*(address(CREATE_SEMAPHORE_IMPORT) as *const CreateSemaphore);
            let semaphore = create(
                null(),
                SEMAPHORE_FIRST,
                SEMAPHORE_MOST,
                null(),
                0,
                SEMAPHORE_ACCESS,
            );
            self.lock.get().write(UNLOCKED);
            self.ready.store(0, Relaxed);
            self.stamp.store(0, Relaxed);
            self.sequence.store(0, Relaxed);
            self.semaphore.store(semaphore, Relaxed);
            !semaphore.is_null()
        }
    }

    unsafe fn close(&self) {
        let semaphore = self.semaphore.swap(null_mut(), Relaxed);
        if !semaphore.is_null() {
            unsafe { title!(CLOSE_HANDLE, fn(*mut c_void) -> i32)(semaphore) };
        }
        self.ready.store(0, Relaxed);
    }

    fn is_ready(&self) -> bool {
        self.ready.load(Acquire) & 1 != 0
    }

    fn is_due(&self, completed: u32) -> bool {
        self.stamp.load(Relaxed).wrapping_add(MIN_AGE_MIXES) <= completed
    }
}

#[repr(C)]
struct Descriptor {
    header: AtomicPtr<Header>,
    data: AtomicPtr<u8>,
    capacity: AtomicU32,
    owns_data: AtomicU8,
    written: AtomicU32,
    most_written: AtomicU32,
    name: AtomicU32,
}

impl Descriptor {
    const fn new() -> Self {
        Self {
            header: AtomicPtr::new(null_mut()),
            data: AtomicPtr::new(null_mut()),
            capacity: AtomicU32::new(0),
            owns_data: AtomicU8::new(0),
            written: AtomicU32::new(0),
            most_written: AtomicU32::new(0),
            name: AtomicU32::new(0),
        }
    }

    unsafe fn open(&self, header: &Header, name: u32) -> bool {
        let data = unsafe { alloc(FRAME_SLOT_DATA) };
        self.data.store(data, Relaxed);
        self.capacity.store(FRAME_SLOT_BYTES, Relaxed);
        self.owns_data.store(0, Relaxed);
        self.written.store(0, Relaxed);
        self.most_written.store(0, Relaxed);
        self.name.store(name, Relaxed);
        self.header
            .store(std::ptr::from_ref(header).cast_mut(), Release);
        !data.is_null()
    }

    unsafe fn close(&self) {
        let data = self.data.swap(null_mut(), Relaxed);
        if !data.is_null() {
            unsafe { dealloc(data, FRAME_SLOT_DATA) };
        }
        self.header.store(null_mut(), Relaxed);
        self.written.store(0, Relaxed);
    }

    unsafe fn header(&self) -> Option<&Header> {
        unsafe { self.header.load(Acquire).as_ref() }
    }
}

#[repr(C)]
struct Client {
    slots: [Descriptor; TITLE_SLOTS],
    headers: [Header; TITLE_SLOTS],
    name: AtomicU32,
    unused: u32,
    active: AtomicI32,
    next_sequence: AtomicU32,
    last_consumed: AtomicU32,
}

const _: () = {
    assert!(size_of::<Descriptor>() == 0x28);
    assert!(std::mem::offset_of!(Descriptor, owns_data) == 0x14);
    assert!(std::mem::offset_of!(Descriptor, written) == 0x18);
    assert!(std::mem::offset_of!(Descriptor, name) == 0x20);
    assert!(size_of::<Header>() == 0x38);
    assert!(std::mem::offset_of!(Header, ready) == 0x28);
    assert!(std::mem::offset_of!(Header, stamp) == 0x2C);
    assert!(std::mem::offset_of!(Header, sequence) == 0x30);
    assert!(size_of::<Client>() == 0xD8);
    assert!(std::mem::offset_of!(Client, headers) == 0x50);
    assert!(std::mem::offset_of!(Client, name) == 0xC0);
    assert!(std::mem::offset_of!(Client, active) == 0xC8);
    assert!(std::mem::offset_of!(Client, next_sequence) == 0xCC);
    assert!(std::mem::offset_of!(Client, last_consumed) == 0xD0);
    assert!(SLOTS.is_power_of_two() && SLOTS <= u32::BITS as usize);
};

struct Ring {
    client: AtomicPtr<Client>,
    slots: [AtomicPtr<Descriptor>; SLOTS],
    added_slots: [Descriptor; ADDED_SLOTS],
    added_headers: [Header; ADDED_SLOTS],
}

unsafe impl Sync for Ring {}

impl Ring {
    const fn new() -> Self {
        Self {
            client: AtomicPtr::new(null_mut()),
            slots: [const { AtomicPtr::new(null_mut()) }; SLOTS],
            added_slots: [const { Descriptor::new() }; ADDED_SLOTS],
            added_headers: [const { Header::new() }; ADDED_SLOTS],
        }
    }

    fn holds(&self, client: *mut Client) -> bool {
        !client.is_null() && self.client.load(Acquire) == client
    }

    fn place(sequence: u32) -> usize {
        (sequence.wrapping_add(FIRST_ACTIVE as u32) & SLOT_MASK) as usize
    }

    fn slot(&self, sequence: u32) -> *mut Descriptor {
        self.slots[Self::place(sequence)].load(Relaxed)
    }

    unsafe fn attach(&self, client: *mut Client, name: u32) -> bool {
        unsafe {
            let fresh = (*client).next_sequence.load(Relaxed) == 0
                && (*client).active.load(Relaxed) == FIRST_ACTIVE;
            if !fresh || !self.client.load(Acquire).is_null() {
                return false;
            }
            if !self.open_added(name) {
                self.free_added();
                return false;
            }
            let own = (*client).slots.iter();
            for (entry, slot) in self.slots.iter().zip(own.chain(&self.added_slots)) {
                entry.store(std::ptr::from_ref(slot).cast_mut(), Relaxed);
            }
            self.client.store(client, Release);
            true
        }
    }

    unsafe fn open_added(&self, name: u32) -> bool {
        self.added_slots
            .iter()
            .zip(&self.added_headers)
            .all(|(slot, header)| unsafe { header.open() && slot.open(header, name) })
    }

    fn detach(&self) -> bool {
        !self.client.swap(null_mut(), SeqCst).is_null()
    }

    unsafe fn free_added(&self) {
        for (slot, header) in self.added_slots.iter().zip(&self.added_headers) {
            unsafe {
                header.close();
                slot.close();
            }
        }
        for entry in &self.slots {
            entry.store(null_mut(), Relaxed);
        }
    }

    unsafe fn ready_header(&self, place: usize) -> Option<&Header> {
        unsafe { self.slots[place].load(Relaxed).as_ref()?.header() }.filter(|h| h.is_ready())
    }

    unsafe fn ready_places(&self) -> u32 {
        (0..SLOTS)
            .filter(|&place| unsafe { self.ready_header(place) }.is_some())
            .fold(0, |ready, place| ready | 1 << place)
    }

    unsafe fn oldest_ready(&self) -> Option<u32> {
        (0..SLOTS)
            .filter_map(|place| unsafe { self.ready_header(place) })
            .map(|header| header.sequence.load(Relaxed))
            .min_by(|a, b| (a.wrapping_sub(*b) as i32).cmp(&0))
    }

    unsafe fn two_slots_would_wait(&self, next: u32) -> bool {
        let submitted = next.wrapping_sub(TITLE_SLOTS as u32);
        unsafe {
            self.slot(submitted)
                .as_ref()
                .and_then(|slot| slot.header())
                .is_some_and(|h| h.is_ready() && h.sequence.load(Relaxed) == submitted)
        }
    }
}

struct Waits {
    count: AtomicU64,
    long: AtomicU64,
    total_us: AtomicU64,
    longest_us: AtomicU64,
}

impl Waits {
    const fn new() -> Self {
        Self {
            count: AtomicU64::new(0),
            long: AtomicU64::new(0),
            total_us: AtomicU64::new(0),
            longest_us: AtomicU64::new(0),
        }
    }

    fn note(&self, us: u64) {
        self.count.fetch_add(1, Relaxed);
        self.total_us.fetch_add(us, Relaxed);
        self.longest_us.fetch_max(us, Relaxed);
        self.long.fetch_add((us > LONG_WAIT_US).into(), Relaxed);
    }

    fn summary(&self, client: &str) -> String {
        format!(
            "{client}_waits={} {client}_waits_over_100us={} {client}_max_wait_us={} {client}_total_wait_us={}",
            self.count.load(Relaxed),
            self.long.load(Relaxed),
            self.longest_us.load(Relaxed),
            self.total_us.load(Relaxed),
        )
    }
}

#[repr(align(64))]
struct Produced {
    submits: AtomicU64,
    immediate: AtomicU64,
    other_submits: AtomicU64,
    frame_waits: Waits,
    other_waits: Waits,
    two_slot_would_wait: AtomicU64,
    peak_in_flight: AtomicU64,
    last_line_ms: AtomicU64,
}

impl Produced {
    const fn new() -> Self {
        Self {
            submits: AtomicU64::new(0),
            immediate: AtomicU64::new(0),
            other_submits: AtomicU64::new(0),
            frame_waits: Waits::new(),
            other_waits: Waits::new(),
            two_slot_would_wait: AtomicU64::new(0),
            peak_in_flight: AtomicU64::new(0),
            last_line_ms: AtomicU64::new(0),
        }
    }
}

#[repr(align(64))]
struct Mixed {
    consumed: AtomicU64,
    other_consumed: AtomicU64,
    commands: AtomicU64,
}

impl Mixed {
    const fn new() -> Self {
        Self {
            consumed: AtomicU64::new(0),
            other_consumed: AtomicU64::new(0),
            commands: AtomicU64::new(0),
        }
    }
}

unsafe fn mixer() -> usize {
    unsafe { (*(address(MIXER) as *const AtomicUsize)).load(Relaxed) }
}

unsafe fn client_count() -> usize {
    unsafe { (*(address(CLIENT_COUNT) as *const AtomicU16)).load(Relaxed) }.into()
}

unsafe fn client_at(index: usize) -> *mut Client {
    unsafe {
        let clients = (*(address(CLIENTS) as *const AtomicPtr<AtomicPtr<Client>>)).load(Relaxed);
        (*clients.add(index)).load(Relaxed)
    }
}

unsafe fn slot_being_written(client: *mut Client) -> *mut Descriptor {
    unsafe {
        if RING.holds(client) {
            RING.slot((*client).next_sequence.load(Acquire))
        } else {
            let active = (*client).active.load(Relaxed) as isize;
            client.cast::<Descriptor>().offset(active)
        }
    }
}

extern "system" fn active_slot(index: i32) -> *mut Descriptor {
    match usize::try_from(index) {
        Ok(index) => unsafe { slot_being_written(client_at(index)) },
        Err(_) => null_mut(),
    }
}

extern "system" fn create_frame_client(frame: usize) {
    unsafe {
        if mixer() == 0 {
            return;
        }
        let context = (address(FRAME_CONTEXT) as *const usize).read();
        let name = ((context + FRAME_CLIENT_NAME) as *const u32).read();
        if title!(FIND_CLIENT, fn(u32) -> u32)(name) != NO_CLIENT {
            return;
        }
        let index = title!(CREATE_CLIENT, fn(u32, u32) -> u32)(name, FRAME_SLOT_BYTES);
        let attached = RING.attach(client_at(index as usize), name);
        ((frame + FRAME_CLIENT_INDEX) as *mut u32).write(index);
        if attached {
            tracing::info!(
                "audio_cmd_ring: attached client={index} slots={SLOTS} slot_bytes={FRAME_SLOT_BYTES}"
            );
        } else {
            ATTACH_REFUSALS.fetch_add(1, Relaxed);
            tracing::warn!(
                "audio_cmd_ring: client {index} was not fresh or could not grow; it keeps {TITLE_SLOTS} slots"
            );
        }
    }
}

extern "system" fn wait_for_slot(index: i32) {
    unsafe {
        if mixer() == 0 {
            return;
        }
        if let Some(header) = active_slot(index).as_ref().and_then(|slot| slot.header()) {
            let client = client_at(index as usize);
            let is_frame_client = RING.holds(client);
            if is_frame_client
                && RING.two_slots_would_wait((*client).next_sequence.load(Relaxed))
            {
                PRODUCED.two_slot_would_wait.fetch_add(1, Relaxed);
            }
            let started = Instant::now();
            title!(WAIT_HANDLE, fn(*mut c_void, u32) -> u8)(
                header.semaphore.load(Relaxed),
                FOREVER,
            );
            let waits = if is_frame_client {
                &PRODUCED.frame_waits
            } else {
                &PRODUCED.other_waits
            };
            waits.note(started.elapsed().as_micros() as u64);
            report_every_few_seconds();
        }
        title!(SET_CURRENT_CLIENT, fn(u32))(NO_CLIENT);
    }
}

fn report_every_few_seconds() {
    static FIRST: OnceLock<Instant> = OnceLock::new();
    let now = FIRST.get_or_init(Instant::now).elapsed().as_millis() as u64;
    if now.saturating_sub(PRODUCED.last_line_ms.load(Relaxed)) >= LINE_EVERY_MS {
        PRODUCED.last_line_ms.store(now, Relaxed);
        report("5s");
    }
}

struct Numbered<'a>(&'a Header);

impl<'a> Numbered<'a> {
    fn new(client: &Client, header: &'a Header, stamp: u32) -> Self {
        let sequence = client.next_sequence.load(Relaxed);
        header.stamp.store(stamp, Relaxed);
        client
            .next_sequence
            .store(sequence.wrapping_add(1), Release);
        header.sequence.store(sequence, Relaxed);
        Self(header)
    }

    fn publish(self) {
        fence(SeqCst);
        self.0.ready.store(1, Release);
    }
}

extern "system" fn submit(index: u32, stamp: u32) {
    if index == NO_CLIENT {
        return;
    }
    unsafe {
        let client = client_at(index as usize);
        let Some(header) = slot_being_written(client)
            .as_ref()
            .and_then(|slot| slot.header())
        else {
            return;
        };
        let client = &*client;
        Numbered::new(client, header, stamp).publish();
        if RING.holds(std::ptr::from_ref(client).cast_mut()) {
            PRODUCED.submits.fetch_add(1, Relaxed);
            PRODUCED.immediate.fetch_add((stamp == 0).into(), Relaxed);
            PRODUCED
                .peak_in_flight
                .fetch_max(RING.ready_places().count_ones().into(), Relaxed);
        } else {
            client.active.store(
                client.active.load(Relaxed).wrapping_add(1) % TITLE_SLOTS as i32,
                Relaxed,
            );
            PRODUCED.other_submits.fetch_add(1, Relaxed);
        }
    }
}

extern "system" fn consume(mixer: usize) {
    unsafe {
        let mut index = 0;
        while index < client_count() {
            let client = client_at(index);
            if RING.holds(client) {
                consume_ring(mixer, &*client);
            } else {
                consume_pair(mixer, &*client);
            }
            index += 1;
        }
    }
}

fn settled(read: impl Fn() -> u32) -> u32 {
    let mut seen = read();
    loop {
        let again = read();
        if again == seen {
            return seen;
        }
        seen = again;
    }
}

unsafe fn consume_ring(mixer: usize, client: &Client) {
    let mut allowed = SLOTS;
    while allowed > 0 {
        let taken = unsafe { take_ready(mixer, client, allowed) };
        if taken == 0 {
            return;
        }
        allowed -= taken;
    }
}

unsafe fn take_ready(mixer: usize, client: &Client, allowed: usize) -> usize {
    unsafe {
        let ready = settled(|| RING.ready_places());
        let Some(oldest) = RING.oldest_ready() else {
            return 0;
        };
        let mut taken = 0;
        for age in 0..SLOTS as u32 {
            let place = Ring::place(oldest.wrapping_add(age));
            if ready & 1 << place == 0 {
                continue;
            }
            let slot = &*RING.slots[place].load(Relaxed);
            if take(mixer, client, slot) {
                MIXED.consumed.fetch_add(1, Relaxed);
                taken += 1;
                if taken == allowed {
                    break;
                }
            }
        }
        taken
    }
}

unsafe fn consume_pair(mixer: usize, client: &Client) {
    unsafe {
        let [first, second] = client.slots.each_ref();
        let sequence = |slot: &Descriptor| slot.header().map_or(0, |h| h.sequence.load(Relaxed));
        let in_order = if sequence(second) < sequence(first) {
            [second, first]
        } else {
            [first, second]
        };
        for slot in in_order {
            if take(mixer, client, slot) {
                MIXED.other_consumed.fetch_add(1, Relaxed);
            }
        }
    }
}

unsafe fn take(mixer: usize, client: &Client, slot: &Descriptor) -> bool {
    unsafe {
        let completed = (*((mixer + MIXER_COMPLETED) as *const AtomicU32)).load(Relaxed);
        let Some(header) = slot
            .header()
            .filter(|h| h.is_ready() && h.is_due(completed))
        else {
            return false;
        };
        client
            .last_consumed
            .store(header.sequence.load(Relaxed), Relaxed);
        run_commands(mixer, slot);
        slot.written.store(0, Relaxed);
        header.ready.store(0, Release);
        title!(RELEASE_SEMAPHORE, fn(*mut c_void, i32))(header.semaphore.load(Relaxed), 1);
        true
    }
}

unsafe fn run_commands(mixer: usize, slot: &Descriptor) {
    let mut at = 0u32;
    let mut run = 0;
    while at < slot.written.load(Relaxed) {
        unsafe {
            let command = slot.data.load(Relaxed).add(at as usize).cast::<u32>();
            let header = command.read();
            if header < SMALLEST_HEADER {
                break;
            }
            at = at.wrapping_add(header >> COMMAND_BYTES_SHIFT);
            if header & COMMAND_KIND != COMMAND_KIND {
                title!(RUN_COMMAND, fn(usize, *mut u32))(mixer, command);
                run += 1;
            }
        }
    }
    MIXED.commands.fetch_add(run, Relaxed);
}

extern "system" fn teardown(mixer: usize) {
    unsafe {
        let is_started = ((mixer + MIXER_STARTED) as *const u8).read() == 1;
        let was_attached = is_started && RING.detach();
        title!(TEARDOWN, fn(usize))(mixer);
        if was_attached {
            RING.free_added();
        }
    }
}

struct Entry {
    rva: u32,
    code: &'static [u8],
    ours: usize,
}

fn entries() -> [Entry; 5] {
    [
        Entry {
            rva: CREATE_FRAME_CLIENT,
            code: &[
                0x56, 0x57, 0x48, 0x83, 0xEC, 0x28, 0x48, 0x83, 0x3D, 0xCA, 0x94, 0xC5, 0x04, 0x00,
            ],
            ours: create_frame_client as *const () as usize,
        },
        Entry {
            rva: WAIT_FOR_SLOT,
            code: &[
                0x48, 0x83, 0xEC, 0x28, 0x48, 0x83, 0x3D, 0xCC, 0xBF, 0x57, 0x0A, 0x00, 0x74, 0x18,
            ],
            ours: wait_for_slot as *const () as usize,
        },
        Entry {
            rva: SUBMIT,
            code: &[
                0x83, 0xF9, 0xFF, 0x74, 0x66, 0x48, 0x8B, 0x05, 0x44, 0x84, 0x70, 0x09,
            ],
            ours: submit as *const () as usize,
        },
        Entry {
            rva: ACTIVE_SLOT,
            code: &[
                0x85, 0xC9, 0x78, 0x1F, 0x48, 0x8B, 0x05, 0x35, 0xDD, 0xD1, 0x04,
            ],
            ours: active_slot as *const () as usize,
        },
        Entry {
            rva: CONSUME,
            code: &[
                0x41, 0x57, 0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x40, 0x66, 0x83, 0x3D,
                0x05, 0x2E, 0x74, 0x05, 0x00,
            ],
            ours: consume as *const () as usize,
        },
    ]
}

#[derive(Debug)]
enum Refusal {
    Unchanged(String),
    Mixed(String),
}

unsafe fn title_code(at: usize, bytes: usize) -> &'static [u8] {
    unsafe { std::slice::from_raw_parts(at as *const u8, bytes) }
}

unsafe fn place_all(base: usize, entries: &[Entry]) -> Result<(), String> {
    for entry in entries {
        unsafe { larp_loader::replace(base + entry.rva as usize, entry.code, entry.ours) }
            .map_err(|error| format!("{:#x}: {error}", entry.rva))?;
    }
    let at = base + TEARDOWN_CALL as usize;
    unsafe { larp_loader::call_site(at, &TEARDOWN_CALL_CODE, teardown as *const () as usize) }
        .map_err(|error| format!("{TEARDOWN_CALL:#x}: {error}"))
}

unsafe fn put_back(
    originals: &[SavedPatch],
    restore: impl Fn(&SavedPatch) -> Result<(), String>,
) -> Result<(), String> {
    let is_altered = |site: &&SavedPatch| {
        let found = unsafe { title_code(site.addr, site.orig.len()) };
        found != site.orig.as_slice()
    };
    let mut left: Vec<String> = originals
        .iter()
        .rev()
        .filter(is_altered)
        .filter_map(|site| restore(site).err())
        .collect();
    let still_altered = originals.iter().filter(is_altered);
    left.extend(still_altered.map(|site| format!("{:#x} is still altered", site.addr)));
    if left.is_empty() {
        Ok(())
    } else {
        Err(left.join("; "))
    }
}

unsafe fn install(
    base: usize,
    restore: impl Fn(&SavedPatch) -> Result<(), String>,
) -> Result<(), Refusal> {
    let entries = entries();
    let replaced: Vec<(u32, &[u8])> = entries
        .iter()
        .map(|entry| (entry.rva, entry.code))
        .chain([(TEARDOWN_CALL, &TEARDOWN_CALL_CODE[..])])
        .collect();
    for &(rva, code) in replaced.iter().chain(&RELIED_ON) {
        if unsafe { title_code(base + rva as usize, code.len()) } != code {
            let why = format!("title code at {rva:#x} does not match");
            return Err(Refusal::Unchanged(why));
        }
    }
    TITLE.store(base, Release);
    let Err(why) = (unsafe { place_all(base, &entries) }) else {
        return Ok(());
    };
    let originals: Vec<SavedPatch> = replaced
        .iter()
        .map(|&(rva, code)| SavedPatch {
            addr: base + rva as usize,
            orig: code.to_vec(),
        })
        .collect();
    Err(match unsafe { put_back(&originals, restore) } {
        Ok(()) => Refusal::Unchanged(why),
        Err(left) => Refusal::Mixed(format!("{why}; not undone: {left}")),
    })
}

fn is_requested(value: Option<&str>) -> bool {
    match value.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
        Some("1" | "on" | "true" | "yes") => true,
        Some("0" | "off" | "false" | "no") => false,
        _ => ON_BY_DEFAULT,
    }
}

fn is_wanted() -> bool {
    is_requested(std::env::var("LARP_AUDIO_RING_8").ok().as_deref())
}

/// Installs the 8-slot audio command ring over the mapped program at `base`
/// before any title thread runs. Returns `Err` only if a partial patch could not
/// be rolled back (preventing startup with half-replaced audio code).
///
/// # Safety
/// `base` is where the program of this build is mapped, and nothing of it runs yet.
pub(crate) unsafe fn start(base: usize) -> Result<(), String> {
    let requested = is_wanted();
    let enabled = if !requested {
        false
    } else {
        // SAFETY: by contract.
        match unsafe { install(base, |patch| patch.restore()) } {
            Ok(()) => true,
            Err(Refusal::Unchanged(why)) => {
                ENTRY_MISMATCH_FALLBACKS.fetch_add(1, Relaxed);
                tracing::warn!(
                    "audio_cmd_ring: {why}; the title keeps its own {TITLE_SLOTS} slots"
                );
                false
            }
            Err(Refusal::Mixed(why)) => {
                let msg = format!(
                    "audio_cmd_ring: {why}; the title's audio code is part replaced and cannot run"
                );
                tracing::error!("{msg}");
                return Err(msg);
            }
        }
    };
    ENABLED.store(enabled, Relaxed);
    tracing::info!("{}", banner(requested, enabled));
    Ok(())
}

/// Periodic status suffix appended to `hustler_sound::line()` when active.
pub(crate) fn line_suffix() -> Option<String> {
    ENABLED.load(Relaxed).then(|| summary("10s"))
}

fn banner(requested: bool, enabled: bool) -> String {
    format!(
        "LARP_AUDIO_RING_8={} audio_cmd_ring: enabled={enabled} slots={} min_age_mixes={MIN_AGE_MIXES} slot_bytes={FRAME_SLOT_BYTES} entry_mismatch_fallbacks={}",
        u8::from(requested),
        if enabled { SLOTS } else { TITLE_SLOTS },
        ENTRY_MISMATCH_FALLBACKS.load(Relaxed),
    )
}

fn summary(at: &str) -> String {
    let [submits, immediate, other_submits, would_wait, peak] = [
        &PRODUCED.submits,
        &PRODUCED.immediate,
        &PRODUCED.other_submits,
        &PRODUCED.two_slot_would_wait,
        &PRODUCED.peak_in_flight,
    ]
    .map(|counter| counter.load(Relaxed));
    let [consumed, other_consumed, commands] =
        [&MIXED.consumed, &MIXED.other_consumed, &MIXED.commands]
            .map(|counter| counter.load(Relaxed));
    format!(
        "audio_cmd_ring: submits={submits} consumed={consumed} immediate_stamp0={immediate} {} {} two_slot_would_wait={would_wait} peak_inflight={peak} other_submits={other_submits} other_consumed={other_consumed} commands={commands} attach_refusals={} entry_mismatch_fallbacks={} at={at}",
        PRODUCED.frame_waits.summary("frame"),
        PRODUCED.other_waits.summary("other"),
        ATTACH_REFUSALS.load(Relaxed),
        ENTRY_MISMATCH_FALLBACKS.load(Relaxed),
    )
}

fn report(at: &str) {
    tracing::info!("{}", summary(at));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::sync::atomic::AtomicI64;
    use std::sync::{Mutex, MutexGuard};

    use windows::Win32::Foundation::{CloseHandle, HANDLE, WAIT_OBJECT_0};
    use windows::Win32::System::Memory::{
        MEM_COMMIT, MEM_RELEASE, MEM_RESERVE, PAGE_EXECUTE_READWRITE, VirtualAlloc, VirtualFree,
    };
    use windows::Win32::System::Threading::{
        CreateSemaphoreExW, ReleaseSemaphore, WaitForSingleObject,
    };
    use windows::core::PCWSTR;

    const FRAME_NAME: u32 = 0x1234_5678;
    const FAKE_IMAGE_BYTES: usize = 0xA92_5000;
    const CONTEXT_BYTES: usize = 0x2000;
    const CANARY: u8 = 0xA5;
    const CANARY_BYTES: usize = 64;
    const BLOCK_PREFIX: usize = 16;
    const MIXES_PER_CYCLE: u64 = 15;
    const MIX_TURNS_PER_CYCLE: u64 = 16;
    const MIX_TURN_NS: u64 = 5_000_000;
    const FIRST_COMPLETED: u32 = 100;

    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());
    static RAN: Mutex<Vec<Ran>> = Mutex::new(Vec::new());
    static LIVE_BLOCKS: AtomicI64 = AtomicI64::new(0);
    static LIVE_SEMAPHORES: AtomicI64 = AtomicI64::new(0);
    static BLOCKED_WAITS: AtomicU64 = AtomicU64::new(0);
    static CLOCK: Clock = Clock::new();
    static MIXER_BLOCK: AtomicUsize = AtomicUsize::new(0);

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    struct Ran {
        serial: u32,
        kind: u32,
        completed: u32,
    }

    struct Clock {
        is_simulated: AtomicBool,
        now_ns: AtomicU64,
        mixes: AtomicU64,
    }

    impl Clock {
        const fn new() -> Self {
            Self {
                is_simulated: AtomicBool::new(false),
                now_ns: AtomicU64::new(0),
                mixes: AtomicU64::new(0),
            }
        }

        fn next_mix_ns(&self) -> u64 {
            let mix = self.mixes.load(Relaxed);
            (mix / MIXES_PER_CYCLE * MIX_TURNS_PER_CYCLE + mix % MIXES_PER_CYCLE) * MIX_TURN_NS
        }

        fn run_next_mix(&self) {
            self.now_ns.fetch_max(self.next_mix_ns(), Relaxed);
            self.mixes.fetch_add(1, Relaxed);
            consume(MIXER_BLOCK.load(Relaxed));
            completed_mixes().fetch_add(1, Relaxed);
        }

        fn advance(&self, ns: u64) {
            let until = self.now_ns.load(Relaxed) + ns;
            while self.next_mix_ns() <= until {
                self.run_next_mix();
            }
            self.now_ns.store(until, Relaxed);
        }
    }

    fn completed_mixes() -> &'static AtomicU32 {
        unsafe { &*((MIXER_BLOCK.load(Relaxed) + MIXER_COMPLETED) as *const AtomicU32) }
    }

    pub(super) unsafe fn alloc(layout: Layout) -> *mut u8 {
        assert!(layout.align() <= BLOCK_PREFIX);
        let bytes = layout.size();
        let whole = BLOCK_PREFIX + bytes + CANARY_BYTES;
        let block = unsafe { std::alloc::alloc(Layout::from_size_align(whole, 16).unwrap()) };
        unsafe {
            std::ptr::write_bytes(block, CANARY, whole);
            block.cast::<usize>().write(bytes);
            LIVE_BLOCKS.fetch_add(1, Relaxed);
            block.add(BLOCK_PREFIX)
        }
    }

    pub(super) unsafe fn dealloc(memory: *mut u8, layout: Layout) {
        let bytes = unsafe { memory.sub(BLOCK_PREFIX).cast::<usize>().read() };
        assert_eq!(bytes, layout.size());
        free(memory);
    }

    fn free(memory: *mut u8) {
        unsafe {
            let block = memory.sub(BLOCK_PREFIX);
            let bytes = block.cast::<usize>().read();
            let tail = std::slice::from_raw_parts(memory.add(bytes), CANARY_BYTES);
            assert!(tail.iter().all(|&b| b == CANARY), "wrote past a {bytes:#x}-byte block");
            LIVE_BLOCKS.fetch_sub(1, Relaxed);
            std::alloc::dealloc(
                block,
                Layout::from_size_align(BLOCK_PREFIX + bytes + CANARY_BYTES, 16).unwrap(),
            );
        }
    }

    extern "system" fn os_create_semaphore(
        _security: *const c_void,
        first: i32,
        most: i32,
        _name: *const u16,
        flags: u32,
        access: u32,
    ) -> *mut c_void {
        LIVE_SEMAPHORES.fetch_add(1, Relaxed);
        let handle =
            unsafe { CreateSemaphoreExW(None, first, most, PCWSTR::null(), Some(flags), access) }
                .expect("CreateSemaphoreExW");
        handle.0
    }

    extern "system" fn os_close(handle: *mut c_void) -> i32 {
        if !handle.is_null() {
            LIVE_SEMAPHORES.fetch_sub(1, Relaxed);
            unsafe { CloseHandle(HANDLE(handle)) }.expect("CloseHandle");
        }
        1
    }

    extern "system" fn os_wait(handle: *mut c_void, ms: u32) -> u8 {
        let is_free = || unsafe { WaitForSingleObject(HANDLE(handle), 0) } == WAIT_OBJECT_0;
        if is_free() {
            return 1;
        }
        BLOCKED_WAITS.fetch_add(1, Relaxed);
        if CLOCK.is_simulated.load(Relaxed) {
            while !is_free() {
                CLOCK.run_next_mix();
            }
            return 1;
        }
        (unsafe { WaitForSingleObject(HANDLE(handle), ms) } == WAIT_OBJECT_0).into()
    }

    extern "system" fn os_release(handle: *mut c_void, count: i32) {
        unsafe { ReleaseSemaphore(HANDLE(handle), count, None) }.expect("ReleaseSemaphore");
    }

    extern "system" fn run_command_stub(_mixer: usize, command: *const u32) {
        let (header, serial) = unsafe { (command.read(), command.add(1).read()) };
        RAN.lock().unwrap().push(Ran {
            serial,
            kind: header & COMMAND_KIND,
            completed: completed_mixes().load(Relaxed),
        });
    }

    extern "system" fn nothing() {}

    extern "system" fn fake_find(name: u32) -> u32 {
        let is_named = |&index: &usize| unsafe { (*client_at(index)).name.load(Relaxed) == name };
        (0..unsafe { client_count() })
            .find(is_named)
            .map_or(NO_CLIENT, |index| index as u32)
    }

    extern "system" fn fake_create(name: u32, bytes: u32) -> u32 {
        unsafe {
            let client = alloc(Layout::from_size_align(size_of::<Client>(), 16).unwrap()).cast::<Client>();
            client.cast::<u8>().write_bytes(0, size_of::<Client>());
            for at in 0..TITLE_SLOTS {
                let header = Header::new();
                header.semaphore.store(
                    os_create_semaphore(null(), 1, 0x7FFF, null(), 0, SEMAPHORE_ACCESS),
                    Relaxed,
                );
                (&raw mut (*client).headers[at]).write(header);
                let slot = Descriptor::new();
                slot.header.store(&raw mut (*client).headers[at], Relaxed);
                slot.data
                    .store(alloc(Layout::from_size_align(bytes as usize, 16).unwrap()), Relaxed);
                slot.capacity.store(bytes, Relaxed);
                slot.owns_data.store(1, Relaxed);
                slot.name.store(name, Relaxed);
                (&raw mut (*client).slots[at]).write(slot);
            }
            (*client).name.store(name, Relaxed);
            (*client).active.store(FIRST_ACTIVE, Relaxed);
            let index = client_count();
            (*(address(CLIENTS) as *const AtomicPtr<AtomicPtr<Client>>))
                .load(Relaxed)
                .add(index)
                .write(AtomicPtr::new(client));
            (*(address(CLIENT_COUNT) as *const AtomicU16)).store(index as u16 + 1, Relaxed);
            index as u32
        }
    }

    extern "system" fn fake_teardown(mixer: usize) {
        unsafe {
            if ((mixer + MIXER_STARTED) as *const u8).read() != 1 {
                return;
            }
            for index in 0..client_count() {
                let client = client_at(index);
                for (slot, header) in (*client).slots.iter().zip(&(*client).headers) {
                    os_close(header.semaphore.load(Relaxed));
                    let data = slot.data.swap(null_mut(), Relaxed);
                    if !data.is_null() {
                        free(data);
                    }
                }
                free(client.cast());
            }
            (*(address(CLIENT_COUNT) as *const AtomicU16)).store(0, Relaxed);
        }
    }

    unsafe fn write_jump(at: usize, target: usize) {
        unsafe {
            (at as *mut [u8; 6]).write([0xFF, 0x25, 0, 0, 0, 0]);
            ((at + 6) as *mut usize).write_unaligned(target);
        }
    }

    struct Rig {
        eight_slots: bool,
        base: usize,
        frame: Vec<usize>,
        context: Vec<usize>,
        mixer: Vec<usize>,
        blocks_before: i64,
        semaphores_before: i64,
        _alone: MutexGuard<'static, ()>,
    }

    impl Rig {
        fn new(eight_slots: bool) -> Self {
            let alone = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
            let base = unsafe {
                VirtualAlloc(None, FAKE_IMAGE_BYTES, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE)
            } as usize;
            assert_ne!(base, 0);
            TITLE.store(base, Relaxed);
            let functions: [(u32, usize); 8] = [
                (FIND_CLIENT, fake_find as *const () as usize),
                (CREATE_CLIENT, fake_create as *const () as usize),
                (CLOSE_HANDLE, os_close as *const () as usize),
                (WAIT_HANDLE, os_wait as *const () as usize),
                (RELEASE_SEMAPHORE, os_release as *const () as usize),
                (RUN_COMMAND, run_command_stub as *const () as usize),
                (SET_CURRENT_CLIENT, nothing as *const () as usize),
                (TEARDOWN, fake_teardown as *const () as usize),
            ];
            for (rva, func) in functions {
                unsafe { write_jump(base + rva as usize, func) };
            }
            unsafe {
                ((base + CREATE_SEMAPHORE_IMPORT as usize) as *mut usize)
                    .write(os_create_semaphore as *const () as usize);
            }
            for counter in [
                &PRODUCED.submits,
                &PRODUCED.immediate,
                &PRODUCED.other_submits,
                &PRODUCED.frame_waits.count,
                &PRODUCED.other_waits.count,
                &PRODUCED.two_slot_would_wait,
                &PRODUCED.peak_in_flight,
                &MIXED.consumed,
                &MIXED.other_consumed,
                &MIXED.commands,
                &BLOCKED_WAITS,
                &CLOCK.now_ns,
                &CLOCK.mixes,
            ] {
                counter.store(0, Relaxed);
            }
            RAN.lock().unwrap().clear();

            let mut rig = Self {
                eight_slots,
                base,
                frame: vec![0; CONTEXT_BYTES / 8],
                context: vec![0; CONTEXT_BYTES / 8],
                mixer: vec![0; CONTEXT_BYTES / 8],
                blocks_before: LIVE_BLOCKS.load(Relaxed),
                semaphores_before: LIVE_SEMAPHORES.load(Relaxed),
                _alone: alone,
            };
            let mixer = rig.mixer.as_mut_ptr() as usize;
            let context = rig.context.as_mut_ptr() as usize;
            MIXER_BLOCK.store(mixer, Relaxed);
            unsafe {
                ((mixer + MIXER_STARTED) as *mut u8).write(1);
                ((context + FRAME_CLIENT_NAME) as *mut u32).write(FRAME_NAME);
                ((base + MIXER as usize) as *mut usize).write(mixer);
                ((base + FRAME_CONTEXT as usize) as *mut usize).write(context);
                let table = Box::leak(Box::new([const { AtomicPtr::new(null_mut::<Client>()) }; 16]));
                (*(address(CLIENTS) as *const AtomicPtr<AtomicPtr<Client>>))
                    .store(table.as_mut_ptr(), Relaxed);
            }
            completed_mixes().store(FIRST_COMPLETED, Relaxed);
            rig
        }

        fn create_frame_client(&self) -> u32 {
            let frame = self.frame.as_ptr() as usize;
            let index = (frame + FRAME_CLIENT_INDEX) as *mut u32;
            unsafe {
                if self.eight_slots {
                    create_frame_client(frame);
                } else {
                    index.write(fake_create(FRAME_NAME, FRAME_SLOT_BYTES));
                }
                index.read()
            }
        }

        fn write(&self, index: u32, serial: u32, kind: u32) {
            const BYTES: u32 = 8;
            unsafe {
                let slot = &*active_slot(index as i32);
                let at = slot.written.load(Relaxed);
                assert!(at + BYTES <= slot.capacity.load(Relaxed));
                assert!(!slot.header().unwrap().is_ready(), "wrote into a slot the mixer still owns");
                let command = slot.data.load(Relaxed).add(at as usize).cast::<u32>();
                command.write(BYTES << COMMAND_BYTES_SHIFT | kind);
                command.add(1).write(serial);
                slot.written.store(at + BYTES, Relaxed);
            }
        }

        fn play(&self, index: u32, frame_ns: u64, frames: u32) -> (Vec<Ran>, Vec<u32>, u64) {
            const COMMANDS: u32 = 3;
            CLOCK.is_simulated.store(true, Relaxed);
            let mut stamps = Vec::new();
            let blocked_before = BLOCKED_WAITS.load(Relaxed);
            for frame in 0..frames {
                wait_for_slot(index as i32);
                for cmd in 0..COMMANDS {
                    self.write(index, frame * COMMANDS + cmd, cmd);
                }
                self.write(index, u32::MAX, COMMAND_KIND);
                CLOCK.advance(frame_ns * 6 / 10);
                let stamp = completed_mixes().load(Relaxed);
                stamps.extend([stamp; COMMANDS as usize]);
                submit(index, stamp);
                CLOCK.advance(frame_ns - frame_ns * 6 / 10);
            }
            CLOCK.advance(MIX_TURN_NS * 6);
            CLOCK.is_simulated.store(false, Relaxed);
            let ran = std::mem::take(&mut *RAN.lock().unwrap());
            (ran, stamps, BLOCKED_WAITS.load(Relaxed) - blocked_before)
        }

        fn end(&self) {
            teardown(self.mixer.as_ptr() as usize);
            assert_eq!(unsafe { client_count() }, 0);
            assert_eq!(LIVE_BLOCKS.load(Relaxed), self.blocks_before, "buffers leaked");
            assert_eq!(LIVE_SEMAPHORES.load(Relaxed), self.semaphores_before, "semaphores leaked");
            assert!(RING.client.load(Relaxed).is_null());
        }
    }

    impl Drop for Rig {
        fn drop(&mut self) {
            CLOCK.is_simulated.store(false, Relaxed);
            unsafe {
                if RING.detach() {
                    RING.free_added();
                }
                let _ = VirtualFree(self.base as *mut c_void, 0, MEM_RELEASE);
            }
        }
    }

    #[test]
    fn eight_slots_never_stall_while_two_slots_do() {
        let rig = Rig::new(true);
        let index = rig.create_frame_client();
        for fps in [90u64, 120, 240] {
            let (ran, stamps, blocked) = rig.play(index, 1_000_000_000 / fps, 500);
            assert_eq!(blocked, 0, "{fps} FPS stalled on 8 slots");
            assert_eq!(ran.len(), stamps.len());
            for (i, (r, &stamp)) in ran.iter().zip(&stamps).enumerate() {
                assert_eq!(r.serial, i as u32);
                assert_eq!(r.completed, stamp + MIN_AGE_MIXES);
                assert_eq!(r.kind, r.serial % 3);
            }
        }
        assert!(PRODUCED.two_slot_would_wait.load(Relaxed) > 0);
        assert!((3..SLOTS as u64).contains(&PRODUCED.peak_in_flight.load(Relaxed)));
        rig.end();
        drop(rig);

        let two = Rig::new(false);
        let index = two.create_frame_client();
        let (_, _, blocked) = two.play(index, 1_000_000_000 / 120, 500);
        assert!(blocked > 0, "120 FPS should stall on 2 slots");
        two.end();
    }

    #[test]
    fn env_switch_and_rollback_and_mismatch_fail_closed() {
        assert!(is_requested(None));
        assert!(is_requested(Some("1")));
        assert!(!is_requested(Some("0")));
        assert!(!is_requested(Some("off")));
        assert_eq!(Ring::place(u32::MAX), 0);

        let reads = [1u32, 3, 7, 7];
        let idx = Cell::new(0usize);
        assert_eq!(
            settled(|| {
                let i = idx.get();
                idx.set(i + 1);
                reads[i]
            }),
            7
        );

        let mut a = [1u8, 2, 3, 4];
        let orig_a = a.to_vec();
        a[0] = 0xE9;
        let patches = [SavedPatch { addr: a.as_mut_ptr() as usize, orig: orig_a.clone() }];
        unsafe {
            put_back(&patches, |p| {
                std::ptr::copy_nonoverlapping(p.orig.as_ptr(), p.addr as *mut u8, p.orig.len());
                Ok(())
            })
            .unwrap();
        }
        assert_eq!(a.as_slice(), orig_a.as_slice());

        // Populate all 20 verified sites, then corrupt only the last RELIED_ON byte
        // to prove install() refuses before modifying any function prologue.
        let mut image = vec![0x90u8; 0x5CD_0000];
        for e in entries() {
            image[e.rva as usize..e.rva as usize + e.code.len()].copy_from_slice(e.code);
        }
        image[TEARDOWN_CALL as usize..TEARDOWN_CALL as usize + TEARDOWN_CALL_CODE.len()]
            .copy_from_slice(&TEARDOWN_CALL_CODE);
        for &(rva, code) in &RELIED_ON {
            image[rva as usize..rva as usize + code.len()].copy_from_slice(code);
        }
        let last_rva = RELIED_ON.last().unwrap().0 as usize;
        image[last_rva] ^= 0xFF;
        let before_create = image[CREATE_FRAME_CLIENT as usize..CREATE_FRAME_CLIENT as usize + 14].to_vec();
        let outcome = unsafe { install(image.as_ptr() as usize, |_| Ok(())) };
        assert!(matches!(outcome, Err(Refusal::Unchanged(_))));
        assert_eq!(&image[CREATE_FRAME_CLIENT as usize..CREATE_FRAME_CLIENT as usize + 14], before_create.as_slice());
        assert!(banner(true, false).contains("slots=2"));
        assert!(banner(true, true).contains("slots=8"));
        assert!(summary("test").contains("at=test"));
    }
}
