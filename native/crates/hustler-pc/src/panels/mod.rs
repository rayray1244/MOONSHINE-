// VODKA Continued, 2026-12-27. Match Normal's shared View binding and split click (8cb94504, 9cc2bd79).
// VODKA Continued, 2026-12-27. Port twinsticks' touchpad controls via skuzadev (9cc2bd79).
// VODKA Continued, 2026-12-27. Port twinsticks' DualSense Edge controls via skuzadev (8cb94504).
// VODKA Continued, 2026-12-27. Port twinsticks' controller remaps via skuzadev (8cb94504).
// VODKA Continued, 2026-12-27. Share processed and pending pipeline counts with the progress bar.
// VODKA Continued, 2026-12-27. Port the performance advisor and F11 from main (f71bf6b6).
// VODKA Continued, 2026-12-27. Preview native menu and overlay appearance changes.
// VODKA Continued, 2026-12-27. Cycle the saved overlay on the panel thread.
// VODKA Continued, 2026-12-27. Route the active settings menu key.
// VODKA Continued, 2026-12-27. Route overlay and first-person keys from native settings.
// VODKA Continued, 2026-12-26. Refresh frame generation status while its setting is selected.
// VODKA Continued, 2026-12-26. Report unavailable NVIDIA settings in the Picture menu.
//! Panels of ours over the picture (`docs/PC_RENDER.md`, "Panels"): how the game runs (F9 by default) and the player's settings (F10 by default).
//!
//! A thread of its own has them. It hears the keys from the window, reads the pads while the menu is open, does what the player wants, and paints a
//! panel anew when something on it has changed. The renderer asks with every picture what lies over it: a look at one number as long as nothing does.
mod advisor;
mod controller;
mod controls;
mod figures;
mod load;
mod menu;
mod page;
mod paint;
mod progress;
pub(crate) mod waiting;

use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering::*};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use hustler_input::{mnk, pad};
use larp_overlay::Picture;
use larp_overlay::achievements::{
    AchievementHub, TOAST_SIZE, ToastAnim, ToastCorner, ToastItem, ToastSettings, apply_alpha,
    play_chime, toast_origin, toast_picture_scaled,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{MAPVK_VSC_TO_VK_EX, MapVirtualKeyW};
use windows_sys::Win32::UI::WindowsAndMessaging::{WM_CHAR, WM_KEYDOWN, WM_KEYUP, WM_SYSCHAR, WM_SYSKEYDOWN, WM_SYSKEYUP};

use crate::{render, settings};
use figures::Figures;
use load::Load;
use menu::{Act, Do, Is, Item, Leaf, Menu};
use page::Page;

/// A panel as it lies over a picture.
pub(crate) struct Pane {
    /// Its upper left corner in the picture.
    pub(crate) at: [u32; 2],
    pub(crate) size: [u32; 2],
    /// Row by row: blue in the lowest byte, green, red, and how much it covers. The colours are multiplied by that.
    pub(crate) texels: Vec<u32>,
}

/// The menu is open.
static OPEN: AtomicBool = AtomicBool::new(false);
/// How much there is of the figures: none, how fast the game runs, all.
static FIGURES: AtomicU8 = AtomicU8::new(0);
static ALERTS: AtomicU8 = AtomicU8::new(1);
/// The size of the pictures the panels lie over: width, height.
static PICTURE: AtomicU64 = AtomicU64::new(0);
/// Something lies over them.
static ANY: AtomicBool = AtomicBool::new(false);
static PANES: Mutex<Vec<Arc<Pane>>> = Mutex::new(Vec::new());
static THREAD: OnceLock<Sender<Event>> = OnceLock::new();

/// What the thread hears of.
enum Event {
    Alert,
    Restyle,
    /// Process every hotkey press in order, including during a pending menu edit.
    Cycle,
    /// The menu was opened or closed, there are more or fewer figures, or the picture has another size.
    Changed,
    /// An Xbox achievement toast was queued for display.
    Toast,
    /// A key went down while the menu is open; again and again as long as it is held.
    Key { vk: u8, again: bool },
}

fn lock<T>(of: &Mutex<T>) -> MutexGuard<'_, T> {
    of.lock().unwrap_or_else(PoisonError::into_inner)
}

fn tell(event: Event) {
    if let Some(thread) = THREAD.get() {
        let _ = thread.send(event);
    }
}

/// Begins the thread that has the panels. Without it there are none, and the game runs as well.
pub fn install() {
    let (say, heard) = channel();
    match std::thread::Builder::new().name("pc-panels".into()).spawn(move || Panels::default().run(&heard)) {
        Ok(_) => _ = THREAD.set(say),
        Err(e) => tracing::warn!("panels: there are none: {e}"),
    }
    // Settings are loaded before the worker starts.
    if FIGURES.load(Relaxed) != 0 || AchievementHub::global().pending_toast_count() > 0 {
        tell(Event::Changed);
    }
}

/// Wake the panel thread when an achievement toast is queued.
pub(crate) fn wake_toast() {
    tell(Event::Toast);
}

/// Wake the worker even if a scene script changed an otherwise static menu.
pub(crate) fn restyle() {
    tell(Event::Restyle);
}

pub(crate) fn set_alerts(mode: u8) {
    if ALERTS.swap(mode, Relaxed) != mode {
        tell(Event::Changed);
    }
}

pub(crate) fn set_overlay(mode: u8) {
    if FIGURES.swap(mode, Relaxed) != mode {
        tell(Event::Changed);
    }
}

/// The menu is open: pads, keys and the mouse are its own.
pub fn open() -> bool {
    OPEN.load(Relaxed)
}

/// What lies over a picture of this size.
pub(crate) fn over(size: [u32; 2]) -> Vec<Arc<Pane>> {
    let picture = u64::from(size[0]) << 32 | u64::from(size[1]);
    if PICTURE.load(Relaxed) != picture {
        PICTURE.store(picture, Relaxed);
        tell(Event::Changed);
    }
    if ANY.load(Acquire) { lock(&PANES).clone() } else { Vec::new() }
}

/// Whom a message for the game's window is for.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum For {
    /// The game and Windows.
    Windows,
    /// It belongs to a panel, and nothing comes of it.
    Nobody,
    /// More or fewer figures.
    Figures,
    /// The menu opens or closes.
    Opening,
    /// A key that went down for the menu.
    Menu,
}

/// ... with the menu `open` or not.
fn meant(message: u32, wparam: usize, lparam: isize, open: bool) -> For {
    route(message, wparam, lparam, open, mnk::menu_key(), mnk::panel_key(), open && mnk::capturing_rebind())
}

