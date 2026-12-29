// MOONSHINE v0.13.0, 2026-12-29. Surgical KIND_04 async rays (0x1847) and P42 (0xCE_F7E0)
// 0x3B00->0x2300 async context fix adapted from Larp More Better v0.9.1 (8e9044a),
// GPL-3.0-or-later; see ATTRIBUTION.md and LICENSE.
//! Dispatches beside the drawing, with more recording threads than the engine was built with.
//!
//! The engine can record some of a frame's dispatches into lists for queues of their own, and the card does them while it draws. Each of its recording
//! threads has a second context for such lists. It numbers its contexts by the bits of one word, twelve of them: with the render thread's and one for
//! each of eight threads three are left.
//!
//! So those are lent. A job that records such lists is only taken by a thread that gets one with it ([`super::order`]), and before the thread takes its
//! next job it gives that back ([`Beside::lend`], [`Beside::take_back`]). Which jobs need one goes by the function that records them and by the kinds of work
//! that may go there ([`Beside::needs`]): of most it is known what they use it for, and any other is taken for one that cannot do without. That matters: with
//! only such jobs left and all contexts lent a thread has nothing to do, and the lighting alone is a sixth of a frame's recording.
//!
//! **In whose turn the lists are sent.** The engine sends them in the order of the frame's jobs, whichever is recorded first. Its sender has a place for
//! each of 64 jobs, with what the job left there before its turn came, and whether it is done. A job has the place of the one 64 before it, and a thread
//! that needs it waits until that one is done. With the longest job first that would be the rule: it stands among the last of a frame, and a frame in the
//! city has 78. So the three functions that find a place by a job's number are replaced by the same over [`COUNT`] places of ours. What is in a place, what
//! the engine's other code does with it and the order of the lists are as they were.
//!
//! The turn waits for every job, also for those that record none of these lists: a thread says so for its second context when the job is done. Without
//! one nobody would, so the thread says it itself then ([`Beside::nothing`]). Not before: a job that only draws may leave a mark the dispatches wait for,
//! or be the last that waits for one of theirs, and either is kept in its place.
//!
//! **Which work.** The engine tells sixteen kinds apart, and asks wherever it has some of one whether that may go beside the drawing. `LARP_PC_BESIDE` says
//! which may ([`asked`]). All that ask about one frame have to get the same answer, or somebody waits for a mark nobody leaves; so what may changes between
//! two frames only, where the engine takes it over itself ([`handed_over`]). Not all of them are worth it: a job that needs one of the few contexts may have
//! to wait, and with it a thread; so unless told otherwise only those go that made frames shorter wherever that was measured.
//!
//! Work without a kind of its own is recorded by functions the engine has in tables, so that nobody can say which jobs come there. In a job without a second
//! context it stays with the drawing ([`general_beside`]).
use std::arch::x86_64::cmpxchg16b;
use std::cell::UnsafeCell;
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering::Acquire, Ordering::Relaxed, Ordering::Release, Ordering::SeqCst};
use std::sync::{Mutex, OnceLock, PoisonError};

use larp_game::mips::CallSite;
use larp_game::subrender::{self, Site};

/// How many places: more than a frame has jobs.
const COUNT: usize = 256;

/// Async-compute work kind bits used by surgical `KIND_04` async rays (`0x1847`)
/// and the P42 (`0xCE_F7E0`) `0x3B00 -> 0x2300` async context fix.
const KIND_04: u32 = 0x0004;
const KIND_40: u32 = 0x0040;
const KIND_1800: u32 = 0x1800;
const GOOD_KINDS_BASE: u32 = 0x1843;
const GOOD_KINDS_SURGICAL_K4: u32 = GOOD_KINDS_BASE | KIND_04; // 0x1847

/// Phase function RVAs for P42 (`0xCE_F7E0`) and surgical `KIND_04` consumers.
/// - P42 (`0xCE_F7E0`): its `0x1800` tail calls return immediately unless phase == `0x3A`
///   (`0xC0_2530`), so stripping `0x1800` (`0x3B00 -> 0x2300`) prevents wasted context loans.
/// - `P01` Lighting (`0x15B_4AA0`), `P1B` (`0x6B_6700`), `P1C` (`0xD2_99F0`): kept on
///   graphics under surgical `KIND_04` so only chained async-ray producer `P52` (`0xC4_CE50`)
///   borrows a lent context for `KIND_04`.
const P42_FN_RVA: usize = 0xCE_F7E0;
const P01_LIGHTING_FN_RVA: usize = 0x15B_4AA0;
const P1B_FN_RVA: usize = 0x6B_6700;
const P1C_FN_RVA: usize = 0xD2_99F0;

// Verified retail 1.0.2.1 RVAs and instruction bytes for surgical `KIND_04` async rays.
const ASYNC_PRED_RVA: usize = 0x0522_DDA0;
const KIND40_CALL_SITE: CallSite = CallSite { rva: 0x0325_EDD8, bytes: [0xE8, 0x23, 0x2C, 0xD3, 0xFE] }; // call 0x01F9_1A00
const K4_PRED_JMP_SITE: Site = Site { rva: 0x006B_6DA5, old: &[0xE9, 0xF6, 0x6F, 0xB7, 0x04] }; // jmp 0x0522_DDA0
const KIND04_MODE_BYTE_RVA: usize = 0x09DD_8F30; // written by 0x0577_9E44 -> 0x0577_9E49
const KIND04_LATCH_CALL_SITE: Site = Site { rva: 0x0577_9E44, old: &[0xE8, 0x57, 0xCF, 0xF3, 0xFA] }; // call 0x006B_6DA0
const KIND04_LATCH_MOV_SITE: Site = Site { rva: 0x0577_9E49, old: &[0x88, 0x05, 0xE1, 0xF0, 0x65, 0x04] }; // mov [0x09DD_8F30], al
const X_READY_FN_RVA: usize = 0x04FD_8550;
/// 4 kind-4-only call sites to `0x04FD_8550(0)` (the other 42 callers stay untouched).
const K4_X_READY_SITES: [CallSite; 4] = [
    CallSite { rva: 0x006B_6CF8, bytes: [0xE8, 0x53, 0x18, 0x92, 0x04] },
    CallSite { rva: 0x006B_6D56, bytes: [0xE8, 0xF5, 0x17, 0x92, 0x04] },
    CallSite { rva: 0x00C4_CF8B, bytes: [0xE8, 0xC0, 0xB5, 0x38, 0x04] },
    CallSite { rva: 0x015B_4E0F, bytes: [0xE8, 0x3C, 0x37, 0xA2, 0x03] },
];
/// Loan-aware backstop at `0x0337_5DB3 -> call 0x006B_6DA0` inside `0x0337_5C50`:
/// keeps any unloaned thread from dereferencing null `TLS+0x1108` at `0x0337_5E26`.
const K4_LOCAL_FB_SITE: CallSite = CallSite { rva: 0x0337_5DB3, bytes: [0xE8, 0xE8, 0x0F, 0x34, 0xFD] };
/// Keeps graphics ray-input release intact when `KIND_04` is lent (`call 0x006B_6D90` -> `xor eax, eax; nop3`).
const K4_RAY_INPUTS_RELEASE_SITE: Site = Site { rva: 0x00C4_CFBA, old: &[0xE8, 0xD1, 0x9D, 0xA6, 0xFF] };
const K4_RAY_INPUTS_RELEASE_FALSE: [u8; 5] = [0x31, 0xC0, 0x0F, 0x1F, 0x00];
/// Graphics ray-return wait at `0x0337_6049 -> call 0x04E3_9D60`: transitions borrowed
/// inputs (`borrowed & 1 != 0`, e.g. depth) on graphics before updating tracked state.
const K4_RAY_RETURN_WAIT_SITE: CallSite = CallSite { rva: 0x0337_6049, bytes: [0xE8, 0x12, 0x3D, 0xAC, 0x01] };
const LIST_WAIT_FN_RVA: usize = 0x04E3_9D60;
const LIST_TRANSITION_FN_RVA: usize = 0x008C_F630;
const RAY_INPUT_LIST_FN_RVA: usize = 0x004E_69F0;

/// No queue chosen, in a place or in a mark.
const NONE: u8 = 0xFF;

/// A place's state (the byte at bit 32): the job has the turn; it is done and its last lists are to be sent; it is done and there are none.
const TURN: u8 = 1;
const DONE: u8 = 2;
const DONE_EMPTY: u8 = DONE | TURN;

/// A job's place, as the engine lays it out.
#[repr(C, align(32))]
struct Place {
    /// From the lowest bit: the number of the job that has it (32 bits), its state (8), the queue its lists go to (8), and who waits for the place (8, nobody
    /// here). The upper half: what the job left to send, the last first.
    word: UnsafeCell<u128>,
    /// The marks (fences in memory) whose first work the job has, and those whose last it has: the works between them go to one queue.
    first: UnsafeCell<usize>,
    last: UnsafeCell<usize>,
}

// SAFETY: the words are only read and written whole, by one instruction; the marks only by the thread that records the job or passes the turn on.
unsafe impl Sync for Place {}

static PLACES: [Place; COUNT] = [const { Place { word: UnsafeCell::new(0), first: UnsafeCell::new(0), last: UnsafeCell::new(0) } }; COUNT];

