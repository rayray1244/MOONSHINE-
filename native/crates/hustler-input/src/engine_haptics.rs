//! Vehicle engine haptics settings picked with the PS5 build's keys.
//! Ported from Chris346logo/dualsense-ps5-parity 1.3 (GPL-3.0-or-later) and
//! `crates/larp-hle/src/modules/gameinput/engine_haptics.rs`.
//!
//! Both builds compute vehicle engine haptic levels from `0x14083c580`. Its
//! curve comes from a settings object looked up by vehicle class (1, 2, 3, 5)
//! through `0x14083ca10`. The Xbox table's keys make engine haptics drop off
//! steeply with RPM (-13.9 dB idle -> -25.9 dB floored -> -62 dB hard accel),
//! whereas the PS5 table's keys make a floored engine strongest.
//!
//! While DualSense haptics are actively playing (`crate::haptics::playing()`),
//! this hook looks up the PS5 keys first and falls back to the Xbox key if the
//! game data lacks a PS5 settings object for that class.

use std::sync::atomic::{AtomicU8, AtomicUsize, Ordering};

/// The Xbox lookup entry: `dec ecx; cmp ecx, 4; ja +0x1b`.
const LOOKUP: usize = 0x83_ca10;
const LOOKUP_ENTRY: [u8; 7] = [0xff, 0xc9, 0x83, 0xf9, 0x04, 0x77, 0x1b];
/// The settings store's find function called with the key in `ecx`.
const FIND: usize = 0x83_ca40;

/// Valid classes 1..=5 (bit `class - 1` of `CLASSES`): 1, 2, 3, 5.
const CLASSES: u32 = 0x17;
const XBOX: [u32; 5] = [0x4e02_24c1, 0xe585_9c7d, 0x27f0_c939, 0x4e02_24c1, 0xfcd1_a8e2];
const PS5: [u32; 5] = [0xb021_20b1, 0x95e6_2057, 0x9fee_c5bd, 0, 0x8097_c4c8];

static FIND_FN: AtomicUsize = AtomicUsize::new(0);
/// Per class, logged once: bit 0 = PS5 found, bit 1 = PS5 missing.
static NOTED: [AtomicU8; 5] = [const { AtomicU8::new(0) }; 5];

/// Installs the PS5 engine-haptics class-key lookup hook.
///
/// # Safety
/// The title image of `size` bytes is mapped at `base` and no title code runs yet.
pub(super) unsafe fn install(base: usize, size: usize) -> Result<(), String> {
    if LOOKUP + LOOKUP_ENTRY.len() > size {
        return Err("the image is too small".into());
    }
    FIND_FN.store(base + FIND, Ordering::Release);
    // SAFETY: entry bytes compared before patching; `lookup` preserves exact ABI.
    unsafe { larp_loader::replace(base + LOOKUP, &LOOKUP_ENTRY, lookup as *const () as usize) }
        .map_err(|e| e.to_string())
}

/// Resolves the vehicle class's engine haptics settings object, preferring the
/// PS5 build's key while DualSense haptics are playing.
extern "system" fn lookup(class: u32) -> usize {
    let Some(index) = class.checked_sub(1).filter(|&i| i <= 4 && CLASSES & (1 << i) != 0) else {
        return 0;
    };
    let index = index as usize;
    // SAFETY: the title's find function, called with the exact ABI of `0x83_ca10`.
    let find: extern "system" fn(u32) -> usize =
        unsafe { std::mem::transmute(FIND_FN.load(Ordering::Acquire)) };
    if crate::haptics::playing() {
        let found = find(PS5[index]);
        note(index, found != 0);
        if found != 0 {
            return found;
        }
    }
    find(XBOX[index])
}

fn note(index: usize, found: bool) {
    let bit = if found { 1 } else { 2 };
    if NOTED[index].fetch_or(bit, Ordering::Relaxed) & bit == 0 {
        if found {
            tracing::info!(
                "haptics: engine: vehicle class {} uses the PS5's settings ({:#010x})",
                index + 1,
                PS5[index]
            );
        } else {
            tracing::warn!(
                "haptics: engine: the game data has no PS5 settings ({:#010x}) for vehicle class {}; it keeps the Xbox ones",
                PS5[index],
                index + 1
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn class_keys_cover_classes_1_2_3_5_and_reject_others() {
        for valid in [1u32, 2, 3, 5] {
            let idx = (valid - 1) as usize;
            assert_ne!(CLASSES & (1 << idx), 0);
            assert_ne!(PS5[idx], 0);
            assert_ne!(XBOX[idx], 0);
            assert_ne!(PS5[idx], XBOX[idx]);
        }
        assert_eq!(CLASSES & (1 << 3), 0); // class 4 unused
        assert_eq!(lookup(0), 0);
        assert_eq!(lookup(4), 0);
        assert_eq!(lookup(6), 0);
    }
}
