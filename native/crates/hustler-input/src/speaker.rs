//! The DualSense's speaker, played as the console version plays it. Ported
//! from Chris346logo/dualsense-ps5-parity 1.3 (`dualsense/speaker.rs`,
//! GPL-3.0-or-later) onto `haptics` and `playstation`.
//!
//! The title's output selector 6 is for sounds on the controller: a mix group
//! `Pad`, mono, made and registered just before `PadHaptics`. Its send is one
//! mono send at twice the voice's gain, with no pan, before the haptics a
//! flagged sound also gets. This build makes no `Pad` group, and its routing
//! puts selector 6 on selector 2's group, the main output (`0x144de67b0`).
//! Here, while the pad's audio is playing:
//!
//! - `Pad` is made and registered before `PadHaptics` (the call to
//!   `PadHaptics`' maker in the audio set-up, `0x141d2dd9d`);
//! - the fallback leaves selector 6 alone (`0x144de69cf`);
//! - the selector's group lookup (`0x144de7250`, called at `0x144de6ab3`)
//!   gives `Pad` for selector 6;
//! - the selector-6 case (`0x144de6bc0`) makes the send to `Pad` with the
//!   title's own send (`0x144de7800`: group, gain, the voice's sends, the
//!   channel) before the haptics;
//! - the group's frame is taken at the mixer's output step (`haptics`) and
//!   played on the speaker: the pad's 4-channel USB audio, channel 2, with
//!   the pad's output path set to its speaker (`set_report`).

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU8, AtomicU32, AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard, OnceLock};

use crate::endpoint::{self, Container};
use crate::haptics::{FRAME, GROUP_BUFFERS, GROUP_CHANNELS, GROUP_COUNT, GROUP_SIZE, GROUPS, MANAGER};
use crate::options::{self, DualSenseOption};

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// The call to `PadHaptics`' maker in the audio set-up.
const MAKERS_CALL: usize = 0x1d2_dd9d;
const MAKERS_CALL_BYTES: [u8; 5] = [0xe8, 0x2e, 0x52, 0xf8, 0x03];
const PAD_HAPTICS_MAKER: usize = 0x5cb_2fd0;
/// The mix manager's group maker and its registration.
const MAKE_GROUP: usize = 0x180_e380;
const REGISTER_GROUP: usize = 0x58f_baa0;
/// In the manager: the room for groups (u32, beside the count of groups
/// made), and the registered groups' count (of 18 places from +0x1240).
const GROUP_ROOM: usize = 0x10;
const REGISTERED: usize = 0x12d0;
const REGISTER_ROOM: u32 = 18;
/// The groups the title makes and registers from here to the end of its
/// set-up: `PadHaptics`, and two more in the next call (`0x145cb3030`).
const TITLES_OWN: u32 = 3;

/// The routing's fallback, `mov edi, 2` (the voice's selector 6 made 2).
const FALLBACK: usize = 0x4de_69cf;
const FALLBACK_BYTES: [u8; 5] = [0xbf, 0x02, 0x00, 0x00, 0x00];
/// The selector's group lookup and its call in the routing.
const LOOKUP: usize = 0x4de_7250;
const LOOKUP_CALL: usize = 0x4de_6ab3;
const LOOKUP_CALL_BYTES: [u8; 5] = [0xe8, 0x98, 0x07, 0x00, 0x00];
/// The routing's `je` to its selector-6 case, and the case.
const SELECTOR_6: usize = 0x4de_6bc0;
const SELECTOR_6_BYTES: [u8; 6] = [0x0f, 0x84, 0xf6, 0x03, 0x00, 0x00];
const SELECTOR_6_CASE: usize = 0x4de_6fbc;
/// The title's single-channel send: group (ecx), gain (xmm1), the voice's
/// sends (r8), the channel (r9d); its first bytes.
const SEND: usize = 0x4de_7800;
const SEND_ENTRY: [u8; 8] = [0x48, 0x83, 0xec, 0x48, 0x83, 0xf9, 0xff, 0x74];

/// The routing's send to a group with the voice's pan: group (ecx), gain
/// (xmm1), the pan (r8: four vectors in the routing's frame at +0x50), the
/// voice's sends (r9); its first bytes.
const PAN_SEND: usize = 0x4de_7060;
const PAN_SEND_ENTRY: [u8; 8] = [0x83, 0xf9, 0xff, 0x74, 0x3d, 0xc4, 0xe2, 0x79];

/// The most samples kept waiting (50 ms).
const BACKLOG: usize = 2400;

/// The output report's audio fields (SDL's `DS5EffectsState_t`): the
/// enable bits for the speaker's volume (0x20) and the audio control
/// (0x80) in byte 0, the speaker's volume (byte 5), and the output path
/// (bits 4-5 of byte 7): 3, the right channel on the speaker.
const ENABLE_SPEAKER_VOLUME: u8 = 0x20;
const ENABLE_AUDIO_CONTROL: u8 = 0x80;
/// The PS5's volume, and the loudest the pad takes.
pub(crate) const SPEAKER_VOLUME: u8 = 0x64;
/// The quietest of the menu's: below 0x3d the pad is silent.
const QUIETEST: u8 = 0x40;
const PATH_SPEAKER: u8 = 0x30;

static BASE: AtomicUsize = AtomicUsize::new(0);
static INSTALLED: AtomicBool = AtomicBool::new(false);
/// `Pad`: the group and its index. Until it is made not -1, which is the
/// title's "no group" and must not pass for it in [`selector_6`].
static GROUP: AtomicUsize = AtomicUsize::new(0);
static GROUP_ID: AtomicI32 = AtomicI32::new(i32::MIN);
/// The title's audio set-up came by [`make_groups`].
static SET_UP: AtomicBool = AtomicBool::new(false);
/// 1 while a DualSense's audio runs and the speaker is not turned off. Every
/// hook tests it first: while it is 0 no code of ours follows voices or lines.
pub(crate) static ARMED: AtomicU32 = AtomicU32::new(0);
/// Whether the pad's speaker plays: its output path is confirmed.
static ROUTED: AtomicU32 = AtomicU32::new(0);
/// Read by the fallback's stub: 1 while selector 6, the phone's own sounds and
/// the GPS, goes to `Pad`, and the voices from the phone to the pad as well.
static PHONE_ROUTED: AtomicU32 = AtomicU32::new(0);
/// The selector's group lookup in the image, for [`group_for`].
static LOOKUP_AT: AtomicUsize = AtomicUsize::new(0);
static SEND_AT: AtomicUsize = AtomicUsize::new(0);
static PAN_SEND_AT: AtomicUsize = AtomicUsize::new(0);
/// Whether a voice for `Pad` also goes to the main output, read by
/// [`selector_6`]: 1 unless the pad plays it alone ([`pad_only`]).
static MAIN_TOO: AtomicU32 = AtomicU32::new(1);
static CASE_AT: AtomicUsize = AtomicUsize::new(0);
/// The streams a sound has come from ([`FROM_PAD`] and the others), set by the
/// mixer and told in the log by the player ([`tell_first_sounds`]).
static HEARD: AtomicU8 = AtomicU8::new(0);
const FROM_PAD: u8 = 1;
const FROM_RADIO: u8 = 2;
const FROM_HANDSET: u8 = 4;
/// The group's samples from the mixer to the player.
static RING: Mutex<VecDeque<f32>> = Mutex::new(VecDeque::new());