fn route(message: u32, wparam: usize, lparam: isize, open: bool, menu: u8, panel: u8, capturing: bool) -> For {
    const ALT: isize = 1 << 29;
    const F4: usize = 0x73;
    const PRINT_SCREEN: usize = 0x2c;
    // Page Up and Page Down turn pages in the open menu. Let rebind capture
    // explain a reserved key instead of accidentally changing the overlay.
    let figures = panel != 0 && wparam == usize::from(panel) && !(open && (capturing || matches!(panel, 0x21 | 0x22)));
    match (wparam, message) {
        (F4, WM_SYSKEYDOWN) if lparam & ALT != 0 => For::Windows,
        (_, WM_KEYUP | WM_SYSKEYUP) if wparam == usize::from(menu) => For::Nobody,
        (_, WM_KEYDOWN | WM_SYSKEYDOWN) if wparam == usize::from(menu) => For::Opening,
        // Windows may deliver Print Screen only on release. Handle it once even when both arrive.
        (PRINT_SCREEN, WM_KEYDOWN | WM_SYSKEYDOWN) if panel as usize == PRINT_SCREEN => For::Nobody,
        (PRINT_SCREEN, WM_KEYUP | WM_SYSKEYUP) if panel as usize == PRINT_SCREEN => {
            if open && capturing { For::Menu } else { For::Figures }
        }
        (_, WM_KEYUP | WM_SYSKEYUP) if figures => For::Nobody,
        (_, WM_KEYDOWN | WM_SYSKEYDOWN) if figures => For::Figures,
        (_, WM_KEYUP | WM_SYSKEYUP | WM_CHAR | WM_SYSCHAR) if open => For::Nobody,
        (_, WM_KEYDOWN | WM_SYSKEYDOWN) if open => For::Menu,
        _ => For::Windows,
    }
}

/// A message for the game's window. True: it was for a panel, and Windows has nothing more to do with it.
pub(crate) fn message(message: u32, wparam: usize, lparam: isize) -> bool {
    const STILL_DOWN: isize = 1 << 30;
    if THREAD.get().is_none() {
        return false;
    }
    let again = matches!(message, WM_KEYDOWN | WM_SYSKEYDOWN) && lparam & STILL_DOWN != 0;
    if wparam == 0x7a && matches!(message, WM_KEYUP | WM_SYSKEYUP) && mnk::ALERT_KEY.release() {
        return true;
    }
    match meant(message, wparam, lparam, open()) {
        // The overlay shortcut, menu and rebind capture all get first refusal.
        For::Windows if wparam == 0x7a && matches!(message, WM_KEYDOWN | WM_SYSKEYDOWN) => {
            if again {
                return mnk::ALERT_KEY.reserved();
            }
            if !mnk::ALERT_KEY.press() {
                return false;
            }
            tell(Event::Alert);
        }
        For::Windows => return false,
        For::Figures if !again => tell(Event::Cycle),
        For::Opening if !again => {
            OPEN.fetch_xor(true, Relaxed);
            tell(Event::Changed);
        }
        For::Menu => tell(Event::Key { vk: which(wparam, lparam), again }),
        For::Nobody | For::Figures | For::Opening => {}
    }
    true
}

/// The key that went down: of those there are two of, which one.
fn which(wparam: usize, lparam: isize) -> u8 {
    const EXTENDED: isize = 1 << 24;
    const SHIFT: usize = 0x10;
    const CONTROL: usize = 0x11;
    const ALT: usize = 0x12;
    let right = lparam & EXTENDED != 0;
    match wparam {
        // SAFETY: a plain question.
        SHIFT => match unsafe { MapVirtualKeyW((lparam >> 16 & 0xff) as u32, MAPVK_VSC_TO_VK_EX) } {
            0xa1 => 0xa1,
            _ => 0xa0,
        },
        CONTROL => 0xa2 + u8::from(right),
        ALT => 0xa4 + u8::from(right),
        other => other as u8,
    }
}

/// What a key wants of the menu. (Held down, only the ones that go somewhere do it again.)
fn wanted(vk: u8, again: bool) -> Option<Do> {
    let what = match vk {
        0x26 => Do::Up,
        0x28 => Do::Down,
        0x25 => Do::Left,
        0x27 => Do::Right,
        0x0d => Do::Enter,
        0x1b => Do::Back,
        0x21 => Do::LeafBefore,
        0x22 | 0x09 => Do::LeafAfter,
        _ => return None,
    };
    (!again || matches!(what, Do::Up | Do::Down | Do::Left | Do::Right)).then_some(what)
}

/// The pads as the menu uses them: what goes down counts, and a direction that is held counts again and again.
#[derive(Default)]
struct Pads {
    held: Option<u32>,
    again: Option<(u32, Instant)>,
}

impl Pads {
    const DIRECTIONS: u32 = pad::UP | pad::DOWN | pad::LEFT | pad::RIGHT;
    const FIRST: Duration = Duration::from_millis(350);
    const EVERY: Duration = Duration::from_millis(90);

    /// The buttons that are pressed; the left stick is the four of the cross as well.
    fn buttons(now: &pad::PadState) -> u32 {
        let far = |v: f32, less: u32, more: u32| match v {
            ..=-0.6 => less,
            0.6.. => more,
            _ => 0,
        };
        now.buttons | far(now.left_y, pad::DOWN, pad::UP) | far(now.left_x, pad::LEFT, pad::RIGHT)
    }

    fn read(&mut self, buttons: u32, now: Instant) -> Option<Do> {
        // (What is held while the menu opens was meant for the game.)
        let before = self.held.replace(buttons).unwrap_or(buttons);
        let new = buttons & !before;
        let mut what = new;
        if new & Self::DIRECTIONS != 0 {
            self.again = Some((new & Self::DIRECTIONS, now + Self::FIRST));
        } else if let Some((which, at)) = self.again {
            if buttons & which == 0 {
                self.again = None;
            } else if now >= at {
                self.again = Some((which, now + Self::EVERY));
                what |= which;
            }
        }
        let all = [
            (pad::UP, Do::Up),
            (pad::DOWN, Do::Down),
            (pad::LEFT, Do::Left),
            (pad::RIGHT, Do::Right),
            (pad::A, Do::Enter),
            (pad::B, Do::Back),
            (pad::LEFT_SHOULDER, Do::LeafBefore),
            (pad::RIGHT_SHOULDER, Do::LeafAfter),
        ];
        all.iter().find(|(button, _)| what & button != 0).map(|&(_, what)| what)
    }
}

