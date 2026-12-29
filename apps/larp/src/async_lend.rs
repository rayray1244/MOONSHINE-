// MOONSHINE v0.13.0, 2026-12-29. Normal-mode P42 (0xCE_F7E0) 0x3B00->0x2300 async context
// fix and surgical KIND_04 async rays (0x1847) companion to `subrender::beside`, adapted
// from Larp More Better v0.9.1 (8e9044a), GPL-3.0-or-later; see ATTRIBUTION.md and LICENSE.

//! P42 (`0xCE_F7E0`) `0x3B00 -> 0x2300` async context fix and surgical `KIND_04`
//! async rays (`0x1847`) for Normal mode (`apps/larp/src/subrender.rs::beside`).
//!
//! Why this companion module exists:
//! 1. **P42 (`0xCE_F7E0`) `0x3B00 -> 0x2300`**: In `larp_game::subrender::SUBRENDER.beside.uses`,
//!    P42 carries `0x3B00` (which includes `0x1800 = 0x0800 | 0x1000`), even though P42's
//!    `0x1800` tail calls return immediately unless phase == `0x3A` (`0xC0_2530`). Stripping
//!    `0x1800` (`0x3B00 -> 0x2300`) stops P42 from wasting one of the 3 scarce lent async
//!    compute contexts under `0x1843` and `0x1847` while preserving `0x2300` when `0x200`/`all`
//!    is active.
//! 2. **Surgical `KIND_04` async rays (`0x1847`)**: Lets chained async-ray producer `P52`
//!    (`0xC4_CE50`) overlap on async compute behind RTAS (`KIND_40`), while keeping consumer
//!    phases `P01` Lighting (`0x15B_4AA0`), `P1B` (`0x6B_6700`), and `P1C` (`0xD2_99F0`) on
//!    graphics (preserving 4-way Lighting Split!) via:
//!    - Single per-frame `K4_FRAME_ACTIVE` latch at `0x0325_EDD8` (`kind40_on && 0x04FD_8550(0)`),
//!      keeping `[0x09DD_8F30]`, `pred(4)` (`0x006B_6DA5`), and the 4 kind-4 `0x04FD_8550(0)`
//!      sites (`0x006B_6CF8`, `0x006B_6D56`, `0x00C4_CF8B`, `0x015B_4E0F`) in lockstep.
//!    - Loan-aware backstop at `0x0337_5DB3` (`call 0x006B_6DA0`) and guard helper for
//!      `0x0337_5E31` (`structures_beside`) so any thread without `TLS+0x1108` stays on graphics.
//!    - Retail `KIND_04` state-tracking fixes at `0x00C4_CFBA` (keep graphics ray-input release
//!      intact) and `0x0337_6049` (transition borrowed inputs such as depth on graphics before
//!      `LIST_WAIT_FN_RVA`, leaving compute-written ray outputs untouched).
//!
//! Zero RVA conflict with existing hooks in `apps/larp` (`subrender.rs`, `hooks.rs`, `mips.rs`):
//! `0x0337_5E31` stays hooked solely by `subrender::beside` and calls [`structures_beside_guard`].

use std::ffi::c_void;
use std::sync::atomic::{
    AtomicBool, AtomicU64, AtomicUsize,
    Ordering::{Acquire, Relaxed, Release},
};

use larp_game::mips::CallSite;
use larp_game::subrender::Site;

/// Async compute work kind bits.
pub(crate) const KIND_04: u32 = 0x0004;
pub(crate) const KIND_40: u32 = 0x0040;
pub(crate) const KIND_1800: u32 = 0x1800;
pub(crate) const GOOD_KINDS_BASE: u32 = 0x1843;
pub(crate) const GOOD_KINDS_SURGICAL_K4: u32 = GOOD_KINDS_BASE | KIND_04; // 0x1847

/// Lighting (`0x15B_4AA0`) async-compute kind bits: full (`0x820C`) vs surgical `KIND_04`
/// (`0x8208`, keeping 4-way Lighting Split active under `0x1847`).
pub(crate) const LIGHTING_KINDS_FULL: u32 = 0x820C;
pub(crate) const LIGHTING_KINDS_SURGICAL_K4: u32 = LIGHTING_KINDS_FULL & !KIND_04; // 0x8208