/// `LARP_DS_SPEAKER=0` leaves the speaker out.
fn enabled() -> bool {
    !std::env::var("LARP_DS_SPEAKER").is_ok_and(|v| {
        let v = v.trim();
        ["0", "off", "false", "no"]
            .iter()
            .any(|off| v.eq_ignore_ascii_case(off))
    })
}

/// The sounds on the main output as well: the menu's choice, else
/// `LARP_DS_SPEAKER=both`.
fn both() -> bool {
    static BOTH: OnceLock<bool> = OnceLock::new();
    match options::chosen(DualSenseOption::Speaker) {
        Some(choice) => choice == 2.0,
        None => *BOTH.get_or_init(|| {
            std::env::var("LARP_DS_SPEAKER")
                .is_ok_and(|v| v.trim().eq_ignore_ascii_case("both"))
        }),
    }
}

/// The connection whose speaker plays, and what its own reader has said of it.
/// The hooks never take its lock: they read what [`Owner::publish`] stores.
struct Owner {
    /// The connection's id; `None` without a DualSense, with two on cables, or
    /// with one on a cable whose sound output cannot be told.
    id: Option<u64>,
    /// Over the cable: the physical device it is, which its sound output is
    /// a part of too.
    wired: Option<Container>,
    /// Whether headphones are in its jack, once it has said.
    jack: Option<bool>,
    /// Whether its reports are to turn its speaker on.
    asked: bool,
    /// Whether it took the last report that did.
    path: bool,
}

static OWNER: Mutex<Owner> = Mutex::new(Owner::none());

impl Owner {
    const fn none() -> Owner {
        Owner {
            id: None,
            wired: None,
            jack: None,
            asked: false,
            path: false,
        }
    }

    /// Lets the hooks move sounds to the pad, or not any more. They do only
    /// while the pad's output path is confirmed to be its speaker.
    fn publish(&self) {
        let on = self.asked && self.path;
        MAIN_TOO.store(u32::from(!pad_only(both(), self.path)), Ordering::Release);
        PHONE_ROUTED.store(
            u32::from(on && options::on(DualSenseOption::PhoneSpeaker)),
            Ordering::Release,
        );
        let was = ROUTED.swap(u32::from(on), Ordering::AcqRel) != 0;
        if was != on {
            for ring in [&RING, &SCANNER, &HANDSET] {
                lock(ring).clear();
            }
            if on {
                tracing::info!("controller speaker: phone, calls and police radio go to the pad");
            }
        }
    }
}

/// The pads open now: `id` is the connection whose speaker is used, over the
/// cable when `wired` (the device it is). Another one than before starts with
/// nothing known, and nothing moves to it until it has said its own; with
/// `None` the hooks are the title's own code again when this returns.
pub(crate) fn own(id: Option<u64>, wired: Option<Container>) {
    let mut owner = lock(&OWNER);
    if (owner.id, owner.wired) == (id, wired) {
        return;
    }
    *owner = Owner {
        id,
        wired,
        ..Owner::none()
    };
    endpoint::publish_jack(owner.wired, owner.jack);
    owner.publish();
    ARMED.store(0, Ordering::Release);
}

/// Whether the speaker is that of connection `id`.
pub(crate) fn owned_by(id: u64) -> bool {
    lock(&OWNER).id == Some(id)
}

/// The connection whose USB sound output is the one of the device `container`:
/// none for an output that Windows still lists for another pad.
pub(crate) fn usb_owner(container: Container) -> Option<u64> {
    let owner = lock(&OWNER);
    owner.id.filter(|_| owner.wired == Some(container))
}

/// The reader of connection `id`: whether the pad's speaker is on, as far as
/// the pad confirmed. Another's than the owner's says nothing.
pub(crate) fn path_set(id: u64, on: bool) {
    let mut owner = lock(&OWNER);
    if owner.id == Some(id) && owner.path != on {
        owner.path = on;
        owner.publish();
        tracing::info!(on, "controller speaker: output path set");
    }
}

/// Whether a voice for the pad's speaker skips the main output.
fn pad_only(both: bool, path_set: bool) -> bool {
    path_set && !both
}