/// All settings as the menu shows them.
fn leaves() -> Vec<Leaf> {
    use larp_game::settings::Page;
    let all = settings::shown();
    let leaf = |name, page| Leaf { name, items: all.iter().filter(|o| o.def.page == page).map(item).collect() };
    let status = hustler_input::edge::unavailable();
    let touch = hustler_input::touchpad::unavailable();
    // Build the labels and capture help from the same live report status
    // as the touch rows. The last frame can predate a reconnect.
    let mut controls = controller::leaf(touch.is_none() && hustler_input::touchpad::split_requested());
    for option in all.iter().filter(|o| o.def.page == Page::Controller) {
        let mut row = item(option);
        use larp_game::settings::{Target, TouchOption};
        if let Target::Touch(key) = option.def.target {
            if let Some(reason) = touch {
                row.is = Is::Unavailable(reason);
                row.about = "Connect a DualSense or DualShock 4 with HID enabled and full reports. Saved gestures stay intact.".into();
            } else if !hustler_input::touchpad::map_ready() {
                if key == TouchOption::TouchInvert {
                    row.is = Is::Unavailable("No map hook");
                }
                if matches!(key, TouchOption::Touchpad | TouchOption::TouchSpeed | TouchOption::TouchInvert) {
                    row.about = "Map gestures unavailable this launch. Swipes still work. Check NativeAim and MenuMouse or use controller-only mode.".into();
                }
            } else if key == TouchOption::Touchpad && !hustler_input::touchpad::zoom_ready() {
                row.about = "One finger moves the map. Pinch zoom unavailable this launch. Swipes work outside the map.".into();
            }
        } else if let Some(reason) = status {
            row.is = Is::Unavailable(reason);
            row.about = "Connect a DualSense Edge with native HID input enabled. Full reports unlock these choices. Saved assignments stay intact.".into();
        }
        controls.items.push(row);
    }
    vec![
        leaf("Picture", Page::Picture),
        leaf("Engine", Page::Untested),
        controls::leaf(),
        controls,
        controller::dualsense_leaf(),
    ]
}

fn unavailable(why: render::Unavailable) -> (&'static str, &'static str) {
    use render::Unavailable::*;
    match why {
        NotRequested => ("Not requested", "Prepare with --nvidia and launch with NVIDIA support to request DLSS and Streamline."),
        MissingRuntime => ("Runtime missing", "Check the NVIDIA driver and native runtime files, then prepare again with --nvidia."),
        Unsupported => ("Unsupported", "Streamline found no support for the required features on this adapter."),
        UpdateDriver => ("Driver too old", "Streamline needs a newer graphics driver."),
        UpdateWindows => ("OS too old", "Streamline needs a newer version of Windows."),
        Scheduling => ("Scheduling off", "Streamline requires hardware-accelerated GPU scheduling in Windows."),
        InitFailed => ("Startup failed", "The NVIDIA runtime could not start. Check the play log for details."),
        NotReady => ("Not ready", "The renderer is still waiting for the NVIDIA runtime or display. Reopen settings to check again."),
        DlssOff => ("DLSS off", "Select DLSS as the upscaler to use this option. Your preference is preserved."),
        NoDlss => ("Unavailable", "NGX did not offer DLSS. Check the driver and installed DLSS model."),
    }
}

fn item(o: &settings::Shown) -> Item {
    use larp_game::settings::When;
    if let Some(why) = o.unavailable {
        let (value, about) = unavailable(why);
        return Item { key: o.def.key, label: o.def.label, about: about.into(), when: None, is: Is::Unavailable(value) };
    }
    let when = match o.def.when {
        When::Now => None,
        When::Reset => Some("The engine makes its pictures anew for it, which takes a moment."),
        When::Start(_) => Some("It counts from the next start on."),
    };
    let is = match &o.fixed {
        Some((value, by)) => Is::Fixed { value: value.clone(), by },
        None => {
            let usual = if o.usual.is_empty() { "default".into() } else { format!("default ({})", o.usual) };
            let mut of: Vec<_> = std::iter::once(usual).chain(o.def.choices.iter().map(|c| c.text.to_owned())).collect();
            let at = if let Some((value, next)) = &o.custom && o.def.target != larp_game::settings::Target::TextureBias {
                return Item { key: o.def.key, label: o.def.label, about: o.def.about.into(), when, is: Is::Custom { of, value: value.clone(), next: next + 1 } };
            } else if let Some((custom, _)) = &o.custom {
                of.push(custom.clone());
                of.len() - 1
            } else {
                o.pick.map_or(0, |pick| pick + 1)
            };
            Is::One { of, at }
        }
    };
    let mut about = o.def.about.to_owned();
    if o.def.target == larp_game::settings::Target::AntiLag {
        let status = crate::render::antilag::status();
        if !status.is_empty() {
            about = status;
        }
    }
    Item { key: o.def.key, label: o.def.label, about, when, is }
}

/// What the thread has.
#[derive(Default)]
struct Panels {
    menu: Option<Menu>,
    pads: Pads,
    telemetry: Option<hustler_input::imu::PadTelemetry>,
    /// The figures: how much of them is painted, and when they are painted anew.
    figures: u8,
    style: settings::Appearance,
    advisor: advisor::Advisor,
    progress: progress::Progress,
    view: advisor::View,
    load: Option<Load>,
    next: Option<Instant>,
    /// The menu, figures and notice. Only two are visible at a time.
    painted: [Option<Arc<Pane>>; 3],
    /// Xbox-style achievement toast floating above all other panels.
    toast: ToastOverlay,
    toast_pane: Option<Arc<Pane>>,
    /// The size of the picture they were painted for.
    picture: [u32; 2],
    failed: bool,
}

impl Panels {
    /// How often the pads are read while the menu is open.
    const PADS: Duration = Duration::from_millis(12);
    /// How often there are new figures.
    const FIGURES: Duration = Duration::from_millis(250);

    fn run(mut self, heard: &Receiver<Event>) {
        let hidden = progress::hidden(
            crate::start::desktop::keys().is_some_and(|keys| keys.hide_pipeline_banner()),
            &std::env::var("LARP_HIDE_PIPELINE_BANNER").unwrap_or_default(),
            &std::env::var("LARP_PIPELINE_BANNER").unwrap_or_default(),
        );
        self.progress.start(hidden, render::pipeline_progress);
        loop {
            let now = Instant::now();
            let event = if self.menu.is_some() {
                heard.recv_timeout(Self::PADS)
            } else if let Some(next) = self
                .next
                .into_iter()
                .chain(self.advisor.deadline())
                .chain(self.progress.next)
                .chain(self.toast.deadline(now))
                .min()
            {
                heard.recv_timeout(next.saturating_duration_since(now))
            } else {
                heard.recv().map_err(|_| RecvTimeoutError::Disconnected)
            };
            let event = match event {
                Ok(event) => Some(event),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => return,
            };
            self.turn(event, Instant::now());
        }
    }

