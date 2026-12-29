// VODKA Continued, 2026-12-27. Port twinsticks' touchpad controls via skuzadev (9cc2bd79).
// VODKA Continued, 2026-12-27. Port twinsticks' DualSense Edge controls via skuzadev (8cb94504).
//! PlayStation pads read straight from HID: the PS4's DualShock 4 (both
//! revisions and Sony's wireless adapter) and the PS5's DualSense and
//! DualSense Edge. They are not XInput devices, so without a remapper (Steam
//! Input, DS4Windows) XInput never lists them. Reports can be USB or
//! Bluetooth. A scan thread looks for new pads every [`SCAN`]; each pad has a
//! reader thread that keeps its latest state until the pad goes away, drives
//! rumble/triggers/lightbar/LEDs/speaker/audio-haptics via [`Told`], and feeds
//! 6-axis IMU gyro aiming, steering, and battery telemetry into [`crate::imu`].
//!
//! Unset, `LARP_DS_TRIGGERS` defaults to on when a PlayStation controller is
//! detected (forwarding the title's PS5 adaptive-trigger effects, light bar, R2
//! vehicle notch and PS5 rumble curves); set `0` to turn them off.

use crate::options::{self, DualSenseOption};
use crate::pad::{
    A, B, DOWN, LEFT, LEFT_SHOULDER, LEFT_STICK, MENU, PadState, RIGHT, RIGHT_SHOULDER,
    RIGHT_STICK, UP, VIEW, X, Y,
};

const SONY: u16 = 0x054C;
/// The DualShock 4 wireless adapter: a USB device that sends the USB
/// reports of the pad paired with it, and reports while no pad is.
const DONGLE: u16 = 0x0BA0;

/// True when `name` is set to a truthy flag (`1`, `true`, `on`, `yes`).
pub(crate) fn env_flag(name: &str) -> bool {
    std::env::var(name).is_ok_and(|v| {
        let v = v.trim();
        v == "1"
            || v.eq_ignore_ascii_case("true")
            || v.eq_ignore_ascii_case("on")
            || v.eq_ignore_ascii_case("yes")
    })
}

/// The pads we read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Sony {
    DualShock4,
    DualSense,
}

impl Sony {
    /// The pad with this vendor and product id, `None` for anything else.
    pub(crate) fn of(vendor: u16, product: u16) -> Option<Sony> {
        match (vendor, product) {
            // Both revisions, and the wireless adapter.
            (SONY, 0x05C4 | 0x09CC | DONGLE) => Some(Sony::DualShock4),
            // DualSense and DualSense Edge.
            (SONY, 0x0CE6 | 0x0DF2) => Some(Sony::DualSense),
            _ => None,
        }
    }

    /// The calibration feature report: asking for it switches a pad on
    /// Bluetooth from its short reports to the full ones.
    fn full_reports_feature(self) -> u8 {
        match self {
            Sony::DualShock4 => 0x02,
            Sony::DualSense => 0x05,
        }
    }

    /// The feature report with the pad's Bluetooth address at 1..7: the
    /// DualSense's on both transports, the DualShock 4's over USB only.
    fn pairing_feature(self) -> u8 {
        match self {
            Sony::DualShock4 => 0x12,
            Sony::DualSense => 0x09,
        }
    }

    fn name(self) -> &'static str {
        match self {
            Sony::DualShock4 => "DualShock 4",
            Sony::DualSense => "DualSense",
        }
    }
}

/// One DualSense adaptive-trigger effect: the eleven bytes Sony's output
/// report carries (mode, then ten parameters).
pub(crate) type Trigger = [u8; 11];

/// The latest effect on each trigger. Zero mode means no active effect.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Triggers {
    pub left: Trigger,
    pub right: Trigger,
}

/// Real adaptive-trigger & lightbar presets as the title's PlayStation version sets them
/// (its control settings), for the 1.0.2.1 build.
pub(crate) mod title_presets {
    use super::{Trigger, encode_multi_position};

    /// 10-zone `Strength` curves (`0` = disabled, `1..=8` = resistance level).
    pub const RIFLE_SHOTGUN_SNIPER: [u8; 10] = [1, 1, 1, 1, 1, 1, 1, 2, 2, 1];
    pub const VEH_BRAKE_HEAVY: [u8; 10] = [0, 0, 0, 2, 3, 5, 5, 3, 2, 2];

    /// Lightbar RGB colors from `<Category>lightEffects</Category>`.
    pub const LIGHTBAR_MAGENTA: [u8; 3] = [0xF3, 0x30, 0xD9];
    pub const LIGHTBAR_RED: [u8; 3] = [0xFF, 0x00, 0x00];
    pub const LIGHTBAR_AMBER: [u8; 3] = [0x94, 0x4F, 0x00];
    pub const LIGHTBAR_WHITE: [u8; 3] = [0xFF, 0xFF, 0xFF];

    pub fn resistance(strengths: [u8; 10]) -> Trigger {
        encode_multi_position(0x21, strengths, 0)
    }
}

/// `LARP_DS_TRIGGERS` parsed setting (whitespace-trimmed).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TriggerSetting {
    Off,
    Auto,
    ForceOn,
    Test,
    Demo,
}

fn parse_trigger_setting(raw: Option<&str>) -> TriggerSetting {
    let Some(val) = raw.map(str::trim) else {
        return TriggerSetting::Auto;
    };
    if val.is_empty() {
        return TriggerSetting::Auto;
    }
    if val == "0"
        || val.eq_ignore_ascii_case("off")
        || val.eq_ignore_ascii_case("false")
        || val.eq_ignore_ascii_case("no")
    {
        return TriggerSetting::Off;
    }
    match val {
        "1" => TriggerSetting::ForceOn,
        "2" => TriggerSetting::Test,
        "3" => TriggerSetting::Demo,
        _ if val.eq_ignore_ascii_case("on")
            || val.eq_ignore_ascii_case("true")
            || val.eq_ignore_ascii_case("yes") =>
        {
            TriggerSetting::ForceOn
        }
        _ => TriggerSetting::Auto,
    }
}

fn trigger_setting() -> TriggerSetting {
    static SETTING: std::sync::LazyLock<TriggerSetting> = std::sync::LazyLock::new(|| {
        parse_trigger_setting(std::env::var("LARP_DS_TRIGGERS").ok().as_deref())
    });
    *SETTING
}

static CONNECTED_NOW: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static RELEASING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub(crate) fn hooks_enabled() -> bool {
    match trigger_setting() {
        TriggerSetting::Off => false,
        TriggerSetting::ForceOn | TriggerSetting::Test | TriggerSetting::Demo => true,
        TriggerSetting::Auto => mode() != Mode::Off,
    }
}

pub(crate) fn enabled() -> bool {
    use std::sync::atomic::Ordering;
    match trigger_setting() {
        TriggerSetting::Off => false,
        TriggerSetting::ForceOn | TriggerSetting::Test | TriggerSetting::Demo => true,
        TriggerSetting::Auto => mode() != Mode::Off && CONNECTED_NOW.load(Ordering::Acquire),
    }
}

fn sync_active_hooks() {
    let active = enabled();
    larp_loader::vehicle_notch::set_active(active);
    larp_loader::ps5_rumble::set_active(active);
}

pub(crate) fn clear_triggers() {
    *HOOKED
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = Triggers::default();
}

fn clear_effects() {
    clear_triggers();
    set_title_lightbar(TitleBar::Never);
}

/// Optional DualSense lightbar override via `LARP_DS_LIGHTBAR`.
pub(crate) fn configured_lightbar() -> Option<[u8; 3]> {
    static LIGHTBAR: std::sync::LazyLock<Option<[u8; 3]>> = std::sync::LazyLock::new(|| {
        let raw = std::env::var("LARP_DS_LIGHTBAR").ok()?;
        parse_lightbar_color(&raw)
    });
    *LIGHTBAR
}

fn parse_lightbar_color(raw: &str) -> Option<[u8; 3]> {
    let s = raw.trim();
    if s.eq_ignore_ascii_case("off") {
        return Some([0, 0, 0]);
    }
    if s.eq_ignore_ascii_case("blue") {
        return Some(LIGHTBAR_DEFAULT);
    }
    if s.eq_ignore_ascii_case("red") {
        return Some(title_presets::LIGHTBAR_RED);
    }
    if s.eq_ignore_ascii_case("amber") || s.eq_ignore_ascii_case("orange") {
        return Some(title_presets::LIGHTBAR_AMBER);
    }
    if s.eq_ignore_ascii_case("magenta") || s.eq_ignore_ascii_case("pink") {
        return Some(title_presets::LIGHTBAR_MAGENTA);
    }
    if s.eq_ignore_ascii_case("white") {
        return Some(title_presets::LIGHTBAR_WHITE);
    }
    let hex = s.strip_prefix('#').unwrap_or(s);
    if hex.len() != 6 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let r = u8::from_str_radix(&hex[0..2], 16).ok()?;
    let g = u8::from_str_radix(&hex[2..4], 16).ok()?;
    let b = u8::from_str_radix(&hex[4..6], 16).ok()?;
    Some([r, g, b])
}

fn test_effect() -> Triggers {
    Triggers {
        left: zone_effect(0x21, 7, 0),
        right: zone_effect(0x21, 7, 0),
    }
}

fn title_demo_effect() -> Triggers {
    Triggers {
        left: title_presets::resistance(title_presets::VEH_BRAKE_HEAVY),
        right: title_presets::resistance(title_presets::RIFLE_SHOTGUN_SNIPER),
    }
}