/// Aims the 6-byte conditional jump at `target` (`0F 8x disp32`) at `hook` via
/// an executable 14-byte relay near `target` (`larp_loader::near_data`).
///
/// # Safety
/// `target` is mapped title code whose 6 bytes are `old`; no title thread runs yet.
unsafe fn jump_site(target: usize, old: &[u8; 6], hook: usize) -> Result<(), String> {
    use windows_sys::Win32::System::Diagnostics::Debug::FlushInstructionCache;
    use windows_sys::Win32::System::Memory::{PAGE_EXECUTE_READ, VirtualProtect};
    use windows_sys::Win32::System::Threading::GetCurrentProcess;

    if old[0] != 0x0f || (old[1] & 0xf0) != 0x80 {
        return Err(format!("not a near conditional jump at {target:#x}"));
    }
    // SAFETY: mapped code, by contract.
    if unsafe { std::slice::from_raw_parts(target as *const u8, 6) } != old {
        return Err(format!("unexpected bytes at {target:#x}"));
    }
    let relay = larp_loader::near_data(target, 16).map_err(|e| e.to_string())?;
    let disp = i32::try_from(relay as i64 - (target + 6) as i64)
        .map_err(|_| format!("relay {relay:#x} out of 32-bit range from {target:#x}"))?;
    let mut code = [0xffu8, 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    code[6..].copy_from_slice(&(hook as u64).to_le_bytes());
    // SAFETY: `relay` is writable memory allocated for us by `near_data`.
    unsafe {
        std::ptr::copy_nonoverlapping(code.as_ptr(), relay as *mut u8, code.len());
        let mut prev = 0u32;
        if VirtualProtect(relay as *const _, code.len(), PAGE_EXECUTE_READ, &mut prev) == 0 {
            return Err(format!("failed to mark relay {relay:#x} executable"));
        }
        FlushInstructionCache(GetCurrentProcess(), relay as *const _, code.len());
    }
    let mut new = *old;
    new[2..6].copy_from_slice(&disp.to_le_bytes());
    // SAFETY: caller's contract.
    unsafe { larp_loader::patch(target, old, &new) }.map_err(|e| e.to_string())
}

/// Places the hooks.
///
/// # Safety
/// The title image of `size` bytes is mapped at `base` and no title code
/// runs yet.
pub(crate) unsafe fn install(base: usize, size: usize) -> Result<(), String> {
    if !enabled() {
        return Err("off (LARP_DS_SPEAKER=0); its sounds stay on the main output".into());
    }
    let sites: [(usize, &[u8]); 6] = [
        (MAKERS_CALL, &MAKERS_CALL_BYTES),
        (FALLBACK, &FALLBACK_BYTES),
        (LOOKUP_CALL, &LOOKUP_CALL_BYTES),
        (SELECTOR_6, &SELECTOR_6_BYTES),
        (SEND, &SEND_ENTRY),
        (PAN_SEND, &PAN_SEND_ENTRY),
    ];
    for (rva, bytes) in sites {
        if rva + bytes.len() > size {
            return Err(format!("title+{rva:#x} is outside the image"));
        }
        // SAFETY: the caller's; mapped code.
        if unsafe { std::slice::from_raw_parts((base + rva) as *const u8, bytes.len()) } != bytes {
            return Err(format!("title+{rva:#x} is not the expected code"));
        }
    }
    BASE.store(base, Ordering::Release);
    LOOKUP_AT.store(base + LOOKUP, Ordering::Release);
    SEND_AT.store(base + SEND, Ordering::Release);
    PAN_SEND_AT.store(base + PAN_SEND, Ordering::Release);
    CASE_AT.store(base + SELECTOR_6_CASE, Ordering::Release);
    lock(&RING).reserve(BACKLOG);
    lock(&SCANNER).reserve(BACKLOG);
    lock(&HANDSET).reserve(BACKLOG);
    let stores = [
        (SCANNER_STORE, SCANNER_STORE_BYTES),
        (HANDSET_STORE, HANDSET_STORE_BYTES),
    ];
    let found = stores.iter().all(|&(rva, bytes)| {
        // SAFETY: the caller's; mapped code, inside the image (checked).
        rva + bytes.len() <= size
            && unsafe { std::slice::from_raw_parts((base + rva) as *const u8, bytes.len()) }
                == bytes
    });
    BUSES_READY.store(found, Ordering::Release);
    if !found {
        tracing::warn!(
            "controller speaker: the police radio's and the phone's buses are not where they were; they stay on the normal output"
        );
    }
    // SAFETY: the caller's; each site was compared above.
    unsafe {
        larp_loader::call_site(
            base + MAKERS_CALL,
            &MAKERS_CALL_BYTES,
            make_groups as *const () as usize,
        )
        .map_err(|e| format!("the group makers: {e}"))?;
        larp_loader::call_stub(base + FALLBACK, &FALLBACK_BYTES, &fallback_stub())
            .map_err(|e| format!("the routing's fallback: {e}"))?;
        larp_loader::call_site(
            base + LOOKUP_CALL,
            &LOOKUP_CALL_BYTES,
            group_for_voice as *const () as usize,
        )
        .map_err(|e| format!("the group lookup: {e}"))?;
        jump_site(
            base + SELECTOR_6,
            &SELECTOR_6_BYTES,
            selector_6 as *const () as usize,
        )
        .map_err(|e| format!("the selector-6 case: {e}"))?;
    }
    // SAFETY: the caller's.
    unsafe { lines::install(base, size) };
    INSTALLED.store(true, Ordering::Release);
    Ok(())
}

/// In place of `mov edi, 2`: 6 (the voice's own selector) while selector 6
/// goes to `Pad`, else 2; every other register and the flags as they were.
fn fallback_stub() -> Vec<u8> {
    let mut code = vec![0x50, 0x9c]; // push rax; pushfq
    code.extend_from_slice(&[0x48, 0xb8]); // mov rax, &PHONE_ROUTED
    code.extend_from_slice(&(&PHONE_ROUTED as *const AtomicU32 as u64).to_le_bytes());
    code.extend_from_slice(&[0x83, 0x38, 0x00]); // cmp dword [rax], 0
    code.extend_from_slice(&[0xbf, 0x02, 0x00, 0x00, 0x00]); // mov edi, 2
    code.extend_from_slice(&[0x74, 0x05]); // je +5
    code.extend_from_slice(&[0xbf, 0x06, 0x00, 0x00, 0x00]); // mov edi, 6
    code.extend_from_slice(&[0x9d, 0x58, 0xc3]); // popfq; pop rax; ret
    code
}

extern "system" fn make_groups() {
    let base = BASE.load(Ordering::Acquire);
    // SAFETY: the title's mix manager, during its audio set-up, on its
    // thread; its own makers and registration.
    unsafe {
        let manager = INSTALLED
            .load(Ordering::Acquire)
            .then(|| *((base + MANAGER) as *const usize));
        make_pad_and(
            manager,
            std::mem::transmute::<usize, MakeGroup>(base + MAKE_GROUP),
            std::mem::transmute::<usize, RegisterGroup>(base + REGISTER_GROUP),
            std::mem::transmute::<usize, extern "system" fn()>(base + PAD_HAPTICS_MAKER),
        );
    }
}

unsafe fn make_pad_and(
    manager: Option<usize>,
    make: MakeGroup,
    register: RegisterGroup,
    titles: extern "system" fn(),
) {
    if let Some(manager) = manager {
        // SAFETY: the caller's.
        unsafe { make_pad(manager, make, register) };
        SET_UP.store(true, Ordering::Release);
    }
    titles();
}

type MakeGroup = extern "system" fn(usize, *const u8, u32, u8, u8, i32) -> usize;
type RegisterGroup = extern "system" fn(usize, usize);

fn has_room(made: u32, room: u32, registered: u32) -> bool {
    let after = |count: u32| count.saturating_add(1 + TITLES_OWN);
    after(made) <= room && after(registered) <= REGISTER_ROOM
}

unsafe fn make_pad(manager: usize, make: MakeGroup, register: RegisterGroup) {
    if manager == 0 {
        return;
    }
    // SAFETY: the manager's fields.
    unsafe {
        let count = |at: usize| *((manager + at) as *const u32);
        if !has_room(count(GROUP_COUNT), count(GROUP_ROOM), count(REGISTERED)) {
            return;
        }
        let group = make(manager, c"Pad".as_ptr().cast(), 1, 1, 0, -1);
        if let Some(id) = index(group, *((manager + GROUPS) as *const usize)) {
            register(manager, group);
            GROUP.store(group, Ordering::Release);
            GROUP_ID.store(id, Ordering::Release);
        }
    }
}

fn tell_group() {
    static TOLD: AtomicBool = AtomicBool::new(false);
    if SET_UP.load(Ordering::Acquire) && !TOLD.swap(true, Ordering::Relaxed) {
        let group = GROUP_ID.load(Ordering::Acquire);
        if group >= 0 {
            tracing::info!(group, "controller speaker: the Pad group is made");
        } else {
            tracing::warn!(
                "controller speaker: no room for the Pad group; its sounds stay on the main output"
            );
        }
    }
}

fn index(group: usize, groups: usize) -> Option<i32> {
    let offset = group.checked_sub(groups).filter(|_| groups != 0)?;
    (offset % GROUP_SIZE == 0)
        .then(|| i32::try_from(offset / GROUP_SIZE).ok())
        .flatten()
}

#[unsafe(naked)]
extern "system" fn group_for_voice() {
    core::arch::naked_asm!(
        "cmp dword ptr [rip + {armed}], 0",
        "je 2f",
        "mov r9, rbx",
        "jmp {to}",
        "2:",
        "jmp qword ptr [rip + {lookup}]",
        armed = sym ARMED,
        to = sym group_for,
        lookup = sym LOOKUP_AT,
    )
}

extern "system" fn group_for(engine: usize, selector: u32, flag: u32, voice: usize) -> i32 {
    // SAFETY: the lookup as it was, with its arguments.
    let original: extern "system" fn(usize, u32, u32) -> i32 =
        unsafe { std::mem::transmute(LOOKUP_AT.load(Ordering::Relaxed)) };
    let id = GROUP_ID.load(Ordering::Relaxed);
    if selector == 6 && id >= 0 && PHONE_ROUTED.load(Ordering::Relaxed) != 0 {
        return id;
    }
    if phone::watched(selector) {
        phone::routed(voice, selector);
    }
    if selector == HANDSET_SELECTOR
        && PHONE_ROUTED.load(Ordering::Relaxed) != 0
        && BUSES_READY.load(Ordering::Relaxed)
        && MAIN_TOO.load(Ordering::Relaxed) == 0
    {
        // SAFETY: the mapped image.
        if let Some(id) = unsafe { group_id(BASE.load(Ordering::Relaxed), HANDSET_ID) } {
            return i32::from(id);
        }
    }
    original(engine, selector, flag)
}

#[unsafe(naked)]
extern "system" fn selector_6() {
    core::arch::naked_asm!(
        "cmp r15d, dword ptr [rip + {id}]",
        "jne 2f",
        "mov ecx, r15d",
        "vaddss xmm1, xmm6, xmm6",
        "mov r8, rdi",
        "xor r9d, r9d",
        "call qword ptr [rip + {send}]",
        "cmp dword ptr [rip + {main_too}], 0",
        "je 2f",
        "xor ecx, ecx",
        "vmovaps xmm1, xmm6",
        "lea r8, [rsp + 0x50]",
        "mov r9, rdi",
        "call qword ptr [rip + {pan_send}]",
        "2:",
        "jmp qword ptr [rip + {case}]",
        id = sym GROUP_ID,
        send = sym SEND_AT,
        main_too = sym MAIN_TOO,
        pan_send = sym PAN_SEND_AT,
        case = sym CASE_AT,
    )
}

/// Whether a DualSense's audio runs with its speaker turned on.
#[inline]
pub(crate) fn armed() -> bool {
    ARMED.load(Ordering::Relaxed) != 0
}

/// Whether the pad's speaker is to play now.
pub(crate) fn route(stream: Option<u64>) {
    let aside = crate::pad::playstation_aside();
    if stream.is_some() {
        tell_group();
    }
    let mut owner = lock(&OWNER);
    let armed = stream.is_some()
        && stream == owner.id
        && available()
        && options::on(DualSenseOption::Speaker);
    owner.asked = armed && owner.jack == Some(false) && !muted() && !aside;
    if armed && !self::armed() {
        phone::reset();
    }
    if armed {
        ARMED.store(1, Ordering::Release);
    }
    owner.publish();
    if !armed {
        ARMED.store(0, Ordering::Release);
    }
}

/// The reader of connection `id`: whether headphones are in the pad's jack.
/// The speaker stops at once when they are plugged in.
pub(crate) fn headphones(id: u64, plugged: bool) {
    let mut owner = lock(&OWNER);
    if owner.id != Some(id) || owner.jack == Some(plugged) {
        return;
    }
    let before = owner.jack.replace(plugged);
    endpoint::publish_jack(owner.wired, owner.jack);
    if plugged {
        owner.asked = false;
        owner.publish();
    }
    if plugged || before.is_some() {
        tracing::info!(
            plugged,
            "controller speaker: headphones in the controller (its speaker is off while they are)"
        );
    }
}

/// Whether the mute button turned the speaker off. Never at the start.
static MUTED: AtomicBool = AtomicBool::new(false);

/// Whether the mute button mutes the speaker: only once chosen.
pub(crate) fn mute_button() -> bool {
    options::chosen(DualSenseOption::MuteButton) == Some(1.0)
        && options::on(DualSenseOption::Speaker)
}

/// Whether the speaker is muted.
pub(crate) fn muted() -> bool {
    mute_button() && MUTED.load(Ordering::Relaxed)
}

/// The mute button went down.
pub(crate) fn mute_pressed() {
    if mute_button() {
        let muted = !MUTED.fetch_xor(true, Ordering::Relaxed);
        tracing::info!(muted, "controller speaker: mute button");
    }
}

/// The button mutes nothing any more: not muted when it next does.
pub(crate) fn unmute() {
    MUTED.store(false, Ordering::Relaxed);
}

/// The mute button's light in the report, after `before`: lit while `muted`,
/// put out once after that, and otherwise not touched.
pub(crate) fn mute_light(before: Option<bool>, muted: bool) -> Option<bool> {
    if muted {
        Some(true)
    } else {
        (before == Some(true)).then_some(false)
    }
}

/// Whether the speaker is playing.
pub(crate) fn routed() -> bool {
    ROUTED.load(Ordering::Relaxed) != 0
}

/// What the report says of the pad's audio.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Audio {
    /// Nothing: the pad's audio as it is.
    Untouched,
    /// The speaker's volume, and the output path to the speaker.
    Speaker,
    /// The output path back to the pad's own (headphones), once the speaker
    /// is done with.
    Restored,
}