    fn turn(&mut self, event: Option<Event>, now: Instant) {
        let packed = PICTURE.load(Relaxed);
        let picture = [(packed >> 32) as u32, packed as u32];
        let another = std::mem::replace(&mut self.picture, picture) != picture;
        let mut menu_changed = another;
        if matches!(event, Some(Event::Cycle)) {
            // Refreshing the menu discards its pending edit. Finish it first,
            // including a pending overlay selection that this press advances.
            if let Some(menu) = &mut self.menu
                && let Some(act) = menu.settle()
            {
                done(menu, act);
            }
            let result = settings::cycle_overlay();
            if let Err(why) = &result {
                tracing::warn!("panels: perf_overlay: {why}");
            }
            if let Some(menu) = &mut self.menu {
                menu.renew(leaves());
                menu.cycled(result);
                menu_changed = true;
            }
        }
        if open() && self.menu.is_none() {
            let mut menu = Menu::new(leaves());
            if let Some(first) = settings::trouble().or_else(|| mnk::trouble().into_iter().next()) {
                menu.tells(first);
            }
            self.menu = Some(menu);
            self.pads = Pads::default();
            self.telemetry = Some(hustler_input::imu::telemetry());
            menu_changed = true;
        }
        if let Some(menu) = &mut self.menu {
            let mut acts = Vec::new();
            if !open() {
                // (The key that closes it ends what was begun.)
                acts.extend(menu.settle());
                acts.push(Act::Close);
            }
            let tel = hustler_input::imu::telemetry();
            let telemetry_changed = self.telemetry != Some(tel)
                && menu.connection_changed("dualsense_status", || Some("refresh"));
            if telemetry_changed
                || menu.connection_changed("controller_edge_left_fn", hustler_input::edge::unavailable)
                || menu.connection_changed("controller_touchpad", hustler_input::touchpad::unavailable)
            {
                self.telemetry = Some(tel);
                menu.renew(leaves());
                menu_changed = true;
            }
            let pad = hustler_input::pads_now();
            let nav = self.pads.read(Pads::buttons(&pad), now);
            let cancel = matches!(event, Some(Event::Key { vk: 0x1b, again: false }));
            match event {
                _ if menu.capturing() => {}
                Some(Event::Key { vk: 0x2e, again: false }) if !menu.listens() => {
                    acts.extend(menu.resetting());
                }
                Some(Event::Key { vk, again }) if menu.listens() => {
                    if !again {
                        acts.extend(menu.heard(vk));
                    }
                }
                Some(Event::Key { vk, again }) => {
                    if let Some(what) = wanted(vk, again) {
                        acts.extend(menu.act(what, now));
                        menu_changed = true;
                    }
                }
                _ => {}
            }
            if menu.listens() {
                acts.extend(mnk::take_rebind_mouse_vk().map(|vk| menu.heard(vk)).unwrap_or_default());
            }
            if let Some(what) = nav && !menu.capturing() {
                // (No button of a pad can be a key.)
                let what = if menu.listens() { menu.heard(0x1b) } else { menu.act(what, now) };
                acts.extend(what);
                menu_changed = true;
            }
            if menu.capturing() {
                self.pads.again = None;
                let held = hustler_input::remap::held(&pad);
                acts.extend(menu.capture(held, cancel || !open(), now));
                menu_changed |= !menu.capturing();
            }
            acts.extend(menu.due(now));
            menu_changed |= !acts.is_empty();
            let closes = acts.contains(&Act::Close);
            for act in acts {
                done(menu, act);
            }
            if closes {
                mnk::set_capturing_rebind(false);
                OPEN.store(false, Relaxed);
                self.menu = None;
                self.telemetry = None;
            } else {
                menu_changed |= menu.refresh_generation(now, render::streamline::generation);
            }
        }
        let figures = FIGURES.load(Relaxed);
        let mode = advisor::Mode::from_setting(ALERTS.load(Relaxed));
        let old = self.view;
        if matches!(event, Some(Event::Alert)) {
            self.advisor.press(old);
        }
        let menu = self.menu.is_some();
        self.advisor.update(now, mode, menu || figures != 0, render::frames::so_far(), |fps, need_busy| {
            let compact_only = !menu && figures == 1 && mode != advisor::Mode::Always;
            load::sample(fps, need_busy && !compact_only)
        });
        self.view = self.advisor.view(mode, mnk::menu_key(), mnk::panel_key() == 0x7a);
        menu_changed |= menu && old != self.view;
        let before = self.style;
        if menu_changed || another || matches!(event, Some(Event::Restyle)) || figures != self.figures {
            self.style = settings::appearance(self.menu.as_mut().and_then(Menu::preview));
        }
        let opacity_changed = before.opacity != self.style.opacity;
        menu_changed |= self.menu.is_some() && (opacity_changed || before.menu != self.style.menu);
        let progress_changed = if picture.contains(&0) {
            self.progress.next = None;
            false
        } else {
            self.progress.tick(now, render::pipeline_progress)
        };
        let notice_changed = another || opacity_changed || menu != self.painted[0].is_some()
            || old.banner_changed(self.view) || (!menu && progress_changed);
        let move_panel = notice_changed || before.position != self.style.position || before.scale != self.style.scale;
        let figures_due = figures > 0 && (another || move_panel || figures != self.figures || self.next.is_none_or(|next| now >= next));
        let toast_changed = if picture.contains(&0) {
            false
        } else if let Some(next_pane) = self.toast.tick(AchievementHub::global(), picture, now, true) {
            self.toast_pane = next_pane;
            true
        } else {
            false
        };
        if !menu_changed && !figures_due && !notice_changed && !toast_changed && figures == self.figures {
            return;
        }
        self.figures = figures;
        if picture.contains(&0) {
            mnk::ALERT_KEY.arm(false);
            return;
        }
        if menu_changed {
            self.painted[0] = self.menu.as_ref().map(Menu::page).and_then(|mut page| {
                self.view.menu(&mut page);
                self.paint(page, self.style.menu, Place::Middle)
            });
        }
        if notice_changed {
            self.painted[2] = if menu { None } else {
                self.progress.notice(self.view.notice()).and_then(|page| self.paint(page, 1.0, Place::Panel(4)))
            };
        }
        // Only consume F11 for an actionable warning or a toggleable bar.
        mnk::ALERT_KEY.arm(!menu && self.view.takes_key() && (self.painted[2].is_some() || mode == advisor::Mode::Always));
        if figures == 0 {
            (self.painted[1], self.next, self.load) = (None, None, None);
        } else if figures_due {
            self.next = Some(now + Self::FIGURES);
            let all = figures == 2;
            let load = self.load.get_or_insert_with(Load::default);
            let mut numbers = Figures::of_frames(&render::frames::last_minute());
            numbers.shown = render::framegen::shown_for_one().map(|each| (each, render::framegen::by_whom()));
            numbers.sizes = render::dlss::sizes();
            if all {
                numbers.warp = render::framewarp::status();
                load.fill(&mut numbers, now);
            }
            self.painted[1] = {
                let generating = numbers.shown.is_some();
                self.hud(&numbers.view(all, self.view.limiter(all, generating)))
            };
        }
        let panes: Vec<_> = self.painted.iter().rev().flatten().chain(self.toast_pane.iter()).cloned().collect();
        let any = !panes.is_empty();
        *lock(&PANES) = panes;
        ANY.store(any, Release);
    }