/// Phase function RVAs for P42 (`0xCE_F7E0`) and surgical `KIND_04` consumers.
pub(crate) const P42_FN_RVA: usize = 0xCE_F7E0;
#[allow(dead_code)]
pub(crate) const P42_FIXED_KINDS: u32 = 0x2300;
const P01_LIGHTING_FN_RVA: usize = 0x15B_4AA0;
const P1B_FN_RVA: usize = 0x6B_6700;
const P1C_FN_RVA: usize = 0xD2_99F0;

// Verified retail 1.0.2.1 RVAs and exact instruction bytes (zero overlap with `subrender.rs`).
const ASYNC_PRED_RVA: usize = 0x0522_DDA0;
const KIND40_CALL_SITE: CallSite = CallSite {
    rva: 0x0325_EDD8,
    bytes: [0xE8, 0x23, 0x2C, 0xD3, 0xFE], // call 0x01F9_1A00
};
const K4_PRED_JMP_SITE: Site = Site {
    rva: 0x006B_6DA5,
    old: &[0xE9, 0xF6, 0x6F, 0xB7, 0x04], // jmp 0x0522_DDA0
};
const KIND04_MODE_BYTE_RVA: usize = 0x09DD_8F30; // written by 0x0577_9E44 -> 0x0577_9E49
const KIND04_LATCH_CALL_SITE: Site = Site {
    rva: 0x0577_9E44,
    old: &[0xE8, 0x57, 0xCF, 0xF3, 0xFA], // call 0x006B_6DA0
};
const KIND04_LATCH_MOV_SITE: Site = Site {
    rva: 0x0577_9E49,
    old: &[0x88, 0x05, 0xE1, 0xF0, 0x65, 0x04], // mov [0x09DD_8F30], al
};
const X_READY_FN_RVA: usize = 0x04FD_8550;
/// 4 kind-4-only call sites to `0x04FD_8550(0)` (the remaining 42 callers stay untouched).
const K4_X_READY_SITES: [CallSite; 4] = [
    CallSite { rva: 0x006B_6CF8, bytes: [0xE8, 0x53, 0x18, 0x92, 0x04] },
    CallSite { rva: 0x006B_6D56, bytes: [0xE8, 0xF5, 0x17, 0x92, 0x04] },
    CallSite { rva: 0x00C4_CF8B, bytes: [0xE8, 0xC0, 0xB5, 0x38, 0x04] },
    CallSite { rva: 0x015B_4E0F, bytes: [0xE8, 0x3C, 0x37, 0xA2, 0x03] },
];
/// Loan-aware backstop inside `0x0337_5C50` (`call 0x006B_6DA0`).
const K4_LOCAL_FB_SITE: CallSite = CallSite {
    rva: 0x0337_5DB3,
    bytes: [0xE8, 0xE8, 0x0F, 0x34, 0xFD],
};
/// Preserves graphics ray-input release when `KIND_04` is lent (`call 0x006B_6D90` -> `xor eax, eax; nop3`).
const K4_RAY_INPUTS_RELEASE_SITE: Site = Site {
    rva: 0x00C4_CFBA,
    old: &[0xE8, 0xD1, 0x9D, 0xA6, 0xFF],
};
const K4_RAY_INPUTS_RELEASE_FALSE: [u8; 5] = [0x31, 0xC0, 0x0F, 0x1F, 0x00];
/// Graphics ray-return wait (`call 0x04E3_9D60`): transitions borrowed inputs before state handoff.
const K4_RAY_RETURN_WAIT_SITE: CallSite = CallSite {
    rva: 0x0337_6049,
    bytes: [0xE8, 0x12, 0x3D, 0xAC, 0x01],
};
const LIST_WAIT_FN_RVA: usize = 0x04E3_9D60;
const LIST_TRANSITION_FN_RVA: usize = 0x008C_F630;
const RAY_INPUT_LIST_FN_RVA: usize = 0x004E_69F0;

static BASE: AtomicUsize = AtomicUsize::new(0);
static KINDS_AT: AtomicUsize = AtomicUsize::new(0);
static SWITCH_AT: AtomicUsize = AtomicUsize::new(0);
static SECOND_OFF: AtomicUsize = AtomicUsize::new(0x1108);
static SURGICAL_K4_ACTIVE: AtomicBool = AtomicBool::new(false);
static K4_FRAME_ACTIVE: AtomicBool = AtomicBool::new(false);
static K4_LOCAL_FALLBACKS: AtomicU64 = AtomicU64::new(0);
static K4_RAY_RETURNS: AtomicU64 = AtomicU64::new(0);