/// The report's audio for now of connection `id`, after `before`.
pub(crate) fn audio(id: u64, before: Audio, ending: bool) -> Audio {
    let asked = || {
        let owner = lock(&OWNER);
        owner.asked && owner.id == Some(id)
    };
    if !ending && asked() {
        Audio::Speaker
    } else if before == Audio::Speaker {
        Audio::Restored
    } else {
        Audio::Untouched
    }
}

/// The speaker's volume in the report: the F10 menu's, else the PS5's.
pub(crate) fn volume() -> u8 {
    volume_of(options::chosen(DualSenseOption::SpeakerVolume))
}

fn volume_of(chosen: Option<f32>) -> u8 {
    chosen.map_or(SPEAKER_VOLUME, |v| {
        (v.round() as u8).clamp(QUIETEST, SPEAKER_VOLUME)
    })
}

/// The report's audio fields for `audio`, in `e`.
pub(crate) fn set_report(e: &mut [u8], audio: Audio, volume: u8) {
    match audio {
        Audio::Untouched => {}
        Audio::Speaker => {
            e[0] |= ENABLE_AUDIO_CONTROL | ENABLE_SPEAKER_VOLUME;
            e[5] = volume;
            e[7] = (e[7] & !0x30) | PATH_SPEAKER;
        }
        Audio::Restored => {
            e[0] |= ENABLE_AUDIO_CONTROL;
            e[7] &= !0x30;
        }
    }
}