    /// The figures for the picture as it is: beside the notice at the top, or below it where both do not fit.
    fn hud(&self, view: &larp_overlay::PerfView) -> Option<Arc<Pane>> {
        static THEME: OnceLock<larp_overlay::Theme> = OnceLock::new();
        let theme = THEME.get_or_init(|| larp_overlay::Theme::parse(&std::env::var("LARP_OVERLAY_THEME").unwrap_or_default()));
        let fit = |top| figures::fit(self.picture, top, view.size(), self.style.scale, self.style.position);
        let covers = |f: &figures::Fit, p: &Pane| (0..2).all(|i| f.at[i] < p.at[i] + p.size[i] && p.at[i] < f.at[i] + f.size[i]);
        let mut fitted = fit(0)?;
        if let Some(notice) = self.painted[2].as_deref().filter(|p| covers(&fitted, p)) {
            fitted = fit(notice.at[1] + notice.size[1])?;
        }
        let picture = view.draw_with_opacity(theme, fitted.scale, (self.style.opacity * 100.0).round() as u32);
        Some(Arc::new(Pane { at: fitted.at, size: [picture.width, picture.height], texels: figures::texels(&picture) }))
    }

    /// A panel for the picture as it is; `scale`: of the usual size of its text.
    fn paint(&mut self, mut page: Page, scale: f32, place: Place) -> Option<Arc<Pane>> {
        page.covers = self.style.opacity;
        let em = fit(self.picture, page.size, scale);
        match paint::paint(&page, em) {
            Ok((size, texels)) => {
                let at = place.at(self.picture, size, em.round() as u32);
                Some(Arc::new(Pane { at, size, texels }))
            }
            Err(why) => {
                if !std::mem::replace(&mut self.failed, true) {
                    tracing::warn!("panels: {why}");
                }
                None
            }
        }
    }
}

#[derive(Clone, Copy)]
enum Place {
    Middle,
    Panel(u8),
}

// Apply the minimum text size before fitting, so even small outputs contain
// the whole panel. Text and geometry always receive the same scale.
fn fit(picture: [u32; 2], page: [f32; 2], scale: f32) -> f32 {
    let [width, height] = picture.map(|n| n as f32);
    (height / 64.0 * scale).max(6.0).min(0.94 * width / page[0]).min(0.94 * height / page[1])
}

impl Place {
    fn at(self, picture: [u32; 2], size: [u32; 2], margin: u32) -> [u32; 2] {
        let [w, h] = [0, 1].map(|i| picture[i].saturating_sub(size[i]));
        let Place::Panel(position) = self else { return [w / 2, h / 2] };
        let x = match position {
            1 | 3 => w.saturating_sub(margin),
            4 | 5 => w / 2,
            _ => w.min(margin),
        };
        let y = if matches!(position, 2 | 3 | 5) { h.saturating_sub(margin) } else { h.min(margin) };
        [x, y]
    }
}

/// Does what the player wanted, and lets the menu say how it went.
fn done(menu: &mut Menu, act: Act) {
    let (key, went) = match act {
        Act::Close => return,
        Act::Listen(on) => return mnk::set_capturing_rebind(on),
        Act::Set { key, to } if controls::has(key) => (key, controls::set(key, to)),
        Act::Set { key, to } if settings::controller::has_dualsense(key) => (key, settings::controller::set_dualsense(key, to)),
        Act::Set { key, to } => (key, settings::choose(key, to.checked_sub(1))),
        Act::Bind { key, to } => (key, controls::bind(key, to)),
        Act::Pad { key, seat, button, at } => (key, settings::controller::bind(seat, button, at)),
        Act::Told(key @ ("reset_pad" | "follow_pad")) => (key, settings::controller::reset(key == "follow_pad")),
        Act::Told(key) => (key, controls::told(key)),
    };
    if let Err(why) = &went {
        tracing::warn!("panels: {key}: {why}");
    }
    menu.renew(leaves());
    menu.went(key, went);
}

// ---------------------------------------------------------------------------
// Xbox achievement toast pane state machine
// ---------------------------------------------------------------------------

const TOAST_TICK: Duration = Duration::from_millis(16);
const TOAST_GAP: Duration = Duration::from_millis(300);

struct ActiveToast {
    item: ToastItem,
    settings: ToastSettings,
    started_at: Instant,
    viewport: [u32; 2],
    base: Picture,
    /// Last published `(at, shift_x, shift_y, alpha_u8)`.
    last_state: Option<([u32; 2], i32, i32, u8)>,
    /// Cached full-opacity resting pane so the 4.2s hold plateau does zero copies.
    hold_pane: Option<Arc<Pane>>,
}

#[derive(Default)]
struct ToastOverlay {
    active: Option<ActiveToast>,
    next_pop_at: Option<Instant>,
}

impl ToastOverlay {
    /// Next wake deadline for `Panels::run`:
    /// - `None` when idle (thread sleeps infinitely)
    /// - 16 ms (~60 Hz) during the 0.35s slide-in / 0.35s slide-out fades
    /// - Exact hold-end timestamp during the 4.20s hold plateau (zero wakeups!)
    /// - Exact gap-end timestamp during the 0.30s inter-toast gap
    fn deadline(&self, now: Instant) -> Option<Instant> {
        let Some(active) = &self.active else {
            return self.next_pop_at;
        };
        let elapsed = now.saturating_duration_since(active.started_at).as_secs_f32();
        if elapsed < ToastAnim::IN_SECS {
            Some(now + TOAST_TICK)
        } else if elapsed < ToastAnim::HOLD_END_SECS {
            let resting_shown = active
                .last_state
                .is_some_and(|(_, sx, sy, a)| sx == 0 && sy == 0 && a == 255);
            if resting_shown {
                Some(active.started_at + Duration::from_secs_f32(ToastAnim::HOLD_END_SECS))
            } else {
                Some(now)
            }
        } else {
            Some(now + TOAST_TICK)
        }
    }

