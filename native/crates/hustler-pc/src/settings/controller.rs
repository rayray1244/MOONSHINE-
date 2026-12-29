// VODKA Continued, 2026-12-27. Port twinsticks' controller remaps via skuzadev (8cb94504).
// SPDX-License-Identifier: GPL-3.0-or-later
// https://git.vodka.build/skuza/vodka/pulls/19
// https://git.gtahub.st/ClemEsBot1/vodka-continued/commit/8cb94504c5146be37b8916d68f2817874227627f
//! Native changes own a complete button layout. With no native choice the
//! desktop profile supplies it, just as a seat without choices follows foot.
use super::*;
use crate::start::desktop::shortcuts::BUTTON_KEYS;
use hustler_input::options::{self as ds_options, DualSenseOption};
use hustler_input::remap::{self, Layout};

const EMPTY: Layout = [[0; 16]; 5];

/// Specification of one DualSense / Gyro / LED / speaker option shared between
/// `settings.ini` (`[controller]`) and the Native F10 `DualSense` tab.
pub(crate) struct DualSenseSpec {
    pub(crate) key: &'static str,
    pub(crate) label: &'static str,
    pub(crate) about: &'static str,
    pub(crate) option: DualSenseOption,
    pub(crate) usual: &'static str,
    pub(crate) choices: &'static [(&'static str, f32)],
}

/// Snapshot of one DualSense option for rendering the F10 `DualSense` tab.
pub(crate) struct DualSenseRow {
    pub(crate) spec: &'static DualSenseSpec,
    pub(crate) pick: Option<usize>,
}

const SWITCH: &[(&str, f32)] = &[("off", 0.0), ("on", 1.0)];
const LIGHT_BAR_COLORS: &[(&str, f32)] = &[
    ("blue", 1.0),
    ("red", 2.0),
    ("amber", 3.0),
    ("magenta", 4.0),
    ("green", 5.0),
    ("purple", 6.0),
    ("white", 7.0),
];
const LIGHT_BAR_COLOR_MODES: &[(&str, f32)] = &[
    ("blue", 1.0),
    ("red", 2.0),
    ("amber", 3.0),
    ("magenta", 4.0),
    ("green", 5.0),
    ("purple", 6.0),
    ("white", 7.0),
    ("battery", 8.0),
    ("weather", 9.0),
];
const LED_BRIGHTNESS: &[(&str, f32)] = &[("low", 0.0), ("medium", 1.0), ("high", 2.0)];
const SPEAKER_MODES: &[(&str, f32)] = &[("off", 0.0), ("on", 1.0), ("both", 2.0)];
const SPEAKER_VOLUMES: &[(&str, f32)] = &[
    ("1", 64.0),
    ("2", 68.0),
    ("3", 72.0),
    ("4", 76.0),
    ("5", 80.0),
    ("6", 84.0),
    ("7", 88.0),
    ("8", 92.0),
    ("9", 96.0),
    ("10", 100.0),
];
const MUTE_BUTTON: &[(&str, f32)] = &[("off", 0.0), ("controller speaker", 1.0)];
const CONNECTIONS: &[(&str, f32)] = &[("auto", 0.0), ("bluetooth", 1.0), ("usb", 2.0)];
const VIBRATION_LEVELS: &[(&str, f32)] = &[
    ("off", 0.0),
    ("1", 0.1),
    ("2", 0.2),
    ("3", 0.3),
    ("4", 0.4),
    ("5", 0.5),
    ("6", 0.6),
    ("7", 0.7),
    ("8", 0.8),
    ("9", 0.9),
    ("10", 1.0),
];
const HAPTICS_BOOSTS: &[(&str, f32)] = &[
    ("off", 1.0),
    ("low", 3.25),
    ("medium", 5.5),
    ("high", 7.75),
    ("max", 10.0),
];
const TRIGGER_LEVELS: &[(&str, f32)] = &[
    ("off", 0.0),
    ("1", 1.0),
    ("2", 2.0),
    ("3", 3.0),
    ("4", 4.0),
    ("5", 5.0),
    ("6", 6.0),
    ("7", 7.0),
    ("8", 8.0),
    ("9", 9.0),
    ("10", 10.0),
    ("11", 11.0),
    ("12", 12.0),
    ("13", 13.0),
    ("14", 14.0),
    ("15", 15.0),
    ("16", 16.0),
    ("17", 17.0),
    ("18", 18.0),
    ("19", 19.0),
    ("20", 20.0),
];
const STIFFNESS_LEVELS: &[(&str, f32)] = &[
    ("off", 0.0),
    ("1", 1.0),
    ("2", 2.0),
    ("3", 3.0),
    ("4", 4.0),
    ("5", 5.0),
    ("6", 6.0),
    ("7", 7.0),
    ("8", 8.0),
    ("9", 9.0),
    ("10", 10.0),
];
const GYRO_AIM_MODES: &[(&str, f32)] = &[("off", 0.0), ("while aiming", 1.0), ("always on", 2.0)];
const GYRO_SENSITIVITIES: &[(&str, f32)] = &[
    ("0.25x", 0.25),
    ("0.5x", 0.5),
    ("0.75x", 0.75),
    ("1.0x", 1.0),
    ("1.25x", 1.25),
    ("1.5x", 1.5),
    ("1.75x", 1.75),
    ("2.0x", 2.0),
    ("2.5x", 2.5),
    ("3.0x", 3.0),
    ("3.5x", 3.5),
    ("4.0x", 4.0),
];
const GYRO_RATCHETS: &[(&str, f32)] = &[
    ("off", 0.0),
    ("touchpad touch", 1.0),
    ("edge left fn", 2.0),
    ("edge right fn", 3.0),
];