/// At the mixer's output step: whether `group` is `Pad`.
pub(crate) fn is_pad(group: usize) -> bool {
    group != 0 && GROUP.load(Ordering::Relaxed) == group
}

const SCANNER_DIRECT_ID: usize = 0xaa3_692e;
const SCANNER_ID: usize = 0xaa3_6930;
const HANDSET_ID: usize = 0xaa3_693e;
const SCANNER_STORE: usize = 0x5cb_288f;
const SCANNER_STORE_BYTES: [u8; 7] = [0x66, 0x89, 0x05, 0x9a, 0x40, 0xd8, 0x04];
const HANDSET_STORE: usize = 0x5cb_2f18;
const HANDSET_STORE_BYTES: [u8; 7] = [0x66, 0x89, 0x05, 0x1f, 0x3a, 0xd8, 0x04];
const HANDSET_SELECTOR: u32 = 0x5a;
const SPEECH_IDS: usize = 0xaa3_4696;
const ANNOUNCEMENTS_ID: usize = 0xaa3_6940;
static BUSES_READY: AtomicBool = AtomicBool::new(false);

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub(crate) enum Bus {
    RadioDirect,
    Radio,
    Handset,
    Speech(u8),
    Announcements,
}

unsafe fn group_id(base: usize, rva: usize) -> Option<u16> {
    // SAFETY: a global of the mapped image.
    let id = unsafe { std::ptr::read_volatile((base + rva) as *const u16) };
    (id != 0 && id != 0xffff).then_some(id)
}

/// Which of the buses `group` is.
///
/// # Safety
/// The title's image is mapped at `base`, and its mixer runs.
pub(crate) unsafe fn bus(base: usize, group: usize) -> Option<Bus> {
    if !BUSES_READY.load(Ordering::Relaxed) {
        return None;
    }
    // SAFETY: the image's globals; the manager and its groups live while its
    // mixer runs.
    unsafe {
        let manager = std::ptr::read_volatile((base + MANAGER) as *const usize);
        if manager == 0 {
            return None;
        }
        let groups = std::ptr::read_volatile((manager + GROUPS) as *const usize);
        let mine = u16::try_from(index(group, groups)?).ok()?;
        let is = |rva| group_id(base, rva) == Some(mine);
        if is(SCANNER_ID) {
            Some(Bus::Radio)
        } else if is(SCANNER_DIRECT_ID) {
            Some(Bus::RadioDirect)
        } else if is(HANDSET_ID) {
            Some(Bus::Handset)
        } else if is(ANNOUNCEMENTS_ID) {
            Some(Bus::Announcements)
        } else {
            (0..8u8)
                .find(|&n| is(SPEECH_IDS + 2 * usize::from(n)))
                .map(Bus::Speech)
        }
    }
}

struct Gather {
    frame: [f32; FRAME],
    seen: u8,
}

impl Gather {
    const fn new() -> Gather {
        Gather {
            frame: [0.0; FRAME],
            seen: 0,
        }
    }

    fn add(&mut self, from: u8, samples: &[f32], last: bool) -> [Option<[f32; FRAME]>; 2] {
        let before = (self.seen & (1 << from) != 0).then(|| self.take());
        for (sum, &s) in self.frame.iter_mut().zip(samples) {
            *sum += if s.is_finite() { s } else { 0.0 };
        }
        self.seen |= 1 << from;
        [before, last.then(|| self.take())]
    }

    fn take(&mut self) -> [f32; FRAME] {
        self.seen = 0;
        std::mem::replace(&mut self.frame, [0.0; FRAME])
    }
}

static RADIO: Mutex<Gather> = Mutex::new(Gather::new());
static SCANNER: Mutex<VecDeque<f32>> = Mutex::new(VecDeque::new());
static HANDSET: Mutex<VecDeque<f32>> = Mutex::new(VecDeque::new());

fn heard(from: u8, samples: &[f32]) {
    if HEARD.load(Ordering::Relaxed) & from == 0 && samples.iter().any(|s| s.abs() > 0.001) {
        HEARD.fetch_or(from, Ordering::Relaxed);
    }
}

pub(crate) fn tell_first_sounds() {
    static TOLD: AtomicU8 = AtomicU8::new(0);
    let heard = HEARD.load(Ordering::Relaxed);
    let new = heard & !TOLD.fetch_or(heard, Ordering::Relaxed);
    for (from, what) in [
        (FROM_PAD, "phone"),
        (FROM_RADIO, "police radio"),
        (FROM_HANDSET, "phone voice"),
    ] {
        if new & from != 0 {
            tracing::info!(
                controller_only = !both(),
                "controller speaker: first {what} sound for the pad's speaker"
            );
        }
    }
}

/// Takes a bus's frame for the pad's speaker.
///
/// # Safety
/// `group` is the bus `which`, in its output step.
pub(crate) unsafe fn take_bus(group: usize, which: Bus) {
    if !routed() {
        return;
    }
    let phone = || PHONE_ROUTED.load(Ordering::Relaxed) != 0;
    let wanted = match which {
        Bus::RadioDirect | Bus::Radio => options::on(DualSenseOption::CopScanner),
        Bus::Handset => phone(),
        Bus::Speech(n) => phone() && phone::on_slot(n),
        Bus::Announcements => false,
    };
    if !wanted {
        return;
    }
    // SAFETY: the group's first channel buffer, of FRAME floats.
    let samples = unsafe {
        if *((group + GROUP_CHANNELS) as *const u32) == 0 {
            return;
        }
        let samples = *((group + GROUP_BUFFERS) as *const *mut f32);
        if samples.is_null() {
            return;
        }
        std::slice::from_raw_parts_mut(samples, FRAME)
    };
    let both = both();
    match which {
        Bus::RadioDirect | Bus::Radio => {
            heard(FROM_RADIO, samples);
            let last = which == Bus::Radio;
            if last || !both {
                for frame in lock(&RADIO)
                    .add(u8::from(last), samples, last)
                    .into_iter()
                    .flatten()
                {
                    push(&SCANNER, &frame, 2.0);
                }
            }
        }
        Bus::Handset | Bus::Speech(_) => {
            heard(FROM_HANDSET, samples);
            push(&HANDSET, samples, if which == Bus::Handset { 2.0 } else { 1.5 });
        }
        Bus::Announcements => return,
    }
    if !both {
        samples.fill(0.0);
    }
}