    /// Advance the toast state machine. Returns `Some(pane)` only when the
    /// displayed toast pane changes (new frame, resting hold arrival, or clear).
    fn tick(
        &mut self,
        hub: &AchievementHub,
        viewport: [u32; 2],
        now: Instant,
        play_audio: bool,
    ) -> Option<Option<Arc<Pane>>> {
        if self.active.is_none() {
            if let Some(at) = self.next_pop_at
                && now < at
            {
                return None;
            }
            let item = hub.pop_next_toast()?;
            let settings = hub.reload_settings();
            if play_audio && settings.sound {
                play_chime(item.rare, settings.volume);
            }
            let Some(display_scale) = toast_display_scale(viewport, settings.scale) else {
                self.next_pop_at = (hub.pending_toast_count() > 0).then_some(now + TOAST_GAP);
                return None;
            };
            let base = toast_picture_scaled(&item, &settings, display_scale);
            self.active = Some(ActiveToast {
                item,
                settings,
                started_at: now,
                viewport,
                base,
                last_state: None,
                hold_pane: None,
            });
            self.next_pop_at = None;
        }

        let active = self.active.as_mut().expect("active toast populated above");
        let elapsed = now.saturating_duration_since(active.started_at).as_secs_f32();
        let (alpha, slide, done) = ToastAnim::sample(elapsed);
        if done {
            self.active = None;
            self.next_pop_at = (hub.pending_toast_count() > 0).then_some(now + TOAST_GAP);
            return Some(None);
        }

        if active.viewport != viewport {
            if let Some(display_scale) = toast_display_scale(viewport, active.settings.scale) {
                active.base = toast_picture_scaled(&active.item, &active.settings, display_scale);
                active.viewport = viewport;
                active.last_state = None;
                active.hold_pane = None;
            } else {
                return active.last_state.take().map(|_| None);
            }
        }

        let alpha_u8 = (alpha.clamp(0.0, 1.0) * 255.0).round() as u8;
        let placed = (alpha_u8 > 0).then(|| {
            toast_placement(
                viewport,
                [active.base.width, active.base.height],
                active.settings.corner,
                slide,
            )
        }).flatten();

        let Some((at, shift_x, shift_y)) = placed else {
            return active.last_state.take().map(|_| None);
        };

        let state = (at, shift_x, shift_y, alpha_u8);
        if active.last_state == Some(state) {
            return None;
        }
        active.last_state = Some(state);

        if shift_x == 0 && shift_y == 0 && alpha_u8 == 255 {
            let pane = active
                .hold_pane
                .get_or_insert_with(|| {
                    Arc::new(Pane {
                        at,
                        size: [active.base.width, active.base.height],
                        texels: figures::texels(&active.base),
                    })
                })
                .clone();
            return Some(Some(pane));
        }

        let pic = compose_toast_picture(&active.base, shift_x, shift_y, alpha);
        Some(Some(Arc::new(Pane {
            at,
            size: [pic.width, pic.height],
            texels: figures::texels(&pic),
        })))
    }
}

fn toast_display_scale(viewport: [u32; 2], user_scale_pct: u16) -> Option<f32> {
    let [vw, vh] = viewport;
    if vw == 0 || vh == 0 {
        return None;
    }
    let user_scale = f32::from(user_scale_pct.clamp(75, 150)) / 100.0;
    let base = vh as f32 / 720.0;
    let max_w = (vw as f32 * 0.90) / (TOAST_SIZE.width * user_scale);
    let max_h = (vh as f32 * 0.40) / (TOAST_SIZE.height * user_scale);
    let display_scale = base.min(max_w).min(max_h);
    if !display_scale.is_finite() || display_scale <= 0.0 {
        return None;
    }
    let final_scale = (user_scale * display_scale).clamp(0.5, 4.0);
    let pw = (TOAST_SIZE.width * final_scale).round() as u32;
    let ph = (TOAST_SIZE.height * final_scale).round() as u32;
    if pw == 0 || ph == 0 || pw > vw || ph > vh {
        return None;
    }
    Some(display_scale)
}

fn toast_placement(
    viewport: [u32; 2],
    picture: [u32; 2],
    corner: ToastCorner,
    slide_offset_frac: f32,
) -> Option<([u32; 2], i32, i32)> {
    let [vw, vh] = viewport;
    let [pw, ph] = picture;
    if pw == 0 || ph == 0 || pw > vw || ph > vh {
        return None;
    }
    let (ox, oy) = toast_origin(corner, (vw, vh), (pw, ph), slide_offset_frac);
    if ox + pw as i32 <= 0 || ox >= vw as i32 || oy + ph as i32 <= 0 || oy >= vh as i32 {
        return None;
    }
    let x = ox.clamp(0, (vw - pw) as i32) as u32;
    let y = oy.clamp(0, (vh - ph) as i32) as u32;
    Some(([x, y], ox - x as i32, oy - y as i32))
}