/// The sender's functions that stay the engine's.
struct Sender {
    /// `(sender) -> queue`: the one used longest ago.
    pick: extern "system" fn(usize) -> u8,
    /// `(sender, queue, all, list, until)`: sends what was left, the oldest first, up to and without `until`; `all`: the last of them too.
    send: extern "system" fn(usize, u8, u8, usize, usize),
    /// `(sender, queue)`: no mark is on the queue any more.
    unused: extern "system" fn(usize, u8),
}

/// What the engine has for it, once it is set up.
pub(super) struct Beside {
    table: &'static subrender::Beside,
    base: usize,
    /// Where its switch for all of it is, its two words of the kinds of work that may (for the frame that is prepared, then for the one that is recorded),
    /// and its pointer to the sender.
    switch: usize,
    kinds_at: usize,
    sender_at: usize,
    sender: Sender,
    places: &'static [Place],
    /// How many contexts there are to lend, how many the engine was asked for so far, and those nobody has.
    contexts: u32,
    asked: AtomicU32,
    free: Mutex<Vec<usize>>,
    /// The kinds of work that may; with several of these each has its stretch of frames ([`Self::stretch_ends`]).
    may: Vec<u32>,
    turn: AtomicUsize,
    /// Whether surgical `KIND_04` async rays (`0x1847`) hooks were verified and installed.
    surgical_k4: bool,
}

static BESIDE: OnceLock<Beside> = OnceLock::new();

/// Base address for surgical `KIND_04` hooks (and unit tests).
static K4_BASE: AtomicUsize = AtomicUsize::new(0);
/// Per-frame latch sampled once per frame at `0x0325_EDD8`: keeps `pred(4)` (`0x006B_6DA0`),
/// `[0x09DD_8F30]`, and the 4 `K4_X_READY_SITES` (`0x04FD_8550(0)`) consistent for the whole frame.
static K4_FRAME_ACTIVE: AtomicBool = AtomicBool::new(false);
/// Telemetry counters for surgical `KIND_04` async rays.
static K4_LOCAL_FALLBACKS: AtomicU64 = AtomicU64::new(0);
static K4_RAY_RETURNS: AtomicU64 = AtomicU64::new(0);

/// How often general work would have gone beside the drawing in a job without a second context ([`general_beside`]).
static STAYED: AtomicU32 = AtomicU32::new(0);

/// Kill switch for surgical `KIND_04` async rays (`LARP_PC_BESIDE_SURGICAL_K4=0|off|false|no` disables).
fn surgical_k4_enabled(raw: Option<&str>) -> bool {
    !raw.map(str::trim)
        .is_some_and(|v| matches!(v.to_ascii_lowercase().as_str(), "0" | "off" | "false" | "no"))
}

/// Promotes the unset default `[0x1843]` to `[0x1847]` when surgical `KIND_04` is enabled,
/// rejects `KIND_04` without `KIND_40`, and strips `KIND_04` cleanly if disabled.
/// Returns `true` when at least one stretch requests `KIND_04` and requires surgical hooks.
fn resolve_surgical_k4_plan(may: &mut [u32], explicit_env: bool, surgical_enabled: bool, all_kinds: u32) -> bool {
    if !explicit_env && surgical_enabled && may == [GOOD_KINDS_BASE] && (all_kinds & GOOD_KINDS_SURGICAL_K4) == GOOD_KINDS_SURGICAL_K4 {
        may[0] = GOOD_KINDS_SURGICAL_K4;
    }
    let mut wants_k4 = false;
    for kinds in may.iter_mut() {
        if (*kinds & KIND_04) != 0 {
            if !surgical_enabled || (*kinds & KIND_40) == 0 {
                *kinds &= !KIND_04;
            } else {
                wants_k4 = true;
            }
        }
    }
    wants_k4
}

/// Effective async-compute kind bits for which `job` actually requires a lent second context:
/// - P42 (`0xCE_F7E0`): strips `0x1800` (`0x3B00 -> 0x2300`) because its `0x1800` tail calls
///   are no-ops unless phase == `0x3A` (`0xC0_2530`), avoiding wasted context loans.
/// - Surgical `KIND_04` consumers (`P01` Lighting `0x15B_4AA0`, `P1B` `0x6B_6700`,
///   `P1C` `0xD2_99F0`): strips `KIND_04` (`0x4`) when `surgical_k4` is active so only `P52`
///   (`0xC4_CE50`) borrows a context for `KIND_04`, while `0x0337_5DB3` and `0x0337_5E31` keep
///   unloaned consumers safely on graphics.
#[inline]
fn effective_uses(job: usize, kinds: u32, surgical_k4: bool) -> u32 {
    let mut eff = if job == P42_FN_RVA { kinds & !KIND_1800 } else { kinds };
    if surgical_k4 && matches!(job, P01_LIGHTING_FN_RVA | P1B_FN_RVA | P1C_FN_RVA) {
        eff &= !KIND_04;
    }
    eff
}

/// Computes the per-frame `KIND_04` latch sampled once per frame at `0x0325_EDD8`.
#[inline]
fn k4_frame_latch_value(prepared_kinds: u32, switch_on: bool, kind40_on: bool, x_ready: bool) -> bool {
    switch_on && kind40_on && x_ready && (prepared_kinds & (KIND_04 | KIND_40)) == (KIND_04 | KIND_40)
}

/// Pure predicate for the `0x0337_5DB3` loan-aware kind-`0x4` context-pick backstop.
/// Returns `(allow_async_ctx, count_local_fallback)`.
#[inline]
fn k4_local_fallback_decision(pred4: bool, has_second: bool) -> (bool, bool) {
    if !pred4 {
        return (false, false);
    }
    if has_second { (true, false) } else { (false, true) }
}

/// Pure predicate for the surgical `0x0337_5E31` (`structures_beside`) consumer guard.
#[inline]
fn consumer_d940_decision(structures: u8, rays: u8, surgical_k4: bool, k4_frame_active: bool, has_second: bool) -> u8 {
    if structures == 0 || rays == 0 {
        return 0;
    }
    if surgical_k4 && (!k4_frame_active || !has_second) {
        return 0;
    }
    1
}

/// `None`: every recording thread has a second context of its own, or none does.
pub(super) fn get() -> Option<&'static Beside> {
    BESIDE.get()
}

/// What `LARP_PC_BESIDE` asks for: `on` for `all` the engine would have, or kinds of work, a bit each (hexadecimal). Several of these with a `+` in between take
/// turns, a stretch between two reports of the renderer's each: so one run says what each is worth. `None`: nothing goes beside the drawing.
pub(super) fn asked(said: &str, all: u32) -> Option<Vec<u32>> {
    let of = |one: &str| match one.trim() {
        "on" => Some(all),
        kinds => u32::from_str_radix(kinds.trim_start_matches("0x"), 16).ok().map(|k| k & all),
    };
    match said.trim() {
        "0" | "off" | "" => None,
        some => some.split('+').map(of).collect(),
    }
}

/// How many second contexts there can be beside the render thread's and one for each of `threads` recording threads.
fn left(contexts: usize, threads: usize) -> u32 {
    contexts.saturating_sub(1 + threads).min(threads) as u32
}

/// The function a call of the engine's goes to.
fn goes_to(base: usize, call: &CallSite) -> usize {
    let to = i32::from_le_bytes(call.bytes[1..].try_into().expect("four bytes"));
    (base + call.rva + 5).wrapping_add_signed(to as isize)
}

unsafe fn get_at<T: Copy>(at: usize) -> T {
    // SAFETY: the caller's.
    unsafe { (at as *const T).read_volatile() }
}

unsafe fn put_at<T>(at: usize, value: T) {
    // SAFETY: the caller's.
    unsafe { (at as *mut T).write_volatile(value) }
}

impl Beside {
    pub(super) fn contexts(&self) -> u32 {
        self.contexts
    }

    pub(super) fn free(&self) -> u32 {
        self.free.lock().unwrap_or_else(PoisonError::into_inner).len() as u32
    }

    /// The engine's own switch for all of it: off if a context could not be made ([`make`]). Then no job needs one.
    pub(super) fn on(&self) -> bool {
        // SAFETY: the engine's byte.
        unsafe { get_at::<u8>(self.switch) & 1 != 0 }
    }

    /// The kinds of work that may go beside the drawing now.
    pub(super) fn may(&self) -> u32 {
        self.may[self.turn.load(Relaxed) % self.may.len()]
    }

    /// The next of several choices has its turn, from the next frame on that is handed over.
    pub(super) fn stretch_ends(&self) {
        self.turn.fetch_add(1, Relaxed);
    }

    /// How often work stayed with the drawing that could have gone beside it, for want of a context, since somebody asked.
    pub(super) fn stayed(&self) -> u32 {
        STAYED.swap(0, Relaxed)
    }

    /// The function that records a job, from the program's beginning. `record`: what the engine queues it with.
    ///
    /// # Safety
    /// A record of the engine's.
    pub(super) unsafe fn function(&self, record: usize) -> usize {
        // SAFETY: the caller's.
        unsafe { get_at::<usize>(record + self.table.record) }.wrapping_sub(self.base)
    }