fn extra_gain() -> f32 {
    static GAIN: OnceLock<f32> = OnceLock::new();
    *GAIN.get_or_init(|| {
        let db = std::env::var("LARP_DS_SPEAKER_GAIN_DB")
            .ok()
            .and_then(|v| v.trim().parse::<f32>().ok());
        10f32.powf(
            db.filter(|db| db.is_finite())
                .unwrap_or(0.0)
                .clamp(-24.0, 24.0)
                / 20.0,
        )
    })
}

fn push(ring: &Mutex<VecDeque<f32>>, samples: &[f32], gain: f32) {
    if samples.iter().all(|&s| s == 0.0) && lock(ring).is_empty() {
        return;
    }
    let waiting = if lock(ring).is_empty() { queued() } else { 0 };
    let mut ring = lock(ring);
    if ring.is_empty() {
        ring.resize(waiting.min(BACKLOG - FRAME), 0.0);
    }
    let gain = gain * extra_gain();
    ring.extend(
        samples
            .iter()
            .map(|&s| if s.is_finite() { s * gain } else { 0.0 }),
    );
    let over = ring.len().saturating_sub(BACKLOG);
    ring.drain(..over);
}

struct Limiter {
    level: f32,
}

impl Limiter {
    const MOST: f32 = 0.97;
    const RELEASE: f32 = 1.0 / (48_000.0 * 0.08);

    const fn new() -> Limiter {
        Limiter { level: 1.0 }
    }

    fn hold(&mut self, samples: &mut [f32]) -> u32 {
        let mut over = 0;
        for s in samples {
            let peak = s.abs();
            self.level += (1.0 - self.level) * Self::RELEASE;
            if peak * self.level > Self::MOST {
                self.level = Self::MOST / peak;
            }
            over += u32::from(peak > 1.0);
            *s *= self.level;
        }
        over
    }
}

static LIMITER: Mutex<Limiter> = Mutex::new(Limiter::new());
static OVER: AtomicU32 = AtomicU32::new(0);
static GAPS: AtomicU32 = AtomicU32::new(0);

pub(crate) fn trouble() -> (u32, u32) {
    (OVER.swap(0, Ordering::Relaxed), GAPS.swap(0, Ordering::Relaxed))
}

/// Copies `Pad`'s frame (channel 1) into its ring, while routed.
///
/// # Safety
/// `group` is `Pad`, in its output step.
pub(crate) unsafe fn take(group: usize) {
    if !routed() {
        return;
    }
    // SAFETY: the group's first channel buffer, of FRAME floats.
    let samples = unsafe {
        if *((group + GROUP_CHANNELS) as *const u32) == 0 {
            return;
        }
        let samples = *((group + GROUP_BUFFERS) as *const *const f32);
        if samples.is_null() {
            return;
        }
        std::slice::from_raw_parts(samples, FRAME)
    };
    heard(FROM_PAD, samples);
    push(&RING, samples, 1.0);
}

pub(crate) fn drain_into(out: &mut [f32]) -> usize {
    let (most, gaps) = mix([&mut lock(&RING), &mut lock(&SCANNER), &mut lock(&HANDSET)], out);
    GAPS.fetch_add(gaps, Ordering::Relaxed);
    OVER.fetch_add(lock(&LIMITER).hold(&mut out[..most]), Ordering::Relaxed);
    most
}

fn mix<const N: usize>(rings: [&mut VecDeque<f32>; N], out: &mut [f32]) -> (usize, u32) {
    out.fill(0.0);
    let mut given = [0; N];
    for (ring, given) in rings.into_iter().zip(&mut given) {
        *given = out.len().min(ring.len());
        for (slot, s) in out.iter_mut().zip(ring.drain(..*given)) {
            *slot += s;
        }
    }
    let most = given.into_iter().max().unwrap_or(0);
    (
        most,
        given.into_iter().filter(|&n| n > 0 && n < most).count() as u32,
    )
}

pub(crate) fn queued() -> usize {
    [&RING, &SCANNER, &HANDSET]
        .map(|ring| lock(ring).len())
        .into_iter()
        .max()
        .unwrap_or(0)
}

pub(crate) fn drop_oldest(n: usize) {
    if n == 0 {
        return;
    }
    let keep = queued().saturating_sub(n);
    for ring in [&RING, &SCANNER, &HANDSET] {
        let mut ring = lock(ring);
        let over = ring.len().saturating_sub(keep);
        ring.drain(..over);
    }
}

pub(crate) fn available() -> bool {
    INSTALLED.load(Ordering::Acquire) && GROUP_ID.load(Ordering::Acquire) >= 0
}

#[cfg(test)]
pub(crate) static ROUTING: Mutex<()> = Mutex::new(());

pub(crate) fn together(haptics: usize, speaker: usize) -> usize {
    match (haptics, speaker) {
        (n, 0) | (0, n) => n,
        (h, s) => h.min(s),
    }
}

pub(crate) fn interleave(samples: &[f32], channels: usize, out: &mut [f32]) {
    if channels < 4 {
        return;
    }
    for (&s, o) in samples.iter().zip(out.chunks_exact_mut(channels)) {
        o[1] = s;
    }
}