fn goes_to(base: usize, call: &CallSite) -> usize {
    let to = i32::from_le_bytes([call.bytes[1], call.bytes[2], call.bytes[3], call.bytes[4]]);
    (base + call.rva + 5).wrapping_add_signed(to as isize)
}

unsafe fn get_at<T: Copy>(at: usize) -> T {
    // SAFETY: caller guarantees readable address.
    unsafe { (at as *const T).read_volatile() }
}

unsafe fn put_at<T>(at: usize, value: T) {
    // SAFETY: caller guarantees writable address.
    unsafe { (at as *mut T).write_volatile(value) }
}

fn thread_block() -> usize {
    let array: usize;
    // SAFETY: reads the calling thread's TLS array pointer from `gs:[0x58]`.
    unsafe {
        std::arch::asm!(
            "mov {}, gs:[0x58]",
            out(reg) array,
            options(nostack, readonly, preserves_flags)
        )
    };
    match larp_loader::title_tls_index() {
        // SAFETY: valid TLS module slot in the thread's TLS array.
        Some(slot) if array != 0 => unsafe { ((array + slot as usize * 8) as *const usize).read() },
        _ => 0,
    }
}

/// Kill switch parser for `LARP_BESIDE_SURGICAL_K4` (default ON unless `0|off|false|no`).
pub(crate) fn parse_surgical_k4(raw: Option<&str>) -> bool {
    !raw.map(str::trim)
        .is_some_and(|v| matches!(v.to_ascii_lowercase().as_str(), "0" | "off" | "false" | "no"))
}

/// Whether surgical `KIND_04` async rays (`0x1847`) are enabled by environment.
pub(crate) fn surgical_k4_enabled() -> bool {
    let env_val = std::env::var("LARP_BESIDE_SURGICAL_K4")
        .ok()
        .or_else(|| std::env::var("LARP_PC_BESIDE_SURGICAL_K4").ok());
    parse_surgical_k4(env_val.as_deref())
}