pub(crate) const DUALSENSE_COUNT: usize = DualSenseOption::COUNT;

pub(crate) const DUALSENSE: [DualSenseSpec; DUALSENSE_COUNT] = [
    DualSenseSpec {
        key: "controller_light_bar",
        label: "Light bar effect",
        about: "Police lights on the light bar. Off keeps your Light bar color on at all times. Also works with DualShock 4.",
        option: DualSenseOption::LightBar,
        usual: "on",
        choices: SWITCH,
    },
    DualSenseSpec {
        key: "controller_light_bar_color",
        label: "Light bar color",
        about: "Light bar color or dynamic battery / weather tint outside police chases. Also works with DualShock 4.",
        option: DualSenseOption::LightBarColor,
        usual: "controller's own",
        choices: LIGHT_BAR_COLOR_MODES,
    },
    DualSenseSpec {
        key: "controller_led_brightness",
        label: "LED brightness",
        about: "DualSense: brightness of the light bar and player indicator lights.",
        option: DualSenseOption::LedBrightness,
        usual: "high",
        choices: LED_BRIGHTNESS,
    },
    DualSenseSpec {
        key: "controller_light_bar_jason",
        label: "Jason's light bar color",
        about: "Instead of Light bar color while playing Jason. Police lights still win. Also works with DualShock 4.",
        option: DualSenseOption::JasonLightBar,
        usual: "light bar color",
        choices: LIGHT_BAR_COLORS,
    },
    DualSenseSpec {
        key: "controller_light_bar_lucia",
        label: "Lucia's light bar color",
        about: "Instead of Light bar color while playing Lucia. Police lights still win. Also works with DualShock 4.",
        option: DualSenseOption::LuciaLightBar,
        usual: "light bar color",
        choices: LIGHT_BAR_COLORS,
    },
    DualSenseSpec {
        key: "controller_wanted_stars",
        label: "Wanted stars on player lights",
        about: "DualSense: player lights show 0-6 wanted stars. All off with none, all five blink at six stars.",
        option: DualSenseOption::WantedStars,
        usual: "off",
        choices: SWITCH,
    },
    DualSenseSpec {
        key: "controller_speaker",
        label: "Controller speaker",
        about: "DualSense USB: phone, calls, GPS and police radio on its speaker, or main output too. Off with headset plugged in.",
        option: DualSenseOption::Speaker,
        usual: "on",
        choices: SPEAKER_MODES,
    },
    DualSenseSpec {
        key: "controller_speaker_volume",
        label: "Controller speaker volume",
        about: "DualSense: how loud its built-in speaker is, 1 to 10. Needs Controller speaker on.",
        option: DualSenseOption::SpeakerVolume,
        usual: "10",
        choices: SPEAKER_VOLUMES,
    },
    DualSenseSpec {
        key: "controller_mute_button",
        label: "Mute button",
        about: "DualSense: pressing Mute routes speaker sounds to main output or back. Orange LED lights while muted.",
        option: DualSenseOption::MuteButton,
        usual: "off",
        choices: MUTE_BUTTON,
    },
    DualSenseSpec {
        key: "controller_speaker_phone",
        label: "Controller phone and GPS",
        about: "DualSense: phone UI, calls and GPS play on the controller speaker. Needs Controller speaker on.",
        option: DualSenseOption::PhoneSpeaker,
        usual: "on",
        choices: SWITCH,
    },
    DualSenseSpec {
        key: "controller_cop_scanner",
        label: "Controller cop scanner",
        about: "DualSense: the police radio scanner plays on the controller speaker. Needs Controller speaker on.",
        option: DualSenseOption::CopScanner,
        usual: "on",
        choices: SWITCH,
    },
    DualSenseSpec {
        key: "controller_connection",
        label: "Controller connection",
        about: "Auto: USB if plugged in, else Bluetooth. Bluetooth: wireless only. USB: no haptics or speaker without cable.",
        option: DualSenseOption::Connection,
        usual: "auto",
        choices: CONNECTIONS,
    },
    DualSenseSpec {
        key: "controller_vibration_strength",
        label: "Vibration strength",
        about: "DualSense vibration on top of the game's setting (off there is off here). Low Windows volume weakens USB haptics.",
        option: DualSenseOption::VibrationStrength,
        usual: "10",
        choices: VIBRATION_LEVELS,
    },
    DualSenseSpec {
        key: "controller_haptics_boost",
        label: "Haptics boost",
        about: "DualSense USB and Bluetooth. Boosts HD haptics above PS5 strength, up to Xbox-class punch at Max.",
        option: DualSenseOption::HapticsBoost,
        usual: "off",
        choices: HAPTICS_BOOSTS,
    },
    DualSenseSpec {
        key: "controller_trigger_strength",
        label: "Trigger strength",
        about: "DualSense adaptive trigger force: 10 matches PS5; 11-20 is stronger than PS5 and uses more battery.",
        option: DualSenseOption::TriggerStrength,
        usual: "10",
        choices: TRIGGER_LEVELS,
    },
    DualSenseSpec {
        key: "controller_trigger_aim",
        label: "Aim trigger",
        about: "L2 on foot and as a passenger. Default matches Trigger strength. Above 10 is stronger than PS5.",
        option: DualSenseOption::AimTrigger,
        usual: "match trigger strength",
        choices: TRIGGER_LEVELS,
    },
    DualSenseSpec {
        key: "controller_trigger_shoot",
        label: "Shoot trigger",
        about: "R2 on foot and as a passenger. Default matches Trigger strength. Above 10 is stronger than PS5.",
        option: DualSenseOption::ShootTrigger,
        usual: "match trigger strength",
        choices: TRIGGER_LEVELS,
    },
    DualSenseSpec {
        key: "controller_trigger_brake",
        label: "Brake trigger",
        about: "L2 in the driver's seat of any vehicle. Default matches Trigger strength. Above 10 is stronger than PS5.",
        option: DualSenseOption::BrakeTrigger,
        usual: "match trigger strength",
        choices: TRIGGER_LEVELS,
    },
    DualSenseSpec {
        key: "controller_trigger_gas",
        label: "Gas trigger",
        about: "R2 in the driver's seat of any vehicle. Default matches Trigger strength. Above 10 is stronger than PS5.",
        option: DualSenseOption::GasTrigger,
        usual: "match trigger strength",
        choices: TRIGGER_LEVELS,
    },
    DualSenseSpec {
        key: "controller_trigger_stiffness",
        label: "Always on stiffness",
        about: "Steady resistance on both triggers, 10 is full. Adds to light game effects. Off in menus, map and F10.",
        option: DualSenseOption::AlwaysOnStiffness,
        usual: "off",
        choices: STIFFNESS_LEVELS,
    },
    DualSenseSpec {
        key: "controller_touchpad_split",
        label: "Touchpad split click",
        about: "Click left half for Map (View) and right half for Pause (Menu). Also works with DualShock 4.",
        option: DualSenseOption::TouchpadSplit,
        usual: "off",
        choices: SWITCH,
    },
    DualSenseSpec {
        key: "controller_gyro_aim",
        label: "Gyro aiming",
        about: "DualSense: 1:1 gravity-projected 6-axis gyroscope camera aiming while aiming (L2) or always on.",
        option: DualSenseOption::GyroAim,
        usual: "off",
        choices: GYRO_AIM_MODES,
    },
    DualSenseSpec {
        key: "controller_gyro_sensitivity",
        label: "Gyro sensitivity",
        about: "DualSense: gyroscope camera turn speed multiplier, from 0.25x to 4.0x real-world rotation.",
        option: DualSenseOption::GyroSensitivity,
        usual: "1.0x",
        choices: GYRO_SENSITIVITIES,
    },
    DualSenseSpec {
        key: "controller_gyro_invert_y",
        label: "Invert gyro Y axis",
        about: "DualSense: tilting the controller up looks down.",
        option: DualSenseOption::GyroInvertY,
        usual: "off",
        choices: SWITCH,
    },
    DualSenseSpec {
        key: "controller_gyro_ratchet",
        label: "Gyro pause / ratchet",
        about: "DualSense: pauses gyro aiming while held so you can recenter your hands without drifting.",
        option: DualSenseOption::GyroRatchet,
        usual: "off",
        choices: GYRO_RATCHETS,
    },
    DualSenseSpec {
        key: "controller_gyro_steering",
        label: "Gyro steering",
        about: "DualSense: tilt the controller like a steering wheel in cars, boats and aircraft during gameplay.",
        option: DualSenseOption::GyroSteering,
        usual: "off",
        choices: SWITCH,
    },
];
const VALUES: [&str; 16] = [
    "cross / A",
    "circle / B",
    "square / X",
    "triangle / Y",
    "L1 / LB",
    "R1 / RB",
    "L2 / LT",
    "R2 / RT",
    "L3 / LS",
    "R3 / RS",
    "d-pad up",
    "d-pad down",
    "d-pad left",
    "d-pad right",
    "options / Menu",
    "touchpad click / View",
];