    /// For a game that stands still: which jobs of the frame are not done, as far as these lists go.
    pub(super) fn standing(&self) -> String {
        let free = self.free.try_lock().map_or("?".into(), |f| f.len().to_string());
        let place = |(k, place): (usize, &Place)| {
            // SAFETY: a place's word, read whole (the engine's own functions use the instruction).
            let word = unsafe { load(place.word.get()) };
            let (number, state, queue, list) = (word as u32, (word >> 32) as u8, (word >> 40) as u8, (word >> 64) as u64);
            // (Free for this frame's job, or left for the next round of numbers.)
            let usual = state == 0 && list == 0 && (number as usize == k || number as usize == k + COUNT);
            (!usual || number as usize == k && k < 100).then(|| format!("{number}: {state} {queue:#x} {list:#x}"))
        };
        let places: Vec<_> = self.places.iter().enumerate().filter_map(place).collect();
        format!("{free} of {} contexts are free; jobs whose lists for other queues are not done (number: state, queue, list): {}", self.contexts, places.join(", "))
    }

    /// The kinds of work that may go beside the drawing in the frame that is recorded or in the one that is prepared: what the engine asks once a frame, while it
    /// prepares it, it answered for one of these.
    fn in_use(&self) -> u32 {
        // SAFETY: the engine's words, which are written where a frame is handed over only.
        unsafe { get_at::<u32>(self.kinds_at) | get_at::<u32>(self.kinds_at + 4) }
    }

    /// Whether a job needs a second context. `record`: what the engine queues it with.
    ///
    /// # Safety
    /// A record of the engine's.
    pub(super) unsafe fn needs(&self, record: usize) -> bool {
        // SAFETY: the caller's.
        let job = unsafe { self.function(record) };
        let uses = self.table.uses;
        match uses.binary_search_by_key(&job, |u| u.0) {
            Ok(k) => effective_uses(job, uses[k].1, self.surgical_k4) & self.in_use() != 0,
            Err(_) => self.table.drawing.binary_search(&job).is_err(),
        }
    }

    /// Lends the thread at `seat` a second context for the job it is about to take. `false`: there is none.
    ///
    /// # Safety
    /// `seat` is the calling thread's element of the engine's table of recording threads, which has none now.
    pub(super) unsafe fn lend(&self, seat: usize) -> bool {
        let Some(second) = self.free.lock().unwrap_or_else(PoisonError::into_inner).pop() else { return false };
        let t = self.table;
        // SAFETY: the caller's, and contexts of the engine's: nobody else has the second one now, and the thread is in no job.
        unsafe {
            let first = get_at::<usize>(seat + t.drawn_with);
            put_at(first + t.pair, second);
            put_at(second + t.pair, first);
            put_at(second + t.mark, get_at::<u32>(first + t.mark));
            put_at(seat + t.at, second);
        }
        true
    }

    /// Takes back what the thread at `seat` was lent, if it was.
    ///
    /// # Safety
    /// See [`Self::lend`]; its job is done.
    pub(super) unsafe fn take_back(&self, seat: usize) {
        let t = self.table;
        // SAFETY: as there.
        unsafe {
            let second = get_at::<usize>(seat + t.at);
            if second == 0 {
                return;
            }
            put_at(seat + t.at, 0usize);
            put_at(get_at::<usize>(seat + t.drawn_with) + t.pair, 0usize);
            put_at(second + t.pair, 0usize);
            self.free.lock().unwrap_or_else(PoisonError::into_inner).push(second);
        }
    }

    /// Job `number` of the frame was recorded without a second context: there are no lists of it.
    ///
    /// # Safety
    /// The calling thread recorded it just now, and nobody else speaks for it.
    pub(super) unsafe fn nothing(&self, number: u32) {
        // SAFETY: the engine's switch and its pointer to the sender; its own functions use the instruction.
        unsafe {
            let sender = get_at::<usize>(self.sender_at);
            if self.on() && sender != 0 && has_turn(find(self.places, number)) {
                pass_on(&self.sender, self.places, sender, number, NONE);
            }
        }
    }
}

/// A place's word, read whole (the instruction writes back what it found).
#[target_feature(enable = "cmpxchg16b")]
unsafe fn load(word: *mut u128) -> u128 {
    // SAFETY: a place's word, by the caller's word.
    unsafe { cmpxchg16b(word, 0, 0, SeqCst, SeqCst) }
}

fn free_word(number: u32, state: u8) -> u128 {
    u128::from(number) | u128::from(state) << 32 | u128::from(NONE) << 40
}

/// All places free for the next frame, the first with the turn.
fn free_all(places: &[Place]) {
    for (number, place) in (0u32..).zip(places) {
        // SAFETY: no job of the frame is there yet.
        unsafe {
            place.word.get().write(free_word(number, if number == 0 { TURN } else { 0 }));
            place.first.get().write(0);
            place.last.get().write(0);
        }
    }
}

/// The place of job `number`, once it is free for it.
///
/// # Safety
/// The processor has `cmpxchg16b`.
#[target_feature(enable = "cmpxchg16b")]
unsafe fn find(places: &[Place], number: u32) -> &Place {
    let place = &places[number as usize % places.len()];
    // SAFETY: a place's word.
    while unsafe { load(place.word.get()) } as u32 != number {
        // (A frame of more jobs than places: until the one that has it is done. The engine's event for this is not used.)
        std::thread::yield_now();
    }
    place
}

/// Job `number` has the turn and is done; `queue` is the one its lists went to ([`NONE`]: as its place says). Its place becomes free, and so do those of
/// the jobs behind it that are done, once what they left is sent. The first that is not done gets the turn.
///
/// # Safety
/// The calling thread speaks for job `number`, which has the turn, `sender` is the engine's object, and the processor has `cmpxchg16b`.
#[target_feature(enable = "cmpxchg16b")]
unsafe fn pass_on(engine: &Sender, places: &[Place], sender: usize, mut number: u32, mut queue: u8) {
    // SAFETY (the whole body): the sender's fields and the marks' as the engine's function reads and writes them, on the thread it would; a place's word is
    // changed whole.
    unsafe {
        let first_queue = ((sender + 0x8) as *const u8).read();
        let queues = ((sender + 0xC) as *const u32).read();
        // How many marks are on each queue.
        let marks = ((sender + 0x10) as *const *mut u32).read();
        loop {
            let place = &places[number as usize % places.len()];
            let word = place.word.get();
            let mut seen = load(word);
            // What of the job's list was sent.
            let mut sent = 0usize;
            loop {
                let state = (seen >> 32) as u8;
                let list = (seen >> 64) as usize;
                if state != 0 {
                    break;
                }
                if list != sent {
                    if queue == NONE {
                        queue = (engine.pick)(sender);
                    }
                    (engine.send)(sender, queue, 1, list, sent);
                    sent = list;
                }
                // The turn, with the queue; the list is taken.
                let turn = (seen & 0x00FF_0000_FFFF_FFFF) | u128::from(queue) << 40 | u128::from(TURN) << 32;
                let found = cmpxchg16b(word, seen, turn, SeqCst, SeqCst);
                if found == seen {
                    return;
                }
                seen = found;
            }
            let (state, list) = ((seen >> 32) as u8, (seen >> 64) as usize);
            let mut to = if queue == NONE { (seen >> 40) as u8 } else { queue };
            if list != sent {
                if to == NONE {
                    to = (engine.pick)(sender);
                }
                (engine.send)(sender, to, u8::from(state == DONE), list, sent);
            }
            if to != NONE {
                let on_it = marks.add(usize::from(to.wrapping_sub(first_queue)));
                let mut mark = place.first.get().read();
                while mark != 0 {
                    let queue_of = (mark + 0x30) as *mut u8;
                    if queue_of.read() == NONE {
                        queue_of.write(to);
                        on_it.write(on_it.read().wrapping_add(1));
                    }
                    mark = ((mark + 0x38) as *const usize).read();
                }
                if on_it.read() == 0 {
                    (engine.unused)(sender, to);
                }
            }
            place.first.get().write(0);
            let mut mark = place.last.get().read();
            while mark != 0 {
                let queue_of = (mark + 0x30) as *mut u8;
                let was = queue_of.read();
                let k = u32::from(was).wrapping_sub(u32::from(first_queue));
                if k < queues {
                    let on_it = marks.add(k as usize);
                    on_it.write(on_it.read().wrapping_sub(1));
                    if on_it.read() == 0 {
                        (engine.unused)(sender, was);
                    }
                }
                let next = ((mark + 0x40) as *const usize).read();
                queue_of.write(NONE);
                ((mark + 0x38) as *mut [usize; 2]).write([0; 2]);
                mark = next;
            }
            place.last.get().write(0);
            let free = free_word(number.wrapping_add(places.len() as u32), 0);
            loop {
                let found = cmpxchg16b(word, seen, free, SeqCst, SeqCst);
                if found == seen {
                    break;
                }
                seen = found;
            }
            number = number.wrapping_add(1);
            queue = NONE;
        }
    }
}

/// Whether the job at `place`, which leaves nothing to send, has the turn; else its place says from now on that it is done, and the turn passes it.
///
/// # Safety
/// The processor has `cmpxchg16b`.
#[target_feature(enable = "cmpxchg16b")]
unsafe fn has_turn(place: &Place) -> bool {
    let word = place.word.get();
    // SAFETY (both): a place's word, changed whole.
    let mut seen = unsafe { load(word) };
    loop {
        if (seen >> 32) as u8 != 0 {
            return true;
        }
        let found = unsafe { cmpxchg16b(word, seen, seen | u128::from(DONE_EMPTY) << 32, SeqCst, SeqCst) };
        if found == seen {
            return false;
        }
        seen = found;
    }
}

/// In place of the engine's `(sender, number) -> place`.
extern "system" fn place_of(_sender: usize, number: u32) -> usize {
    // SAFETY: the engine's own function uses the instruction.
    unsafe { find(&PLACES, number) }.word.get() as usize
}

