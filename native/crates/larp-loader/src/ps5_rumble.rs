//! The motor levels as the PS5 build makes them.
//!
//! Ported from Chris346logo/dualsense-ps5-parity 1.3 (GPL-3.0-or-later) and
//! `crates/larp-hle/src/modules/gameinput/ps5_rumble.rs`.
//!
//! Both builds compute the title's rumble the same way up to three small
//! functions, which split a strength between the two motors for the pad of
//! their platform. Each is replaced at its entry by one that splits as the
//! PS5 build does while a PlayStation pad is open and active, and as the Xbox
//! build does otherwise:
//!
//! - the curve `0x1443a2ba0` (two callers: the single-strength rumble emitter
//!   `0x1441c5e30`, and the scripts' pad shake `0x142233d50`, whose strength
//!   is the script's `0..256 / 256`). Strength `v`, clamped to `0..1`:
//!   - PS5: below 0.1 only the light motor, at `5.8333 v + 0.41667`; from 0.1
//!     the heavy motor at `0.925 v + 0.075`, and from 0.9 the light one at full
//!     as well;
//!   - Xbox: the light motor at `0.996 v + 0.004`; from 0.5 the heavy one at
//!     `0.8 v + 0.2`; above 0.9 the light one at the function's 250;
//! - the pad-shake helper `0x14112d920` (28 callers: vehicles, weapons,
//!   impacts), duration, intensity and delay, levels of 256:
//!   - PS5: both motors at `254 v + 1`;
//!   - Xbox: below 0.2 the light motor only, at `249 v + 1`; from 0.2 the
//!     heavy one at `160 v + 40`; above 0.9 the light one at 250;
//! - its copy `0x142234860`, with no delay, whose only caller (`0x140538ba0`)
//!   plays the Xbox build's rumble tracks: envelopes some sounds carry for its
//!   motors (engine, driving, burnout). The PS5 build reads none of them for
//!   its motors (its pad plays the sounds' haptics instead), so they are
//!   dropped while DualSense haptics play; a pad without haptics keeps the
//!   tracks.
//!
//! The title's Vibration & Haptics Strength `s` is a factor of the pad shakes,
//! `(s / 10)^2` (set by its settings listener at `0x145c90750`, stored at
//! `0x146848190`). It is read here as the replaced functions read it, with a
//! fallback factor supplied by the input layer if the listener is not found.

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};

const CURVE: usize = 0x43a_2ba0;
/// `vmovss xmm0, [rip+..]; vxorps xmm2, xmm2, xmm2; vminss xmm0, xmm0, xmm1`.
const CURVE_ENTRY: [u8; 16] = [
    0xc5, 0xfa, 0x10, 0x05, 0x30, 0x43, 0xc2, 0x01, 0xc5, 0xe8, 0x57, 0xd2, 0xc5, 0xfa, 0x5d, 0xc1,
];
const SHAKE: usize = 0x112_d920;
/// `sub rsp, 0x38; vmulss xmm0, xmm1, [rip+..]`.
const SHAKE_ENTRY: [u8; 12] = [0x48, 0x83, 0xec, 0x38, 0xc5, 0xf2, 0x59, 0x05, 0x64, 0xa8, 0x71, 0x05];
const TRACKS: usize = 0x223_4860;
const TRACKS_ENTRY: [u8; 12] = [0x48, 0x83, 0xec, 0x38, 0xc5, 0xf2, 0x59, 0x05, 0x24, 0x39, 0x61, 0x04];
/// The two-motor submit and the pad-shake manager the helpers hand it.
const SUBMIT: usize = 0x112_d9d0;
const MANAGER: usize = 0xab7_78d0;
/// The strength's factor (f32), and the listener's read of the strength
/// (`mov r8d, [rdi+230h]; test r8d, r8d; mov [r14+3888h], r8d;
/// setne [r14+388Ch]`), by which it is known to be there.
const FACTOR: usize = 0x684_8190;
const LISTENER: usize = 0x5c9_0861;
const LISTENER_CODE: [u8; 25] = [
    0x44, 0x8b, 0x87, 0x30, 0x02, 0x00, 0x00, 0x45, 0x85, 0xc0, 0x45, 0x89, 0x86, 0x88, 0x38, 0x00,
    0x00, 0x41, 0x0f, 0x95, 0x86, 0x8c, 0x38, 0x00, 0x00,
];