fn position(key: &str) -> Option<(usize, usize)> {
    key.strip_prefix("controller_remap_")?;
    BUTTON_KEYS.iter().enumerate().find_map(|(set, row)| {
        row.iter().position(|&k| k == key).map(|at| (set, at))
    })
}

fn dualsense_index(key: &str) -> Option<usize> {
    DUALSENSE.iter().position(|spec| spec.key == key)
}

pub(crate) fn has_dualsense(key: &str) -> bool {
    dualsense_index(key).is_some()
}

pub(super) fn known(key: &str) -> bool {
    position(key).is_some() || has_dualsense(key)
}

fn parse_dualsense_choice(spec: &DualSenseSpec, raw: &str) -> Option<Option<usize>> {
    let text = raw.trim();
    if text.eq_ignore_ascii_case("default") {
        return Some(None);
    }
    if let Some(i) = spec.choices.iter().position(|&(name, _)| name.eq_ignore_ascii_case(text)) {
        return Some(Some(i));
    }
    // Accept common boolean aliases for binary on/off switches.
    if spec.choices == SWITCH {
        if matches!(text.to_ascii_lowercase().as_str(), "true" | "yes") {
            return Some(Some(1));
        }
        if matches!(text.to_ascii_lowercase().as_str(), "false" | "no") {
            return Some(Some(0));
        }
    }
    // Numeric fallback matches Normal's INI numeric serialization.
    let n = text.strip_suffix('x').or_else(|| text.strip_suffix('X')).unwrap_or(text).parse::<f32>().ok()?;
    if !n.is_finite() {
        return None;
    }
    spec.choices.iter().position(|&(_, val)| (val - n).abs() < 1e-4).map(Some)
}

