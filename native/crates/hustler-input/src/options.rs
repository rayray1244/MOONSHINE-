//! Live DualSense, Gyro, LED, and audio-routing options set from `settings.ini`
//! and the Native F10 `DualSense` panel.
//!
//! All values are stored atomically as `f32` bits (`u32::MAX` = default / unset)
//! so HID reader threads, the mixer hook, the WASAPI/Bluetooth player thread,
//! and the camera hook read them with zero locking.

use std::sync::atomic::{AtomicU32, Ordering};

/// A DualSense / Gyro / LED / speaker option controlled by `settings.ini` and
/// the Native F10 `DualSense` panel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(usize)]
pub enum DualSenseOption {
    /// Dynamic police pursuit lights on the light bar: 0 off, 1 on (default).
    LightBar = 0,
    /// Base light bar color: 1 blue, 2 red, 3 amber, 4 magenta, 5 green,
    /// 6 purple, 7 white, 8 battery, 9 weather.
    LightBarColor,
    /// Jason's light bar color (same palette; unset = follow LightBarColor).
    JasonLightBar,
    /// Lucia's light bar color (same palette; unset = follow LightBarColor).
    LuciaLightBar,
    /// Wanted stars (0-6) on DualSense's 5 player LEDs: 0 off (default), 1 on.
    WantedStars,
    /// DualSense speaker routing: 0 off, 1 on (default), 2 both.
    Speaker,
    /// DualSense speaker volume: 64..=100 (steps of 4; default 100).
    SpeakerVolume,
    /// Mute button behavior: 0 off (default), 1 toggles controller speaker.
    MuteButton,
    /// Phone UI, calls, and GPS on controller speaker: 0 off, 1 on (default).
    PhoneSpeaker,
    /// Police radio scanner on controller speaker: 0 off, 1 on (default).
    CopScanner,
    /// Connection preference: 0 auto (default), 1 bluetooth, 2 usb.
    Connection,
    /// Vibration & haptics strength: 0.0 off, 0.1..=1.0 (default 1.0 = PS5).
    VibrationStrength,
    /// Haptics boost multiplier: 1.0 off (default), 3.25 low, 5.5 med, 7.75 high, 10.0 max.
    HapticsBoost,
    /// Adaptive trigger strength: 0 off, 1..=10 (PS5), 11..=20 (boosted). Default 10.
    TriggerStrength,
    /// L2 on foot / passenger override: 0..=20 (unset = match TriggerStrength).
    AimTrigger,
    /// R2 on foot / passenger override: 0..=20 (unset = match TriggerStrength).
    ShootTrigger,
    /// L2 driving override: 0..=20 (unset = match TriggerStrength).
    BrakeTrigger,
    /// R2 driving override: 0..=20 (unset = match TriggerStrength).
    GasTrigger,
    /// Always-on base stiffness on both triggers: 0 off (default), 1..=10.
    AlwaysOnStiffness,
    /// DualSense LED & lightbar brightness: 0 low, 1 medium, 2 high (default).
    LedBrightness,
    /// Touchpad split click (left half = View/Map, right half = Menu/Pause): 0 off, 1 on.
    TouchpadSplit,
    /// 6-axis gyro camera aim: 0 off (default), 1 while aiming (L2), 2 always on.
    GyroAim,
    /// Gyro aim real-world sensitivity multiplier: 0.25..=4.0 (default 1.0).
    GyroSensitivity,
    /// Invert gyro vertical pitch: 0 off (default), 1 on.
    GyroInvertY,
    /// Ratchet button to pause gyro aim while repositioning hands:
    /// 0 off (default), 1 touchpad touch, 2 edge left fn, 3 edge right fn.
    GyroRatchet,
    /// 6-axis gyro steering wheel in vehicles: 0 off (default), 1 on.
    GyroSteering,
}

impl DualSenseOption {
    pub const COUNT: usize = Self::GyroSteering as usize + 1;
}

/// Sentinel indicating no explicit override (use layer/env default).
const NONE: u32 = u32::MAX;

static CHOSEN: [AtomicU32; DualSenseOption::COUNT] = [const { AtomicU32::new(NONE) }; DualSenseOption::COUNT];

/// Returns the chosen value for `option`, or `None` when left at default.
pub fn chosen(option: DualSenseOption) -> Option<f32> {
    let bits = CHOSEN[option as usize].load(Ordering::Relaxed);
    (bits != NONE).then(|| f32::from_bits(bits))
}

/// Returns whether a default-on switch is currently enabled (`chosen != Some(0.0)`).
pub fn on(option: DualSenseOption) -> bool {
    chosen(option) != Some(0.0)
}

/// Updates `option` live (`None` restores the default).
pub fn set(option: DualSenseOption, value: Option<f32>) {
    let bits = value.filter(|v| v.is_finite()).map_or(NONE, f32::to_bits);
    let changed = CHOSEN[option as usize].swap(bits, Ordering::Relaxed) != bits;
    if option == DualSenseOption::MuteButton && value != Some(1.0) {
        crate::speaker::unmute();
    }
    if changed {
        match option {
            DualSenseOption::TouchpadSplit => crate::touchpad::on_split_changed(),
            DualSenseOption::Connection => crate::playstation::on_connection_option_changed(),
            DualSenseOption::GyroAim | DualSenseOption::GyroSteering => crate::imu::on_mode_changed(),
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn options_store_and_clear_independently() {
        let opt = DualSenseOption::GyroSensitivity;
        set(opt, None);
        assert_eq!(chosen(opt), None);
        set(opt, Some(1.5));
        assert_eq!(chosen(opt), Some(1.5));
        set(opt, Some(f32::NAN));
        assert_eq!(chosen(opt), None);

        set(DualSenseOption::LightBar, Some(0.0));
        assert!(!on(DualSenseOption::LightBar));
        set(DualSenseOption::LightBar, None);
        assert!(on(DualSenseOption::LightBar));
    }
}