static BASE: AtomicUsize = AtomicUsize::new(0);
/// Whether the PS5's levels are enabled (a PlayStation pad is open).
static ACTIVE: AtomicBool = AtomicBool::new(false);
/// Whether a non-PlayStation pad is currently the active pad in hand.
static OTHER_PAD: AtomicBool = AtomicBool::new(false);
/// Whether DualSense audio haptics are actively playing (so Xbox rumble tracks
/// are dropped on PS5 pads).
static HAPTICS_PLAYING: AtomicBool = AtomicBool::new(false);
/// Whether the title's live strength factor was verified at [`FACTOR`].
static KNOWN: AtomicBool = AtomicBool::new(false);
/// Fallback title vibration factor `(s / 10)^2` if [`FACTOR`] is not verified.
static FALLBACK_FACTOR: AtomicU32 = AtomicU32::new(1.0_f32.to_bits());

/// Enables or disables the PS5 rumble curve at runtime (e.g. when a
/// PlayStation pad connects or disconnects after startup).
pub fn set_active(on: bool) {
    ACTIVE.store(on, Ordering::Relaxed);
}

/// Reports whether a non-PlayStation pad is currently the pad in hand so it
/// keeps the Xbox rumble curves and tracks.
pub fn set_other_pad_in_use(on: bool) {
    OTHER_PAD.store(on, Ordering::Relaxed);
}

/// Reports whether DualSense audio haptics are actively playing so Xbox rumble
/// tracks (`0x223_4860`) are dropped instead of doubling motor vibration.
pub fn set_haptics_playing(on: bool) {
    HAPTICS_PLAYING.store(on, Ordering::Relaxed);
}

/// Updates the fallback title vibration strength factor `(strength / 10)^2`
/// used only if [`FACTOR`] was not verified at install time.
pub fn set_title_factor(factor: f32) {
    let clamped = if factor.is_finite() { factor.clamp(0.0, 1.0) } else { 1.0 };
    FALLBACK_FACTOR.store(clamped.to_bits(), Ordering::Relaxed);
}

/// The PS5's levels: a PlayStation pad is open, and no other pad is the one in
/// use (that one gets the Xbox build's levels and rumble tracks).
fn active() -> bool {
    ACTIVE.load(Ordering::Relaxed) && !OTHER_PAD.load(Ordering::Relaxed)
}

/// The title's factor of its pad shakes now.
fn factor() -> f32 {
    if !KNOWN.load(Ordering::Acquire) {
        return f32::from_bits(FALLBACK_FACTOR.load(Ordering::Relaxed));
    }
    // SAFETY: a plain aligned f32 in the mapped title image; the title writes
    // it atomically as a 32-bit word.
    f32::from_bits(
        unsafe { &*((BASE.load(Ordering::Acquire) + FACTOR) as *const AtomicU32) }
            .load(Ordering::Relaxed),
    )
}

/// The PS5's split of strength `x`: `(heavy, light)`. Levels above 1 are full.
pub(crate) fn ps5_split(x: f32) -> (f32, f32) {
    let v = if x.is_nan() || x < 0.0 {
        0.0
    } else {
        x.min(1.0)
    };
    if v == 0.0 {
        (0.0, 0.0)
    } else if v < 0.1 {
        (0.0, v * 5.833_333_5 + 0.416_666_7)
    } else if v < 0.9 {
        (v * 0.925 + 0.075, 0.0)
    } else {
        (v * 0.925 + 0.075, 1.0)
    }
}

/// The Xbox build's split, matching `0x1443a2ba0`: `(heavy, light)`. Above 0.9
/// the light level is its own 250 (full once clamped).
pub(crate) fn xbox_split(x: f32) -> (f32, f32) {
    let v = if x.is_nan() || x < 0.0 {
        0.0
    } else {
        x.min(1.0)
    };
    if v == 0.0 {
        (0.0, 0.0)
    } else if v < 0.5 {
        (0.0, v.mul_add(0.996, 0.004))
    } else if v > 0.9 {
        (v.mul_add(0.8, 0.2), 250.0)
    } else {
        (v.mul_add(0.8, 0.2), v.mul_add(0.996, 0.004))
    }
}