/// Cleanly disables an adaptive trigger motor (DualSense mode `0x05`).
pub(crate) const fn effect_off() -> Trigger {
    [0x05, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
}

/// Encodes a 10-zone `Strength` array (`0` = zone inactive, `1..=8` = force)
/// into DualSense's 11-byte multi-position payload.
pub(crate) fn encode_multi_position(mode: u8, strengths: [u8; 10], frequency_hz: u8) -> Trigger {
    let mut effect = [0u8; 11];
    let mut mask = 0u16;
    let mut packed = 0u32;
    for (zone, &strength) in strengths.iter().enumerate() {
        if strength == 0 {
            continue;
        }
        mask |= 1u16 << zone;
        let force = u32::from(strength.min(8) - 1);
        packed |= force << (3 * zone);
    }
    if mask == 0 {
        return effect_off();
    }
    effect[0] = mode;
    effect[1] = (mask & 0xFF) as u8;
    effect[2] = ((mask >> 8) & 0x03) as u8;
    effect[3..7].copy_from_slice(&packed.to_le_bytes());
    effect[9] = frequency_hz;
    effect
}

fn zone_effect(mode: u8, force: u8, frequency: u8) -> Trigger {
    let mut effect = [0u8; 11];
    effect[0] = mode;
    effect[1] = 0xFF;
    effect[2] = 0x03;
    let force = u32::from(force.min(7));
    let mut bits = 0u32;
    for zone in 0..10 {
        bits |= force << (3 * zone);
    }
    effect[3..7].copy_from_slice(&bits.to_le_bytes());
    effect[9] = frequency;
    effect
}

static HOOKED: std::sync::Mutex<Triggers> = std::sync::Mutex::new(Triggers {
    left: [0; 11],
    right: [0; 11],
});

fn lock_triggers(slot: &'static std::sync::Mutex<Triggers>) -> Triggers {
    *slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn configured_trigger_intensity() -> crate::ps5_trigger::Intensity {
    static INTENSITY: std::sync::LazyLock<crate::ps5_trigger::Intensity> =
        std::sync::LazyLock::new(|| {
            let word = larp_core::switch::word(
                "LARP_DS_TRIGGER_STRENGTH",
                &["strong", "medium", "weak", "off"],
            );
            crate::ps5_trigger::Intensity::parse(word)
        });
    *INTENSITY
}

/// The F10 menu's Trigger Strength (`0..=20`), else `LARP_DS_TRIGGER_STRENGTH`.
pub(crate) fn trigger_intensity() -> crate::ps5_trigger::Intensity {
    options::chosen(DualSenseOption::TriggerStrength).map_or_else(
        configured_trigger_intensity,
        |level| crate::ps5_trigger::Intensity::from_level(level.round() as u8),
    )
}

fn side_intensities(
    main: crate::ps5_trigger::Intensity,
) -> (crate::ps5_trigger::Intensity, crate::ps5_trigger::Intensity) {
    let own = [
        DualSenseOption::AimTrigger,
        DualSenseOption::ShootTrigger,
        DualSenseOption::BrakeTrigger,
        DualSenseOption::GasTrigger,
    ]
    .map(|option| {
        options::chosen(option)
            .map(|level| crate::ps5_trigger::Intensity::from_level(level.round() as u8))
    });
    if own.iter().all(Option::is_none) {
        return (main, main);
    }
    pick_sides(trigger_place(), main, own)
}

fn pick_sides(
    place: crate::vehicle::TriggerPlace,
    main: crate::ps5_trigger::Intensity,
    [aim, shoot, brake, gas]: [Option<crate::ps5_trigger::Intensity>; 4],
) -> (crate::ps5_trigger::Intensity, crate::ps5_trigger::Intensity) {
    use crate::vehicle::TriggerPlace;
    match place {
        TriggerPlace::OnFoot => (aim.unwrap_or(main), shoot.unwrap_or(main)),
        TriggerPlace::Driving => (brake.unwrap_or(main), gas.unwrap_or(main)),
        TriggerPlace::Unsure => (main, main),
    }
}

#[cfg(not(test))]
fn trigger_place() -> crate::vehicle::TriggerPlace {
    crate::seat::now().place
}

#[cfg(test)]
thread_local! {
    static TEST_PLACE: std::cell::Cell<crate::vehicle::TriggerPlace> =
        const { std::cell::Cell::new(crate::vehicle::TriggerPlace::Unsure) };
    static TEST_STIFFNESS_ALLOWED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static TEST_CHARACTER: std::cell::Cell<Option<DualSenseOption>> =
        const { std::cell::Cell::new(None) };
    static TEST_WEATHER: std::cell::Cell<crate::imu::WeatherMood> =
        const { std::cell::Cell::new(crate::imu::WeatherMood::SunnyDay) };
}

#[cfg(test)]
fn trigger_place() -> crate::vehicle::TriggerPlace {
    TEST_PLACE.get()
}

fn stiffness_level() -> u8 {
    options::chosen(DualSenseOption::AlwaysOnStiffness)
        .map_or(0, |level| level.round().clamp(0.0, 10.0) as u8)
}

#[cfg(not(test))]
fn stiffness_allowed() -> bool {
    crate::seat::now().gameplay && !crate::held_out() && crate::frame::focused()
}

#[cfg(test)]
fn stiffness_allowed() -> bool {
    TEST_STIFFNESS_ALLOWED.get()
}

fn with_stiffness(raw: Triggers, scaled: Triggers, level: u8) -> Triggers {
    let free = |effect: Trigger| effect[0] == 0 || effect[0] == 0x05;
    let stiff = crate::ps5_trigger::stiffness(level);
    let one = |raw: Trigger, scaled: Trigger| {
        if free(raw) {
            stiff
        } else {
            crate::ps5_trigger::stiffer(scaled, stiff)
        }
    };
    Triggers {
        left: one(raw.left, scaled.left),
        right: one(raw.right, scaled.right),
    }
}

/// The effects to send: the title's own (from the hook), scaled by
/// per-context [`side_intensities`] and combined with `AlwaysOnStiffness`.
pub(crate) fn triggers() -> Triggers {
    if RELEASING.load(std::sync::atomic::Ordering::Acquire)
        || !crate::frame::focused()
        || !crate::Feedback::current().enabled()
        || !enabled()
        || crate::pad::playstation_aside()
    {
        return Triggers::default();
    }
    match trigger_setting() {
        TriggerSetting::Test => return test_effect(),
        TriggerSetting::Demo => return title_demo_effect(),
        _ => {}
    }
    let main = trigger_intensity();
    let (left, right) = side_intensities(main);
    let stiffness = stiffness_level();
    if left == crate::ps5_trigger::Intensity::OFF
        && right == crate::ps5_trigger::Intensity::OFF
        && stiffness == 0
    {
        return Triggers::default();
    }
    let raw = lock_triggers(&HOOKED);
    let scaled = Triggers {
        left: crate::ps5_trigger::scale_encoded(raw.left, left),
        right: crate::ps5_trigger::scale_encoded(raw.right, right),
    };
    if stiffness == 0 || !stiffness_allowed() {
        return scaled;
    }
    with_stiffness(raw, scaled, stiffness)
}

/// Resolves the hardware report triggers from the previous sent state and the
/// newly desired state: if a previously active trigger (`mode != 0 && mode != 0x05`)
/// drops to zero, emit `effect_off()` (`0x05`) so the hardware releases it.
pub(crate) fn resolve_trigger_transition(sent: Triggers, wanted: Triggers) -> Triggers {
    let transition = |prev: Trigger, next: Trigger| -> Trigger {
        if next[0] != 0 {
            next
        } else if prev[0] != 0 && prev[0] != 0x05 {
            effect_off()
        } else {
            [0u8; 11]
        }
    };
    Triggers {
        left: transition(sent.left, wanted.left),
        right: transition(sent.right, wanted.right),
    }
}

/// What one output report tells a pad.
#[derive(Clone, Copy, PartialEq)]
struct Output {
    motors: (u16, u16),
    triggers: Triggers,
    lightbar: Option<[u8; 3]>,
    led_brightness: crate::imu::LedBrightness,
    audio: PadAudio,
    player: Option<u8>,
}

/// Reliable output delivery tracker with exponential backoff retry.
struct Told {
    pad: Output,
    tried: Output,
    failed: Option<std::time::Instant>,
    fails: u32,
    speaker_on: bool,
}

impl Told {
    const AGAIN: std::time::Duration = std::time::Duration::from_millis(200);

    fn new(pad: Output) -> Told {
        Told {
            pad,
            tried: pad,
            failed: None,
            fails: 0,
            speaker_on: false,
        }
    }

    fn due(&self, next: &Output, now: std::time::Instant) -> bool {
        let wait = Self::AGAIN * (1 << self.fails.saturating_sub(1).min(5));
        *next != self.tried
            || self
                .failed
                .is_some_and(|at| now.saturating_duration_since(at) >= wait)
    }

    fn report(&self, pad: Sony, bluetooth: bool, len: usize, next: &Output) -> Vec<u8> {
        let triggers = resolve_trigger_transition(self.pad.triggers, next.triggers);
        let mut report = rumble_report_with_lightbar_and_brightness(
            pad,
            bluetooth,
            len,
            next.motors.0,
            next.motors.1,
            triggers,
            next.lightbar,
            next.led_brightness,
        );
        set_audio(pad, bluetooth, &mut report, next.audio);
        if let Some(lights) =
            player_lights_in_report(next.player, self.pad.player, next.lightbar.is_some())
        {
            set_player_lights(pad, bluetooth, &mut report, lights);
        }
        report
    }

    fn sent(&mut self, next: Output, went: bool, now: std::time::Instant) {
        self.tried = next;
        self.failed = (!went).then_some(now);
        self.fails = if went { 0 } else { self.fails.saturating_add(1) };
        let on = next.audio.speaker == crate::speaker::Audio::Speaker;
        self.speaker_on = on && (went || self.speaker_on);
        if went {
            self.pad = next;
            return;
        }
        let trigger = |before: Trigger, next: Trigger| {
            if matches!(next[0], 0 | 0x05) {
                before
            } else {
                next
            }
        };
        self.pad = Output {
            motors: next.motors,
            triggers: Triggers {
                left: trigger(self.pad.triggers.left, next.triggers.left),
                right: trigger(self.pad.triggers.right, next.triggers.right),
            },
            lightbar: next.lightbar.or(self.pad.lightbar),
            led_brightness: next.led_brightness,
            audio: next.audio.unconfirmed(self.pad.audio),
            player: next.player.or(self.pad.player),
        };
    }
}

/// Where the title's `pad` class apply lives in the 1.0.2.1 image, and the
/// vtable slot that holds it (also the base vtable's slot 22).
const APPLY_RVA: usize = 0xc16250;
const APPLY_SLOT_RVA: usize = 0x65f1cf0;
const IMAGE_MAX: usize = 0xb06c200;

/// What the title's light bar effects asked for last (target 4).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TitleBar {
    Never,
    Lit([u8; 3]),
    Reset,
}

static TITLE_LIGHTBAR: std::sync::Mutex<TitleBar> = std::sync::Mutex::new(TitleBar::Never);

fn title_lightbar() -> TitleBar {
    *TITLE_LIGHTBAR
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn set_title_lightbar(bar: TitleBar) {
    let before = std::mem::replace(
        &mut *TITLE_LIGHTBAR
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        bar,
    );
    let lit = |bar| matches!(bar, TitleBar::Lit(_));
    if lit(before) != lit(bar) {
        tracing::info!(on = lit(bar), "light bar: the title's police lights");
    }
}

fn title_lightbar_effect(ty: i32, values: &[u8; 16]) {
    match ty {
        1 => set_title_lightbar(TitleBar::Lit([values[0], values[1], values[2]])),
        2 => set_title_lightbar(TitleBar::Reset),
        _ => {}
    }
}

#[cfg(not(test))]
fn character_colour() -> Option<DualSenseOption> {
    use crate::vehicle::Character;
    crate::seat::now().character.map(|who| match who {
        Character::Jason => DualSenseOption::JasonLightBar,
        Character::Lucia => DualSenseOption::LuciaLightBar,
    })
}

#[cfg(not(test))]
fn current_weather_mood() -> crate::imu::WeatherMood {
    crate::seat::now().weather.unwrap_or_default()
}

#[cfg(test)]
fn character_colour() -> Option<DualSenseOption> {
    TEST_CHARACTER.get()
}

#[cfg(test)]
fn current_weather_mood() -> crate::imu::WeatherMood {
    TEST_WEATHER.get()
}

fn colour_of(option: DualSenseOption, elapsed: std::time::Duration) -> Option<[u8; 3]> {
    Some(match options::chosen(option)?.round() as u8 {
        1 => [0x00, 0x00, 0xFF],
        2 => title_presets::LIGHTBAR_RED,
        3 => title_presets::LIGHTBAR_AMBER,
        4 => title_presets::LIGHTBAR_MAGENTA,
        5 => [0x00, 0xFF, 0x00],
        6 => [0x80, 0x00, 0xFF],
        7 => title_presets::LIGHTBAR_WHITE,
        8 if option == DualSenseOption::LightBarColor => {
            crate::imu::battery_lightbar_rgb(crate::imu::telemetry(), elapsed)
        }
        9 if option == DualSenseOption::LightBarColor => current_weather_mood().lightbar_rgb(),
        _ => return None,
    })
}

fn chosen_lightbar(elapsed: std::time::Duration) -> Option<[u8; 3]> {
    character_colour()
        .and_then(|opt| colour_of(opt, elapsed))
        .or_else(|| colour_of(DualSenseOption::LightBarColor, elapsed))
}

fn pick_bar(
    title: TitleBar,
    effects: bool,
    chosen: Option<[u8; 3]>,
    configured: Option<[u8; 3]>,
) -> Option<[u8; 3]> {
    let title = if effects { title } else { TitleBar::Never };
    if let Some(chosen) = chosen {
        return Some(if let TitleBar::Lit(rgb) = title {
            rgb
        } else {
            chosen
        });
    }
    configured.or(match title {
        TitleBar::Lit(rgb) => Some(rgb),
        TitleBar::Reset => Some(LIGHTBAR_DEFAULT),
        TitleBar::Never => None,
    })
}

pub(crate) fn lightbar_at(elapsed: std::time::Duration) -> Option<[u8; 3]> {
    pick_bar(
        title_lightbar(),
        options::on(DualSenseOption::LightBar),
        chosen_lightbar(elapsed),
        configured_lightbar(),
    )
}

#[cfg(test)]
pub(crate) fn lightbar() -> Option<[u8; 3]> {
    lightbar_at(std::time::Duration::ZERO)
}

/// The colour the PS5 build puts back with a type 2 effect on the light bar.
pub(crate) const LIGHTBAR_DEFAULT: [u8; 3] = [0, 0, 0x40];

/// Points the title's pad apply at [`apply_hook`], and installs the PS5 R2
/// vehicle notch and all 3 PS5 rumble hooks.
///
/// # Safety
/// `base` is where the title's image of `size` bytes is mapped, and none of its code runs yet.
pub(crate) unsafe fn install_hook(base: usize, size: usize) {
    use std::sync::atomic::Ordering;

    CONNECTED_NOW.store(present(), Ordering::Release);
    if !hooks_enabled() {
        tracing::debug!("adaptive triggers: disabled (LARP_DS_TRIGGERS=0 or LARP_DUALSENSE=0)");
        return;
    }
    let active = enabled();
    let original = base + APPLY_RVA;
    let ours = apply_hook as *const () as usize;
    ORIGINAL.store(original, Ordering::Release);
    // SAFETY: the slot is in the mapped image's read-only data; the original is known before it is replaced.
    let placed = unsafe {
        larp_loader::patch(
            base + APPLY_SLOT_RVA,
            &original.to_le_bytes(),
            &ours.to_le_bytes(),
        )
    };
    if let Err(error) = placed {
        tracing::warn!(%error, "adaptive triggers: none, the pad apply slot is not as expected");
        return;
    }
    if active {
        tracing::info!("adaptive triggers: forwarding the title's DualSense effects");
    } else {
        tracing::info!(
            "adaptive triggers: hooks ready in standby (will activate automatically when a PlayStation pad connects; LARP_DS_TRIGGERS=0 disables)"
        );
    }
    // SAFETY: `base` is the mapped title image (`size` bytes) and title
    // code is not running yet.
    unsafe {
        larp_loader::vehicle_notch::install(base, size, false, active);
        larp_loader::ps5_rumble::install(base, size, active);
    }
}

static ORIGINAL: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

unsafe extern "system" fn apply_hook(
    pad: *mut std::ffi::c_void,
    list: *const std::ffi::c_void,
) -> u8 {
    use std::sync::atomic::Ordering;
    larp_loader::vehicle_notch::set_pad(pad as usize);
    let original = ORIGINAL.load(Ordering::Acquire);
    if original == 0 {
        return 0;
    }
    // SAFETY: the slot held this function until [`install_hook`] replaced it.
    let apply: unsafe extern "system" fn(*mut std::ffi::c_void, *const std::ffi::c_void) -> u8 =
        unsafe { std::mem::transmute(original) };
    // SAFETY: forwarded from the title's call.
    let result = unsafe { apply(pad, list) };
    if enabled() && !RELEASING.load(Ordering::Acquire) {
        let base = original - APPLY_RVA;
        // SAFETY: the list is the title's, and `capture` checks every pointer.
        unsafe { capture(base, list) };
    }
    result
}

unsafe fn capture(base: usize, list: *const std::ffi::c_void) {
    if list.is_null() {
        return;
    }
    // SAFETY: the title passes this layout.
    let objects =
        unsafe { std::ptr::read_unaligned(list.cast::<*const *const std::ffi::c_void>()) };
    let count = unsafe { std::ptr::read_unaligned((list as *const u8).add(8).cast::<u32>()) };
    if objects.is_null() || count == 0 || count > 64 {
        return;
    }
    let in_image = |address: usize, size: usize| {
        address >= base && address.saturating_add(size) <= base.saturating_add(IMAGE_MAX)
    };
    let feedback = crate::Feedback::current();
    let mut found = lock_triggers(&HOOKED);
    for index in 0..count as usize {
        // SAFETY: checked pointer array.
        let object = unsafe { std::ptr::read_unaligned(objects.add(index)) };
        if object.is_null() {
            continue;
        }
        // SAFETY: the object starts with its vtable.
        let vtable = unsafe { std::ptr::read_unaligned(object.cast::<usize>()) };
        if !in_image(vtable, 16) {
            continue;
        }
        // SAFETY: the type getter is the object's second vtable method.
        let getter = unsafe { std::ptr::read_unaligned((vtable as *const usize).add(1)) };
        if !in_image(getter, 1) {
            continue;
        }
        let getter: unsafe extern "system" fn(*const std::ffi::c_void) -> i32 =
            unsafe { std::mem::transmute(getter) };
        // SAFETY: a method of this object's vtable.
        let ty = unsafe { getter(object) };
        // SAFETY: the object has its target at +8 and its values from +0x10.
        let target = unsafe { std::ptr::read_unaligned((object as *const u8).add(8).cast::<u32>()) };
        let values =
            unsafe { std::ptr::read_unaligned((object as *const u8).add(0x10).cast::<[u8; 16]>()) };
        if target == 4 {
            title_lightbar_effect(ty, &values);
            continue;
        }
        let slot = match target {
            2 => &mut found.left,
            3 => &mut found.right,
            _ => continue,
        };
        let Some(effect) = crate::ps5_trigger::decode(ty, &values) else {
            continue;
        };
        let Some(bytes) = crate::ps5_trigger::encode(effect) else {
            continue;
        };
        *slot = if bytes[0] == 0x05 { [0; 11] } else { bytes };
    }
    keep(feedback, found);
}

pub(crate) fn keep(feedback: crate::Feedback, effects: Triggers) {
    let mut hooked = HOOKED
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if feedback.allows() {
        *hooked = effects;
    }
}

fn hat(value: u8) -> u32 {
    match value & 0xF {
        0 => UP,
        1 => UP | RIGHT,
        2 => RIGHT,
        3 => RIGHT | DOWN,
        4 => DOWN,
        5 => DOWN | LEFT,
        6 => LEFT,
        7 => LEFT | UP,
        _ => 0,
    }
}

const BUTTONS: [(usize, u8, u32); 11] = [
    (0, 0x10, X), // square
    (0, 0x20, A), // cross
    (0, 0x40, B), // circle
    (0, 0x80, Y), // triangle
    (1, 0x01, LEFT_SHOULDER),
    (1, 0x02, RIGHT_SHOULDER),
    (1, 0x10, VIEW), // create
    (1, 0x20, MENU), // options
    (1, 0x40, LEFT_STICK),
    (1, 0x80, RIGHT_STICK),
    (2, 0x02, VIEW), // touchpad click
];

fn report_offsets(pad: Sony, report_id: u8, bluetooth: bool) -> Option<(usize, usize, usize)> {
    match (pad, report_id, bluetooth) {
        (Sony::DualSense, 0x01, false) => Some((1, 5, 8)),
        (Sony::DualSense, 0x31, true) => Some((2, 6, 9)),
        (Sony::DualSense, 0x01, true) => Some((1, 8, 5)),
        (Sony::DualShock4, 0x01, _) => Some((1, 8, 5)),
        (Sony::DualShock4, 0x11, _) => Some((3, 10, 7)),
        _ => None,
    }
}

fn raw_clicks(pad: Sony, report: &[u8], bluetooth: bool) -> (bool, bool) {
    let Some(&report_id) = report.first() else {
        return (false, false);
    };
    let Some((_, _, buttons)) = report_offsets(pad, report_id, bluetooth) else {
        return (false, false);
    };
    if report.len() < buttons + 3 {
        return (false, false);
    }
    let bytes = &report[buttons..buttons + 3];
    (bytes[1] & 0x10 != 0, bytes[2] & 0x02 != 0)
}

/// Whether the mute button is held, from one DualSense input report.
fn mute_held(pad: Sony, report: &[u8], bluetooth: bool) -> Option<bool> {
    let at = match (pad, report.first()?, bluetooth) {
        (Sony::DualSense, 0x01, false) => 10,
        (Sony::DualSense, 0x31, true) => 11,
        _ => return None,
    };
    report.get(at).map(|buttons| buttons & 0x04 != 0)
}

/// Whether headphones are plugged into the DualSense 3.5mm jack (`status1 & 1`).
pub(crate) fn headphones(pad: Sony, report: &[u8], bluetooth: bool) -> Option<bool> {
    let at = match (pad, report.first()?, bluetooth) {
        (Sony::DualSense, 0x01, false) => 54,
        (Sony::DualSense, 0x31, true) => 55,
        _ => return None,
    };
    report.get(at).map(|status| status & 1 != 0)
}

fn apply_split_click(state: &mut PadState, create_held: bool) {
    if !create_held {
        state.buttons &= !VIEW;
    }
    state.buttons |= MENU;
}

/// Preserve Normal's order. A right-half touchpad click replaces View
/// even when a rear button also adds View, unless Create is held.
pub(crate) fn apply_report_buttons(
    state: &mut PadState,
    back: Option<u8>,
    split_create: Option<bool>,
) {
    if let Some(bits) = back {
        crate::edge::add(state, bits);
    }
    if let Some(create) = split_create {
        apply_split_click(state, create);
    }
}

/// Maps a hardware stick byte (`0..=255`, centered at `128`) to `-1.0..=1.0`
/// with exact `stick_axis(128) == 0.0`.
fn stick_axis(v: u8) -> f32 {
    let from_centre = f32::from(v) - 128.0;
    (from_centre / if v < 128 { 128.0 } else { 127.0 }).clamp(-1.0, 1.0)
}

pub(crate) fn parse(pad: Sony, report: &[u8], bluetooth: bool) -> Option<PadState> {
    let (sticks, triggers, buttons) = report_offsets(pad, *report.first()?, bluetooth)?;
    if report.len() < sticks + 4 || report.len() < triggers + 2 || report.len() < buttons + 3 {
        return None;
    }
    let bytes = &report[buttons..buttons + 3];
    Some(PadState {
        buttons: BUTTONS
            .iter()
            .filter(|&&(byte, mask, _)| bytes[byte] & mask != 0)
            .fold(hat(bytes[0]), |all, &(_, _, bit)| all | bit),
        left_trigger: f32::from(report[triggers]) / 255.0,
        right_trigger: f32::from(report[triggers + 1]) / 255.0,
        left_x: stick_axis(report[sticks]),
        left_y: -stick_axis(report[sticks + 1]),
        right_x: stick_axis(report[sticks + 2]),
        right_y: -stick_axis(report[sticks + 3]),
    })
}

fn mac(pairing: &[u8]) -> Option<[u8; 6]> {
    let mac: [u8; 6] = pairing.get(1..7)?.try_into().ok()?;
    (mac != [0; 6]).then_some(mac)
}

fn serial_mac(serial: &str) -> Option<[u8; 6]> {
    let digits: Vec<u8> = serial
        .bytes()
        .filter(|c| !matches!(c, b':' | b'-'))
        .map(|c| char::from(c).to_digit(16).map(|d| d as u8))
        .collect::<Option<_>>()?;
    if digits.len() != 12 {
        return None;
    }
    let mut mac = [0u8; 6];
    for (byte, pair) in mac.iter_mut().rev().zip(digits.chunks(2)) {
        *byte = pair[0] << 4 | pair[1];
    }
    (mac != [0; 6]).then_some(mac)
}

fn dongle_empty(report: &[u8]) -> bool {
    report.len() >= 64 && report[0] == 0x01 && report[31] & 0x04 != 0
}

/// CRC-32 (IEEE) as Sony's Bluetooth output reports carry it.
pub(crate) fn crc32(parts: &[&[u8]]) -> u32 {
    let mut crc = !0u32;
    for byte in parts.iter().flat_map(|p| p.iter()) {
        crc ^= u32::from(*byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0xEDB8_8320 & (crc & 1).wrapping_neg());
        }
    }
    !crc
}

#[cfg(test)]
pub(crate) fn rumble_report(
    pad: Sony,
    bluetooth: bool,
    length: usize,
    low: u16,
    high: u16,
    triggers: Triggers,
) -> Vec<u8> {
    rumble_report_with_lightbar(pad, bluetooth, length, low, high, triggers, None)
}

pub(crate) fn rumble_report_with_lightbar(
    pad: Sony,
    bluetooth: bool,
    length: usize,
    low: u16,
    high: u16,
    triggers: Triggers,
    lightbar: Option<[u8; 3]>,
) -> Vec<u8> {
    rumble_report_with_lightbar_and_brightness(
        pad,
        bluetooth,
        length,
        low,
        high,
        triggers,
        lightbar,
        crate::imu::LedBrightness::High,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn rumble_report_with_lightbar_and_brightness(
    pad: Sony,
    bluetooth: bool,
    length: usize,
    low: u16,
    high: u16,
    triggers: Triggers,
    lightbar: Option<[u8; 3]>,
    brightness: crate::imu::LedBrightness,
) -> Vec<u8> {
    let motor = |level: u16| match pad {
        // Exact PS5 `scePadSetVibration` motor byte scaling.
        Sony::DualSense => ((u32::from(level) * 0xff01) >> 24) as u8,
        Sony::DualShock4 => (level >> 8) as u8,
    };
    let (low, high) = (motor(low), motor(high));
    let min_usb = if pad == Sony::DualSense
        && (lightbar.is_some() || brightness != crate::imu::LedBrightness::High)
    {
        48
    } else {
        32
    };
    let mut r = vec![0u8; if bluetooth { 78 } else { length.max(min_usb) }];
    let common = match (pad, bluetooth) {
        (Sony::DualSense, false) => {
            r[0] = 0x02;
            1
        }
        (Sony::DualSense, true) => {
            r[0] = 0x31;
            r[1] = 0x00;
            r[2] = 0x10;
            3
        }
        (Sony::DualShock4, false) => {
            r[0] = 0x05;
            1
        }
        (Sony::DualShock4, true) => {
            r[0] = 0x11;
            r[1] = 0xC0;
            3
        }
    };
    r[common] = match pad {
        Sony::DualSense => 0x03,
        Sony::DualShock4 => 0x01,
    };
    let motors = match pad {
        Sony::DualSense => common + 2,
        Sony::DualShock4 => common + 3,
    };
    r[motors] = high;
    r[motors + 1] = low;
    match pad {
        Sony::DualSense => {
            // Motor power reduction (common + 36) at none: the PS5's "Strong".
            if r.len() > common + 36 {
                r[common + 1] |= 0x40;
            }
            if triggers.right[0] != 0 {
                r[common] |= 0x04;
                r[common + 10..common + 21].copy_from_slice(&triggers.right);
            }
            if triggers.left[0] != 0 {
                r[common] |= 0x08;
                r[common + 21..common + 32].copy_from_slice(&triggers.left);
            }
            if let Some(rgb) = lightbar
                && r.len() > common + 46
            {
                let [red, green, blue] = brightness.scale_rgb(rgb);
                r[common + 1] |= 0x04;
                r[common + 38] |= 0x02;
                r[common + 41] = 0x02;
                r[common + 42] = brightness.hardware_byte();
                r[common + 44] = red;
                r[common + 45] = green;
                r[common + 46] = blue;
                r[common + 1] |= 0x10;
                r[common + 43] = 0x04;
            } else if brightness != crate::imu::LedBrightness::High && r.len() > common + 43 {
                r[common + 38] |= 0x02;
                r[common + 41] = 0x02;
                r[common + 42] = brightness.hardware_byte();
                r[common + 1] |= 0x10;
                r[common + 43] = 0x04;
            }
        }
        Sony::DualShock4 => {
            if let Some(rgb) = lightbar
                && r.len() > common + 7
            {
                let [red, green, blue] = brightness.scale_rgb(rgb);
                r[common] |= 0x02;
                r[common + 5] = red;
                r[common + 6] = green;
                r[common + 7] = blue;
            }
        }
    }
    if bluetooth {
        let crc = crc32(&[&[0xA2], &r[..74]]);
        r[74..].copy_from_slice(&crc.to_le_bytes());
        r.resize(length.max(78), 0);
    }
    r
}

pub(crate) fn release_report(
    pad: Sony,
    bluetooth: bool,
    length: usize,
    reset_lightbar: bool,
) -> Vec<u8> {
    rumble_report_with_lightbar(
        pad,
        bluetooth,
        length,
        0,
        0,
        Triggers {
            left: effect_off(),
            right: effect_off(),
        },
        reset_lightbar.then_some(LIGHTBAR_DEFAULT),
    )
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct PadAudio {
    speaker: crate::speaker::Audio,
    volume: u8,
    haptics: bool,
    mute_light: Option<bool>,
}

impl PadAudio {
    fn new(speaker: crate::speaker::Audio, haptics: bool, mute_light: Option<bool>) -> Self {
        let volume = match speaker {
            crate::speaker::Audio::Speaker => crate::speaker::volume(),
            _ => crate::speaker::SPEAKER_VOLUME,
        };
        Self {
            speaker,
            volume,
            haptics,
            mute_light,
        }
    }

    fn unconfirmed(self, before: Self) -> Self {
        use crate::speaker::Audio;
        Self {
            speaker: if self.speaker == Audio::Speaker {
                Audio::Speaker
            } else {
                before.speaker
            },
            mute_light: if before.mute_light == Some(true) {
                before.mute_light
            } else {
                self.mute_light
            },
            ..self
        }
    }
}

/// Applies speaker path, preamp, mute LED, and CRITICAL BUG #1 fix (clears
/// bit `0x02` *Disable Audio Haptics* whenever `audio.haptics` is true!).
fn set_audio(pad: Sony, bluetooth: bool, report: &mut [u8], audio: PadAudio) {
    if pad != Sony::DualSense {
        return;
    }
    let shared = if bluetooth { 3 } else { 1 };
    let e = &mut report[shared..];
    crate::speaker::set_report(e, audio.speaker, audio.volume);
    if audio.haptics {
        // Clear "Disable Audio Haptics" (bit 0x02) so USB/BT audio haptics stay active.
        e[0] &= !0x02;
    }
    if audio.speaker == crate::speaker::Audio::Speaker && e.len() > 37 {
        e[1] |= 0x80;
        e[7] |= 0x08;
        e[37] = 0x02;
    }
    if let Some(lit) = audio.mute_light {
        e[1] |= 0x01;
        e[8] = u8::from(lit);
    }
    if bluetooth {
        let crc = crc32(&[&[0xA2], &report[..74]]);
        report[74..78].copy_from_slice(&crc.to_le_bytes());
    }
}

fn motor_speeds(pad: Sony, speeds: (u16, u16), strength: f32) -> (u16, u16) {
    if pad == Sony::DualSense {
        crate::haptics::usb::motors(speeds, strength)
    } else {
        speeds
    }
}

/// 1 Hz USB reminder report keeping bit `0x02` (*Disable Audio Haptics*) clear
/// without touching triggers, lights, or speaker routing.
fn audio_haptics_report(length: usize, (low, high): (u16, u16)) -> Vec<u8> {
    let mut report = rumble_report_with_lightbar(
        Sony::DualSense,
        false,
        length,
        low,
        high,
        Triggers::default(),
        None,
    );
    report[1] &= !0x02;
    report
}

/// Wanted stars (0–6★) on DualSense's 5 player indicator LEDs.
pub(crate) mod player_lights {
    use std::time::Duration;

    pub const NORMAL_WITH_LIGHTBAR: u8 = 0x04;
    pub const NORMAL_WITHOUT_LIGHTBAR: u8 = 0x00;
    pub const UNKNOWN: u8 = 0xFF;
    const ALL: u8 = 0x1F;
    const BLINK: Duration = Duration::from_millis(500);

    const STARS: [u8; 5] = [0x04, 0x0A, 0x15, 0x1B, ALL];

    pub fn pattern(stars: u8, since: Duration) -> u8 {
        match stars {
            0 => 0,
            1..=5 => STARS[usize::from(stars) - 1],
            _ => {
                if (since.as_millis() / BLINK.as_millis()) % 2 == 0 {
                    ALL
                } else {
                    0
                }
            }
        }
    }

    pub fn normal(lightbar_sent: bool) -> u8 {
        if lightbar_sent {
            NORMAL_WITH_LIGHTBAR
        } else {
            NORMAL_WITHOUT_LIGHTBAR
        }
    }
}

fn wanted_player_lights(since: std::time::Duration) -> Option<u8> {
    if options::chosen(DualSenseOption::WantedStars) != Some(1.0) {
        return None;
    }
    Some(player_lights::pattern(crate::seat::now().stars?, since))
}

fn player_lights_in_report(
    wanted: Option<u8>,
    sent: Option<u8>,
    lightbar_sent: bool,
) -> Option<u8> {
    wanted.or_else(|| sent.map(|_| player_lights::normal(lightbar_sent)))
}

fn set_player_lights(pad: Sony, bluetooth: bool, report: &mut [u8], lights: u8) {
    let shared = if bluetooth { 3 } else { 1 };
    if pad != Sony::DualSense || report.len() <= shared + 43 || (bluetooth && report.len() < 78) {
        return;
    }
    report[shared + 1] |= 0x10;
    report[shared + 43] = lights & 0x1F;
    if bluetooth {
        let crc = crc32(&[&[0xA2], &report[..74]]);
        report[74..78].copy_from_slice(&crc.to_le_bytes());
    }
}

/// Which connection a DualSense that has both is used over.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Link {
    Auto,
    Bluetooth,
    Usb,
}

impl Link {
    fn of(value: f32) -> Link {
        match value.round() as i32 {
            0 => Link::Auto,
            1 => Link::Bluetooth,
            _ => Link::Usb,
        }
    }
}

fn parse_link(text: &str) -> Option<Link> {
    match text
        .trim()
        .trim_start_matches('\u{feff}')
        .to_ascii_lowercase()
        .as_str()
    {
        "auto" => Some(Link::Auto),
        "bluetooth" | "bt" | "wireless" => Some(Link::Bluetooth),
        "usb" | "cable" | "wired" => Some(Link::Usb),
        _ => None,
    }
}

pub(crate) fn default_link() -> Link {
    static ASKED: std::sync::OnceLock<Link> = std::sync::OnceLock::new();
    *ASKED.get_or_init(|| {
        let asked = std::env::var("LARP_DS_LINK").ok();
        let link = asked.as_deref().and_then(parse_link).unwrap_or(Link::Auto);
        if let Some(asked) = asked {
            tracing::info!(
                ?link,
                asked = asked.trim(),
                "DualSense connection (LARP_DS_LINK: auto, bluetooth, usb)"
            );
        }
        link
    })
}

pub(crate) fn link() -> Link {
    options::chosen(DualSenseOption::Connection).map_or_else(default_link, Link::of)
}

pub(crate) use host::{
    bluetooth_radio, edge_ready, media_out, media_pad, on_cable, on_connection_option_changed,
    pads_into, rumble, stop_rumble, touch_ready,
};
use host::hid_paths;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Mode {
    Off,
    Auto,
    Both,
    Native,
}

fn parse_dualsense_mode(raw: Option<&str>) -> Mode {
    let Some(val) = raw.map(str::trim) else {
        return Mode::Auto;
    };
    if val == "0"
        || val.eq_ignore_ascii_case("off")
        || val.eq_ignore_ascii_case("false")
        || val.eq_ignore_ascii_case("no")
    {
        return Mode::Off;
    }
    if val == "1" {
        return Mode::Both;
    }
    if val.eq_ignore_ascii_case("native") {
        return Mode::Native;
    }
    Mode::Auto
}

pub(crate) fn mode() -> Mode {
    static MODE: std::sync::LazyLock<Mode> = std::sync::LazyLock::new(|| {
        parse_dualsense_mode(std::env::var("LARP_DUALSENSE").ok().as_deref())
    });
    *MODE
}

pub(crate) fn present() -> bool {
    mode() != Mode::Off
        && hid_paths()
            .iter()
            .any(|path| in_path(&String::from_utf16_lossy(path)).is_some())
}

pub(crate) fn dualsense_present() -> bool {
    mode() != Mode::Off
        && hid_paths()
            .iter()
            .any(|path| in_path(&String::from_utf16_lossy(path)) == Some(Sony::DualSense))
}

pub(crate) fn connected() -> bool {
    CONNECTED_NOW.load(std::sync::atomic::Ordering::Acquire)
}

pub(crate) fn connected_now() -> bool {
    connected()
}

#[cfg(test)]
pub(crate) fn is_connected(there: bool) {
    CONNECTED_NOW.store(there, std::sync::atomic::Ordering::Release);
}

pub(crate) fn in_path(path: &str) -> Option<Sony> {
    let path = path.to_ascii_lowercase();
    let hex = |key: &str| -> Option<u16> {
        let at = path.find(key)? + key.len();
        u16::from_str_radix(path.get(at..at + 4)?, 16).ok()
    };
    let vendor = hex("vid_").or_else(|| hex("vid&0002"))?;
    let product = hex("pid_").or_else(|| hex("pid&"))?;
    Sony::of(vendor, product)
}

mod host {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::{Condvar, LazyLock, Mutex, PoisonError};
    use std::time::{Duration, Instant};

    use windows_sys::Win32::Devices::DeviceAndDriverInstallation::{
        DIGCF_DEVICEINTERFACE, DIGCF_PRESENT, SP_DEVICE_INTERFACE_DATA,
        SP_DEVICE_INTERFACE_DETAIL_DATA_W, SP_DEVINFO_DATA, SetupDiCreateDeviceInfoList,
        SetupDiDestroyDeviceInfoList, SetupDiEnumDeviceInfo, SetupDiEnumDeviceInterfaces,
        SetupDiGetClassDevsW, SetupDiGetDeviceInterfaceDetailW, SetupDiGetDevicePropertyW,
        SetupDiOpenDeviceInterfaceW,
    };
    use windows_sys::Win32::Devices::HumanInterfaceDevice::{
        HIDD_ATTRIBUTES, HIDP_CAPS, HIDP_STATUS_SUCCESS, HidD_FreePreparsedData,
        HidD_GetAttributes, HidD_GetFeature, HidD_GetHidGuid, HidD_GetPreparsedData,
        HidD_GetSerialNumberString, HidP_GetCaps,
    };
    use windows_sys::Win32::Devices::Properties::{DEVPKEY_Device_ContainerId, DEVPROP_TYPE_GUID};
    use windows_sys::Win32::Foundation::{
        CloseHandle, ERROR_IO_PENDING, GENERIC_READ, GENERIC_WRITE, GetLastError, HANDLE,
        INVALID_HANDLE_VALUE, WAIT_TIMEOUT,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_FLAG_OVERLAPPED, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
        ReadFile, WriteFile,
    };
    use windows_sys::Win32::System::IO::{
        CancelIoEx, GetOverlappedResult, GetOverlappedResultEx, OVERLAPPED,
    };
    use windows_sys::Win32::System::Threading::CreateEventW;

    use crate::endpoint::Container;
    use crate::feedback::Motors;
    use crate::{haptics, imu, speaker};

    use super::{
        CONNECTED_NOW, DONGLE, Output, PadAudio, PadState, RELEASING, Sony, Told, Triggers,
        apply_report_buttons, clear_effects, dongle_empty, effect_off, enabled, lightbar_at, mac,
        parse, raw_clicks, release_report, rumble_report_with_lightbar, serial_mac, set_audio,
        sync_active_hooks, triggers,
    };

    const SCAN: Duration = Duration::from_secs(2);
    const QUIET_MS: u32 = 500;
    const WRITE_MS: u32 = 100;
    const REMIND: Duration = Duration::from_secs(1);

    struct Pad {
        id: u64,
        handle: usize,
        path: Vec<u16>,
        mac: Option<[u8; 6]>,
        bluetooth: bool,
        container: Option<Container>,
        state: Option<PadState>,
        back: Option<u8>,
        touch: crate::touchpad::Sample,
        rumble: Motors,
        releasing: bool,
    }

    static PADS: Mutex<Vec<Pad>> = Mutex::new(Vec::new());
    static RELEASED: Condvar = Condvar::new();

    fn lock() -> std::sync::MutexGuard<'static, Vec<Pad>> {
        PADS.lock().unwrap_or_else(PoisonError::into_inner)
    }

    static TWINS: Mutex<Vec<(Vec<u16>, [u8; 6])>> = Mutex::new(Vec::new());

    pub(crate) fn edge_ready() -> bool {
        lock()
            .iter()
            .any(|pad| pad.state.is_some() && pad.back.is_some())
    }

    pub(crate) fn touch_ready() -> bool {
        lock()
            .iter()
            .any(|pad| pad.state.is_some() && pad.touch.ready)
    }

    fn fill_states_at(
        pads: &[Pad],
        now: Instant,
        out: &mut Vec<(u64, PadState)>,
        touch: &mut crate::touchpad::Poll,
    ) {
        out.clear();
        out.extend(pads.iter().filter_map(|pad| {
            let mut state = pad.state?;
            apply_report_buttons(&mut state, pad.back, pad.touch.split_create);
            let physical = state;
            if pad.touch.apply(&mut state, now, touch.context) && touch.track {
                touch.before.push((pad.id, physical));
            }
            Some((pad.id, state))
        }));
    }

    fn fill_states(
        pads: &[Pad],
        out: &mut Vec<(u64, PadState)>,
        touch: &mut crate::touchpad::Poll,
    ) {
        fill_states_at(pads, Instant::now(), out, touch);
    }

    pub(crate) fn pads_into(out: &mut Vec<(u64, PadState)>, touch: &mut crate::touchpad::Poll) {
        static STARTED: LazyLock<()> = LazyLock::new(|| {
            let looking = std::thread::Builder::new()
                .name("input: PlayStation pads".into())
                .spawn(|| {
                    while !RELEASING.load(Ordering::Acquire) {
                        scan();
                        std::thread::sleep(SCAN);
                    }
                });
            if let Err(error) = looking {
                tracing::warn!(%error, "PlayStation pads: not looked for");
            }
        });
        LazyLock::force(&STARTED);
        let pads = lock();
        crate::touchpad::reports(pads.iter().any(|pad| pad.touch.ready));
        fill_states(&pads, out, touch)
    }

    pub(crate) fn rumble(id: u64, request: Motors) {
        if let Some(pad) = lock().iter_mut().find(|pad| pad.id == id) {
            pad.rumble = request;
        }
    }

    pub(crate) fn stop_rumble() -> bool {
        RELEASING.store(true, Ordering::Release);
        CONNECTED_NOW.store(false, Ordering::Release);
        sync_active_hooks();
        clear_effects();
        let deadline = Instant::now() + Duration::from_millis(250);
        let mut pads = lock();
        if pads.is_empty() {
            return false;
        }
        let cancel_waiting = |pads: &mut Vec<Pad>| {
            for pad in pads.iter_mut() {
                pad.rumble = Motors::default();
                if !pad.releasing {
                    // SAFETY: `pad.handle` stays open until `read` removes it from `PADS`.
                    unsafe { CancelIoEx(pad.handle as HANDLE, std::ptr::null()) };
                }
            }
        };
        cancel_waiting(&mut pads);
        while !pads.is_empty() {
            let Some(left) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            let step = left.min(Duration::from_millis(50));
            let (guard, wait_result) = RELEASED
                .wait_timeout(pads, step)
                .unwrap_or_else(PoisonError::into_inner);
            pads = guard;
            if wait_result.timed_out() && !pads.is_empty() {
                cancel_waiting(&mut pads);
            }
        }
        true
    }

    pub(super) fn on_pad_disconnected(id: u64) {
        let any_open = {
            let mut pads = lock();
            pads.retain(|pad| pad.id != id);
            note_media_pad(&pads);
            let any = !pads.is_empty();
            CONNECTED_NOW.store(any, Ordering::Release);
            RELEASED.notify_all();
            any
        };
        if !any_open {
            sync_active_hooks();
            imu::clear_telemetry();
            imu::clear_gyro_aim();
            imu::set_steering_x(0.0);
            super::set_title_lightbar(super::TitleBar::Never);
            if !enabled() {
                clear_effects();
            }
        }
    }

    /// Re-evaluates USB vs Bluetooth media/speaker ownership immediately when
    /// `controller_connection` changes live in F10.
    pub(crate) fn on_connection_option_changed() {
        let pads = lock();
        note_media_pad(&pads);
        let any_ds = pads.iter().any(is_dualsense);
        drop(pads);
        if any_ds {
            haptics::on_dualsense_connected();
        }
    }

    #[cfg(test)]
    pub(super) fn insert_test_pad(id: u64, releasing: bool) {
        insert_test_pad_at(id, releasing, "", None);
    }

    #[cfg(test)]
    pub(super) fn insert_test_pad_at(
        id: u64,
        releasing: bool,
        path: &str,
        container: Option<Container>,
    ) {
        let mut pads = lock();
        pads.push(Pad {
            id,
            handle: 0,
            path: path.encode_utf16().collect(),
            mac: None,
            bluetooth: over_bluetooth(path),
            container,
            state: None,
            back: None,
            touch: Default::default(),
            rumble: crate::Feedback::current().motors(0x8000, 0x4000),
            releasing,
        });
        note_media_pad(&pads);
        drop(pads);
        CONNECTED_NOW.store(true, Ordering::Release);
        sync_active_hooks();
    }

    struct Reports {
        input: Vec<u8>,
        feature: Vec<u8>,
        output: usize,
    }

    impl Reports {
        fn for_device(handle: HANDLE) -> Option<Self> {
            let mut data = 0;
            // SAFETY: open HID device handle.
            if !unsafe { HidD_GetPreparsedData(handle, &mut data) } {
                return None;
            }
            let mut caps = HIDP_CAPS::default();
            // SAFETY: `data` obtained above and freed immediately after.
            let status = unsafe { HidP_GetCaps(data, &mut caps) };
            unsafe { HidD_FreePreparsedData(data) };
            if status != HIDP_STATUS_SUCCESS
                || caps.InputReportByteLength == 0
                || caps.FeatureReportByteLength == 0
            {
                return None;
            }
            Some(Self {
                input: vec![0; usize::from(caps.InputReportByteLength)],
                feature: vec![0; usize::from(caps.FeatureReportByteLength)],
                output: usize::from(caps.OutputReportByteLength),
            })
        }
    }

    fn feature(handle: HANDLE, id: u8, buffer: &mut [u8]) -> bool {
        buffer.fill(0);
        buffer[0] = id;
        // SAFETY: buffer is writable for `buffer.len()` bytes.
        unsafe { HidD_GetFeature(handle, buffer.as_mut_ptr().cast(), buffer.len() as u32) }
    }

    fn full_reports(handle: HANDLE, pad: Sony, buffer: &mut [u8]) -> bool {
        feature(handle, pad.full_reports_feature(), buffer)
    }

    fn address(handle: HANDLE, pad: Sony, bluetooth: bool, buffer: &mut [u8]) -> Option<[u8; 6]> {
        if pad == Sony::DualShock4 && bluetooth {
            let mut serial = [0u16; 128];
            // SAFETY: buffer is writable for `size_of_val(&serial)` bytes.
            let ok = unsafe {
                HidD_GetSerialNumberString(
                    handle,
                    serial.as_mut_ptr().cast(),
                    size_of_val(&serial) as u32,
                )
            };
            let end = serial.iter().position(|&c| c == 0).unwrap_or(serial.len());
            return ok
                .then(|| serial_mac(&String::from_utf16_lossy(&serial[..end])))
                .flatten();
        }
        feature(handle, pad.pairing_feature(), buffer)
            .then(|| mac(buffer))
            .flatten()
    }

    fn write(handle: HANDLE, event: HANDLE, report: &[u8]) -> bool {
        // SAFETY: plain zeroed OVERLAPPED with our manual-reset event.
        let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
        overlapped.hEvent = event;
        let mut put = 0;
        // SAFETY: `report` and `overlapped` outlive the overlapped I/O.
        let started = unsafe {
            WriteFile(
                handle,
                report.as_ptr(),
                report.len() as u32,
                std::ptr::null_mut(),
                &mut overlapped,
            )
        };
        // SAFETY: plain query.
        if started == 0 && unsafe { GetLastError() } != ERROR_IO_PENDING {
            return false;
        }
        // SAFETY: overlapped write was started above.
        if unsafe { GetOverlappedResultEx(handle, &overlapped, &mut put, WRITE_MS, 0) } != 0 {
            return put as usize >= report.len();
        }
        // SAFETY: cancel and wait so Windows never reads `report` after return.
        unsafe {
            CancelIoEx(handle, &overlapped);
            GetOverlappedResult(handle, &overlapped, &mut put, 1);
        }
        false
    }

    fn over_bluetooth(path: &str) -> bool {
        path.to_ascii_lowercase().contains("{00001124-")
    }

    fn twin_of(pads: &[Pad], mac: Option<[u8; 6]>) -> Option<usize> {
        pads.iter()
            .position(|pad| mac.is_some() && pad.mac == mac)
    }

    fn takes_over(open: &Pad, bluetooth: bool, link: super::Link) -> bool {
        open.bluetooth != bluetooth && bluetooth == (link == super::Link::Bluetooth)
    }

    fn is_dualsense(pad: &Pad) -> bool {
        super::in_path(&String::from_utf16_lossy(&pad.path)) == Some(Sony::DualSense)
    }

    fn media_pad_of(pads: &[Pad], link: super::Link) -> Option<u64> {
        let wired = pads
            .iter()
            .filter(|pad| is_dualsense(pad))
            .any(|pad| !pad.bluetooth);
        if link == super::Link::Usb || wired && link == super::Link::Auto {
            return None;
        }
        pads.iter()
            .filter(|pad| is_dualsense(pad))
            .find(|pad| pad.bluetooth)
            .map(|pad| pad.id)
    }

    fn speaker_pad_of(pads: &[Pad], link: super::Link) -> Option<(u64, Option<Container>)> {
        if let Some(id) = media_pad_of(pads, link) {
            return Some((id, None));
        }
        let mut wired = pads
            .iter()
            .filter(|pad| is_dualsense(pad) && !pad.bluetooth);
        let pad = wired.next().filter(|_| wired.next().is_none())?;
        Some((pad.id, Some(pad.container?)))
    }

    fn cabled_of(pads: &[Pad]) -> Vec<Container> {
        pads.iter()
            .filter(|pad| is_dualsense(pad) && !pad.bluetooth)
            .filter_map(|pad| pad.container)
            .collect()
    }

    static CABLED: Mutex<Vec<Container>> = Mutex::new(Vec::new());

    pub(crate) fn on_cable(output: Container) -> bool {
        CABLED
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains(&output)
    }

    static MEDIA_PAD: AtomicU64 = AtomicU64::new(0);

    pub(crate) fn media_pad() -> Option<u64> {
        MEDIA_PAD.load(Ordering::Acquire).checked_sub(1)
    }

    fn note_media_pad(pads: &[Pad]) {
        static TOLD: Mutex<(Option<(u64, Option<Container>)>, bool)> = Mutex::new((None, false));
        let link = super::link();
        MEDIA_PAD.store(
            media_pad_of(pads, link).map_or(0, |id| id + 1),
            Ordering::Release,
        );
        *CABLED.lock().unwrap_or_else(PoisonError::into_inner) = cabled_of(pads);
        let now = (speaker_pad_of(pads, link), pads.iter().any(is_dualsense));
        let mut told = TOLD.lock().unwrap_or_else(PoisonError::into_inner);
        if told.0 != now.0 {
            speaker::own(now.0.map(|(id, _)| id), now.0.and_then(|(_, wired)| wired));
        }
        if told.1 != now.1 {
            haptics::dualsense_open(now.1);
        }
        *told = now;
    }

    pub(crate) struct MediaOut {
        handle: HANDLE,
        event: HANDLE,
        length: usize,
    }

    impl MediaOut {
        pub(crate) fn length(&self) -> usize {
            self.length
        }

        pub(crate) fn write(&self, report: &[u8]) -> bool {
            let mut whole = report.to_vec();
            whole.resize(self.length.max(report.len()), 0);
            write(self.handle, self.event, &whole)
        }
    }

    impl Drop for MediaOut {
        fn drop(&mut self) {
            // SAFETY: ours, and no write is in flight.
            unsafe {
                CloseHandle(self.event);
                CloseHandle(self.handle);
            }
        }
    }

    static STREAMED: AtomicU64 = AtomicU64::new(0);

    /// Disconnects a Bluetooth DualSense via `IOCTL_BTH_DISCONNECT_DEVICE`
    /// (`0x41_000c`) when USB takes over from an active wireless haptics link.
    fn hang_up(mac: [u8; 6]) -> bool {
        const DISCONNECT_DEVICE: u32 = 0x41_000c;
        let mut address = [0u8; 8];
        address[..6].copy_from_slice(&mac);
        device_paths(BTHPORT).into_iter().any(|mut path| {
            path.push(0);
            // SAFETY: NUL-terminated Bluetooth radio interface path.
            let handle = unsafe {
                CreateFileW(
                    path.as_ptr(),
                    GENERIC_READ | GENERIC_WRITE,
                    FILE_SHARE_READ | FILE_SHARE_WRITE,
                    std::ptr::null(),
                    OPEN_EXISTING,
                    0,
                    std::ptr::null_mut(),
                )
            };
            if handle == INVALID_HANDLE_VALUE {
                return false;
            }
            let mut got = 0;
            // SAFETY: open radio handle + 8-byte BTH_ADDR input buffer.
            unsafe {
                let ok = windows_sys::Win32::System::IO::DeviceIoControl(
                    handle,
                    DISCONNECT_DEVICE,
                    address.as_ptr().cast(),
                    address.len() as u32,
                    std::ptr::null_mut(),
                    0,
                    &mut got,
                    std::ptr::null_mut(),
                );
                CloseHandle(handle);
                ok != 0
            }
        })
    }

    pub(crate) fn media_out(id: u64) -> Option<MediaOut> {
        let path = lock().iter().find(|pad| pad.id == id)?.path.clone();
        let (handle, reports, ..) = open(&path)?;
        // SAFETY: unnamed manual-reset event.
        let event = unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) };
        if event.is_null() {
            // SAFETY: just opened.
            unsafe { CloseHandle(handle) };
            return None;
        }
        STREAMED.store(id + 1, Ordering::Release);
        Some(MediaOut {
            handle,
            event,
            length: reports.output,
        })
    }

    fn scan() {
        if RELEASING.load(Ordering::Acquire) {
            return;
        }
        let mut paths = hid_paths();
        let first = super::link() == super::Link::Bluetooth;
        paths.sort_by_key(|path| over_bluetooth(&String::from_utf16_lossy(path)) != first);
        {
            let pads = lock();
            TWINS
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .retain(|(path, mac)| {
                    paths.contains(path) && pads.iter().any(|pad| pad.mac == Some(*mac))
                });
        }
        for path in paths {
            if RELEASING.load(Ordering::Acquire) {
                return;
            }
            let lower = String::from_utf16_lossy(&path).to_ascii_lowercase();
            if !lower.contains("054c") {
                continue;
            }
            if lock().iter().any(|pad| pad.path == path)
                || TWINS
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .iter()
                    .any(|(twin, _)| *twin == path)
            {
                continue;
            }
            let Some((handle, mut reports, pad, product)) = open(&path) else {
                continue;
            };
            let bluetooth = over_bluetooth(&lower) || reports.input.len() > 64;
            let name = pad.name();
            if !full_reports(handle, pad, &mut reports.feature) {
                tracing::debug!(path = %lower, pad = name, "PlayStation pad listed but not answering");
                // SAFETY: just opened, nothing else has it.
                unsafe { CloseHandle(handle) };
                continue;
            }
            // Capture 41-byte DualSense Feature Report 0x05 factory IMU calibration
            // before `address()` reuses `reports.feature` for pairing report 0x09.
            let imu_calib = if pad == Sony::DualSense {
                let calib = imu::ImuCalibration::from_report_05(&reports.feature);
                tracing::info!(
                    pad = name,
                    bluetooth,
                    factory_calib = calib.factory,
                    "DualSense IMU calibration loaded from feature report 0x05"
                );
                calib
            } else {
                imu::ImuCalibration::fallback()
            };
            let mac = address(handle, pad, bluetooth, &mut reports.feature);
            let container = if bluetooth {
                None
            } else {
                container_of(&path)
            };
            static NEXT_ID: AtomicU64 = AtomicU64::new(0);
            let raw = handle as usize;
            let mut left_streaming = false;
            let mut took_over = false;
            let id = {
                let mut pads = lock();
                if RELEASING.load(Ordering::Acquire) {
                    None
                } else {
                    let twin = twin_of(&pads, mac);
                    let before = twin
                        .filter(|&at| takes_over(&pads[at], bluetooth, super::link()))
                        .map(|at| {
                            // SAFETY: handle stays open while listed, lock held.
                            unsafe { CancelIoEx(pads[at].handle as HANDLE, std::ptr::null()) };
                            pads.remove(at)
                        });
                    if let Some(before) = &before {
                        took_over = true;
                        left_streaming =
                            !bluetooth && STREAMED.load(Ordering::Acquire) == before.id + 1;
                        tracing::info!(
                            pad = name,
                            bluetooth,
                            "PlayStation pad: taken over by its other connection"
                        );
                    }
                    (twin.is_none() || before.is_some()).then(|| {
                        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
                        pads.push(Pad {
                            id,
                            handle: raw,
                            path: path.clone(),
                            mac,
                            bluetooth,
                            container,
                            state: before.as_ref().and_then(|pad| pad.state),
                            back: None,
                            touch: Default::default(),
                            rumble: before.map_or_else(Motors::default, |pad| pad.rumble),
                            releasing: false,
                        });
                        note_media_pad(&pads);
                        id
                    })
                }
            };
            let Some(id) = id else {
                if !RELEASING.load(Ordering::Acquire) {
                    tracing::info!(path = %lower, pad = name, bluetooth, "PlayStation pad already open over the other transport");
                    if let Some(mac) = mac {
                        TWINS
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .push((path, mac));
                    }
                }
                // SAFETY: just opened, nothing else has it.
                unsafe { CloseHandle(handle) };
                continue;
            };
            tracing::info!(path = %lower, pad = name, bluetooth, "PlayStation pad connected");
            if pad == Sony::DualSense && !bluetooth && container.is_none() {
                tracing::warn!(
                    "PlayStation pad: Windows does not say which sound output is this controller's; plain rumble only, speaker off"
                );
            }
            if let Some(mac) = mac.filter(|_| left_streaming) {
                let ended = hang_up(mac);
                tracing::info!(
                    ended,
                    "PlayStation pad: Bluetooth link disconnected so USB haptics & speaker take over cleanly"
                );
                if ended {
                    std::thread::sleep(Duration::from_millis(300));
                }
            }
            let was_connected = CONNECTED_NOW.swap(true, Ordering::AcqRel);
            sync_active_hooks();
            if pad == Sony::DualSense {
                haptics::on_dualsense_connected();
            }
            if !was_connected && enabled() {
                tracing::info!(
                    "PlayStation pad active: DualSense adaptive triggers, light bar, R2 notch, and PS5 rumble curves enabled"
                );
            }
            let conn = Connection {
                pad,
                product,
                edge: product == 0x0DF2,
                bluetooth,
                took_over,
                imu_calib,
            };
            if let Err(error) = std::thread::Builder::new()
                .name("input: PlayStation pad".into())
                .spawn(move || read(raw as HANDLE, id, conn, reports))
            {
                on_pad_disconnected(id);
                // SAFETY: just opened, no reader owns it.
                unsafe { CloseHandle(handle) };
                tracing::warn!(%error, "could not start a PlayStation pad reader");
            }
        }
        let any_open = !lock().is_empty();
        if CONNECTED_NOW.swap(any_open, Ordering::AcqRel) != any_open {
            sync_active_hooks();
        }
    }

    #[derive(Clone, Copy)]
    struct Connection {
        pad: Sony,
        product: u16,
        edge: bool,
        bluetooth: bool,
        took_over: bool,
        imu_calib: imu::ImuCalibration,
    }

    fn read(handle: HANDLE, id: u64, link: Connection, mut reports: Reports) {
        let Connection {
            pad: kind,
            product,
            edge,
            bluetooth,
            took_over,
            imu_calib,
        } = link;
        let pad_model = match (kind, edge) {
            (Sony::DualSense, true) => imu::PadModel::DualSenseEdge,
            (Sony::DualSense, false) => imu::PadModel::DualSense,
            (Sony::DualShock4, _) => imu::PadModel::DualShock4,
        };
        let pad_transport = if bluetooth {
            imu::PadTransport::Bluetooth
        } else {
            imu::PadTransport::Usb
        };
        imu::publish_telemetry(imu::PadTelemetry {
            connected: true,
            model: pad_model,
            transport: pad_transport,
            battery_pct: None,
            charging: imu::ChargeState::Unknown,
        });
        let set = |state: Option<PadState>, back: Option<u8>, touch| {
            lock().iter_mut().find(|pad| pad.id == id).map(|pad| {
                pad.state = state;
                pad.back = back;
                pad.touch = touch;
                pad.rumble
            })
        };
        let mut touchpad = crate::touchpad::Reader::default();
        let mut imu_filter = imu::ImuFilter::new(imu_calib);
        let mut was_aiming_gyro = false;
        // SAFETY: unnamed manual-reset events.
        let (event, wrote) = unsafe {
            (
                CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()),
                CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()),
            )
        };
        let mut request = Motors::default();
        let stars_since = Instant::now();
        let player = (kind == Sony::DualSense
            && crate::options::chosen(crate::options::DualSenseOption::WantedStars) == Some(1.0))
        .then_some(super::player_lights::UNKNOWN);
        let speaker_left = if took_over && kind == Sony::DualSense {
            speaker::Audio::Speaker
        } else {
            speaker::Audio::Untouched
        };
        let mut told = Told::new(Output {
            motors: (0, 0),
            triggers: Triggers {
                left: [0xFF; 11],
                right: [0xFF; 11],
            },
            lightbar: None,
            led_brightness: imu::LedBrightness::High,
            audio: PadAudio::new(speaker_left, false, speaker::mute_button().then_some(true)),
            player,
        });
        let mut mute_was_held = true;
        let mut write_failed = false;
        let mut carrying = false;
        let mut written = Instant::now();
        let nothing = PadAudio::new(speaker::Audio::Untouched, false, None);
        release_adaptive_triggers(handle, wrote, kind, bluetooth, reports.output, nothing);
        let listed = || lock().iter().any(|pad| pad.id == id);
        let why = 'pad: loop {
            if !listed() {
                break 'pad "now read over its other connection";
            }
            if RELEASING.load(Ordering::Acquire) {
                break 'pad "exiting";
            }
            if event.is_null() {
                break 'pad "no event";
            }
            let asked = request.speeds();
            let carried = kind == Sony::DualSense
                && haptics::playing()
                && if bluetooth {
                    media_pad() == Some(id)
                } else {
                    media_pad().is_none()
                };
            if carried || carrying {
                haptics::rumble::ask(if carried { asked } else { (0, 0) });
            }
            carrying = carried;
            let wanted = if carried {
                (0, 0)
            } else {
                super::motor_speeds(kind, asked, haptics::usb::strength())
            };
            let usb_haptics = carried && !bluetooth;
            let elapsed = stars_since.elapsed();
            let player = if kind != Sony::DualSense {
                None
            } else {
                super::wanted_player_lights(elapsed)
            };
            let led_brightness = imu::LedBrightness::current();
            let bar = lightbar_at(elapsed)
                .or(told.pad.lightbar.and(Some(super::LIGHTBAR_DEFAULT)))
                .or((led_brightness != imu::LedBrightness::High).then_some(super::LIGHTBAR_DEFAULT));
            let muted = speaker::muted() && speaker::owned_by(id);
            let next = Output {
                motors: wanted,
                triggers: triggers(),
                lightbar: bar,
                led_brightness,
                audio: PadAudio::new(
                    speaker::audio(id, told.pad.audio.speaker, false),
                    carried,
                    speaker::mute_light(told.pad.audio.mute_light, muted),
                ),
                player,
            };
            if told.due(&next, Instant::now()) && reports.output > 0 && !wrote.is_null() {
                let went = write(
                    handle,
                    wrote,
                    &told.report(kind, bluetooth, reports.output, &next),
                );
                written = Instant::now();
                told.sent(next, went, written);
                if !went && !write_failed && !RELEASING.load(Ordering::Acquire) {
                    write_failed = true;
                    tracing::info!(
                        pad = kind.name(),
                        bluetooth,
                        "a PlayStation pad output report did not go out; retrying with backoff"
                    );
                }
            } else if usb_haptics
                && written.elapsed() >= REMIND
                && crate::Feedback::current().enabled()
                && reports.output > 0
                && !wrote.is_null()
            {
                // 1 Hz reminder keeping bit 0x02 (Disable Audio Haptics) clear on USB.
                write(
                    handle,
                    wrote,
                    &super::audio_haptics_report(reports.output, told.tried.motors),
                );
                written = Instant::now();
            }
            speaker::path_set(id, told.speaker_on);
            if RELEASING.load(Ordering::Acquire) {
                break 'pad "exiting";
            }
            // SAFETY: plain zeroed OVERLAPPED with our manual-reset event.
            let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
            overlapped.hEvent = event;
            let mut got = 0;
            // SAFETY: `reports.input` and `overlapped` outlive the overlapped read.
            let started = unsafe {
                ReadFile(
                    handle,
                    reports.input.as_mut_ptr(),
                    reports.input.len() as u32,
                    std::ptr::null_mut(),
                    &mut overlapped,
                )
            };
            // SAFETY: plain query.
            if started == 0 && unsafe { GetLastError() } != ERROR_IO_PENDING {
                break 'pad if RELEASING.load(Ordering::Acquire) {
                    "exiting"
                } else {
                    "read failed"
                };
            }
            loop {
                // SAFETY: overlapped read started above.
                let done =
                    unsafe { GetOverlappedResultEx(handle, &overlapped, &mut got, QUIET_MS, 0) };
                if done != 0 {
                    if got == 0 {
                        break 'pad "read nothing";
                    }
                    break;
                }
                // SAFETY: plain query.
                if unsafe { GetLastError() } != WAIT_TIMEOUT {
                    break 'pad if RELEASING.load(Ordering::Acquire) {
                        "exiting"
                    } else {
                        "read failed"
                    };
                }
                if RELEASING.load(Ordering::Acquire) {
                    // SAFETY: cancel and wait before returning.
                    unsafe {
                        CancelIoEx(handle, &overlapped);
                        GetOverlappedResult(handle, &overlapped, &mut got, 1);
                    }
                    break 'pad "exiting";
                }
                touchpad.reset();
                imu_filter.reset_timing();
                imu::set_steering_x(0.0);
                if was_aiming_gyro {
                    imu::clear_gyro_aim();
                    was_aiming_gyro = false;
                }
                set(None, None, Default::default());
                if !full_reports(handle, kind, &mut reports.feature) {
                    // SAFETY: cancel and wait so Windows never writes into `reports.input` after return.
                    unsafe {
                        CancelIoEx(handle, &overlapped);
                        GetOverlappedResult(handle, &overlapped, &mut got, 1);
                    }
                    break 'pad "not answering";
                }
            }
            let report = &reports.input[..got as usize];
            if let Some((pct, charging)) = imu::parse_battery(kind, report, bluetooth) {
                imu::publish_telemetry(imu::PadTelemetry {
                    connected: true,
                    model: pad_model,
                    transport: pad_transport,
                    battery_pct: Some(pct),
                    charging,
                });
            }
            if let Some(plugged) = super::headphones(kind, report, bluetooth) {
                speaker::headphones(id, plugged);
            }
            if let Some(held) = super::mute_held(kind, report, bluetooth) {
                if held && !mute_was_held && speaker::available() && speaker::owned_by(id) {
                    speaker::mute_pressed();
                }
                mute_was_held = held;
            }
            let mut touch = Default::default();
            let state = if product == DONGLE && dongle_empty(report) {
                touchpad.reset();
                imu_filter.reset_timing();
                imu::set_steering_x(0.0);
                if was_aiming_gyro {
                    imu::clear_gyro_aim();
                    was_aiming_gyro = false;
                }
                Some(None)
            } else {
                parse(kind, report, bluetooth).map(|state| {
                    let packets = crate::touchpad::parse_report(kind, report, bluetooth);
                    touch = touchpad.report(
                        &packets,
                        raw_clicks(kind, report, bluetooth),
                        Instant::now(),
                    );
                    // 6-axis IMU gyro aiming & vehicle steering (DualSense / DualSense Edge).
                    if kind == Sony::DualSense {
                        let aim_mode = imu::gyro_aim_mode();
                        let steer_on = imu::gyro_steering_enabled();
                        if aim_mode != imu::GyroAimMode::Off || steer_on {
                            if let Some(sample) = imu::parse_dualsense_imu(report, bluetooth) {
                                let out = imu_filter.update(sample);
                                if steer_on {
                                    imu::set_steering_x(out.steer_x);
                                } else {
                                    imu::set_steering_x(0.0);
                                }
                                let touch_active = packets
                                    .as_slice()
                                    .last()
                                    .is_some_and(|f| f.points[0].is_some() || f.points[1].is_some());
                                let (left_fn, right_fn) =
                                    imu::edge_fn_held(report, bluetooth, edge);
                                let ratcheting = match imu::gyro_ratchet() {
                                    imu::GyroRatchet::Off => false,
                                    imu::GyroRatchet::TouchpadTouch => touch_active,
                                    imu::GyroRatchet::EdgeLeftFn => left_fn,
                                    imu::GyroRatchet::EdgeRightFn => right_fn,
                                };
                                let aim_now = imu::should_aim_now(
                                    aim_mode,
                                    state.left_trigger,
                                    ratcheting,
                                ) && !crate::held_out()
                                    && crate::frame::focused();
                                if aim_now {
                                    let (dy_urad, dp_urad) =
                                        imu_filter.quantize_urad(out.dyaw_rad, out.dpitch_rad);
                                    imu::add_gyro_aim_urad(dy_urad, dp_urad);
                                } else {
                                    imu_filter.clear_carry();
                                    if was_aiming_gyro {
                                        imu::clear_gyro_aim();
                                    }
                                }
                                was_aiming_gyro = aim_now;
                            }
                        } else {
                            if was_aiming_gyro {
                                imu_filter.clear_carry();
                                imu::clear_gyro_aim();
                                was_aiming_gyro = false;
                            }
                            imu::set_steering_x(0.0);
                        }
                    }
                    Some(state)
                })
            };
            if let Some(state) = state
                && let Some(asked) = set(
                    state,
                    crate::edge::buttons(product, report, bluetooth),
                    touch,
                )
            {
                request = asked;
            }
        };
        let parting = PadAudio::new(
            speaker::audio(id, told.pad.audio.speaker, true),
            false,
            speaker::mute_light(told.pad.audio.mute_light, false),
        );
        if RELEASING.load(Ordering::Acquire) {
            if let Some(pad) = lock().iter_mut().find(|pad| pad.id == id) {
                pad.releasing = true;
            }
            if reports.output > 0 && !wrote.is_null() {
                let mut report =
                    release_report(kind, bluetooth, reports.output, told.pad.lightbar.is_some());
                set_audio(kind, bluetooth, &mut report, parting);
                if let Some(lights) = super::player_lights_in_report(
                    None,
                    told.pad.player,
                    told.pad.lightbar.is_some(),
                ) {
                    super::set_player_lights(kind, bluetooth, &mut report, lights);
                }
                let _ = write(handle, wrote, &report) || write(handle, wrote, &report);
            }
        }
        tracing::info!(
            why,
            pad = kind.name(),
            bluetooth,
            "PlayStation pad disconnected"
        );
        if carrying {
            haptics::rumble::ask((0, 0));
        }
        if listed() {
            release_adaptive_triggers(handle, wrote, kind, bluetooth, reports.output, parting);
        }
        on_pad_disconnected(id);
        // SAFETY: ours, and no I/O remains in flight.
        unsafe {
            for event in [event, wrote] {
                if !event.is_null() {
                    CloseHandle(event);
                }
            }
            CloseHandle(handle);
        }
    }

    fn release_adaptive_triggers(
        handle: HANDLE,
        wrote: HANDLE,
        kind: Sony,
        bluetooth: bool,
        output_len: usize,
        audio: PadAudio,
    ) {
        if kind != Sony::DualSense || output_len == 0 || wrote.is_null() {
            return;
        }
        let off = Triggers {
            left: effect_off(),
            right: effect_off(),
        };
        let mut report = rumble_report_with_lightbar(kind, bluetooth, output_len, 0, 0, off, None);
        set_audio(kind, bluetooth, &mut report, audio);
        if !write(handle, wrote, &report) {
            tracing::debug!(
                pad = kind.name(),
                bluetooth,
                "DualSense adaptive-trigger release report did not go out"
            );
        }
    }

    fn open(path: &[u16]) -> Option<(HANDLE, Reports, Sony, u16)> {
        let mut name = path.to_vec();
        name.push(0);
        // SAFETY: NUL-terminated HID path.
        let handle = unsafe {
            CreateFileW(
                name.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_OVERLAPPED,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return None;
        }
        let mut attributes = HIDD_ATTRIBUTES {
            Size: size_of::<HIDD_ATTRIBUTES>() as u32,
            ..Default::default()
        };
        // SAFETY: open HID handle + sized attributes struct.
        let ours = unsafe { HidD_GetAttributes(handle, &mut attributes) }
            .then(|| Sony::of(attributes.VendorID, attributes.ProductID))
            .flatten();
        if let Some(pad) = ours
            && let Some(reports) = Reports::for_device(handle)
        {
            return Some((handle, reports, pad, attributes.ProductID));
        }
        // SAFETY: just opened.
        unsafe { CloseHandle(handle) };
        None
    }

    pub(super) fn hid_paths() -> Vec<Vec<u16>> {
        // SAFETY: plain HID GUID query.
        let guid = unsafe {
            let mut guid = std::mem::zeroed();
            HidD_GetHidGuid(&mut guid);
            guid
        };
        device_paths(guid)
    }

    const BTHPORT: windows_sys::core::GUID =
        windows_sys::core::GUID::from_u128(0x0850302a_b344_4fda_9be9_90576b8d46f0);

    pub(crate) fn bluetooth_radio() -> Option<(String, Vec<u8>)> {
        const GET_LOCAL_INFO: u32 = 0x41_0000;
        device_paths(BTHPORT).into_iter().find_map(|mut path| {
            let name = String::from_utf16_lossy(&path);
            path.push(0);
            // SAFETY: NUL-terminated radio path.
            let handle = unsafe {
                CreateFileW(
                    path.as_ptr(),
                    GENERIC_READ,
                    FILE_SHARE_READ | FILE_SHARE_WRITE,
                    std::ptr::null(),
                    OPEN_EXISTING,
                    0,
                    std::ptr::null_mut(),
                )
            };
            if handle == INVALID_HANDLE_VALUE {
                return None;
            }
            let mut info = vec![0u8; 512];
            let mut got = 0;
            // SAFETY: open radio handle + writable 512-byte buffer.
            let ok = unsafe {
                let ok = windows_sys::Win32::System::IO::DeviceIoControl(
                    handle,
                    GET_LOCAL_INFO,
                    std::ptr::null(),
                    0,
                    info.as_mut_ptr().cast(),
                    info.len() as u32,
                    &mut got,
                    std::ptr::null_mut(),
                );
                CloseHandle(handle);
                ok
            };
            info.truncate(if ok != 0 { got as usize } else { 0 });
            Some((name, info))
        })
    }

    fn container_of(path: &[u16]) -> Option<Container> {
        let path: Vec<u16> = path.iter().copied().chain([0]).collect();
        let mut id = windows::core::GUID::zeroed();
        let mut kind = 0;
        // SAFETY: NUL-terminated path + SetupDi handles destroyed before return.
        let told = unsafe {
            let set = SetupDiCreateDeviceInfoList(std::ptr::null(), std::ptr::null_mut());
            if set == INVALID_HANDLE_VALUE as isize {
                return None;
            }
            let mut interface = SP_DEVICE_INTERFACE_DATA {
                cbSize: size_of::<SP_DEVICE_INTERFACE_DATA>() as u32,
                ..std::mem::zeroed()
            };
            let mut device = SP_DEVINFO_DATA {
                cbSize: size_of::<SP_DEVINFO_DATA>() as u32,
                ..std::mem::zeroed()
            };
            let told = SetupDiOpenDeviceInterfaceW(set, path.as_ptr(), 0, &mut interface) != 0
                && SetupDiEnumDeviceInfo(set, 0, &mut device) != 0
                && SetupDiGetDevicePropertyW(
                    set,
                    &device,
                    &DEVPKEY_Device_ContainerId,
                    &mut kind,
                    (&raw mut id).cast(),
                    size_of_val(&id) as u32,
                    std::ptr::null_mut(),
                    0,
                ) != 0;
            SetupDiDestroyDeviceInfoList(set);
            told
        };
        if told && kind == DEVPROP_TYPE_GUID {
            Container::new(id.to_u128())
        } else {
            None
        }
    }

    fn device_paths(guid: windows_sys::core::GUID) -> Vec<Vec<u16>> {
        let mut paths = Vec::new();
        // SAFETY: plain SetupDi queries into owned buffers, destroyed before return.
        unsafe {
            let set = SetupDiGetClassDevsW(
                &guid,
                std::ptr::null(),
                std::ptr::null_mut(),
                DIGCF_PRESENT | DIGCF_DEVICEINTERFACE,
            );
            if set == INVALID_HANDLE_VALUE as isize {
                return paths;
            }
            for index in 0.. {
                let mut interface = SP_DEVICE_INTERFACE_DATA {
                    cbSize: size_of::<SP_DEVICE_INTERFACE_DATA>() as u32,
                    ..std::mem::zeroed()
                };
                if SetupDiEnumDeviceInterfaces(set, std::ptr::null(), &guid, index, &mut interface)
                    == 0
                {
                    break;
                }
                let mut size = 0;
                SetupDiGetDeviceInterfaceDetailW(
                    set,
                    &interface,
                    std::ptr::null_mut(),
                    0,
                    &mut size,
                    std::ptr::null_mut(),
                );
                if size == 0 {
                    continue;
                }
                let mut buffer = vec![0u64; (size as usize).div_ceil(8)];
                let detail = buffer
                    .as_mut_ptr()
                    .cast::<SP_DEVICE_INTERFACE_DETAIL_DATA_W>();
                (*detail).cbSize = size_of::<SP_DEVICE_INTERFACE_DETAIL_DATA_W>() as u32;
                if SetupDiGetDeviceInterfaceDetailW(
                    set,
                    &interface,
                    detail,
                    size,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                ) == 0
                {
                    continue;
                }
                let start = std::ptr::addr_of!((*detail).DevicePath).cast::<u16>();
                let room = (size as usize
                    - std::mem::offset_of!(SP_DEVICE_INTERFACE_DETAIL_DATA_W, DevicePath))
                    / 2;
                let wide = std::slice::from_raw_parts(start, room);
                let end = wide.iter().position(|&c| c == 0).unwrap_or(room);
                paths.push(wide[..end].to_vec());
            }
            SetupDiDestroyDeviceInfoList(set);
        }
        paths
    }

    #[cfg(test)]
    #[test]
    fn fill_states_reuses_capacity_and_skips_silent_pads() {
        let state = PadState {
            buttons: 0x4,
            ..Default::default()
        };
        let pad = |id, state, touch_pulse| Pad {
            id,
            handle: 0,
            path: Vec::new(),
            mac: None,
            bluetooth: false,
            container: None,
            state,
            back: None,
            touch: crate::touchpad::Sample {
                pulse: touch_pulse,
                ..Default::default()
            },
            rumble: Motors::default(),
            releasing: false,
        };
        let t0 = Instant::now();
        let pads = [
            pad(1, Some(state), Some((super::UP, t0 + Duration::from_millis(80)))),
            pad(2, None, Some((super::DOWN, t0 + Duration::from_millis(80)))),
        ];
        let mut out = Vec::with_capacity(2);
        out.push((99, PadState::default()));
        let pointer = out.as_ptr();
        let capacity = out.capacity();

        let mut touch = crate::touchpad::Poll {
            track: true,
            ..Default::default()
        };
        fill_states_at(&pads, t0 + Duration::from_millis(20), &mut out, &mut touch);
        assert_eq!(touch.before, [(1, state)]);
        assert_eq!(
            out,
            [(
                1,
                PadState {
                    buttons: 0x4 | super::UP,
                    ..Default::default()
                }
            )]
        );
        assert_eq!(out.capacity(), capacity);
        assert_eq!(out.as_ptr(), pointer);

        touch.before.clear();
        fill_states_at(&pads, t0 + Duration::from_millis(80), &mut out, &mut touch);
        assert!(touch.before.is_empty());
        assert_eq!(out, [(1, state)]);
    }

    #[cfg(test)]
    #[test]
    fn usb_takes_over_from_bluetooth_unless_bluetooth_is_asked_for() {
        use super::Link;
        let pad = |mac, bluetooth| Pad {
            id: 0,
            handle: 0,
            path: Vec::new(),
            mac,
            bluetooth,
            container: (!bluetooth).then(|| Container::new(1)).flatten(),
            state: None,
            back: None,
            touch: Default::default(),
            rumble: Motors::default(),
            releasing: false,
        };
        let (ours, other) = (Some([1; 6]), Some([2; 6]));
        let pads = [pad(None, true), pad(other, true), pad(ours, true)];
        assert_eq!(twin_of(&pads, ours), Some(2));
        assert_eq!(twin_of(&pads, Some([3; 6])), None);
        assert_eq!(twin_of(&pads, None), None);
        assert!(takes_over(&pad(ours, true), false, Link::Auto));
        assert!(!takes_over(&pad(ours, true), true, Link::Auto));
        assert!(!takes_over(&pad(ours, false), true, Link::Auto));
        assert!(takes_over(&pad(ours, false), true, Link::Bluetooth));
        assert!(!takes_over(&pad(ours, true), false, Link::Bluetooth));

        let paths = [
            r"\\?\hid#vid_054c&pid_0ce6&mi_03#a",
            r"\\?\hid#{00001124-0000-1000-8000-00805f9b34fb}_vid&0002054c_pid&0ce6#c",
        ];
        let on = |id, bluetooth| Pad {
            id,
            path: paths[usize::from(bluetooth)].encode_utf16().collect(),
            ..pad(ours, bluetooth)
        };
        let wired = Container::new(1);
        assert_eq!(media_pad_of(&[on(3, true)], Link::Auto), Some(3));
        assert_eq!(media_pad_of(&[on(3, true)], Link::Usb), None);
        assert_eq!(media_pad_of(&[on(3, true), on(4, false)], Link::Auto), None);
        assert_eq!(media_pad_of(&[on(4, false), on(3, true)], Link::Bluetooth), Some(3));
        assert_eq!(speaker_pad_of(&[on(3, true), on(4, false)], Link::Auto), Some((4, wired)));
        assert_eq!(speaker_pad_of(&[on(4, false), on(5, false)], Link::Auto), None);
        assert_eq!(cabled_of(&[on(3, true), on(4, false)]), [wired.unwrap()]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_playstation_pad_is_found_by_its_device_path() {
        let usb = r"\\?\HID#VID_054C&PID_0CE6&MI_03#8&1a2b3c&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}";
        let bluetooth = concat!(
            r"\\?\hid#{00001124-0000-1000-8000-00805f9b34fb}_vid&0002054c_pid&0ce6",
            "#9&2b3c4d&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}",
        );
        let edge = r"\\?\HID#VID_054C&PID_0DF2#7&aa&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}";
        let ds4 = r"\\?\HID#VID_054C&PID_09CC#7&bb&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}";
        let xbox = r"\\?\HID#VID_045E&PID_0B13&IG_00#7&cc&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}";
        let sony_other = r"\\?\HID#VID_054C&PID_1234#7&dd&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}";
        assert_eq!(in_path(usb), Some(Sony::DualSense));
        assert_eq!(in_path(bluetooth), Some(Sony::DualSense));
        assert_eq!(in_path(edge), Some(Sony::DualSense));
        assert_eq!(in_path(ds4), Some(Sony::DualShock4));
        assert_eq!(in_path(xbox), None);
        assert_eq!(in_path(sony_other), None);
    }

    #[test]
    fn stick_center_is_exact_zero_and_ends_reach_full_deflection() {
        assert_eq!(stick_axis(128), 0.0);
        assert_eq!(stick_axis(0), -1.0);
        assert_eq!(stick_axis(255), 1.0);
        let mut report = [0u8; 64];
        report[0] = 0x01;
        report[1..5].copy_from_slice(&[128, 128, 128, 128]);
        let pad = parse(Sony::DualSense, &report, false).unwrap();
        assert_eq!((pad.left_x, pad.left_y, pad.right_x, pad.right_y), (0.0, 0.0, 0.0, 0.0));
    }

    #[test]
    fn audio_haptics_clears_disable_bit_and_reminder_keeps_it_clear() {
        let mut usb = rumble_report(Sony::DualSense, false, 48, 0, 0, Triggers::default());
        assert_eq!(usb[1] & 0x02, 0x02);
        let audio = PadAudio::new(crate::speaker::Audio::Speaker, true, Some(true));
        set_audio(Sony::DualSense, false, &mut usb, audio);
        // Critical Bug #1 fix: bit 0x02 (Disable Audio Haptics) MUST be clear!
        assert_eq!(usb[1] & 0x02, 0x00, "audio haptics must clear Disable Audio Haptics bit");
        // Speaker preamp + path + mute LED bits set cleanly.
        assert_eq!(usb[2] & 0x81, 0x81);
        assert_eq!(usb[8] & 0x38, 0x38);
        assert_eq!(usb[9], 1);
        assert_eq!(usb[38], 0x02);

        // 1 Hz USB reminder clears bit 0x02 without touching triggers or lights.
        let remind = audio_haptics_report(48, (0, 0));
        assert_eq!(remind[0], 0x02);
        assert_eq!(remind[1], 0x01);
        assert_eq!(remind[2] & 0x40, 0x40);
    }

    #[test]
    fn rumble_reports_use_ps5_motor_scaling_strong_power_and_led_brightness() {
        let r = rumble_report(Sony::DualSense, false, 48, 0xFFFF, 0x8000, Triggers::default());
        assert_eq!(r.len(), 48);
        assert_eq!(r[0], 0x02);
        assert_eq!(r[1], 0x03);
        assert_eq!(r[2], 0x40, "Strong motor power flag (0x40) must be set");
        assert_eq!(r[3], 0x7f, "((0x8000 * 0xff01) >> 24) == 0x7f");
        assert_eq!(r[4], 0xff, "((0xffff * 0xff01) >> 24) == 0xff");

        let dim = rumble_report_with_lightbar_and_brightness(
            Sony::DualSense,
            false,
            48,
            0,
            0,
            Triggers::default(),
            Some([200, 100, 0]),
            crate::imu::LedBrightness::Low,
        );
        assert_eq!(dim[43], 0x02, "common+42 LED brightness byte Low = 0x02");
        assert_eq!(&dim[45..48], &[50, 25, 0], "RGB scaled by Low (0.25x)");

        let r = rumble_report(Sony::DualShock4, false, 32, 0x1000, 0x2000, Triggers::default());
        assert_eq!(&r[..6], &[0x05, 0x01, 0x00, 0x00, 0x20, 0x10]);

        for pad in [Sony::DualSense, Sony::DualShock4] {
            for length in [78, 547] {
                let r = rumble_report(pad, true, length, 0xFFFF, 0, Triggers::default());
                assert_eq!(r.len(), length);
                let crc = crc32(&[&[0xA2], &r[..74]]);
                assert_eq!(&r[74..78], &crc.to_le_bytes());
                assert!(r[78..].iter().all(|&b| b == 0));
            }
        }
    }

    #[test]
    fn player_lights_encode_zero_to_six_wanted_stars_and_blink_at_six() {
        use std::time::Duration;
        assert_eq!(player_lights::pattern(0, Duration::ZERO), 0x00);
        assert_eq!(player_lights::pattern(1, Duration::ZERO), 0x04);
        assert_eq!(player_lights::pattern(2, Duration::ZERO), 0x0A);
        assert_eq!(player_lights::pattern(3, Duration::ZERO), 0x15);
        assert_eq!(player_lights::pattern(4, Duration::ZERO), 0x1B);
        assert_eq!(player_lights::pattern(5, Duration::ZERO), 0x1F);
        assert_eq!(player_lights::pattern(6, Duration::from_millis(100)), 0x1F);
        assert_eq!(player_lights::pattern(6, Duration::from_millis(600)), 0x00);

        let mut r = rumble_report(Sony::DualSense, false, 48, 0, 0, Triggers::default());
        set_player_lights(Sony::DualSense, false, &mut r, 0x15);
        assert_eq!(r[2] & 0x10, 0x10);
        assert_eq!(r[44], 0x15);
    }

    #[test]
    fn per_context_trigger_sides_and_always_on_stiffness_behave() {
        use crate::ps5_trigger::Intensity;
        use crate::vehicle::TriggerPlace;
        let main = Intensity::from_level(10);
        let aim = Some(Intensity::from_level(4));
        let shoot = Some(Intensity::from_level(16));
        let brake = Some(Intensity::from_level(12));
        let gas = Some(Intensity::from_level(8));
        assert_eq!(
            pick_sides(TriggerPlace::OnFoot, main, [aim, shoot, brake, gas]),
            (aim.unwrap(), shoot.unwrap())
        );
        assert_eq!(
            pick_sides(TriggerPlace::Driving, main, [aim, shoot, brake, gas]),
            (brake.unwrap(), gas.unwrap())
        );
        assert_eq!(
            pick_sides(TriggerPlace::Unsure, main, [aim, shoot, brake, gas]),
            (main, main)
        );

        let stiff = with_stiffness(Triggers::default(), Triggers::default(), 5);
        assert_eq!(stiff.left, crate::ps5_trigger::stiffness(5));
        assert_eq!(stiff.right, crate::ps5_trigger::stiffness(5));
    }

    #[test]
    fn told_retries_failed_reports_with_backoff() {
        use std::time::{Duration, Instant};
        let t0 = Instant::now();
        let base = Output {
            motors: (0, 0),
            triggers: Triggers::default(),
            lightbar: None,
            led_brightness: crate::imu::LedBrightness::High,
            audio: PadAudio::new(crate::speaker::Audio::Untouched, false, None),
            player: None,
        };
        let mut told = Told::new(base);
        let next = Output {
            motors: (0x8000, 0),
            ..base
        };
        assert!(told.due(&next, t0));
        told.sent(next, false, t0);
        assert!(!told.due(&next, t0 + Duration::from_millis(50)));
        assert!(told.due(&next, t0 + Duration::from_millis(250)));
        told.sent(next, true, t0 + Duration::from_millis(250));
        assert!(!told.due(&next, t0 + Duration::from_secs(10)));
    }

    #[test]
    fn mute_button_and_headphones_jack_bytes_decode_over_usb_and_bt() {
        let mut usb = [0u8; 64];
        usb[0] = 0x01;
        usb[10] = 0x04;
        usb[54] = 0x01;
        assert_eq!(mute_held(Sony::DualSense, &usb, false), Some(true));
        assert_eq!(headphones(Sony::DualSense, &usb, false), Some(true));

        let mut bt = [0u8; 78];
        bt[0] = 0x31;
        bt[11] = 0x00;
        bt[55] = 0x00;
        assert_eq!(mute_held(Sony::DualSense, &bt, true), Some(false));
        assert_eq!(headphones(Sony::DualSense, &bt, true), Some(false));
    }

    #[test]
    fn dualsense_reports_carry_trigger_effects() {
        let triggers = Triggers {
            right: [0x06, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
            left: [0x03, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20],
        };
        let r = rumble_report(Sony::DualSense, false, 48, 0, 0, triggers);
        assert_eq!(r[1], 0x03 | 0x04 | 0x08);
        assert_eq!(&r[11..22], &triggers.right);
        assert_eq!(&r[22..33], &triggers.left);

        let r = rumble_report(Sony::DualSense, true, 547, 0, 0, triggers);
        assert_eq!(r[3], 0x03 | 0x04 | 0x08);
        assert_eq!(&r[13..24], &triggers.right);
        assert_eq!(&r[24..35], &triggers.left);

        let r = rumble_report(Sony::DualShock4, false, 32, 0, 0, triggers);
        assert_eq!(r[1], 0x01);
        assert!(r[2..].iter().all(|&b| b == 0));
    }

    #[test]
    fn exit_release_report_releases_both_triggers_and_stops_motors() {
        let usb = release_report(Sony::DualSense, false, 48, false);
        assert_eq!(usb[0], 0x02);
        assert_eq!(usb[1], 0x03 | 0x04 | 0x08);
        assert_eq!(usb[2] & 0x04, 0);
        assert_eq!((usb[3], usb[4]), (0, 0));
        assert_eq!(&usb[11..22], &effect_off());
        assert_eq!(&usb[22..33], &effect_off());

        let bt = release_report(Sony::DualSense, true, 547, true);
        assert_eq!(bt[0], 0x31);
        assert_eq!(bt[3], 0x03 | 0x04 | 0x08);
        assert_eq!(bt[4] & 0x04, 0x04);
        assert_eq!((bt[5], bt[6]), (0, 0));
        assert_eq!(&bt[13..24], &effect_off());
        assert_eq!(&bt[24..35], &effect_off());
        assert_eq!(&bt[47..50], &LIGHTBAR_DEFAULT);
        let crc = crc32(&[&[0xA2], &bt[..74]]);
        assert_eq!(&bt[74..78], &crc.to_le_bytes());

        let ds4 = release_report(Sony::DualShock4, false, 32, false);
        assert_eq!(&ds4[..6], &[0x05, 0x01, 0x00, 0x00, 0x00, 0x00]);
    }

    #[test]
    fn lightbar_color_parser_and_character_weather_selection() {
        assert_eq!(parse_lightbar_color("off"), Some([0, 0, 0]));
        assert_eq!(parse_lightbar_color("blue"), Some(LIGHTBAR_DEFAULT));
        assert_eq!(parse_lightbar_color("#FF0080"), Some([0xFF, 0x00, 0x80]));
        assert_eq!(parse_lightbar_color("invalid"), None);

        // Weather tint wins when LightBarColor = weather (9) and no police lights.
        TEST_WEATHER.set(crate::imu::WeatherMood::Storm);
        options::set(DualSenseOption::LightBarColor, Some(9.0));
        assert_eq!(
            chosen_lightbar(std::time::Duration::ZERO),
            Some(crate::imu::WeatherMood::Storm.lightbar_rgb())
        );
        // Character override takes priority over base LightBarColor.
        TEST_CHARACTER.set(Some(DualSenseOption::LuciaLightBar));
        options::set(DualSenseOption::LuciaLightBar, Some(4.0));
        assert_eq!(
            chosen_lightbar(std::time::Duration::ZERO),
            Some(title_presets::LIGHTBAR_MAGENTA)
        );
        // Clean up globals.
        TEST_CHARACTER.set(None);
        options::set(DualSenseOption::LuciaLightBar, None);
        options::set(DualSenseOption::LightBarColor, None);
    }

    #[test]
    fn zero_strength_vibration_releases_trigger_off() {
        let zero_vib = crate::ps5_trigger::encode(crate::ps5_trigger::Trigger::Vibration {
            position: 0,
            amplitude: 0,
            frequency: 40,
        })
        .unwrap();
        assert_eq!(zero_vib, effect_off());
        let active = Triggers {
            left: [0; 11],
            right: zone_effect(0x26, 4, 54),
        };
        let released = resolve_trigger_transition(active, Triggers::default());
        assert_eq!(released.right, effect_off());
    }

    #[test]
    fn shutdown_is_idempotent_uninitialized_and_through_disconnect_with_active_trigger() {
        use std::sync::atomic::Ordering;
        use std::time::{Duration, Instant};

        let this = concat!(
            module_path!(),
            "::shutdown_is_idempotent_uninitialized_and_through_disconnect_with_active_trigger"
        );
        if !crate::alone(this, &[]) {
            return;
        }

        crate::shut_down();
        crate::shut_down();
        assert!(!stop_rumble());
        assert!(!crate::haptics::player_started_for_test());
        assert_eq!(triggers(), Triggers::default());

        RELEASING.store(false, Ordering::Release);
        crate::haptics::reset_for_test();

        let weapon = crate::ps5_trigger::encode(crate::ps5_trigger::Trigger::Weapon {
            start: 2,
            end: 6,
            strength: 8,
        })
        .unwrap();
        let active = Triggers {
            left: [0; 11],
            right: weapon,
        };
        host::insert_test_pad(9001, true);
        *HOOKED
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = active;
        set_title_lightbar(TitleBar::Lit(title_presets::LIGHTBAR_RED));
        assert_eq!(triggers(), active);
        assert_eq!(lightbar(), Some(title_presets::LIGHTBAR_RED));

        host::on_pad_disconnected(9001);
        assert!(!CONNECTED_NOW.load(Ordering::Acquire));
        assert_eq!(triggers(), Triggers::default());
        assert_eq!(lightbar(), None);
        let transition = resolve_trigger_transition(active, triggers());
        assert_eq!(transition.right, effect_off());

        crate::shut_down();
        crate::shut_down();
        assert!(!stop_rumble());

        RELEASING.store(false, Ordering::Release);
        crate::haptics::reset_for_test();
        host::insert_test_pad(9002, true);
        *HOOKED
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = active;
        let disconnector = std::thread::spawn(|| {
            std::thread::sleep(Duration::from_millis(15));
            let rel = release_report(Sony::DualSense, false, 48, true);
            assert_eq!(&rel[11..22], &effect_off());
            assert_eq!(&rel[22..33], &effect_off());
            host::on_pad_disconnected(9002);
        });
        let started = Instant::now();
        assert!(stop_rumble());
        assert!(
            started.elapsed() < Duration::from_millis(200),
            "shutdown should wake promptly when the pad finishes releasing"
        );
        disconnector.join().unwrap();
        crate::shut_down();
        assert!(!stop_rumble());
        assert_eq!(triggers(), Triggers::default());
    }
}