/// In place of the engine's `(sender, number, queue)`.
extern "system" fn turn_passed(sender: usize, number: u32, queue: u8) {
    let b = BESIDE.get().expect("set before the call comes here");
    // SAFETY: the engine calls it on the thread that has the turn.
    unsafe { pass_on(&b.sender, &PLACES, sender, number, queue) };
}

/// In place of the engine's `(sender)`.
extern "system" fn frame_begins(_sender: usize) {
    free_all(&PLACES);
}

/// Behind the engine's call that takes over for the threads that record a frame what those that prepared it were told: what the next one's are.
fn handed_over(_: usize, _: usize) {
    if let Some(b) = BESIDE.get() {
        // SAFETY: the engine's word, which others only read.
        unsafe { put_at(b.kinds_at, b.may()) };
    }
}

/// In place of the engine's question whether the ray structures are built beside the drawing, where the pass that shoots the lighting's rays asks it. With a yes
/// that has its second context wait for them, even if its rays go with the first: a wait for nothing, and the job may have no second one then.
/// Under surgical `KIND_04`, also verifies `K4_FRAME_ACTIVE` and that the calling thread actually holds a live second context (`TLS+0x1108 != 0`), keeping
/// unloaned consumer phases (`P01`, `P1B`, `P1C`) on the graphics `D938` wait arm.
extern "system" fn structures_beside() -> u8 {
    let b = BESIDE.get().expect("set before the call comes here");
    // SAFETY: two questions of the engine's, which take nothing: the one the call was to, and whether this pass's rays go there.
    let [structures, rays] =
        [goes_to(b.base, &b.table.structures), b.base + b.table.rays].map(|at| unsafe { std::mem::transmute::<usize, extern "system" fn() -> u8>(at) }());
    let has_second = if b.surgical_k4 {
        let block = super::thread_block();
        // SAFETY: the calling thread's own TLS block when non-zero.
        block != 0 && unsafe { has_second_context(b.table, block) }
    } else {
        true
    };
    consumer_d940_decision(structures, rays, b.surgical_k4, K4_FRAME_ACTIVE.load(Acquire), has_second)
}

/// Whether the thread with this static block currently holds a live second context (`TLS+0x1108 != 0`).
///
/// # Safety
/// A live title TLS block of the engine's.
unsafe fn has_second_context(table: &subrender::Beside, block: usize) -> bool {
    // SAFETY: the caller's.
    unsafe { get_at::<usize>(block + table.second) != 0 }
}

/// Whether the thread with this static block records a job without a second context.
///
/// # Safety
/// A block of the engine's.
unsafe fn has_none(table: &subrender::Beside, block: usize) -> bool {
    // SAFETY: the caller's.
    unsafe { get_at::<u8>(block + table.thread_flags) & table.records != 0 && !has_second_context(table, block) }
}

/// Replaces `0x0325_EDD8 -> call 0x01F9_1A00`: samples `X_READY_FN_RVA(0)` once per frame
/// to latch `K4_FRAME_ACTIVE` and keeps `[0x09DD_8F30]` in lockstep.
extern "system" fn k40_frame_latch() -> u8 {
    let Some(b) = BESIDE.get() else { return 0 };
    // SAFETY: verified retail zero-arg kind-0x40 predicate `0x01F9_1A00`.
    let kind40_on = unsafe { std::mem::transmute::<usize, extern "system" fn() -> u8>(goes_to(b.base, &KIND40_CALL_SITE)) }();
    if b.surgical_k4 {
        // SAFETY: engine's prepared-frame kinds word and verified `0x04FD_8550(0)` readiness query.
        let prepared = unsafe { get_at::<u32>(b.kinds_at) };
        let k4_frame = if kind40_on != 0 && b.on() && (prepared & (KIND_04 | KIND_40)) == (KIND_04 | KIND_40) {
            let x_ready = unsafe { std::mem::transmute::<usize, extern "system" fn(u32) -> u8>(b.base + X_READY_FN_RVA) }(0) != 0;
            k4_frame_latch_value(prepared, true, true, x_ready)
        } else {
            false
        };
        K4_FRAME_ACTIVE.store(k4_frame, Release);
        // SAFETY: retail kind-4 mode byte `[0x09DD_8F30]` verified by `KIND04_LATCH_MOV_SITE`.
        unsafe { put_at(b.base + KIND04_MODE_BYTE_RVA, u8::from(k4_frame)) };
    }
    kind40_on
}

/// Tail-jump replacement for `0x006B_6DA5` (`0x006B_6DA0`: `mov ecx, 4; jmp 0x0522_DDA0`):
/// keeps `pred(4)` strictly consistent with the per-frame `K4_FRAME_ACTIVE` latch while
/// delegating active frames to retail `0x0522_DDA0(req_mask)`.
extern "system" fn k4_pred(req_mask: u32) -> u8 {
    if !K4_FRAME_ACTIVE.load(Acquire) {
        return 0;
    }
    let base = K4_BASE.load(Acquire);
    if base == 0 {
        return 0;
    }
    // SAFETY: retail `0x0522_DDA0(req_mask)` is left unpatched and takes `u32 -> u8`.
    let pred: extern "system" fn(u32) -> u8 = unsafe { std::mem::transmute(base + ASYNC_PRED_RVA) };
    pred(req_mask)
}

/// Call-site replacement for the 4 kind-4-only `0x04FD_8550(0)` sites:
/// serves `K4_FRAME_ACTIVE` when `KIND_04` is active in the frame, else forwards transparently
/// to retail `0x04FD_8550(arg)`.
extern "system" fn k4_x_ready(arg: u32) -> u8 {
    let Some(b) = BESIDE.get() else { return 0 };
    if b.surgical_k4 && b.on() && (b.in_use() & KIND_04) != 0 {
        return u8::from(K4_FRAME_ACTIVE.load(Acquire));
    }
    // SAFETY: verified retail read-only readiness function `0x04FD_8550`.
    let ready: extern "system" fn(u32) -> u8 = unsafe { std::mem::transmute(b.base + X_READY_FN_RVA) };
    ready(arg)
}

/// Loan-aware backstop replacement for `0x0337_5DB3 -> call 0x006B_6DA0` inside `0x0337_5C50`.
/// Keeps any unloaned thread (such as `P01`/`P1B`/`P1C` or inline render calls) from
/// dereferencing null `TLS+0x1108` at `0x0337_5E26`.
extern "system" fn k4_local_fallback() -> u8 {
    let Some(b) = BESIDE.get() else { return 0 };
    let pred4 = k4_pred(KIND_04) != 0;
    let has_second = if pred4 {
        let block = super::thread_block();
        // SAFETY: calling thread's own TLS block when non-zero.
        block != 0 && unsafe { has_second_context(b.table, block) }
    } else {
        false
    };
    let (allow, count_fb) = k4_local_fallback_decision(pred4, has_second);
    if count_fb {
        K4_LOCAL_FALLBACKS.fetch_add(1, Relaxed);
    }
    u8::from(allow)
}

type StateEntryFn = unsafe extern "system" fn(*mut c_void, *mut c_void, *const c_void, u16, u8);
type StateListFn = unsafe extern "system" fn(*const *mut c_void, *mut StateSink);

#[repr(C)]
struct StateSink {
    target: *mut c_void,
    entry: StateEntryFn,
}

unsafe extern "system" fn forward_borrowed_input(
    sink: *mut c_void,
    resource: *mut c_void,
    range: *const c_void,
    state: u16,
    borrowed: u8,
) {
    if borrowed & 1 != 0 {
        // SAFETY: `sink` points to our stack `StateSink` created in `transition_borrowed_ray_inputs`.
        let sink = unsafe { &*sink.cast::<StateSink>() };
        // SAFETY: forwards verbatim to the engine's transition callback.
        unsafe { (sink.entry)(sink.target, resource, range, state, borrowed) };
    }
}

unsafe extern "system" fn transition_borrowed_ray_inputs(rays: *const *mut c_void, sink: *mut StateSink) {
    let base = K4_BASE.load(Acquire);
    // SAFETY: verified retail ray-input list walker `0x004E_69F0`.
    let ray_inputs: unsafe extern "system" fn(*mut c_void, *mut StateSink) = unsafe { std::mem::transmute(base + RAY_INPUT_LIST_FN_RVA) };
    let mut borrowed_only = StateSink { target: sink.cast(), entry: forward_borrowed_input };
    // SAFETY: `*rays` is the engine's ray-pass input object passed to `0x0337_6049`.
    unsafe { ray_inputs(*rays, &mut borrowed_only) };
}

/// Replaces `0x0337_6049 -> call 0x04E3_9D60` (`LIST_WAIT_FN_RVA`):
/// transitions borrowed inputs (e.g. depth moved to `READ_WITH_DEPTH_TEST` while async rays ran)
/// on the graphics list before `wait` updates the engine's state tracker to `READ`, leaving
/// compute-written ray outputs untouched.
unsafe extern "system" fn k4_ray_return(
    fence: *mut c_void,
    graphics: *mut c_void,
    rays: *const *mut c_void,
    returned: StateListFn,
) {
    let base = K4_BASE.load(Acquire);
    // SAFETY: verified retail list transition (`0x008C_F630`) and wait (`0x04E3_9D60`) helpers.
    let transition: unsafe extern "system" fn(*mut c_void, *const *mut c_void, StateListFn) = unsafe { std::mem::transmute(base + LIST_TRANSITION_FN_RVA) };
    let wait: unsafe extern "system" fn(*mut c_void, *mut c_void, *const *mut c_void, StateListFn) = unsafe { std::mem::transmute(base + LIST_WAIT_FN_RVA) };
    // SAFETY: engine arguments from `0x0337_6049`.
    unsafe {
        transition(graphics, rays, transition_borrowed_ray_inputs);
        wait(fence, graphics, rays, returned);
    }
    K4_RAY_RETURNS.fetch_add(1, Relaxed);
}