/// In place of `0x1443a2ba0`: two-motor object in `rcx`, strength in `xmm1`;
/// light level at `+0x10`, heavy at `+0x14`.
extern "system" fn curve(object: *mut u8, strength: f32) {
    if object.is_null() {
        return;
    }
    let (heavy, light) = if active() {
        ps5_split(strength)
    } else {
        xbox_split(strength)
    };
    // SAFETY: the title's two-motor object.
    unsafe {
        std::ptr::write_unaligned(object.add(0x10).cast::<f32>(), light);
        std::ptr::write_unaligned(object.add(0x14).cast::<f32>(), heavy);
    }
}

/// The PS5's pad-shake levels for intensity `v`: `(heavy, light)` of 256,
/// `min(v, 1) * 254 + 1` (a negative or NaN intensity as 0 -> 1).
pub(crate) fn ps5_shake(v: f32) -> (i32, i32) {
    let level = if v.is_nan() || v < 0.0 {
        1
    } else {
        v.min(1.0).mul_add(254.0, 1.0) as i32
    };
    (level, level)
}

/// The Xbox build's pad-shake levels, matching `0x14112d920`.
pub(crate) fn xbox_shake(v: f32) -> (i32, i32) {
    let v = if v.is_nan() || v < 0.0 {
        0.0
    } else {
        v.min(1.0)
    };
    if v == 0.0 {
        return (0, 0);
    }
    let light = v.mul_add(249.0, 1.0) as i32;
    if v < 0.2 {
        (0, light)
    } else if v > 0.9 {
        (v.mul_add(160.0, 40.0) as i32, 250)
    } else {
        (v.mul_add(160.0, 40.0) as i32, light)
    }
}

/// The title's two-motor submit (`0x14112d9d0`): manager; heavy motor's
/// duration and level; light motor's; delay.
fn submit(duration: i32, (heavy, light): (i32, i32), delay: i32) -> usize {
    let base = BASE.load(Ordering::Acquire);
    // SAFETY: the title's function, called as the helpers call it.
    let submit: extern "system" fn(usize, i32, i32, i32, i32, i32) -> usize =
        unsafe { std::mem::transmute(base + SUBMIT) };
    submit(base + MANAGER, duration, heavy, duration, light, delay)
}

/// In place of the 28-caller pad-shake helper (`0x14112d920`): duration (ms),
/// intensity, delay.
extern "system" fn shake(duration: i32, intensity: f32, delay: i32) -> usize {
    let intensity = intensity * factor();
    let levels = if active() {
        ps5_shake(intensity)
    } else {
        xbox_shake(intensity)
    };
    submit(duration, levels, delay)
}

/// In place of the Xbox rumble-tracks helper (`0x142234860`). Dropped while
/// DualSense audio haptics play so engine/burnout audio haptics are not
/// doubled by Xbox motor envelopes.
extern "system" fn tracks(duration: i32, intensity: f32) -> usize {
    if active() && HAPTICS_PLAYING.load(Ordering::Relaxed) {
        return 0;
    }
    submit(duration, xbox_shake(intensity * factor()), 0)
}