mod phone {
    use std::collections::{BTreeMap, VecDeque};
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicU8, Ordering};
    use std::time::{Duration, Instant};

    use super::lines::read;
    use super::lock;

    const SLOTS: std::ops::RangeInclusive<u32> = 0x6b..=0x72;
    const TOGETHER: Duration = Duration::from_millis(4);
    const GONE: Duration = Duration::from_millis(150);
    const STALE: Duration = Duration::from_secs(120);
    const PAUSE: Duration = Duration::from_secs(6);
    const BATCH: Duration = Duration::from_secs(1);

    struct Line {
        sound: usize,
        by_phone: bool,
        at: Instant,
    }

    struct Voice {
        selector: u32,
        began: Instant,
        seen: Instant,
        known: Option<bool>,
        sound: Option<usize>,
    }

    pub(super) struct Phone {
        lines: VecDeque<Line>,
        voices: BTreeMap<usize, Voice>,
        spoken: Option<Instant>,
        last: Option<(usize, u32, bool)>,
        pub(super) slots: [bool; 8],
    }

    pub(super) static PHONE: Mutex<Phone> = Mutex::new(Phone::new());
    static ON_PHONE: AtomicU8 = AtomicU8::new(0);

    pub(super) fn on_slot(n: u8) -> bool {
        ON_PHONE.load(Ordering::Acquire) & (1 << (n & 7)) != 0
    }

    fn publish(phone: &Phone) {
        let bits = phone
            .slots
            .iter()
            .enumerate()
            .fold(0, |bits, (n, &on)| bits | u8::from(on) << n);
        ON_PHONE.store(bits, Ordering::Release);
    }

    pub(super) fn reset() {
        let mut phone = lock(&PHONE);
        *phone = Phone::new();
        publish(&phone);
    }

    pub(super) fn slot(selector: u32) -> bool {
        SLOTS.contains(&selector)
    }

    pub(super) fn watched(selector: u32) -> bool {
        slot(selector) || matches!(selector, 15 | 21)
    }

    const SETTINGS: usize = 0x5e0;
    const VOICE: usize = 0x548;

    fn named(settings: &[u8; SETTINGS], sounds: &[usize]) -> Option<usize> {
        const SOUND: usize = 0x2c0;
        settings.as_chunks::<8>().0.iter().find_map(|word| {
            let word = usize::from_le_bytes(*word);
            sounds
                .iter()
                .copied()
                .find(|&sound| (sound..sound + SOUND).contains(&word))
        })
    }

    pub(super) fn routed(settings: usize, selector: u32) {
        let Some(settings) = read::<SETTINGS>(settings) else {
            return;
        };
        let voice = usize::from_le_bytes(settings[VOICE..VOICE + 8].try_into().unwrap_or_default());
        let mut phone = lock(&PHONE);
        phone.voice(voice, selector, Instant::now(), |sounds| named(&settings, sounds));
        publish(&phone);
    }

    impl Phone {
        pub(super) const fn new() -> Phone {
            Phone {
                lines: VecDeque::new(),
                voices: BTreeMap::new(),
                spoken: None,
                last: None,
                slots: [false; 8],
            }
        }

        pub(super) fn line(&mut self, sound: usize, by_phone: bool, now: Instant) {
            let fresh = self.lines.back().is_none_or(|last| now - last.at > BATCH);
            if fresh && self.spoken.is_none_or(|at| now - at > PAUSE) {
                self.lines.retain(|line| by_phone && line.by_phone);
            }
            self.lines
                .retain(|line| now - line.at < STALE && line.sound != sound);
            if by_phone {
                self.lines
                    .retain(|line| line.by_phone || now - line.at < BATCH);
            }
            self.lines.push_back(Line {
                sound,
                by_phone,
                at: now,
            });
        }

        pub(super) fn voice(
            &mut self,
            voice: usize,
            selector: u32,
            now: Instant,
            named: impl FnOnce(&[usize]) -> Option<usize>,
        ) -> bool {
            if slot(selector) {
                self.spoken = Some(now);
            }
            let known = self
                .voices
                .get_mut(&voice)
                .filter(|v| v.selector == selector && now - v.seen < GONE)
                .map(|v| {
                    v.seen = now;
                    (v.began, v.known)
                });
            let began = match known {
                Some((_, Some(by_phone))) => return by_phone,
                Some((began, None)) => began,
                None => {
                    self.voices.retain(|_, v| now - v.seen < GONE);
                    let sound = if slot(selector) {
                        self.slots[(selector - SLOTS.start()) as usize] = false;
                        let sounds: Vec<usize> = self.lines.iter().map(|line| line.sound).collect();
                        (!sounds.is_empty()).then(|| named(&sounds)).flatten()
                    } else {
                        None
                    };
                    self.voices.insert(
                        voice,
                        Voice {
                            selector,
                            began: now,
                            seen: now,
                            known: None,
                            sound,
                        },
                    );
                    return false;
                }
            };
            if !slot(selector) || now - began < TOGETHER {
                return false;
            }
            let beside = |v: &Voice| v.began.max(began) - v.began.min(began) < TOGETHER;
            let radio = self
                .voices
                .values()
                .any(|v| matches!(v.selector, 15 | 21) && beside(v));
            let resumed = self
                .last
                .filter(|&(who, on, _)| (who, on) == (voice, selector));
            let twin = self.voices.iter().find_map(|(&who, v)| {
                v.known
                    .filter(|_| who != voice && v.selector == selector && beside(v))
            });
            let by_phone = if let Some((.., by_phone)) = resumed {
                by_phone
            } else if let Some(by_phone) = twin {
                by_phone
            } else if radio {
                false
            } else {
                let sound = self.voices[&voice].sound;
                let at = sound
                    .and_then(|s| self.lines.iter().position(|line| line.sound == s))
                    .unwrap_or(0);
                let line = self
                    .lines
                    .drain(..(at + 1).min(self.lines.len()))
                    .next_back();
                let by_phone = line.as_ref().is_some_and(|line| line.by_phone);
                self.last = Some((voice, selector, by_phone));
                by_phone
            };
            self.slots[(selector - SLOTS.start()) as usize] = by_phone;
            if let Some(v) = self.voices.get_mut(&voice) {
                v.known = Some(by_phone);
            }
            by_phone
        }
    }
}

mod lines {
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Instant;

    use super::lock;

    const LINE_PLAY: usize = 0x1aa_9bb0;
    const LINE_PLAY_ENTRY: [u8; 6] = [0x41, 0x57, 0x41, 0x56, 0x41, 0x55];

    static ORIGINAL: AtomicUsize = AtomicUsize::new(0);

    pub(super) unsafe fn install(base: usize, size: usize) {
        if LINE_PLAY + LINE_PLAY_ENTRY.len() > size {
            return;
        }
        // SAFETY: the caller's; the detour compares the entry first.
        match unsafe {
            larp_loader::detour(
                base + LINE_PLAY,
                &LINE_PLAY_ENTRY,
                &[],
                play_gate as *const () as usize,
                &ORIGINAL,
            )
        } {
            Ok(()) => {}
            Err(error) => tracing::warn!(
                %error,
                "controller speaker: spoken lines are not followed; the other end of a call stays on the main output"
            ),
        }
    }

    #[unsafe(naked)]
    pub(super) extern "system" fn play_gate() {
        core::arch::naked_asm!(
            "cmp dword ptr [rip + {armed}], 0",
            "je 2f",
            "jmp {play}",
            "2:",
            "jmp qword ptr [rip + {original}]",
            armed = sym super::ARMED,
            play = sym play,
            original = sym ORIGINAL,
        )
    }

    pub(super) fn read<const N: usize>(at: usize) -> Option<[u8; N]> {
        use windows_sys::Win32::System::{
            Diagnostics::Debug::ReadProcessMemory, Threading::GetCurrentProcess,
        };
        let mut out = [0; N];
        let mut got = 0;
        // SAFETY: room for `N` bytes.
        (at != 0
            && unsafe {
                ReadProcessMemory(
                    GetCurrentProcess(),
                    at as *const _,
                    out.as_mut_ptr().cast(),
                    N,
                    &mut got,
                )
            } != 0
            && got == N)
            .then_some(out)
    }