/// Pre-verifies all retail 1.0.2.1 byte signatures required for surgical `KIND_04` async rays
/// before patching any byte so a mismatch degrades cleanly without partial patches.
///
/// # Safety
/// Mapped title image at `base` with no title thread running yet.
unsafe fn verify_surgical_k4_sites(base: usize) -> Result<(), String> {
    let check = |name: &str, rva: usize, expected: &[u8]| -> Result<(), String> {
        // SAFETY: mapped image code at `base + rva`, caller's contract.
        let actual = unsafe { std::slice::from_raw_parts((base + rva) as *const u8, expected.len()) };
        if actual == expected {
            Ok(())
        } else {
            Err(format!("surgical KIND_04 {name} at +{rva:#x} bytes mismatch"))
        }
    };
    check("kind40_call", KIND40_CALL_SITE.rva, &KIND40_CALL_SITE.bytes)?;
    check("k4_pred_jmp", K4_PRED_JMP_SITE.rva, K4_PRED_JMP_SITE.old)?;
    check("k4_latch_call", KIND04_LATCH_CALL_SITE.rva, KIND04_LATCH_CALL_SITE.old)?;
    check("k4_latch_mov", KIND04_LATCH_MOV_SITE.rva, KIND04_LATCH_MOV_SITE.old)?;
    for (i, site) in K4_X_READY_SITES.iter().enumerate() {
        check(&format!("k4_x_ready[{i}]"), site.rva, &site.bytes)?;
    }
    check("k4_local_fb", K4_LOCAL_FB_SITE.rva, &K4_LOCAL_FB_SITE.bytes)?;
    check("k4_ray_inputs_release", K4_RAY_INPUTS_RELEASE_SITE.rva, K4_RAY_INPUTS_RELEASE_SITE.old)?;
    check("k4_ray_return_wait", K4_RAY_RETURN_WAIT_SITE.rva, &K4_RAY_RETURN_WAIT_SITE.bytes)?;
    Ok(())
}

/// Installs all pre-verified surgical `KIND_04` hooks.
///
/// # Safety
/// `verify_surgical_k4_sites(base)` succeeded and no title thread is running yet.
unsafe fn install_surgical_k4_hooks(base: usize) -> Result<(), String> {
    // SAFETY: all sites pre-verified by `verify_surgical_k4_sites`; program not running yet.
    unsafe {
        larp_loader::call_site(base + KIND40_CALL_SITE.rva, &KIND40_CALL_SITE.bytes, k40_frame_latch as *const () as usize)
            .map_err(|e| format!("at +{:#x}: {e}", KIND40_CALL_SITE.rva))?;
        larp_loader::replace(base + K4_PRED_JMP_SITE.rva, K4_PRED_JMP_SITE.old, k4_pred as *const () as usize)
            .map_err(|e| format!("at +{:#x}: {e}", K4_PRED_JMP_SITE.rva))?;
        for site in &K4_X_READY_SITES {
            larp_loader::call_site(base + site.rva, &site.bytes, k4_x_ready as *const () as usize)
                .map_err(|e| format!("at +{:#x}: {e}", site.rva))?;
        }
        larp_loader::call_site(base + K4_LOCAL_FB_SITE.rva, &K4_LOCAL_FB_SITE.bytes, k4_local_fallback as *const () as usize)
            .map_err(|e| format!("at +{:#x}: {e}", K4_LOCAL_FB_SITE.rva))?;
        larp_loader::patch(base + K4_RAY_INPUTS_RELEASE_SITE.rva, K4_RAY_INPUTS_RELEASE_SITE.old, &K4_RAY_INPUTS_RELEASE_FALSE)
            .map_err(|e| format!("at +{:#x}: {e}", K4_RAY_INPUTS_RELEASE_SITE.rva))?;
        larp_loader::call_site(base + K4_RAY_RETURN_WAIT_SITE.rva, &K4_RAY_RETURN_WAIT_SITE.bytes, k4_ray_return as *const () as usize)
            .map_err(|e| format!("at +{:#x}: {e}", K4_RAY_RETURN_WAIT_SITE.rva))?;
    }
    Ok(())
}

/// In place of the engine's question whether work without a kind of its own goes beside the drawing, where whoever asks records it into the thread's second
/// context with a yes: a job that nobody knows to do so has none ([`Beside::needs`]). (Not where the same is asked for the marks between such work and the
/// drawing. Those who draw leave one for it, or wait for its, by the same answer, and need no second context for that.)
extern "system" fn general_beside() -> u8 {
    let b = BESIDE.get().expect("set before the call comes here");
    // SAFETY: the engine's function that the calls were to, which takes nothing.
    let goes = unsafe { std::mem::transmute::<usize, extern "system" fn() -> u8>(goes_to(b.base, &b.table.general[0])) }();
    let block = super::thread_block();
    // SAFETY: the calling thread's own.
    if goes != 0 && block != 0 && unsafe { has_none(b.table, block) } {
        STAYED.fetch_add(1, Relaxed);
        return 0;
    }
    goes
}

/// In place of the engine's call that makes a recording thread's second context, once for each before any of them runs. None gets one for good: as many as
/// there can be are made and kept to be lent.
extern "system" fn make(descriptor: usize) -> usize {
    let Some(b) = BESIDE.get() else { return 0 };
    if b.asked.fetch_add(1, Relaxed) >= b.contexts {
        return 0;
    }
    // SAFETY: the function the call was to, with its argument; then what it made, which nobody has yet.
    unsafe {
        let engines: extern "system" fn(usize) -> usize = std::mem::transmute(goes_to(b.base, &b.table.make));
        let second = engines(descriptor);
        if second == 0 {
            // (Then nothing is recorded into such lists; the threads do not run yet.)
            tracing::warn!("the engine: no context for dispatches beside the drawing: there are none");
            put_at(b.switch, 0u8);
            K4_FRAME_ACTIVE.store(false, Release);
            if b.surgical_k4 {
                put_at(b.base + KIND04_MODE_BYTE_RVA, 0u8);
            }
            return 0;
        }
        let first = get_at::<usize>(second + b.table.pair);
        if first != 0 {
            put_at(first + b.table.pair, 0usize);
        }
        put_at(second + b.table.pair, 0usize);
        b.free.lock().unwrap_or_else(PoisonError::into_inner).push(second);
    }
    0
}

/// Sets it up for `threads` recording threads and the kinds of work that `may` go there ([`asked`]): how many contexts there are to lend. An error may leave the engine's code for it half changed, and its switch
/// has to be turned off then, which is all there is to it.
///
/// # Safety
/// The engine's program is mapped at `base` and does not run yet.
pub(super) unsafe fn install(table: &'static subrender::Beside, base: usize, threads: usize, mut may: Vec<u32>) -> Result<u32, String> {
    let contexts = left(table.contexts, threads);
    if contexts == 0 {
        return Err("no contexts are left for it".into());
    }
    if !std::is_x86_feature_detected!("cmpxchg16b") {
        return Err("the processor cannot change sixteen bytes at once".into());
    }
    let explicit_env = std::env::var_os("LARP_PC_BESIDE").is_some();
    let k4_switch = surgical_k4_enabled(std::env::var("LARP_PC_BESIDE_SURGICAL_K4").ok().as_deref());
    let mut surgical_k4 = resolve_surgical_k4_plan(&mut may, explicit_env, k4_switch, table.all_kinds);
    if surgical_k4 {
        // SAFETY: mapped image at `base`, no title thread running yet.
        if let Err(why) = unsafe { verify_surgical_k4_sites(base) } {
            tracing::warn!("beside: {why}; stripping KIND_04 and falling back cleanly");
            for kinds in &mut may {
                *kinds &= !KIND_04;
            }
            surgical_k4 = false;
        }
    }
    // SAFETY: the functions at these places of this program (the table's).
    let sender = unsafe {
        Sender {
            pick: std::mem::transmute::<usize, extern "system" fn(usize) -> u8>(base + table.pick),
            send: std::mem::transmute::<usize, extern "system" fn(usize, u8, u8, usize, usize)>(base + table.send),
            unused: std::mem::transmute::<usize, extern "system" fn(usize, u8)>(base + table.unused),
        }
    };
    let patch = |site: &Site, new: &[u8]| {
        // SAFETY: the bytes are compared, and the program does not run yet.
        unsafe { larp_loader::patch(base + site.rva, site.old, new) }.map_err(|e| format!("at +{:#x}: {e}", site.rva))
    };
    let replace = |site: &Site, ours: usize| {
        // `jmp [rip]` and the address, over the function's first 14 bytes: nothing of it runs any more.
        let mut jump = vec![0xFF, 0x25, 0, 0, 0, 0];
        jump.extend((ours as u64).to_le_bytes());
        patch(site, &jump)
    };
    replace(&table.place, place_of as *const () as usize)?;
    replace(&table.pass_on, turn_passed as *const () as usize)?;
    replace(&table.frame_begins, frame_begins as *const () as usize)?;
    let general = table.general.iter().map(|site| (site, general_beside as *const () as usize));
    for (site, ours) in [(&table.make, make as *const () as usize), (&table.structures, structures_beside as *const () as usize)].into_iter().chain(general) {
        // SAFETY: as above.
        unsafe { larp_loader::call_site(base + site.rva, &site.bytes, ours) }.map_err(|e| format!("at +{:#x}: {e}", site.rva))?;
    }
    // SAFETY: as above.
    unsafe { larp_loader::call_after(base + table.handed.rva, &table.handed.bytes, handed_over, 0) }.map_err(|e| format!("at +{:#x}: {e}", table.handed.rva))?;
    // `nop word [rax + rax]`: a thread without one is as good as any.
    patch(&table.without, &[0x66, 0x0F, 0x1F, 0x44, 0x00, 0x00])?;
    K4_BASE.store(base, Release);
    K4_FRAME_ACTIVE.store(false, Release);
    if surgical_k4 {
        // SAFETY: all sites pre-verified by `verify_surgical_k4_sites(base)` above.
        unsafe { install_surgical_k4_hooks(base) }?;
        tracing::info!(
            kinds = format_args!("{:#x}", may[0]),
            "beside: surgical KIND_04 async rays installed (P52 producer, P01/P1B/P1C graphics, P42 0xCE_F7E0 -> 0x2300)"
        );
    }
    let _ = BESIDE.set(Beside {
        table,
        base,
        switch: base + table.switch,
        kinds_at: base + table.kinds,
        sender_at: base + table.sender,
        sender,
        places: &PLACES,
        contexts,
        asked: AtomicU32::new(0),
        free: Mutex::default(),
        may,
        turn: AtomicUsize::new(0),
        surgical_k4,
    });
    Ok(contexts)
}