/// Places all three PS5 rumble hooks (`0x43a_2ba0`, `0x112_d920`, `0x223_4860`)
/// and verifies the title's live vibration strength factor (`0x684_8190`).
///
/// # Safety
/// The image of `size` bytes at `base` stays mapped and nothing of it runs yet.
#[cfg(windows)]
pub unsafe fn install(base: usize, size: usize, active: bool) {
    BASE.store(base, Ordering::Release);
    ACTIVE.store(active, Ordering::Relaxed);
    let functions = [
        (CURVE, &CURVE_ENTRY[..], curve as *const () as usize),
        (SHAKE, &SHAKE_ENTRY[..], shake as *const () as usize),
        (TRACKS, &TRACKS_ENTRY[..], tracks as *const () as usize),
    ];
    if functions.iter().any(|(rva, entry, _)| rva + entry.len() > size) {
        tracing::warn!("PS5 rumble: not installed, the image is too small");
        return;
    }
    // All or none: verify every entry before writing any.
    // SAFETY: mapped code inside `size` (checked above).
    if let Some(&(rva, ..)) = functions.iter().find(|&&(rva, entry, _)| {
        let found = unsafe { std::slice::from_raw_parts((base + rva) as *const u8, entry.len()) };
        found != entry
    }) {
        tracing::warn!(
            "PS5 rumble: not installed, title+{rva:#x} is not the expected code (another build?)"
        );
        return;
    }
    for (rva, entry, hook) in functions {
        // SAFETY: entry bytes verified above; nothing runs yet.
        if let Err(error) = unsafe { crate::replace(base + rva, entry, hook) } {
            tracing::warn!(%error, "PS5 rumble: failed to hook title+{rva:#x}");
            return;
        }
    }
    // SAFETY: mapped code inside `size` (checked).
    let known = LISTENER + LISTENER_CODE.len() <= size && FACTOR + 4 <= size && {
        let found = unsafe {
            std::slice::from_raw_parts((base + LISTENER) as *const u8, LISTENER_CODE.len())
        };
        found == LISTENER_CODE
    };
    KNOWN.store(known, Ordering::Release);
    if !known {
        tracing::warn!(
            "PS5 rumble: the title's live vibration strength was not found; pad shakes use the fallback strength"
        );
    }
    if active {
        tracing::info!(
            "PS5 rumble: curve (0x43a2ba0), 28-caller shake (0x112d920), and rumble-tracks dropper (0x2234860) active"
        );
    } else {
        tracing::debug!("PS5 rumble: all 3 hooks placed in standby until a PlayStation pad connects");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ps5_and_xbox_splits_match_console_curves() {
        assert_eq!(ps5_split(0.0), (0.0, 0.0));
        assert_eq!(ps5_split(-1.0), (0.0, 0.0));
        assert_eq!(ps5_split(f32::NAN), (0.0, 0.0));
        let (l, s) = ps5_split(0.05);
        assert_eq!(l, 0.0);
        assert!((s - 0.708_333).abs() < 1e-4);
        let (l, s) = ps5_split(0.5);
        assert!((l - 0.5375).abs() < 1e-6);
        assert_eq!(s, 0.0);
        let (l, s) = ps5_split(2.0);
        assert!((l - 1.0).abs() < 1e-6);
        assert_eq!(s, 1.0);

        // Script pad shake of 2/256: ~1% light on Xbox vs ~46% light on PS5.
        let v = 2.0 / 256.0;
        let (xh, xl) = xbox_split(v);
        assert_eq!(xh, 0.0);
        assert!((xl - 0.01178).abs() < 1e-4);
        let (ph, pl) = ps5_split(v);
        assert_eq!(ph, 0.0);
        assert!((pl - 0.4622).abs() < 1e-3);
        assert_eq!(xbox_split(0.95), (0.95_f32.mul_add(0.8, 0.2), 250.0));
        assert_eq!(xbox_split(f32::NAN), (0.0, 0.0));
    }

    #[test]
    fn shake_levels_match_ps5_and_xbox_helpers() {
        assert_eq!(xbox_shake(0.0), (0, 0));
        assert_eq!(xbox_shake(0.02), (0, 5));
        assert_eq!(xbox_shake(0.5), (120, 125));
        assert_eq!(xbox_shake(0.95), (192, 250));
        assert_eq!(xbox_shake(-1.0), (0, 0));
        assert_eq!(xbox_shake(f32::NAN), (0, 0));

        assert_eq!(ps5_shake(0.02), (6, 6));
        assert_eq!(ps5_shake(0.5), (128, 128));
        assert_eq!(ps5_shake(2.0), (255, 255));
        assert_eq!(ps5_shake(0.0), (1, 1));
        assert_eq!(ps5_shake(-1.0), (1, 1));
        assert_eq!(ps5_shake(f32::NAN), (1, 1));
    }

    #[test]
    fn fallback_factor_and_other_pad_gate_behave_cleanly() {
        set_active(true);
        set_other_pad_in_use(false);
        assert!(active());
        set_other_pad_in_use(true);
        assert!(!active());
        set_other_pad_in_use(false);
        set_active(false);
        assert!(!active());

        KNOWN.store(false, Ordering::Release);
        set_title_factor(0.25);
        assert!((factor() - 0.25).abs() < 1e-6);
        set_title_factor(f32::NAN);
        assert!((factor() - 1.0).abs() < 1e-6);
    }
}