    fn pointer(at: usize) -> usize {
        read::<8>(at).map_or(0, usize::from_le_bytes)
    }

    fn text(at: usize) -> String {
        let bytes: Vec<u8> = (0..64)
            .map_while(|i| read::<1>(at + i).map(|b| b[0]).filter(|&b| b != 0))
            .collect();
        String::from_utf8_lossy(&bytes).into_owned()
    }

    const PHONE_ROUTES: [u32; 2] = [0x8_77b9, 0x8_5456];

    fn over_the_phone(route: u32, name: impl FnOnce() -> String) -> bool {
        route != u32::MAX
            && (PHONE_ROUTES.contains(&route)
                || name()
                    .split('_')
                    .any(|part| matches!(part, "VM" | "CALL")))
    }

    pub(super) fn made_ready(
        phone: &Mutex<super::phone::Phone>,
        sound: usize,
        route: u32,
        name: impl FnOnce() -> String,
    ) -> bool {
        let by_phone = over_the_phone(route, name);
        lock(phone).line(sound, by_phone, Instant::now());
        by_phone
    }

    extern "system" fn play(line: usize, params: usize) -> u64 {
        // SAFETY: the function as it was.
        let original: extern "system" fn(usize, usize) -> u64 =
            unsafe { std::mem::transmute(ORIGINAL.load(Ordering::Acquire)) };
        let before = pointer(line + 24);
        let result = original(line, params);
        let sound = pointer(line + 24);
        if sound == 0 || sound == before {
            return result;
        }
        let route = read::<4>(params + 96).map_or(0, u32::from_le_bytes);
        let about = pointer(line + 48);
        let _by_phone = made_ready(&super::phone::PHONE, sound, route, || {
            text(pointer(about + 8))
        });
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_sites_line_up() {
        assert_eq!(PAN_SEND_ENTRY[..4], [0x83, 0xf9, 0xff, 0x74]);
        let target = |site: usize, bytes: &[u8]| {
            (site + 5)
                .wrapping_add_signed(i32::from_le_bytes(bytes[1..5].try_into().unwrap()) as isize)
        };
        assert_eq!(target(MAKERS_CALL, &MAKERS_CALL_BYTES), PAD_HAPTICS_MAKER);
        assert_eq!(target(LOOKUP_CALL, &LOOKUP_CALL_BYTES), LOOKUP);
        let je = (SELECTOR_6 + 6).wrapping_add_signed(
            i32::from_le_bytes(SELECTOR_6_BYTES[2..].try_into().unwrap()) as isize,
        );
        assert_eq!(je, SELECTOR_6_CASE);
    }

    #[test]
    fn group_indices_as_the_title_counts_them() {
        assert_eq!(index(0x1000 + 3 * GROUP_SIZE, 0x1000), Some(3));
        assert_eq!(index(0x1000, 0x1000), Some(0));
        assert_eq!(index(0x1001, 0x1000), None);
        assert_eq!(index(0x800, 0x1000), None);
        assert_eq!(index(0x1000, 0), None);
    }

    #[test]
    fn the_fallback_stub_fits_a_slot_and_picks_the_selector() {
        let code = fallback_stub();
        assert!(code.len() <= 48);
        assert_eq!(code[..2], [0x50, 0x9c]);
        assert_eq!(code[code.len() - 3..], [0x9d, 0x58, 0xc3]);
        let je = code.len() - 10;
        assert_eq!(code[je..je + 7], [0x74, 5, 0xbf, 0x06, 0, 0, 0]);
    }

    #[test]
    fn report_fields_and_volume_clamping() {
        let mut e = [0u8; 47];
        e[0] = 0x0d;
        e[10] = 0x21;
        set_report(&mut e, Audio::Speaker, SPEAKER_VOLUME);
        assert_eq!((e[0], e[5], e[7], e[10]), (0x0d | 0xa0, 0x64, 0x30, 0x21));
        set_report(&mut e, Audio::Speaker, QUIETEST);
        assert_eq!((e[0], e[5], e[7]), (0x0d | 0xa0, 0x40, 0x30));
        set_report(&mut e, Audio::Restored, SPEAKER_VOLUME);
        assert_eq!(e[7] & 0x30, 0);
        assert_eq!(e[0] & 0x80, 0x80);
        let mut e = [0u8; 47];
        set_report(&mut e, Audio::Untouched, SPEAKER_VOLUME);
        assert!(e.iter().all(|&b| b == 0));

        assert_eq!(volume_of(None), 0x64);
        assert_eq!(volume_of(Some(-1.0)), QUIETEST);
        assert_eq!(volume_of(Some(255.0)), SPEAKER_VOLUME);
    }

    #[test]
    fn the_buses_indices_are_where_their_makers_store_them() {
        for (store, bytes, id) in [
            (SCANNER_STORE, SCANNER_STORE_BYTES, SCANNER_ID),
            (HANDSET_STORE, HANDSET_STORE_BYTES, HANDSET_ID),
        ] {
            let at = i32::from_le_bytes(bytes[3..].try_into().unwrap());
            assert_eq!((store + bytes.len()).wrapping_add_signed(at as isize), id);
        }
    }

    #[test]
    fn buses_gather_and_phone_routes_work() {
        let (a, b) = ([0.25f32; FRAME], [0.5f32; FRAME]);
        let mut g = Gather::new();
        assert_eq!(g.add(0, &a, false), [None, None]);
        let [before, whole] = g.add(1, &b, true);
        assert!(before.is_none() && whole.unwrap().iter().all(|&s| s == 0.75));

        let phone = Mutex::new(phone::Phone::new());
        let told = |route: u32, name: &str| lines::made_ready(&phone, 0x1000, route, || name.to_owned());
        assert!(told(0x8_77b9, "PSUM_X_MEET_1"));
        assert!(told(0x8_5456, "FLOW_X_VM_1"));
        assert!(told(0x1234, "X_CALL_Y_1"));
        assert!(!told(0x8_002a, "X_ALARM_START_1"));
        assert!(!told(u32::MAX, "X_CALL_Y_1"));
    }

    #[test]
    fn mute_button_and_mute_light_transitions() {
        mute_pressed();
        assert!(!muted());
        options::set(DualSenseOption::MuteButton, Some(1.0));
        assert!(!muted());
        mute_pressed();
        assert!(muted());
        options::set(DualSenseOption::Speaker, Some(0.0));
        assert!(!muted());
        options::set(DualSenseOption::Speaker, None);
        assert!(muted());
        options::set(DualSenseOption::MuteButton, None);
        assert!(!muted());

        let mut light = None;
        let told = [false, true, true, false, false].map(|m| {
            light = mute_light(light, m);
            light
        });
        assert_eq!(told, [None, Some(true), Some(true), Some(false), None]);
    }
}