#[cfg(test)]
pub(super) mod tests {
    use std::cell::RefCell;

    use super::*;

    thread_local! {
        static DID: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
    }

    fn did(what: String) {
        DID.with_borrow_mut(|d| d.push(what));
    }

    extern "system" fn pick(_: usize) -> u8 {
        did("pick".into());
        7
    }

    extern "system" fn send(_: usize, queue: u8, all: u8, list: usize, until: usize) {
        did(format!("send {list:#x}..{until:#x} on {queue}, all {all}"));
    }

    extern "system" fn unused(_: usize, queue: u8) {
        did(format!("unused {queue}"));
    }

    const FAKE: Sender = Sender { pick, send, unused };

    /// `contexts` to lend, for a program that is mapped at `base`.
    pub(in super::super) fn fake(base: usize, contexts: Vec<usize>) -> &'static Beside {
        let table = &larp_game::hooks::hooks(crate::title::BUILD).unwrap().subrender.unwrap().beside;
        fn stays<T>(what: T) -> usize {
            std::ptr::from_ref(Box::leak(Box::new(what))) as usize
        }
        let sender = stays(Fields { used: 0, first: 6, queues: 4, marks: Box::leak(Box::new([0u32; 4])).as_mut_ptr() });
        Box::leak(Box::new(Beside {
            table,
            base,
            switch: stays(1u8),
            kinds_at: stays([table.all_kinds; 2]),
            sender_at: stays(sender),
            sender: FAKE,
            places: Box::leak(Box::new(places::<COUNT>())),
            contexts: contexts.len() as u32,
            asked: AtomicU32::new(0),
            free: Mutex::new(contexts),
            may: vec![table.all_kinds, 0x40],
            turn: AtomicUsize::new(0),
            surgical_k4: true,
        }))
    }

    #[test]
    fn what_may_go_beside_the_drawing_is_chosen_and_takes_turns() {
        const ALL: u32 = 0xDE4F;
        assert_eq!(["0", " off ", "", "maybe", "4+x"].map(|said| asked(said, ALL)), [const { None }; 5]);
        assert_eq!(["on", "0x40", "8", "10"].map(|said| asked(said, ALL)), [ALL, 0x40, 8, 0].map(|k| Some(vec![k])));
        assert_eq!(asked("on+00+5e43", ALL), Some(vec![ALL, 0, 0x5E43]));
        let b = fake(0, vec![]);
        let stretch = || (b.may(), b.stretch_ends()).0;
        assert_eq!([stretch(), stretch(), stretch(), stretch()], [ALL, 0x40, ALL, 0x40]);
    }

    #[test]
    fn all_calls_about_general_work_are_to_one_function() {
        let b = fake(0x1000, vec![]);
        assert_eq!(b.table.general.iter().map(|site| goes_to(b.base, site)).collect::<std::collections::BTreeSet<_>>(), [0x1000 + 0x522_DD70].into());
    }

    #[test]
    fn a_thread_without_a_second_context_is_known() {
        let table = fake(0, vec![]).table;
        let mut block = vec![0u64; 0x260];
        let at = block.as_mut_ptr() as usize;
        // SAFETY: the test's own block.
        let with = |flags: u8, second: usize| unsafe {
            put_at(at + table.thread_flags, flags);
            put_at(at + table.second, second);
            has_none(table, at)
        };
        assert_eq!([with(0, 0), with(1, 0), with(4, 0x1000), with(4, 0), with(2, 0), with(7, 0)], [false, false, false, true, true, true]);
    }

    /// Whether job `number` still has its place, as whoever leaves a mark there needs it (and waits for it, in the game).
    pub(in super::super) fn has_its_place(b: &Beside, number: u32) -> bool {
        word(&b.places[number as usize % COUNT]) as u32 == number
    }

    /// The end of a frame of so many jobs: whether the turn went past all of them and no further. The next can begin.
    pub(in super::super) fn frame_ends(b: &Beside, jobs: u32) -> bool {
        let turn = |k: u32| (word(&b.places[k as usize]) >> 32) as u8 == TURN;
        let all = (0..jobs).all(|k| word(&b.places[k as usize]) == free_word(k + COUNT as u32, 0)) && has_its_place(b, jobs) && turn(jobs);
        free_all(b.places);
        all
    }

    /// The engine's sender, as far as it is read here: queues 6 to 9.
    #[repr(C)]
    struct Fields {
        used: usize,
        first: u8,
        queues: u32,
        marks: *mut u32,
    }

    #[repr(C, align(16))]
    struct Mark {
        pad: [u8; 0x30],
        queue: u8,
        next_first: usize,
        next_last: usize,
    }

    fn places<const N: usize>() -> [Place; N] {
        let places = [const { Place { word: UnsafeCell::new(0), first: UnsafeCell::new(0), last: UnsafeCell::new(0) } }; N];
        free_all(&places);
        places
    }

    fn word(place: &Place) -> u128 {
        // SAFETY: the test's own.
        unsafe { place.word.get().read() }
    }

    #[test]
    fn the_layout_is_the_engines() {
        assert_eq!(std::mem::size_of::<Place>(), 32);
        assert_eq!((std::mem::offset_of!(Place, first), std::mem::offset_of!(Place, last)), (0x10, 0x18));
        assert_eq!((std::mem::offset_of!(Fields, first), std::mem::offset_of!(Fields, queues), std::mem::offset_of!(Fields, marks)), (8, 12, 16));
        assert_eq!((std::mem::offset_of!(Mark, queue), std::mem::offset_of!(Mark, next_first), std::mem::offset_of!(Mark, next_last)), (0x30, 0x38, 0x40));
        // As the engine makes them free: the first has the turn.
        let p = places::<4>();
        assert_eq!((word(&p[0]), word(&p[3])), (0xFF01_0000_0000, 0xFF00_0000_0003));
    }

    #[test]
    fn jobs_done_in_any_order_are_sent_in_theirs() {
        DID.with_borrow_mut(Vec::clear);
        let p = places::<8>();
        let mut marks = [0u32; 4];
        let sender = Fields { used: 0, first: 6, queues: 4, marks: marks.as_mut_ptr() };
        let at = std::ptr::from_ref(&sender) as usize;
        // SAFETY (the whole test): places, a sender and a list of our own.
        unsafe {
            // Job 2 is done first and left a list; 1 has nothing; 3 is under way and left a list as well; 0 has the turn.
            p[2].word.get().write(word(&p[2]) | u128::from(DONE) << 32 | 0xAAA0 << 64);
            assert!(!has_turn(&p[1]));
            assert_eq!((word(&p[1]) >> 32) as u8, DONE_EMPTY);
            p[3].word.get().write(word(&p[3]) | 0xBBB0 << 64);
            assert!(has_turn(&p[0]) && DID.with_borrow(Vec::is_empty));
            pass_on(&FAKE, &p, at, 0, NONE);
        }
        assert_eq!(
            DID.take(),
            [
                // Nothing of 0 and 1; all of 2, on a queue picked for it, which no mark holds.
                "pick", "send 0xaaa0..0x0 on 7, all 1", "unused 7",
                // What 3 left so far, with the turn.
                "pick", "send 0xbbb0..0x0 on 7, all 1",
            ]
        );
        for (k, number) in [(0, 8), (1, 9), (2, 10)] {
            assert_eq!(word(&p[k]), free_word(number, 0), "free for job {number}");
        }
        assert_eq!(word(&p[3]), free_word(3, 0) & !(0xFF << 40) | 7 << 40 | u128::from(TURN) << 32, "job 3 has the turn and queue 7");
        assert_eq!(word(&p[4]), free_word(4, 0), "not its turn");
        // 3 is done: 4 has the turn, and the next round of numbers fits in.
        unsafe { pass_on(&FAKE, &p, at, 3, 7) };
        assert_eq!(DID.take(), ["unused 7"]);
        assert_eq!((word(&p[3]), (word(&p[4]) >> 32) as u8), (free_word(11, 0), TURN));
    }

    #[test]
    fn works_between_two_marks_stay_on_one_queue() {
        DID.with_borrow_mut(Vec::clear);
        let p = places::<8>();
        let mut marks = [0u32; 4];
        let sender = Fields { used: 0, first: 6, queues: 4, marks: marks.as_mut_ptr() };
        let at = std::ptr::from_ref(&sender) as usize;
        // SAFETY: the test's array.
        let on_queues = || unsafe { sender.marks.cast::<[u32; 4]>().read() };
        let mut second = Mark { pad: [0; 0x30], queue: NONE, next_first: 0, next_last: 0 };
        let mut first = Mark { pad: [0; 0x30], queue: NONE, next_first: std::ptr::from_mut(&mut second) as usize, next_last: 0 };
        let (a, b) = (std::ptr::from_mut(&mut first) as usize, std::ptr::from_mut(&mut second) as usize);
        // SAFETY: as above.
        unsafe {
            // Job 0 begins both on queue 8, job 1 ends them (b, then a).
            p[0].first.get().write(a);
            put_at(b + 0x40, a);
            pass_on(&FAKE, &p, at, 0, 8);
            assert_eq!(on_queues(), [0, 0, 2, 0]);
            assert_eq!([a, b].map(|m| get_at::<u8>(m + 0x30)), [8, 8]);
            assert!(DID.take().is_empty(), "held: not unused");
            p[1].last.get().write(b);
            pass_on(&FAKE, &p, at, 1, NONE);
            assert_eq!(on_queues(), [0; 4]);
            assert_eq!([a, b].map(|m| get_at::<u8>(m + 0x30)), [NONE; 2]);
            assert_eq!([a, b].map(|m| get_at::<[usize; 2]>(m + 0x38)), [[0; 2]; 2]);
            assert_eq!(DID.take(), ["unused 8"]);
            assert_eq!((p[0].first.get().read(), p[1].last.get().read()), (0, 0));
        }
    }

    #[test]
    fn a_job_that_only_draws_leaves_marks_too() {
        let b = fake(0, vec![]);
        let mut theirs = Mark { pad: [0; 0x30], queue: 7, next_first: 0, next_last: 0 };
        let theirs = std::ptr::from_mut(&mut theirs) as usize;
        // SAFETY (the whole test): places, a sender and marks of our own.
        unsafe {
            let sender = get_at::<usize>(b.sender_at) as *const Fields;
            let on_queues = || (*sender).marks.cast::<[u32; 4]>().read();
            (*sender).marks.add(1).write(1);
            // Job 1 is the last that waits for a mark queue 7 wrote; it is recorded before job 0.
            assert!(has_its_place(b, 1));
            b.places[1].last.get().write(theirs);
            b.nothing(1);
            assert_eq!((has_its_place(b, 1), on_queues()), (true, [0, 1, 0, 0]), "0 has the turn");
            b.nothing(0);
            // The turn went past both, and the mark is free for the next frame.
            assert_eq!((has_its_place(b, 0), has_its_place(b, 1), on_queues(), get_at::<u8>(theirs + 0x30)), (false, false, [0; 4], NONE));
        }
        assert!(frame_ends(b, 2));
        assert!(has_its_place(b, 0) && !frame_ends(b, 1));
    }

    #[test]
    fn a_context_is_lent_as_a_pair_and_comes_back() {
        let room = |words: usize| Box::leak(vec![0u64; words].into_boxed_slice()).as_ptr() as usize;
        let (first, second, seat) = (room(0x2500), room(0x2500), room(8));
        let b = fake(0, vec![second]);
        let t = b.table;
        // SAFETY (the whole test): memory of ours, as long as what is read and written there.
        unsafe {
            put_at(seat + t.drawn_with, first);
            put_at(first + t.mark, 0x3Eu32);
            let pair = || (get_at::<usize>(seat + t.at), get_at::<usize>(first + t.pair), get_at::<usize>(second + t.pair));
            b.take_back(seat);
            assert_eq!((b.free(), pair()), (1, (0, 0, 0)), "it had none");
            assert!(b.lend(seat));
            assert_eq!((b.free(), pair(), get_at::<u32>(second + t.mark)), (0, (second, second, first), 0x3E));
            assert!(!b.lend(room(8)), "there is no other");
            b.take_back(seat);
            assert_eq!((b.free(), pair()), (1, (0, 0, 0)));
        }
    }

    #[test]
    fn what_is_left_of_the_engines_contexts() {
        assert_eq!((5..=8).map(|threads| left(12, threads)).collect::<Vec<_>>(), [5, 5, 4, 3]);
        assert_eq!(left(5, 8), 0);
    }

    #[test]
    fn a_job_needs_one_for_what_it_uses_it_for() {
        let b = fake(0x1_4000_0000, vec![]);
        let t = b.table;
        assert!(t.drawing.is_sorted() && t.uses.is_sorted_by_key(|u| u.0));
        assert!(t.uses.iter().all(|u| u.1 != 0 && t.drawing.binary_search(&u.0).is_err()));
        let needs = |[prepared, recorded]: [u32; 2]| {
            // SAFETY: the test's own words, and records of ours.
            unsafe { put_at(b.kinds_at, [prepared, recorded]) };
            // The trees and the pre-pass, which draw; the lighting, the ray structures, the water; one that is not known.
            [0x4A_DB60, 0x135_3D40, 0x15B_4AA0, 0x93_CD10, 0x125_8AD0, 0x1234].map(|job| unsafe { b.needs([0usize, 0x1_4000_0000 + job].as_ptr() as usize) })
        };
        assert_eq!(needs([t.all_kinds; 2]), [false, false, true, true, true, true]);
        assert_eq!(needs([0x5C43; 2]), [false, false, false, true, true, true]);
        assert_eq!(needs([0; 2]), [false, false, false, false, false, true]);
        // What may in one of two frames only.
        assert_eq!((needs([0x40, 0x8]), needs([0x8, 0x40])), ([false, false, true, true, false, true], [false, false, true, true, false, true]));
    }

    #[test]
    fn p42_strips_1800_and_surgical_k4_keeps_consumers_on_graphics() {
        assert_eq!(effective_uses(P42_FN_RVA, 0x3B00, false), 0x2300);
        assert_eq!(effective_uses(P42_FN_RVA, 0x3B00, true), 0x2300);
        assert_eq!(effective_uses(P01_LIGHTING_FN_RVA, 0x820C, true), 0x8208);
        assert_eq!(effective_uses(P01_LIGHTING_FN_RVA, 0x820C, false), 0x820C);
        assert_eq!(effective_uses(P1B_FN_RVA, KIND_04, true), 0);
        assert_eq!(effective_uses(P1C_FN_RVA, KIND_04, true), 0);
        assert_eq!(effective_uses(0xC4_CE50, 0x205, true), 0x205);

        let b = fake(0x1_4000_0000, vec![]);
        let needs_at = |mask: u32, job: usize| {
            // SAFETY: test's own words and record buffer.
            unsafe {
                put_at(b.kinds_at, [mask, mask]);
                b.needs([0usize, 0x1_4000_0000 + job].as_ptr() as usize)
            }
        };
        // P42 (0xCE_F7E0) never steals a context under 0x1843 or 0x1847, but still gets one under 0x200 / all_kinds.
        assert!(!needs_at(0x1843, P42_FN_RVA));
        assert!(!needs_at(0x1847, P42_FN_RVA));
        assert!(needs_at(0x0200, P42_FN_RVA));
        assert!(needs_at(b.table.all_kinds, P42_FN_RVA));
        // Under surgical 0x1847: P52, P4E/P25, P3A, P53..59 need a context; P01 Lighting, P1B, P1C stay on graphics.
        assert!(needs_at(0x1847, 0xC4_CE50));
        assert!(needs_at(0x1847, 0x93_CD10));
        assert!(needs_at(0x1847, 0xC0_2530));
        assert!(needs_at(0x1847, 0x47_DF60));
        assert!(!needs_at(0x1847, P01_LIGHTING_FN_RVA));
        assert!(!needs_at(0x1847, P1B_FN_RVA));
        assert!(!needs_at(0x1847, P1C_FN_RVA));
    }

    #[test]
    fn surgical_k4_plan_promotes_default_and_respects_kill_switch_and_overrides() {
        const ALL: u32 = 0xDE4F;
        // Default unset env promotes 0x1843 -> 0x1847 when surgical K4 is enabled.
        let mut may = vec![0x1843];
        assert!(resolve_surgical_k4_plan(&mut may, false, true, ALL));
        assert_eq!(may, [0x1847]);

        // Explicit LARP_PC_BESIDE=1843 is never promoted.
        let mut may = vec![0x1843];
        assert!(!resolve_surgical_k4_plan(&mut may, true, true, ALL));
        assert_eq!(may, [0x1843]);

        // Explicit LARP_PC_BESIDE=1847 enables surgical K4.
        let mut may = vec![0x1847];
        assert!(resolve_surgical_k4_plan(&mut may, true, true, ALL));
        assert_eq!(may, [0x1847]);

        // Kill switch disables surgical K4 and strips KIND_04 safely.
        let mut may = vec![0x1847];
        assert!(!resolve_surgical_k4_plan(&mut may, true, false, ALL));
        assert_eq!(may, [0x1843]);
        assert!(!surgical_k4_enabled(Some("0")));
        assert!(!surgical_k4_enabled(Some(" off ")));
        assert!(surgical_k4_enabled(None));
        assert!(surgical_k4_enabled(Some("1")));

        // KIND_04 without KIND_40 has zero overlap window and is stripped.
        let mut may = vec![0x1807];
        assert!(!resolve_surgical_k4_plan(&mut may, true, true, ALL));
        assert_eq!(may, [0x1803]);
    }

    #[test]
    fn surgical_k4_predicates_and_retail_call_targets_match() {
        assert!(k4_frame_latch_value(0x1847, true, true, true));
        assert!(!k4_frame_latch_value(0x1847, true, true, false));
        assert!(!k4_frame_latch_value(0x1847, true, false, true));
        assert!(!k4_frame_latch_value(0x1847, false, true, true));
        assert!(!k4_frame_latch_value(0x1843, true, true, true));

        assert_eq!(k4_local_fallback_decision(true, true), (true, false));
        assert_eq!(k4_local_fallback_decision(true, false), (false, true));
        assert_eq!(k4_local_fallback_decision(false, true), (false, false));

        assert_eq!(consumer_d940_decision(1, 1, true, true, true), 1);
        assert_eq!(consumer_d940_decision(1, 1, true, true, false), 0);
        assert_eq!(consumer_d940_decision(1, 1, true, false, true), 0);
        assert_eq!(consumer_d940_decision(1, 0, true, true, true), 0);
        assert_eq!(consumer_d940_decision(1, 1, false, false, false), 1);

        let target5 = |rva: usize, bytes: &[u8]| -> usize {
            let rel = i32::from_le_bytes(bytes[1..5].try_into().unwrap());
            (rva + 5).wrapping_add_signed(rel as isize)
        };
        assert_eq!(KIND40_CALL_SITE.bytes[0], 0xE8);
        assert_eq!(target5(KIND40_CALL_SITE.rva, &KIND40_CALL_SITE.bytes), 0x01F9_1A00);
        assert_eq!(K4_PRED_JMP_SITE.old[0], 0xE9);
        assert_eq!(target5(K4_PRED_JMP_SITE.rva, K4_PRED_JMP_SITE.old), ASYNC_PRED_RVA);
        assert_eq!(KIND04_LATCH_CALL_SITE.old[0], 0xE8);
        assert_eq!(target5(KIND04_LATCH_CALL_SITE.rva, KIND04_LATCH_CALL_SITE.old), 0x006B_6DA0);
        let mov_disp = i32::from_le_bytes(KIND04_LATCH_MOV_SITE.old[2..6].try_into().unwrap());
        assert_eq!((KIND04_LATCH_MOV_SITE.rva + 6).wrapping_add_signed(mov_disp as isize), KIND04_MODE_BYTE_RVA);
        for site in &K4_X_READY_SITES {
            assert_eq!(site.bytes[0], 0xE8);
            assert_eq!(target5(site.rva, &site.bytes), X_READY_FN_RVA);
        }
        assert_eq!(K4_LOCAL_FB_SITE.bytes[0], 0xE8);
        assert_eq!(target5(K4_LOCAL_FB_SITE.rva, &K4_LOCAL_FB_SITE.bytes), 0x006B_6DA0);
        assert_eq!(K4_RAY_INPUTS_RELEASE_SITE.old[0], 0xE8);
        assert_eq!(target5(K4_RAY_INPUTS_RELEASE_SITE.rva, K4_RAY_INPUTS_RELEASE_SITE.old), 0x006B_6D90);
        assert_eq!(K4_RAY_RETURN_WAIT_SITE.bytes[0], 0xE8);
        assert_eq!(target5(K4_RAY_RETURN_WAIT_SITE.rva, &K4_RAY_RETURN_WAIT_SITE.bytes), LIST_WAIT_FN_RVA);
    }

    #[test]
    fn k4_ray_return_transitions_borrowed_depth_only_before_list_wait() {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RELEASE, MEM_RESERVE, PAGE_EXECUTE_READWRITE, VirtualAlloc, VirtualFree};

        const READ: u16 = 1;
        const WRITTEN: u16 = 5;
        const READ_WITH_DEPTH_TEST: u16 = 0x13;
        const DEPTH: usize = 0;
        const RAY_OUTPUT: usize = 1;
        const IMAGE_BYTES: usize = 0x04E4_0000;

        #[derive(Clone, Copy, Debug, PartialEq, Eq)]
        enum Event {
            Barrier { resource: usize, before: u16, after: u16 },
            Wait { fence: usize, graphics: usize },
        }

        #[derive(Default)]
        struct Title {
            tracked: [u16; 2],
            planes: [u16; 2],
            events: Vec<Event>,
        }

        thread_local! {
            static TITLE: RefCell<Title> = RefCell::default();
        }

        unsafe extern "system" fn barrier(_: *mut c_void, resource: *mut c_void, _: *const c_void, state: u16, _: u8) {
            let r = resource as usize;
            TITLE.with_borrow_mut(|t| {
                let before = t.tracked[r];
                if before == state {
                    return;
                }
                t.planes[r] = state;
                t.tracked[r] = state;
                t.events.push(Event::Barrier { resource: r, before, after: state });
            });
        }

        unsafe extern "system" fn assume_state(_: *mut c_void, resource: *mut c_void, _: *const c_void, state: u16, _: u8) {
            TITLE.with_borrow_mut(|t| t.tracked[resource as usize] = state);
        }

        unsafe extern "system" fn ray_inputs(_: *mut c_void, sink: *mut StateSink) {
            // SAFETY: test sink.
            let sink = unsafe { &*sink };
            for (res, st, borrowed) in [(RAY_OUTPUT, WRITTEN, 0u8), (DEPTH, READ, 1u8)] {
                // SAFETY: test callback.
                unsafe { (sink.entry)(sink.target, res as *mut c_void, std::ptr::null(), st, borrowed) };
            }
        }

        unsafe extern "system" fn returned(rays: *const *mut c_void, sink: *mut StateSink) {
            // SAFETY: test callbacks.
            unsafe {
                ray_inputs(*rays, sink);
                let sink = &*sink;
                for res in [RAY_OUTPUT, DEPTH] {
                    (sink.entry)(sink.target, res as *mut c_void, std::ptr::null(), READ, 0);
                }
            }
        }

        unsafe extern "system" fn transition(graphics: *mut c_void, rays: *const *mut c_void, list: StateListFn) {
            // SAFETY: test callback.
            unsafe { list(rays, &mut StateSink { target: graphics, entry: barrier }) };
        }

        unsafe extern "system" fn wait(fence: *mut c_void, graphics: *mut c_void, rays: *const *mut c_void, list: StateListFn) {
            TITLE.with_borrow_mut(|t| t.events.push(Event::Wait { fence: fence as usize, graphics: graphics as usize }));
            // SAFETY: test callback.
            unsafe { list(rays, &mut StateSink { target: graphics, entry: assume_state }) };
        }

        // SAFETY: reserved/committed test memory freed before return.
        let image = unsafe { VirtualAlloc(std::ptr::null(), IMAGE_BYTES, MEM_RESERVE, PAGE_EXECUTE_READWRITE) } as usize;
        assert_ne!(image, 0);
        for (rva, target) in [
            (RAY_INPUT_LIST_FN_RVA, ray_inputs as *const () as usize),
            (LIST_TRANSITION_FN_RVA, transition as *const () as usize),
            (LIST_WAIT_FN_RVA, wait as *const () as usize),
        ] {
            let mut jump = [0x48, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xE0];
            jump[2..10].copy_from_slice(&target.to_le_bytes());
            let at = (image + rva) as *mut u8;
            // SAFETY: committing small code stub inside reserved test region.
            unsafe {
                assert!(!VirtualAlloc(at.cast(), jump.len(), MEM_COMMIT, PAGE_EXECUTE_READWRITE).is_null());
                std::ptr::copy_nonoverlapping(jump.as_ptr(), at, jump.len());
            }
        }
        let prev_base = K4_BASE.swap(image, SeqCst);
        let prev_returns = K4_RAY_RETURNS.load(Relaxed);
        TITLE.set(Title { tracked: [READ_WITH_DEPTH_TEST, WRITTEN], planes: [READ_WITH_DEPTH_TEST, READ], events: Vec::new() });
        let rays = std::ptr::null_mut();
        // SAFETY: points to committed test stubs at `image`.
        unsafe { k4_ray_return(0x40 as *mut c_void, 0x80 as *mut c_void, &rays, returned) };
        let title = TITLE.take();
        K4_BASE.store(prev_base, Release);
        // SAFETY: frees `image` allocated above.
        assert_ne!(unsafe { VirtualFree(image as *mut _, 0, MEM_RELEASE) }, 0);

        assert_eq!(
            title.events,
            [
                Event::Barrier { resource: DEPTH, before: READ_WITH_DEPTH_TEST, after: READ },
                Event::Wait { fence: 0x40, graphics: 0x80 },
            ]
        );
        assert_eq!(title.tracked, [READ, READ]);
        assert_eq!(title.planes, [READ, READ]);
        assert_eq!(K4_RAY_RETURNS.load(Relaxed) - prev_returns, 1);
    }
}