fn compose_toast_picture(base: &Picture, shift_x: i32, shift_y: i32, alpha: f32) -> Picture {
    if shift_x == 0 && shift_y == 0 {
        let mut pic = base.clone();
        apply_alpha(&mut pic, alpha);
        return pic;
    }
    let w = base.width as usize;
    let h = base.height as usize;
    let mut pixels = vec![[0u8; 3]; w * h];
    let mut alpha_plane = vec![0u8; w * h];
    let wi = base.width as i32;
    let hi = base.height as i32;

    let dy_start = shift_y.max(0).min(hi);
    let dy_end = (hi + shift_y).max(0).min(hi);
    let dx_start = shift_x.max(0).min(wi);
    let dx_end = (wi + shift_x).max(0).min(wi);

    if dx_start < dx_end && dy_start < dy_end {
        let copy_w = (dx_end - dx_start) as usize;
        let dst_x = dx_start as usize;
        let src_x = (dx_start - shift_x) as usize;
        for dy in dy_start..dy_end {
            let sy = (dy - shift_y) as usize;
            let dy_u = dy as usize;
            let src_off = sy * w + src_x;
            let dst_off = dy_u * w + dst_x;
            pixels[dst_off..dst_off + copy_w]
                .copy_from_slice(&base.pixels[src_off..src_off + copy_w]);
            alpha_plane[dst_off..dst_off + copy_w]
                .copy_from_slice(&base.alpha[src_off..src_off + copy_w]);
        }
    }

    let mut pic = Picture {
        width: base.width,
        height: base.height,
        pixels,
        alpha: alpha_plane,
        corner: base.corner,
    };
    apply_alpha(&mut pic, alpha);
    pic
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn overlay_and_menu_capture_get_f11_before_the_advisor() {
        for msg in [WM_KEYDOWN, WM_SYSKEYDOWN] {
            assert_eq!(route(msg, 0x7a, 0, false, 0x79, 0x7a, false), For::Figures);
            assert_eq!(route(msg, 0x7a, 0, true, 0x79, 0x7a, true), For::Menu);
            assert_eq!(route(msg, 0x7a, 0, true, 0x79, 0x78, false), For::Menu);
            assert_eq!(route(msg, 0x7a, 0, false, 0x79, 0x78, false), For::Windows);
        }
    }

    #[test]
    fn the_top_notice_and_figures_never_overlap() {
        let numbers = Figures::of_frames(&[20.0; 200]);
        for picture in [[1080, 1920], [1280, 720], [1920, 1080], [3440, 1440]] {
            // A notice in the middle of the top, as wide as ours.
            let notice = Pane { at: [picture[0] / 4, 7], size: [picture[0] / 2, 60], texels: Vec::new() };
            for (position, scale) in (0..=5).flat_map(|p| [0.5, 1.0, 2.5].map(|s| (p, s))) {
                let style = settings::Appearance { position, scale, ..Default::default() };
                let mut panels = Panels { picture, style, ..Default::default() };
                let view = numbers.clone().view(false, None);
                let alone = panels.hud(&view).unwrap();
                assert_eq!(alone.texels.len(), alone.size.map(|n| n as usize).iter().product::<usize>());
                panels.painted[2] = Some(Arc::new(Pane { texels: Vec::new(), ..notice }));
                let beside = panels.hud(&view).unwrap();
                let apart = (0..2).any(|i| beside.at[i] + beside.size[i] <= notice.at[i] || notice.at[i] + notice.size[i] <= beside.at[i]);
                assert!(apart && (0..2).all(|i| beside.at[i] + beside.size[i] <= picture[i]), "{picture:?} {position} {scale}");
            }
        }
    }

    #[test]
    fn panel_positions_keep_the_edges_and_centers_at_every_size() {
        let picture = [101, 81];
        let panel = [30, 20];
        let expected = [[5, 5], [66, 5], [5, 56], [66, 56], [35, 5], [35, 56]];
        for (position, at) in expected.into_iter().enumerate() {
            let place = Place::Panel(position as u8);
            assert_eq!(place.at(picture, panel, 5), at);
            for output in [[1, 1], [160, 90], [1280, 720], [3840, 2160]] {
                for scale in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5] {
                    let page = [24.0, 40.0];
                    let em = fit(output, page, scale);
                    let size = page.map(|n| (n * em).ceil() as u32);
                    let origin = place.at(output, size, em.round() as u32);
                    assert!((0..2).all(|i| origin[i] + size[i] <= output[i]));
                }
            }
        }
        assert_eq!(Place::Middle.at(picture, panel, 5), [35, 30]);
    }

    #[test]
    fn menu_key_routes_releases_and_keeps_alt_f4_available() {
        for menu in [0x70u8, 0x71, 0x72, 0x73, 0x79] {
            for open in [false, true] {
                for down in [WM_KEYDOWN, WM_SYSKEYDOWN] {
                    assert_eq!(route(down, menu.into(), 0, open, menu, 0x78, false), For::Opening);
                }
                for up in [WM_KEYUP, WM_SYSKEYUP] {
                    assert_eq!(route(up, menu.into(), 1 << 30, open, menu, 0x78, false), For::Nobody);
                }
                assert_eq!(route(WM_SYSKEYDOWN, 0x73, 1 << 29, open, menu, 0x78, false), For::Windows);
            }
            if menu != 0x79 {
                assert_eq!(route(WM_SYSKEYDOWN, 0x79, 0, false, menu, 0x78, false), For::Windows);
            }
        }
    }

    #[test]
    fn overlay_key_respects_windows_navigation_capture_and_off() {
        let route = |message, key, flags, open, panel, capture| super::route(message, key, flags, open, 0x79, panel, capture);
        let route_key = |key, open, capture| route(WM_KEYDOWN, key as usize, 0, open, key, capture);
        for vk in [0x21, 0x22, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x91] {
            assert_eq!(route_key(vk, false, false), For::Figures);
            assert_eq!(route_key(vk, true, true), For::Menu);
        }
        for vk in [0x21, 0x22] {
            assert_eq!(route_key(vk, true, false), For::Menu);
        }
        assert_eq!(route(WM_SYSKEYDOWN, 0x73, 1 << 29, true, 0x73, false), For::Windows);
        assert_eq!(route(WM_KEYDOWN, 0x78, 0, false, 0, false), For::Windows);
        assert_eq!(route(WM_KEYDOWN, 0x78, 0, false, 0x70, false), For::Windows);
        assert_eq!(route(WM_SYSKEYDOWN, 0x79, 0, false, 0, false), For::Opening);
        assert_eq!(route(WM_CHAR, 0x70, 0, false, 0x70, false), For::Windows);
        assert_eq!(route_key(0x2c, false, false), For::Nobody);
        // Rebind must still be listening at release, even when there was a down.
        for (down, up) in [(WM_KEYDOWN, WM_KEYUP), (WM_SYSKEYDOWN, WM_SYSKEYUP)] {
            assert_eq!(route(down, 0x2c, 0, true, 0x2c, true), For::Nobody);
            assert_eq!(route(up, 0x2c, 1 << 30, true, 0x2c, true), For::Menu);
        }
        assert_eq!(route(WM_KEYUP, 0x2c, 1 << 30, false, 0x2c, false), For::Figures);
    }

    #[test]
    fn a_custom_texture_bias_shows_its_value_and_can_turn_back_to_default() {
        let def = larp_game::settings::SETTINGS.iter().find(|s| s.key == "texture_bias").unwrap();
        let shown = settings::Shown { def, usual: "off".into(), pick: None, custom: Some(("-0.35".into(), 0)), fixed: None, unavailable: None };
        let bias = item(&shown);
        let Is::One { of, at } = &bias.is else { panic!("the file's offset is editable") };
        assert_eq!(of[*at], "-0.35");
        assert_eq!(of[0], "default (off)");
        let mut menu = Menu::new(vec![Leaf { name: "Picture", items: vec![bias] }]);
        assert!(menu.act(Do::Right, Instant::now()).is_empty());
        assert_eq!(menu.settle(), Some(Act::Set { key: "texture_bias", to: 0 }));
    }

    #[test]
    fn keys_go_to_the_menu_only_while_it_is_open() {
        assert_eq!((wanted(0x26, true), wanted(0x0d, false), wanted(0x0d, true), wanted(b'W', false)), (Some(Do::Up), Some(Do::Enter), None, None));
        const RIGHT: isize = 1 << 24;
        assert_eq!([which(0x11, 0), which(0x11, RIGHT), which(0x12, RIGHT), which(b'Q'.into(), RIGHT)], [0xa2, 0xa3, 0xa5, b'Q']);
        // (The left and the right one have places of their own on every keyboard.)
        assert_eq!([which(0x10, 0x2a << 16), which(0x10, 0x36 << 16)], [0xa0, 0xa1]);
        // Alt+F4 ends the game with the menu open too; F4 alone, and Alt with another key, are the menu's.
        const ALT: isize = 1 << 29;
        let to = |message, wparam, lparam| meant(message, wparam, lparam, true);
        assert_eq!(to(WM_SYSKEYDOWN, 0x73, ALT), For::Windows);
        assert_eq!(to(WM_SYSKEYDOWN, 0x73, ALT | 1 << 30), For::Windows);
        assert_eq!(to(WM_KEYDOWN, 0x73, 0), For::Menu);
        assert_eq!(to(WM_SYSKEYDOWN, b'Q'.into(), ALT), For::Menu);
        assert_eq!((to(WM_SYSCHAR, b'q'.into(), ALT), to(WM_KEYUP, b'Q'.into(), 0)), (For::Nobody, For::Nobody));
        assert_eq!((to(WM_SYSKEYDOWN, 0x79, 0), to(WM_KEYDOWN, 0x78, 0), to(WM_KEYUP, 0x78, 0)), (For::Opening, For::Figures, For::Nobody));
        assert_eq!([(WM_KEYDOWN, 0x57), (WM_KEYUP, 0x57), (WM_SYSKEYDOWN, 0x73)].map(|(m, vk)| meant(m, vk, 0, false)), [For::Windows; 3]);
        // Without the thread nobody would close it again.
        assert!(!message(WM_KEYDOWN, 0x79, 0) && !open());
    }

    #[test]
    fn a_pad_goes_through_the_menu() {
        let (mut pads, t) = (Pads::default(), Instant::now());
        let at = |ms| t + Duration::from_millis(ms);
        assert_eq!(pads.read(pad::A | pad::DOWN, at(0)), None, "held since before the menu");
        assert_eq!(pads.read(pad::A, at(10)), None);
        assert_eq!(pads.read(pad::DOWN, at(20)), Some(Do::Down));
        assert_eq!(pads.read(pad::DOWN, at(300)), None);
        assert_eq!(pads.read(pad::DOWN, at(371)), Some(Do::Down));
        assert_eq!(pads.read(pad::DOWN, at(400)), None);
        assert_eq!(pads.read(pad::DOWN, at(465)), Some(Do::Down));
        assert_eq!(pads.read(pad::DOWN | pad::B, at(470)), Some(Do::Back));
        assert_eq!(pads.read(0, at(480)), None);
        assert_eq!(pads.read(0, at(900)), None);
        let stick = |left_x, left_y| Pads::buttons(&pad::PadState { left_x, left_y, buttons: pad::X, ..Default::default() });
        assert_eq!([stick(0.0, 0.9), stick(-0.7, 0.3), stick(0.5, -0.5)], [pad::X | pad::UP, pad::X | pad::LEFT, pad::X]);
    }

    #[test]
    fn leaves_exposes_dualsense_tab_and_all_headers_fit_cleanly() {
        let all = leaves();
        let names: Vec<_> = all.iter().map(|l| l.name).collect();
        assert_eq!(names, ["Picture", "Engine", "Keys and mouse", "Controller", "DualSense"]);
        let total_header_width: f32 = names.iter().map(|n| 0.62 * n.chars().count() as f32 + 1.4).sum();
        // Menu header is 46.0 em wide with 1.2 em margin; left-aligned "Settings" (~6.7 em at 1.45x) ends near x = 8.0.
        let tabs_left = 46.0 - 1.2 - total_header_width;
        assert!(tabs_left >= 8.5, "tabs collide with Settings title: left={tabs_left:.2}");
    }

    #[test]
    fn toast_overlay_sleeps_when_idle_holds_without_reraster_and_spaces_queued_toasts() {
        let hub = AchievementHub::new();
        let mut toast = ToastOverlay::default();
        let vp = [2560, 1440];
        let t0 = Instant::now();

        // Idle: infinite sleep (no deadline) and no pane change.
        assert!(toast.deadline(t0).is_none());
        assert!(toast.tick(&hub, vp, t0, false).is_none());

        hub.trigger_test_toast(true);
        hub.trigger_test_toast(false);

        // t = 0.00s: pops toast #1, alpha = 0 (no pane yet), schedules 16ms animation tick.
        assert!(toast.tick(&hub, vp, t0, false).is_none());
        assert!(toast.active.is_some());
        assert_eq!(toast.deadline(t0), Some(t0 + TOAST_TICK));

        // t = 0.175s: mid slide-in builds a valid Pane fitting strictly inside viewport.
        let pane_in = toast
            .tick(&hub, vp, t0 + Duration::from_millis(175), false)
            .expect("slide-in update")
            .expect("visible slide-in pane");
        assert!(pane_in.at[0] + pane_in.size[0] <= vp[0]);
        assert!(pane_in.at[1] + pane_in.size[1] <= vp[1]);
        assert_eq!(pane_in.texels.len(), (pane_in.size[0] * pane_in.size[1]) as usize);

        // t = 0.40s: enters hold plateau, publishes resting pane once, then sleeps until 4.55s.
        let hold_t = t0 + Duration::from_millis(400);
        let pane_hold = toast
            .tick(&hub, vp, hold_t, false)
            .expect("hold update")
            .expect("visible hold pane");
        assert_eq!(pane_hold.size, pane_in.size);
        assert_eq!(
            toast.deadline(hold_t),
            Some(t0 + Duration::from_secs_f32(ToastAnim::HOLD_END_SECS))
        );

        // Throughout 4.2s hold plateau: zero updates and zero re-uploads.
        for ms in [1000, 2500, 4500] {
            assert!(toast.tick(&hub, vp, t0 + Duration::from_millis(ms), false).is_none());
        }

        // t = 4.725s: mid fade-out produces faded pane + 16ms tick.
        let out_t = t0 + Duration::from_millis(4725);
        assert!(toast.tick(&hub, vp, out_t, false).expect("fade-out update").is_some());
        assert_eq!(toast.deadline(out_t), Some(out_t + TOAST_TICK));

        // t = 4.95s: done -> clears pane and schedules 0.3s inter-toast gap for toast #2.
        let done_t = t0 + Duration::from_millis(4950);
        assert!(toast.tick(&hub, vp, done_t, false).expect("clear update").is_none());
        assert_eq!(toast.deadline(done_t), Some(done_t + TOAST_GAP));
        assert_eq!(hub.pending_toast_count(), 1);

        // During gap: does not pop toast #2 yet.
        assert!(toast.tick(&hub, vp, done_t + Duration::from_millis(150), false).is_none());
        assert_eq!(hub.pending_toast_count(), 1);

        // After 300ms gap: pops toast #2.
        let t2 = done_t + Duration::from_millis(310);
        assert!(toast.tick(&hub, vp, t2, false).is_none());
        assert_eq!(hub.pending_toast_count(), 0);
        assert!(toast.active.is_some());

        // After toast #2 finishes: clears pane and returns to infinite sleep.
        let end_t = t2 + Duration::from_millis(5000);
        assert!(toast.tick(&hub, vp, end_t, false).expect("final clear").is_none());
        assert!(toast.deadline(end_t).is_none());
    }
}