/// Promotes the unset default `[0x1843]` to `[0x1847]` when surgical `KIND_04` is enabled,
/// strips `KIND_04` when `KIND_40` is absent (zero overlap window) or kill-switched off,
/// and returns whether surgical `KIND_04` hooks should be installed.
pub(crate) fn resolve_surgical_k4_plan(
    may: &mut [u32],
    explicit_env: bool,
    surgical_enabled: bool,
    all_kinds: u32,
) -> bool {
    if !explicit_env
        && surgical_enabled
        && may == [GOOD_KINDS_BASE]
        && (all_kinds & GOOD_KINDS_SURGICAL_K4) == GOOD_KINDS_SURGICAL_K4
    {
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

/// Effective async-compute kind bits for which `job_rva` requires a lent second context:
/// - **P42 (`0xCE_F7E0`)**: strips `0x1800` (`0x3B00 -> 0x2300`) because its `0x1800`
///   tail calls are no-ops unless phase == `0x3A` (`0xC0_2530`).
/// - **Surgical `KIND_04` consumers** (`P01` Lighting `0x15B_4AA0`, `P1B` `0x6B_6700`,
///   `P1C` `0xD2_99F0`): strips `KIND_04` (`0x4`) when `surgical_k4` is active so only
///   `P52` (`0xC4_CE50`) borrows a context for `KIND_04`.
#[inline]
pub(crate) fn effective_uses(job_rva: usize, table_kinds: u32, surgical_k4: bool) -> u32 {
    let mut eff = if job_rva == P42_FN_RVA {
        table_kinds & !KIND_1800
    } else {
        table_kinds
    };
    if surgical_k4 && matches!(job_rva, P01_LIGHTING_FN_RVA | P1B_FN_RVA | P1C_FN_RVA) {
        eff &= !KIND_04;
    }
    eff
}

/// Effective Lighting (`0x15B_4AA0`) second-context kind mask for `lighting_uses_second_context()`.
/// Strips `KIND_04` (`0x820C -> 0x8208`) when surgical `KIND_04` is active so 4-way Lighting Split
/// remains enabled under `0x1847`.
#[inline]
pub(crate) const fn effective_lighting_kinds(surgical_k4: bool) -> u32 {
    if surgical_k4 {
        LIGHTING_KINDS_SURGICAL_K4
    } else {
        LIGHTING_KINDS_FULL
    }
}

/// Computes the per-frame `KIND_04` latch sampled once per frame at `0x0325_EDD8`.
#[inline]
pub(crate) fn k4_frame_latch_value(
    prepared_kinds: u32,
    switch_on: bool,
    kind40_on: bool,
    x_ready: bool,
) -> bool {
    switch_on
        && kind40_on
        && x_ready
        && (prepared_kinds & (KIND_04 | KIND_40)) == (KIND_04 | KIND_40)
}

/// Pure predicate for `0x0337_5DB3` (`k4_local_fallback`).
/// Returns `(allow_async_ctx, count_local_fallback)`.
#[inline]
pub(crate) fn k4_local_fallback_decision(pred4: bool, has_second: bool) -> (bool, bool) {
    if !pred4 {
        return (false, false);
    }
    if has_second {
        (true, false)
    } else {
        (false, true)
    }
}

/// Pure guard predicate for `subrender::beside::structures_beside` (`0x0337_5E31`).
#[inline]
pub(crate) fn consumer_d940_decision(
    structures: u8,
    rays: u8,
    surgical_k4: bool,
    k4_frame_active: bool,
    has_second: bool,
) -> u8 {
    if structures == 0 || rays == 0 {
        return 0;
    }
    if surgical_k4 && (!k4_frame_active || !has_second) {
        return 0;
    }
    1
}

/// Guard called from `subrender::beside::structures_beside` (`0x0337_5E31`):
/// keeps unloaned consumer phases (`P01`, `P1B`, `P1C`) on the graphics `D938` wait arm
/// when surgical `KIND_04` is active.
#[inline]
pub(crate) fn structures_beside_guard(
    structures: u8,
    rays: u8,
    tls_block: usize,
    second_off: usize,
) -> u8 {
    let surgical_k4 = SURGICAL_K4_ACTIVE.load(Acquire);
    let has_second = if surgical_k4 {
        // SAFETY: `tls_block` is the calling thread's own title TLS block when non-zero.
        tls_block != 0 && unsafe { get_at::<usize>(tls_block + second_off) != 0 }
    } else {
        true
    };
    consumer_d940_decision(
        structures,
        rays,
        surgical_k4,
        K4_FRAME_ACTIVE.load(Acquire),
        has_second,
    )
}

#[inline]
pub(crate) fn is_surgical_k4_active() -> bool {
    SURGICAL_K4_ACTIVE.load(Acquire)
}

#[inline]
#[allow(dead_code)]
pub(crate) fn k4_frame_active() -> bool {
    K4_FRAME_ACTIVE.load(Acquire)
}

/// Returns `(local_fallbacks, ray_returns)` telemetry counters.
#[inline]
#[allow(dead_code)]
pub(crate) fn telemetry() -> (u64, u64) {
    (
        K4_LOCAL_FALLBACKS.load(Relaxed),
        K4_RAY_RETURNS.load(Relaxed),
    )
}

/// Clears `KIND_04` latches if `subrender::beside::make` fails to allocate a context and
/// turns off the engine's async-compute switch.
pub(crate) fn on_context_create_failed() {
    K4_FRAME_ACTIVE.store(false, Release);
    if SURGICAL_K4_ACTIVE.load(Acquire) {
        let base = BASE.load(Acquire);
        if base != 0 {
            // SAFETY: verified retail kind-4 mode byte `[0x09DD_8F30]`.
            unsafe { put_at(base + KIND04_MODE_BYTE_RVA, 0u8) };
        }
    }
}

#[inline]
fn switch_on() -> bool {
    let sw = SWITCH_AT.load(Acquire);
    // SAFETY: engine's async-compute enabled byte.
    sw != 0 && unsafe { get_at::<u8>(sw) & 1 != 0 }
}

#[inline]
fn kinds_in_use() -> u32 {
    let at = KINDS_AT.load(Acquire);
    if at == 0 {
        return 0;
    }
    // SAFETY: engine's prepared-frame and recorded-frame async-compute kind words.
    unsafe { get_at::<u32>(at) | get_at::<u32>(at + 4) }
}

extern "system" fn k40_frame_latch() -> u8 {
    let base = BASE.load(Acquire);
    if base == 0 {
        return 0;
    }
    // SAFETY: verified retail zero-arg kind-0x40 predicate `0x01F9_1A00`.
    let kind40_on = unsafe {
        std::mem::transmute::<usize, extern "system" fn() -> u8>(goes_to(base, &KIND40_CALL_SITE))
    }();
    if SURGICAL_K4_ACTIVE.load(Acquire) {
        let kinds_at = KINDS_AT.load(Acquire);
        // SAFETY: engine's prepared-frame kinds word.
        let prepared = if kinds_at != 0 { unsafe { get_at::<u32>(kinds_at) } } else { 0 };
        let k4_frame = if kind40_on != 0
            && switch_on()
            && (prepared & (KIND_04 | KIND_40)) == (KIND_04 | KIND_40)
        {
            // SAFETY: verified retail read-only readiness query `0x04FD_8550(0)`.
            let x_ready = unsafe {
                std::mem::transmute::<usize, extern "system" fn(u32) -> u8>(base + X_READY_FN_RVA)
            }(0) != 0;
            k4_frame_latch_value(prepared, true, true, x_ready)
        } else {
            false
        };
        K4_FRAME_ACTIVE.store(k4_frame, Release);
        // SAFETY: verified retail kind-4 mode byte `[0x09DD_8F30]`.
        unsafe { put_at(base + KIND04_MODE_BYTE_RVA, u8::from(k4_frame)) };
    }
    kind40_on
}

extern "system" fn k4_pred(req_mask: u32) -> u8 {
    if !K4_FRAME_ACTIVE.load(Acquire) {
        return 0;
    }
    let base = BASE.load(Acquire);
    if base == 0 {
        return 0;
    }
    // SAFETY: retail `0x0522_DDA0(req_mask)` is left unpatched.
    let pred: extern "system" fn(u32) -> u8 = unsafe { std::mem::transmute(base + ASYNC_PRED_RVA) };
    pred(req_mask)
}

extern "system" fn k4_x_ready(arg: u32) -> u8 {
    let base = BASE.load(Acquire);
    if base == 0 {
        return 0;
    }
    if SURGICAL_K4_ACTIVE.load(Acquire) && switch_on() && (kinds_in_use() & KIND_04) != 0 {
        return u8::from(K4_FRAME_ACTIVE.load(Acquire));
    }
    // SAFETY: verified retail read-only readiness query `0x04FD_8550`.
    let ready: extern "system" fn(u32) -> u8 = unsafe { std::mem::transmute(base + X_READY_FN_RVA) };
    ready(arg)
}

extern "system" fn k4_local_fallback() -> u8 {
    let pred4 = k4_pred(KIND_04) != 0;
    let has_second = if pred4 {
        let block = thread_block();
        let off = SECOND_OFF.load(Acquire);
        // SAFETY: calling thread's own title TLS block when non-zero.
        block != 0 && unsafe { get_at::<usize>(block + off) != 0 }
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

unsafe extern "system" fn transition_borrowed_ray_inputs(
    rays: *const *mut c_void,
    sink: *mut StateSink,
) {
    let base = BASE.load(Acquire);
    // SAFETY: verified retail ray-input walker `0x004E_69F0`.
    let ray_inputs: unsafe extern "system" fn(*mut c_void, *mut StateSink) =
        unsafe { std::mem::transmute(base + RAY_INPUT_LIST_FN_RVA) };
    let mut borrowed_only = StateSink {
        target: sink.cast(),
        entry: forward_borrowed_input,
    };
    // SAFETY: `*rays` is the engine's ray-pass input object from `0x0337_6049`.
    unsafe { ray_inputs(*rays, &mut borrowed_only) };
}

unsafe extern "system" fn k4_ray_return(
    fence: *mut c_void,
    graphics: *mut c_void,
    rays: *const *mut c_void,
    returned: StateListFn,
) {
    let base = BASE.load(Acquire);
    // SAFETY: verified retail list transition (`0x008C_F630`) and wait (`0x04E3_9D60`) helpers.
    let transition: unsafe extern "system" fn(*mut c_void, *const *mut c_void, StateListFn) =
        unsafe { std::mem::transmute(base + LIST_TRANSITION_FN_RVA) };
    let wait: unsafe extern "system" fn(*mut c_void, *mut c_void, *const *mut c_void, StateListFn) =
        unsafe { std::mem::transmute(base + LIST_WAIT_FN_RVA) };
    // SAFETY: engine arguments from `0x0337_6049`.
    unsafe {
        transition(graphics, rays, transition_borrowed_ray_inputs);
        wait(fence, graphics, rays, returned);
    }
    K4_RAY_RETURNS.fetch_add(1, Relaxed);
}

/// Pre-verifies all 10 retail 1.0.2.1 byte signatures for surgical `KIND_04` before patching.
///
/// # Safety
/// Mapped retail `1.0.2.1` image at `base` with no title thread running yet.
pub(crate) unsafe fn verify_surgical_k4_sites(base: usize) -> Result<(), String> {
    let check = |name: &str, rva: usize, expected: &[u8]| -> Result<(), String> {
        // SAFETY: mapped image code at `base + rva`, by caller contract.
        let actual = unsafe { std::slice::from_raw_parts((base + rva) as *const u8, expected.len()) };
        if actual == expected {
            Ok(())
        } else {
            Err(format!("async_lend: surgical KIND_04 {name} at +{rva:#x} bytes mismatch"))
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
    check(
        "k4_ray_inputs_release",
        K4_RAY_INPUTS_RELEASE_SITE.rva,
        K4_RAY_INPUTS_RELEASE_SITE.old,
    )?;
    check(
        "k4_ray_return_wait",
        K4_RAY_RETURN_WAIT_SITE.rva,
        &K4_RAY_RETURN_WAIT_SITE.bytes,
    )?;
    Ok(())
}

/// Verifies and installs all surgical `KIND_04` async rays (`0x1847`) patches for Normal mode.
/// Must be called from `subrender::beside::install` before any title thread starts.
///
/// # Safety
/// Mapped retail `1.0.2.1` image at `base` with no title thread running yet.
pub(crate) unsafe fn install_surgical_k4(
    base: usize,
    kinds_at: usize,
    switch_at: usize,
    second_off: usize,
) -> Result<(), String> {
    // SAFETY: mapped image at `base`.
    unsafe { verify_surgical_k4_sites(base) }?;

    BASE.store(base, Release);
    KINDS_AT.store(kinds_at, Release);
    SWITCH_AT.store(switch_at, Release);
    SECOND_OFF.store(second_off, Release);
    K4_FRAME_ACTIVE.store(false, Release);

    // SAFETY: all sites pre-verified by `verify_surgical_k4_sites`; no title thread runs yet.
    unsafe {
        larp_loader::call_site(
            base + KIND40_CALL_SITE.rva,
            &KIND40_CALL_SITE.bytes,
            k40_frame_latch as *const () as usize,
        )
        .map_err(|e| format!("at +{:#x}: {e}", KIND40_CALL_SITE.rva))?;
        larp_loader::replace(
            base + K4_PRED_JMP_SITE.rva,
            K4_PRED_JMP_SITE.old,
            k4_pred as *const () as usize,
        )
        .map_err(|e| format!("at +{:#x}: {e}", K4_PRED_JMP_SITE.rva))?;
        for site in &K4_X_READY_SITES {
            larp_loader::call_site(
                base + site.rva,
                &site.bytes,
                k4_x_ready as *const () as usize,
            )
            .map_err(|e| format!("at +{:#x}: {e}", site.rva))?;
        }
        larp_loader::call_site(
            base + K4_LOCAL_FB_SITE.rva,
            &K4_LOCAL_FB_SITE.bytes,
            k4_local_fallback as *const () as usize,
        )
        .map_err(|e| format!("at +{:#x}: {e}", K4_LOCAL_FB_SITE.rva))?;
        larp_loader::patch(
            base + K4_RAY_INPUTS_RELEASE_SITE.rva,
            K4_RAY_INPUTS_RELEASE_SITE.old,
            &K4_RAY_INPUTS_RELEASE_FALSE,
        )
        .map_err(|e| format!("at +{:#x}: {e}", K4_RAY_INPUTS_RELEASE_SITE.rva))?;
        larp_loader::call_site(
            base + K4_RAY_RETURN_WAIT_SITE.rva,
            &K4_RAY_RETURN_WAIT_SITE.bytes,
            k4_ray_return as *const () as usize,
        )
        .map_err(|e| format!("at +{:#x}: {e}", K4_RAY_RETURN_WAIT_SITE.rva))?;
    }

    SURGICAL_K4_ACTIVE.store(true, Release);
    tracing::info!(
        "async_lend: surgical KIND_04 async rays installed (P52 producer, P01/P1B/P1C graphics, P42 0xCE_F7E0 -> 0x2300)"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    #[test]
    fn p42_fix_strips_1800_and_preserves_other_bits() {
        assert_eq!(effective_uses(P42_FN_RVA, 0x3B00, false), P42_FIXED_KINDS);
        assert_eq!(effective_uses(P42_FN_RVA, 0x3B00, true), P42_FIXED_KINDS);
        assert_eq!(effective_uses(P42_FN_RVA, 0x3B00, false) & GOOD_KINDS_BASE, 0);
        assert_eq!(effective_uses(P42_FN_RVA, 0x3B00, true) & GOOD_KINDS_SURGICAL_K4, 0);
        assert_ne!(effective_uses(P42_FN_RVA, 0x3B00, true) & 0xDE4F, 0);
    }

    #[test]
    fn surgical_k4_keeps_consumers_on_graphics_and_preserves_lighting_split() {
        assert_eq!(effective_lighting_kinds(true), 0x8208);
        assert_eq!(effective_lighting_kinds(false), 0x820C);
        assert_eq!(effective_lighting_kinds(true) & GOOD_KINDS_SURGICAL_K4, 0);
        assert_ne!(effective_lighting_kinds(true) & 0xDE4F, 0);

        assert_eq!(effective_uses(P01_LIGHTING_FN_RVA, 0x820C, true), 0x8208);
        assert_eq!(effective_uses(P1B_FN_RVA, KIND_04, true), 0);
        assert_eq!(effective_uses(P1C_FN_RVA, KIND_04, true), 0);
        assert_eq!(effective_uses(0xC4_CE50, 0x205, true), 0x205);
    }

    #[test]
    fn plan_resolution_promotes_default_and_honors_kill_switch_and_overrides() {
        const ALL: u32 = 0xDE4F;
        let mut may = vec![0x1843];
        assert!(resolve_surgical_k4_plan(&mut may, false, true, ALL));
        assert_eq!(may, [0x1847]);

        let mut may = vec![0x1843];
        assert!(!resolve_surgical_k4_plan(&mut may, true, true, ALL));
        assert_eq!(may, [0x1843]);

        let mut may = vec![0x1847];
        assert!(!resolve_surgical_k4_plan(&mut may, true, false, ALL));
        assert_eq!(may, [0x1843]);

        let mut may = vec![0x1807];
        assert!(!resolve_surgical_k4_plan(&mut may, true, true, ALL));
        assert_eq!(may, [0x1803]);

        for off in ["0", "off", "OFF", "false", "no"] {
            assert!(!parse_surgical_k4(Some(off)), "{off}");
        }
        assert!(parse_surgical_k4(None));
        assert!(parse_surgical_k4(Some("1")));
    }

    #[test]
    fn predicates_and_retail_targets_verify_mathematically() {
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
        let disp = i32::from_le_bytes(KIND04_LATCH_MOV_SITE.old[2..6].try_into().unwrap());
        assert_eq!((KIND04_LATCH_MOV_SITE.rva + 6).wrapping_add_signed(disp as isize), KIND04_MODE_BYTE_RVA);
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
    fn borrowed_input_filter_forwards_only_borrowed_resources() {
        thread_local! {
            static SEEN: RefCell<Vec<(usize, u16, u8)>> = const { RefCell::new(Vec::new()) };
        }
        unsafe extern "system" fn record(
            _: *mut c_void,
            resource: *mut c_void,
            _: *const c_void,
            state: u16,
            borrowed: u8,
        ) {
            SEEN.with_borrow_mut(|v| v.push((resource as usize, state, borrowed)));
        }

        let mut inner = StateSink {
            target: std::ptr::null_mut(),
            entry: record,
        };
        let sink_ptr = (&raw mut inner).cast::<c_void>();
        // SAFETY: `sink_ptr` points to our valid stack `StateSink`.
        unsafe {
            forward_borrowed_input(sink_ptr, 1 as *mut c_void, std::ptr::null(), 5, 0);
            forward_borrowed_input(sink_ptr, 2 as *mut c_void, std::ptr::null(), 1, 1);
            forward_borrowed_input(sink_ptr, 3 as *mut c_void, std::ptr::null(), 2, 3);
            forward_borrowed_input(sink_ptr, 4 as *mut c_void, std::ptr::null(), 4, 2);
        }
        assert_eq!(SEEN.take(), [(2, 1, 1), (3, 2, 3)]);
    }
}