fn read_dualsense(file: &file::File) -> [Option<usize>; DUALSENSE_COUNT] {
    let mut values = [None; DUALSENSE_COUNT];
    for e in file.entries() {
        let Some(idx) = dualsense_index(e.key) else { continue };
        match parse_dualsense_choice(&DUALSENSE[idx], e.value) {
            Some(pick) => values[idx] = pick,
            None => tracing::warn!("settings: invalid {} value `{}` on line {}", e.key, e.value, e.line),
        }
    }
    values
}

fn read_layout(file: &file::File) -> Layout {
    let mut layout = EMPTY;
    for e in file.entries() {
        let Some((set, at)) = position(e.key) else { continue };
        let choice = VALUES.iter().position(|s| s.eq_ignore_ascii_case(e.value)).or_else(|| {
            let n = e.value.parse::<f64>().ok()?;
            (0..16).find(|&i| (i as f64 + 1.0 - n).abs() < 1e-4)
        });
        if let Some(i) = choice {
            layout[set][at] = i as u8 + 1;
        } else if e.value.eq_ignore_ascii_case("default") {
            layout[set][at] = 0;
        } else {
            tracing::warn!("settings: invalid controller button on line {}", e.line);
        }
    }
    layout
}

#[derive(Clone, Copy)]
pub(super) struct Buttons {
    native: Layout,
    desktop: Option<Layout>,
    dualsense: [Option<usize>; DUALSENSE_COUNT],
}

impl Default for Buttons {
    fn default() -> Self {
        Self { native: EMPTY, desktop: None, dualsense: [None; DUALSENSE_COUNT] }
    }
}

impl Buttons {
    pub(super) fn load(file: &file::File, desktop: Option<Layout>) -> Self {
        Self { native: read_layout(file), desktop, dualsense: read_dualsense(file) }
    }

    fn current(&self) -> Layout {
        if self.native == EMPTY { self.desktop.unwrap_or(EMPTY) } else { self.native }
    }

    fn bind(&self, seat: Option<usize>, action: usize, at: usize) -> Layout {
        let current = self.current();
        let next = moved(current, seat, action, at);
        if (0..next.len()).all(|set| remap::presses(&next, set) == remap::presses(&current, set)) {
            // Resetting an unchanged action must not stop desktop inheritance.
            self.native
        } else {
            next
        }
    }

    fn reset(&self, follow: bool) -> Result<Layout, String> {
        match (self.desktop, follow) {
            (None, true) => Err("No separate desktop layout.".into()),
            (Some(_), false) => Ok([std::array::from_fn(|i| i as u8 + 1); 5]),
            _ => Ok(EMPTY),
        }
    }

    pub(super) fn publish(&self) {
        remap::publish(&self.current());
        for (spec, &pick) in DUALSENSE.iter().zip(&self.dualsense) {
            ds_options::set(spec.option, pick.map(|i| spec.choices[i].1));
        }
    }

    fn save(&self, path: &Path, next: &Layout) -> std::io::Result<()> {
        let before = read(path)?;
        let mut file = file::File::parse(&before.clone().unwrap_or_else(file::default_text));
        if read_layout(&file) != self.native {
            return Err(std::io::Error::other("Controller layout changed on disk. Restart to load it."));
        }
        for (set, keys) in BUTTON_KEYS.iter().enumerate() {
            for (i, key) in keys.iter().enumerate() {
                let value = next[set][i];
                if self.native[set][i] != value {
                    let text = if value == 0 { "default" } else { VALUES[usize::from(value - 1)] };
                    file.set_in(key, text, "controller");
                }
            }
        }
        write(path, before.as_deref(), &file.text())
    }
}

pub(crate) fn has_desktop() -> bool {
    state().as_ref().is_some_and(|s| s.buttons.desktop.is_some())
}

pub(crate) fn layout() -> Layout {
    state().as_ref().map_or(EMPTY, |s| s.buttons.current())
}

// As in Normal, split the seats before making a change. Move the displaced
// action back onto the old button(s) so a swap cannot strand it.
fn moved(mut next: Layout, seat: Option<usize>, action: usize, at: usize) -> Layout {
    let foot = remap::presses(&next, 0).map(|to| to as u8 + 1);
    for row in &mut next[1..] {
        if *row == [0; 16] {
            *row = foot;
        }
    }
    for set in 0..next.len() {
        if seat.is_some_and(|s| s != set) {
            continue;
        }
        let presses = remap::presses(&next, set);
        let before = presses[at];
        let mut assign = |from: usize, to: usize| {
            next[set][from] = if set == 0 && from == to { 0 } else { to as u8 + 1 };
        };
        for (from, &to) in presses.iter().enumerate() {
            if from != at && to == action {
                assign(from, if before == action { from } else { before });
            }
        }
        if before != action {
            assign(at, action);
        }
    }
    next
}

fn change(edit: impl FnOnce(&Buttons) -> Result<Layout, String>) -> Result<(), String> {
    let _one = SAVE.lock().unwrap_or_else(PoisonError::into_inner);
    let (buttons, path) = {
        let guard = state();
        let s = guard.as_ref().ok_or("Settings unavailable.")?;
        if s.unread.is_some() {
            return Err("Cannot read settings.ini.".into());
        }
        (s.buttons, s.path.clone())
    };
    let next = edit(&buttons)?;
    if next == buttons.native {
        return Ok(());
    }
    buttons.save(&path, &next).map_err(|e| e.to_string())?;
    if let Some(s) = state().as_mut() {
        s.buttons.native = next;
        s.buttons.publish();
    }
    Ok(())
}

pub(crate) fn bind(seat: Option<usize>, action: usize, at: usize) -> Result<(), String> {
    change(|buttons| Ok(buttons.bind(seat, action, at)))
}

pub(crate) fn reset(follow: bool) -> Result<(), String> {
    change(|buttons| buttons.reset(follow))
}

pub(crate) fn dualsense_rows() -> Vec<DualSenseRow> {
    let picks = state().as_ref().map_or([None; DUALSENSE_COUNT], |s| s.buttons.dualsense);
    DUALSENSE
        .iter()
        .zip(picks)
        .map(|(spec, pick)| DualSenseRow { spec, pick })
        .collect()
}

pub(crate) fn set_dualsense(key: &str, to: usize) -> Result<(), String> {
    let idx = dualsense_index(key).ok_or_else(|| format!("unknown DualSense setting `{key}`"))?;
    let spec = &DUALSENSE[idx];
    let pick = match to {
        0 => None,
        n if n <= spec.choices.len() => Some(n - 1),
        _ => return Err("it has no such choice".into()),
    };
    let text = pick.map_or("default", |i| spec.choices[i].0);
    let value = pick.map(|i| spec.choices[i].1);

    let path = {
        let mut guard = state();
        let s = guard.as_mut().ok_or("Settings unavailable.")?;
        s.buttons.dualsense[idx] = pick;
        ds_options::set(spec.option, value);
        tracing::info!("settings: {key} = {text}");
        if s.unread.is_some() {
            return Err("it counts until the game ends; it is not kept: cannot read settings.ini".into());
        }
        s.path.clone()
    };

    let _one = SAVE.lock().unwrap_or_else(PoisonError::into_inner);
    let before = read(&path).map_err(|e| format!("it counts until the game ends; it is not kept: {e}"))?;
    let mut file = file::File::parse(&before.clone().unwrap_or_else(file::default_text));
    // Re-read the latest value under SAVE lock so rapid changes always persist the last selection.
    let latest = state()
        .as_ref()
        .and_then(|s| s.buttons.dualsense[idx])
        .map_or("default", |i| spec.choices[i].0);
    file.set_in(key, latest, "controller");
    write(&path, before.as_deref(), &file.text())
        .map_err(|e| format!("it counts until the game ends; it is not kept: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_and_standalone_profiles_cannot_clear_buttons_by_following_themselves() {
        let file = file::File::parse("controller_remap_cross=4");
        let shared = Buttons::load(&file, None);
        assert!(shared.reset(true).is_err());
        assert_eq!(shared.current()[0][0], 4);
        assert_eq!(shared.reset(false).unwrap(), EMPTY);
        let separate = Buttons::load(&file, Some(EMPTY));
        assert_eq!(separate.reset(true).unwrap(), EMPTY);
        assert_eq!(separate.reset(false).unwrap()[0][0], 1);
    }

    #[test]
    fn choosing_the_current_button_does_not_pin_the_desktop_layout() {
        let mut desktop = EMPTY;
        desktop[0][0] = 4;
        desktop[0][3] = 1;
        let buttons = Buttons { desktop: Some(desktop), native: EMPTY, ..Buttons::default() };
        assert_eq!(buttons.bind(Some(0), 0, 3), EMPTY);
        assert_eq!(buttons.bind(None, 15, 15), EMPTY);
        assert_ne!(buttons.bind(Some(1), 0, 0), EMPTY);
    }

    #[test]
    fn a_swap_freezes_the_other_seats_and_shared_actions_move_in_every_seat() {
        let mut start = EMPTY;
        start[0][0] = 4;
        start[0][3] = 1;
        start[2][4] = 6;
        let next = moved(start, Some(0), 0, 2);
        assert_eq!(remap::presses(&next, 0)[..4], [3, 1, 0, 2]);
        for seat in 1..5 {
            assert_eq!(remap::presses(&start, seat), remap::presses(&next, seat));
        }
        let all = moved(next, None, 15, 7);
        for seat in 0..5 {
            assert_eq!(remap::presses(&all, seat)[7], 15);
            assert_eq!(remap::presses(&all, seat)[15], 7);
        }
    }

    #[test]
    fn invalid_values_do_not_hide_valid_lines_and_a_stale_save_changes_nothing() {
        let mut text = String::from("[controller]\r\n; keep\r\nother = kept\r\n");
        for (i, key) in BUTTON_KEYS[0].iter().enumerate() {
            text.push_str(&format!("{key}={}\r\n{key}=invalid\r\n", i + 1));
        }
        let buttons = Buttons::load(&file::File::parse(&text), None);
        assert_eq!(buttons.native[0], std::array::from_fn(|i| i as u8 + 1));
        let path = std::env::temp_dir().join(format!("native-pad-{}.ini", std::process::id()));
        let mut file = std::fs::File::create_new(&path).unwrap();
        std::io::Write::write_all(&mut file, text.as_bytes()).unwrap();
        drop(file);
        let next = moved(buttons.current(), Some(0), 3, 0);
        buttons.save(&path, &next).unwrap();
        let saved = std::fs::read_to_string(&path).unwrap();
        assert!(saved.contains("; keep\r\nother = kept\r\n"));
        assert_eq!(read_layout(&file::File::parse(&saved)), next);
        assert!(buttons.save(&path, &EMPTY).is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), saved);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn dualsense_specs_cover_every_option_with_fit_labels_and_unique_keys() {
        assert_eq!(DUALSENSE.len(), DualSenseOption::COUNT);
        let mut seen_opts = [false; DualSenseOption::COUNT];
        for (i, spec) in DUALSENSE.iter().enumerate() {
            assert!(!DUALSENSE[..i].iter().any(|o| o.key == spec.key), "duplicate key {}", spec.key);
            assert!(known(spec.key) && has_dualsense(spec.key), "{}", spec.key);
            assert!(spec.label.chars().count() < 32, "label too long: {}", spec.label);
            assert!(spec.about.len() <= 148, "about too long for {}: {}", spec.key, spec.about.len());
            assert!(!spec.choices.is_empty(), "{}", spec.key);
            let slot = spec.option as usize;
            assert!(!seen_opts[slot], "duplicate DualSenseOption {:?}", spec.option);
            seen_opts[slot] = true;
        }
        assert!(seen_opts.iter().all(|&seen| seen));
    }

    #[test]
    fn dualsense_ini_parses_text_numeric_aliases_and_publishes_live() {
        let text = "\
[controller]
controller_light_bar = off
controller_light_bar_color = weather
controller_led_brightness = low
controller_wanted_stars = true
controller_speaker = both
controller_speaker_volume = 10
controller_mute_button = controller speaker
controller_connection = usb
controller_vibration_strength = 0.5
controller_haptics_boost = max
controller_trigger_strength = 15
controller_trigger_aim = 0
controller_trigger_stiffness = 7
controller_touchpad_split = on
controller_gyro_aim = while aiming
controller_gyro_sensitivity = 1.75
controller_gyro_invert_y = yes
controller_gyro_ratchet = touchpad touch
controller_gyro_steering = 1
controller_gyro_aim = invalid_ignored
";
        let buttons = Buttons::load(&file::File::parse(text), None);
        buttons.publish();
        assert_eq!(ds_options::chosen(DualSenseOption::LightBar), Some(0.0));
        assert_eq!(ds_options::chosen(DualSenseOption::LightBarColor), Some(9.0));
        assert_eq!(ds_options::chosen(DualSenseOption::LedBrightness), Some(0.0));
        assert_eq!(ds_options::chosen(DualSenseOption::WantedStars), Some(1.0));
        assert_eq!(ds_options::chosen(DualSenseOption::Speaker), Some(2.0));
        assert_eq!(ds_options::chosen(DualSenseOption::SpeakerVolume), Some(100.0));
        assert_eq!(ds_options::chosen(DualSenseOption::MuteButton), Some(1.0));
        assert_eq!(ds_options::chosen(DualSenseOption::Connection), Some(2.0));
        assert_eq!(ds_options::chosen(DualSenseOption::VibrationStrength), Some(0.5));
        assert_eq!(ds_options::chosen(DualSenseOption::HapticsBoost), Some(10.0));
        assert_eq!(ds_options::chosen(DualSenseOption::TriggerStrength), Some(15.0));
        assert_eq!(ds_options::chosen(DualSenseOption::AimTrigger), Some(0.0));
        assert_eq!(ds_options::chosen(DualSenseOption::AlwaysOnStiffness), Some(7.0));
        assert_eq!(ds_options::chosen(DualSenseOption::TouchpadSplit), Some(1.0));
        assert_eq!(ds_options::chosen(DualSenseOption::GyroAim), Some(1.0));
        assert_eq!(ds_options::chosen(DualSenseOption::GyroSensitivity), Some(1.75));
        assert_eq!(ds_options::chosen(DualSenseOption::GyroInvertY), Some(1.0));
        assert_eq!(ds_options::chosen(DualSenseOption::GyroRatchet), Some(1.0));
        assert_eq!(ds_options::chosen(DualSenseOption::GyroSteering), Some(1.0));
        // Reset global atomic state back to defaults so other tests see a clean slate.
        Buttons::default().publish();
        assert_eq!(ds_options::chosen(DualSenseOption::GyroAim), None);
        assert_eq!(ds_options::chosen(DualSenseOption::LightBar), None);
    }
}
