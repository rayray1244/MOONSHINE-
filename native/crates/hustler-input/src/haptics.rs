//! DualSense haptics (`LARP_DS_HAPTICS`, default on when a PlayStation
//! controller is detected; `0` disables): the PS5 build's haptic sounds,
//! played on the controller's actuators. Ported from lobomfz/VIctory-xmem#273
//! and Chris346logo/dualsense-ps5-parity 1.3 (GPL-3.0-or-later).
//!
//! - Captures `PadHaptics` (effect route 7) at the mixer's per-group output
//!   step (`0x4e5_9960`) via a zero-overhead naked `mixer_gate` trampoline.
//! - Patches `Haptics_XBOX_Gain` -> `Haptics_PS5_Gain` (`0x5ad_0dd4`, +20 dB).
//! - Applies a 385-tap Kaiser-windowed sinc 1.3 kHz anti-aliasing LPF
//!   ([`Band`]), a 200 Hz 5th-order Butterworth crossover + steady-engine-to-
//!   rumble / sharp-hit separator ([`Felt`]), look-ahead soft limiting
//!   ([`Limit`]), harmonic warmth ([`fuller`]), and synthesized classic motors
//!   ([`rumble`]).
//! - Plays over USB via WASAPI 4-channel shared mode (channels 3/4 actuators,
//!   channel 2 DualSense speaker) with a 2 s endpoint stall watchdog
//!   ([`usb::Flow`]), or wirelessly over Bluetooth via pure-Rust `0x32` HD
//!   haptics ([`bluetooth`]).

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};
use std::sync::{Condvar, LazyLock, Mutex};
use std::time::{Duration, Instant};

pub(crate) mod bluetooth;
pub(crate) mod rumble;
pub(crate) mod usb;

/// The mixer's per-group output step (title offset) and its first 17 bytes
/// (`push rsi; push rdi; push rbx; sub rsp, 0xa0; mov rsi, [rcx+0x7b0]`).
const OUTPUT_STEP: usize = 0x4e5_9960;
const OUTPUT_PROLOGUE: [u8; 17] = [
    0x56, 0x57, 0x53, 0x48, 0x81, 0xec, 0xa0, 0x00, 0x00, 0x00, 0x48, 0x8b, 0xb1, 0xb0, 0x07, 0x00,
    0x00,
];
/// The mix group manager (a pointer, title offset) and the `PadHaptics`
/// group's index (u16, a field of the audio engine object at 0x14aa31d00).
pub(crate) const MANAGER: usize = 0xa92_4088;
const PAD_HAPTICS_ID: usize = 0xaa3_6944;
/// In the manager: group count (u32) and the groups (pointer).
pub(crate) const GROUP_COUNT: usize = 0x14;
pub(crate) const GROUPS: usize = 0x18;
pub(crate) const GROUP_SIZE: usize = 0x820;
/// In a group: channel buffer pointers, channel count, output object, send count.
pub(crate) const GROUP_BUFFERS: usize = 0x670;
pub(crate) const GROUP_CHANNELS: usize = 0x7d0;
const GROUP_OUTPUT: usize = 0x7b0;
const GROUP_SENDS: usize = 0x7cc;

/// Samples per channel in a mixer frame.
pub(crate) const FRAME: usize = 256;
/// The mixer's and the controller's rate.
const RATE: u32 = 48_000;
/// Ring capacity in stereo frames (~85 ms); older audio is dropped beyond it.
const RING: usize = 4096;
/// On top of the title's own gain for the group (the PS5's).
const DEFAULT_GAIN_DB: f32 = 0.0;
/// The same where the group keeps the Xbox gain ([`patch_gain`] left out).
const XBOX_GROUP_GAIN_DB: f32 = 8.0;

/// `mov edx, joaat("Haptics_XBOX_Gain")` in the audio settings' registration,
/// and the same with the PS5 build's `Haptics_PS5_Gain`.
const GAIN_NAME: usize = 0x5ad_0dd4;
const XBOX_GAIN: [u8; 5] = [0xba, 0x1b, 0x18, 0x13, 0xf6];
const PS5_GAIN: [u8; 5] = [0xba, 0x79, 0xf1, 0x2a, 0xe4];

static IMAGE: AtomicUsize = AtomicUsize::new(0);
static TRAMPOLINE: AtomicUsize = AtomicUsize::new(0);
static HOOKED: AtomicBool = AtomicBool::new(false);
static PLAYER_STARTED: AtomicBool = AtomicBool::new(false);
/// Whether the haptics are on: the player runs, and nobody switched them off.
static WANTED: AtomicBool = AtomicBool::new(false);
/// Whether no DualSense is open: none came yet, or the last one went away.
static LOST: AtomicBool = AtomicBool::new(true);
/// Whether the mixer hook takes the haptics, read by [`mixer_gate`].
static ACTIVE: AtomicBool = AtomicBool::new(false);
static LIVE_DISABLED: AtomicBool = AtomicBool::new(false);
static STOPPING: AtomicBool = AtomicBool::new(false);
static LOG: AtomicBool = AtomicBool::new(false);
static DESCRIBED: AtomicBool = AtomicBool::new(false);
/// Linear gain, as f32 bits.
static GAIN: AtomicU32 = AtomicU32::new(0);

/// Filter length: a Kaiser-windowed sinc (beta 5) cut at 1.3 kHz, 385 taps
/// at 48 kHz (4 ms delay). Flat to 1.1 kHz, >= 53 dB down from 1.5 kHz on.
const TAPS: usize = 385;
const CUTOFF_HZ: f64 = 1300.0;
const BETA: f64 = 5.0;

static FILTER: LazyLock<[f32; TAPS]> = LazyLock::new(|| {
    let i0 = |x: f64| {
        let (mut sum, mut term, mut k) = (1.0, 1.0, 1.0);
        while term > 1e-12 * sum {
            term *= (x / (2.0 * k)).powi(2);
            sum += term;
            k += 1.0;
        }
        sum
    };
    let middle = (TAPS - 1) as f64 / 2.0;
    let cut = 2.0 * CUTOFF_HZ / f64::from(RATE);
    let taps: Vec<f64> = (0..TAPS)
        .map(|n| {
            let m = n as f64 - middle;
            let sinc = if m == 0.0 {
                1.0
            } else {
                (std::f64::consts::PI * cut * m).sin() / (std::f64::consts::PI * cut * m)
            };
            let r = m / middle;
            sinc * i0(BETA * (1.0 - r * r).sqrt()) / i0(BETA)
        })
        .collect();
    let sum: f64 = taps.iter().sum();
    std::array::from_fn(|n| (taps[n] / sum) as f32)
});

/// One stream's DSP chain to the DualSense actuators.
struct Band {
    history: Box<[[f32; 2 * TAPS]; 2]>,
    at: usize,
    felt: Box<[Felt; 2]>,
    limit: Box<[Limit<3>; 2]>,
    last: Box<[Limit<1>; 2]>,
    rumble: rumble::Rumble,
}

impl Band {
    fn new() -> Band {
        Band {
            history: Box::new([[0.0; 2 * TAPS]; 2]),
            at: 0,
            felt: Box::new([Felt::new(), Felt::new()]),
            limit: Box::new([Limit::new(LIMIT), Limit::new(LIMIT)]),
            last: Box::new([Limit::new(LAST_LIMIT), Limit::new(LAST_LIMIT)]),
            rumble: Default::default(),
        }
    }

    fn push(&mut self, frame: [f32; 2]) -> [f32; 2] {
        for (history, x) in self.history.iter_mut().zip(frame) {
            let x = if x.is_finite() {
                x.clamp(-1000.0, 1000.0)
            } else {
                0.0
            };
            history[self.at] = x;
            history[self.at + TAPS] = x;
        }
        self.at = (self.at + 1) % TAPS;
        let at = self.at;
        let motors = self.rumble.next();
        let mut out = [0.0; 2];
        for (channel, out) in out.iter_mut().enumerate() {
            let below = dot(&self.history[channel][at..at + TAPS], &FILTER[..]);
            let [low, engine, hit] = self.felt[channel].push(below);
            let ([low, engine, hit], gain) =
                self.limit[channel].push([low + motors[channel], engine, hit]);
            let ([sum], _) = self.last[channel].push([fuller(low, gain) + engine + hit]);
            *out = sum.clamp(-1.0, 1.0);
        }
        out
    }

    fn reset(&mut self) {
        *self = Band::new();
    }

    fn rumbling(&self) -> bool {
        self.rumble.playing()
    }
}

const SPLIT_HZ: f64 = 200.0;
const RUMBLE_HZ: [f64; 2] = [55.0, 110.0];
const PITCH_HZ: [f64; 2] = [200.0, 1300.0];
const HIT_RATIO: [f64; 2] = [1.6, 3.0];
const FAST_S: f64 = 0.003;
const SLOW_S: f64 = 0.12;
const LEVEL_S: f64 = 0.015;
const PITCH_S: f64 = 0.04;
const HIT_S: f64 = 0.06;
const AHEAD: usize = 96;

fn pole(seconds: f64) -> f64 {
    1.0 - (-1.0 / (f64::from(RATE) * seconds)).exp()
}

#[derive(Clone, Copy)]
struct Section {
    b: [f64; 3],
    a: [f64; 2],
    s: [f64; 2],
}

impl Section {
    fn split() -> ([Section; 3], [Section; 3]) {
        let k = (std::f64::consts::PI * SPLIT_HZ / f64::from(RATE)).tan();
        let section = |b: [f64; 3], a: [f64; 2]| Section { b, a, s: [0.0; 2] };
        let one = 1.0 / (1.0 + k);
        let first = |b: [f64; 3]| section(b, [(k - 1.0) * one, 0.0]);
        let pair = |q: f64, high: bool| {
            let n = 1.0 / (1.0 + k / q + k * k);
            let b = if high {
                [n, -2.0 * n, n]
            } else {
                [k * k * n, 2.0 * k * k * n, k * k * n]
            };
            section(b, [2.0 * (k * k - 1.0) * n, (1.0 - k / q + k * k) * n])
        };
        let q = [
            1.0 / (2.0 * 36f64.to_radians().cos()),
            1.0 / (2.0 * 72f64.to_radians().cos()),
        ];
        (
            [
                first([k * one, k * one, 0.0]),
                pair(q[0], false),
                pair(q[1], false),
            ],
            [
                first([one, -one, 0.0]),
                pair(q[0], true),
                pair(q[1], true),
            ],
        )
    }

    fn both(half: &mut [Section; 3], x: f64) -> f64 {
        half.iter_mut().fold(x, |x, section| section.run(x))
    }

    fn run(&mut self, x: f64) -> f64 {
        let y = self.b[0] * x + self.s[0];
        self.s[0] = self.b[1] * x - self.a[0] * y + self.s[1];
        self.s[1] = self.b[2] * x - self.a[1] * y;
        if y.abs() < 1e-30 && self.s[0].abs() < 1e-30 {
            self.s = [0.0; 2];
        }
        y
    }
}

struct Felt {
    low: [Section; 3],
    high: [Section; 3],
    fast: f64,
    slow: f64,
    level: f64,
    crossings: f64,
    last: f64,
    hit: f64,
    phase: f64,
    late: [[f64; 2]; AHEAD],
    at: usize,
}

impl Felt {
    fn new() -> Felt {
        let (low, high) = Section::split();
        Felt {
            low,
            high,
            fast: 0.0,
            slow: 0.0,
            level: 0.0,
            crossings: 0.0,
            last: 0.0,
            hit: 0.0,
            phase: 0.0,
            late: [[0.0; 2]; AHEAD],
            at: 0,
        }
    }

    fn push(&mut self, x: f32) -> [f32; 3] {
        static POLES: LazyLock<[f64; 5]> = LazyLock::new(|| {
            [
                pole(FAST_S),
                pole(SLOW_S),
                pole(LEVEL_S),
                pole(PITCH_S),
                1.0 - pole(HIT_S),
            ]
        });
        let [fast, slow, level, pitch, hold] = *POLES;
        let x = f64::from(x);
        let (low, high) = (
            Section::both(&mut self.low, x),
            Section::both(&mut self.high, x),
        );
        let power = high * high;
        self.fast += (power - self.fast) * fast;
        self.slow += (power - self.slow) * slow;
        self.level += (power - self.level) * level;
        let crossed = (high > 0.0) != (self.last > 0.0) && high != 0.0;
        self.crossings += (f64::from(u8::from(crossed)) - self.crossings) * pitch;
        self.last = high;
        let ratio = if self.slow > 1e-18 {
            (self.fast / self.slow).sqrt()
        } else {
            0.0
        };
        let t = ((ratio - HIT_RATIO[0]) / (HIT_RATIO[1] - HIT_RATIO[0])).clamp(0.0, 1.0);
        self.hit = (t * t * (3.0 - 2.0 * t)).max(self.hit * hold);
        if self.hit < 1e-9 {
            self.hit = 0.0;
        }
        if self.fast < 1e-30 && self.slow < 1e-30 && self.level < 1e-30 {
            (self.fast, self.slow, self.level) = (0.0, 0.0, 0.0);
        }
        let [low, high] = std::mem::replace(&mut self.late[self.at], [low, high]);
        self.at = (self.at + 1) % AHEAD;
        let heard = self.crossings * f64::from(RATE) / 2.0;
        let along = ((heard - PITCH_HZ[0]) / (PITCH_HZ[1] - PITCH_HZ[0])).clamp(0.0, 1.0);
        self.phase = (self.phase
            + (RUMBLE_HZ[0] + along * (RUMBLE_HZ[1] - RUMBLE_HZ[0])) / f64::from(RATE))
            .fract();
        let rumble = (2.0 * self.level).sqrt() * (std::f64::consts::TAU * self.phase).sin();
        [
            low as f32,
            ((1.0 - self.hit).sqrt() * rumble) as f32,
            (self.hit.sqrt() * high) as f32,
        ]
    }
}

const LIMIT: [f32; 2] = [0.8, 0.98];
const LAST_LIMIT: [f32; 2] = [0.95, 0.995];
const FULL_FROM: f32 = 0.7;
const LOOK: usize = 48;
const LIMIT_HOLD_S: f64 = 0.03;
const LIMIT_UP_S: f64 = 0.08;

struct Limit<const N: usize> {
    knee: f32,
    top: f32,
    late: [[f32; N]; LOOK],
    needs: [f32; LOOK],
    at: usize,
    gain: f32,
    held: u32,
}

impl<const N: usize> Limit<N> {
    fn new([knee, top]: [f32; 2]) -> Self {
        Limit {
            knee,
            top,
            late: [[0.0; N]; LOOK],
            needs: [1.0; LOOK],
            at: 0,
            gain: 1.0,
            held: 0,
        }
    }

    fn bent(&self, level: f32) -> f32 {
        if level <= self.knee {
            return level;
        }
        self.knee
            + (self.top - self.knee) * ((level - self.knee) / (self.top - self.knee)).tanh()
    }

    fn push(&mut self, x: [f32; N]) -> ([f32; N], f32) {
        static UP: LazyLock<f32> = LazyLock::new(|| pole(LIMIT_UP_S) as f32);
        const DOWN: f32 = 8.0 / LOOK as f32;
        const HOLD: u32 = (LIMIT_HOLD_S * RATE as f64) as u32;
        let level = x.iter().sum::<f32>().abs();
        let need = if level > self.knee {
            self.bent(level) / level
        } else {
            1.0
        };
        let want = self.needs.iter().fold(need, |a, &b| a.min(b));
        let out = std::mem::replace(&mut self.late[self.at], x);
        self.needs[self.at] = need;
        self.at = (self.at + 1) % LOOK;
        if want < self.gain {
            self.gain += (want - self.gain) * DOWN;
            self.held = HOLD;
        } else if want < self.gain * 1.02 {
            self.held = HOLD;
        } else if self.held > 0 {
            self.held -= 1;
        } else {
            self.gain += (want - self.gain) * *UP;
        }
        (out.map(|x| x * self.gain), self.gain)
    }
}

fn fuller(x: f32, gain: f32) -> f32 {
    let part = ((1.0 - gain) / (1.0 - FULL_FROM)).clamp(0.0, 1.0);
    let x = x.clamp(-1.0, 1.0);
    let round = 3f32.sqrt() * (x - 4.0 / 9.0 * x * x * x);
    x + (round - x) * part
}

fn dot(a: &[f32], b: &[f32]) -> f32 {
    let mut lanes = [0f32; 8];
    let (a8, b8) = (a.chunks_exact(8), b.chunks_exact(8));
    let tail: f32 = a8
        .remainder()
        .iter()
        .zip(b8.remainder())
        .map(|(x, y)| x * y)
        .sum();
    for (x, y) in a8.zip(b8) {
        for i in 0..8 {
            lanes[i] += x[i] * y[i];
        }
    }
    lanes.iter().sum::<f32>() + tail
}

const START: usize = 768;
const START_WAIT: Duration = Duration::from_millis(16);
const TARGET: u32 = 1152;
const MOST: usize = 2880;
const LOW: u32 = 144;
const TOP_UP: u32 = 96;
const QUIET: usize = 2400;

#[derive(Default)]
struct Stream {
    playing: bool,
    waiting: Option<Instant>,
    quiet: usize,
}

impl Stream {
    fn ready(&mut self, queued: usize) -> bool {
        if self.playing {
            return true;
        }
        if queued == 0 {
            self.waiting = None;
            return false;
        }
        let since = *self.waiting.get_or_insert_with(Instant::now);
        if queued < START && since.elapsed() < START_WAIT {
            return false;
        }
        *self = Stream {
            playing: true,
            waiting: None,
            quiet: 0,
        };
        true
    }

    fn played(&mut self, n: usize, real: usize) -> bool {
        self.quiet = if real > 0 { 0 } else { self.quiet + n };
        if self.quiet >= QUIET {
            self.playing = false;
        }
        self.playing
    }
}

fn excess(queued: usize, padding: u32) -> usize {
    let total = queued + padding as usize;
    if total > MOST {
        (total - START).min(queued)
    } else {
        0
    }
}

static PLAYING: AtomicBool = AtomicBool::new(false);

fn sync_loader_haptics_flag() {
    larp_loader::ps5_rumble::set_haptics_playing(playing());
}

fn follow_pad(change: impl FnOnce()) {
    static ONE: Mutex<()> = Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    change();
    let on = WANTED.load(Ordering::Acquire)
        && PLAYING.load(Ordering::Acquire)
        && !LOST.load(Ordering::Acquire);
    if ACTIVE.swap(on, Ordering::AcqRel) && !on {
        clear_pending();
    }
    sync_loader_haptics_flag();
}

fn set_playing(on: bool) {
    follow_pad(|| PLAYING.store(on, Ordering::Release));
}

/// The HID pads: whether any DualSense is open.
pub(crate) fn dualsense_open(any: bool) {
    follow_pad(|| LOST.store(!any, Ordering::Release));
}

/// Refreshes `larp_loader::ps5_rumble`'s live haptics flag when another pad
/// takes over or yields focus.
pub(crate) fn refresh_playing_state() {
    sync_loader_haptics_flag();
}

/// Whether the haptics go to the pad: the PS5's behaviour that goes with
/// them (`engine_haptics`, `ps5_rumble`) is on only then.
pub(crate) fn playing() -> bool {
    PLAYING.load(Ordering::Relaxed)
        && ACTIVE.load(Ordering::Relaxed)
        && !crate::pad::other_pad_in_use()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HapticsSetting {
    Off,
    Auto,
    ForceOn,
}

fn parse_haptics_setting(raw: Option<&str>) -> HapticsSetting {
    let Some(val) = raw.map(str::trim) else {
        return HapticsSetting::Auto;
    };
    if val.is_empty() {
        return HapticsSetting::Auto;
    }
    if val == "0"
        || val.eq_ignore_ascii_case("off")
        || val.eq_ignore_ascii_case("false")
        || val.eq_ignore_ascii_case("no")
    {
        return HapticsSetting::Off;
    }
    if val == "1"
        || val.eq_ignore_ascii_case("on")
        || val.eq_ignore_ascii_case("true")
        || val.eq_ignore_ascii_case("yes")
    {
        return HapticsSetting::ForceOn;
    }
    HapticsSetting::Auto
}

struct Ring {
    data: Box<[[f32; 2]]>,
    start: usize,
    len: usize,
    frames: u64,
    dropped: u64,
    peak: f32,
}

impl Ring {
    fn new(capacity: usize) -> Self {
        Self {
            data: vec![[0.0; 2]; capacity].into_boxed_slice(),
            start: 0,
            len: 0,
            frames: 0,
            dropped: 0,
            peak: 0.0,
        }
    }

    fn push(&mut self, left: &[f32], right: &[f32]) {
        let cap = self.data.len();
        for (&l, &r) in left.iter().zip(right) {
            if self.len == cap {
                self.start = (self.start + 1) % cap;
                self.len -= 1;
                self.dropped += 1;
            }
            self.data[(self.start + self.len) % cap] = [l, r];
            self.len += 1;
            self.peak = self.peak.max(l.abs()).max(r.abs());
        }
        self.frames += 1;
    }

    fn pop_into(&mut self, out: &mut [[f32; 2]]) -> usize {
        let n = out.len().min(self.len);
        let cap = self.data.len();
        for (i, o) in out[..n].iter_mut().enumerate() {
            *o = self.data[(self.start + i) % cap];
        }
        self.start = (self.start + n) % cap;
        self.len -= n;
        n
    }

    fn trim(&mut self, max: usize) {
        if self.len > max {
            let extra = self.len - max;
            self.start = (self.start + extra) % self.data.len();
            self.len = max;
            self.dropped += extra as u64;
        }
    }

    fn silent(&self, floor: f32) -> bool {
        let cap = self.data.len();
        (0..self.len).all(|i| {
            self.data[(self.start + i) % cap]
                .iter()
                .all(|x| x.abs() <= floor)
        })
    }

    fn clear(&mut self) {
        self.start = 0;
        self.len = 0;
    }
}

static RING_STATE: Mutex<Option<Ring>> = Mutex::new(None);

fn lock() -> std::sync::MutexGuard<'static, Option<Ring>> {
    RING_STATE.lock().unwrap_or_else(|e| e.into_inner())
}

fn interleave(frames: &[[f32; 2]], gain: f32, channels: usize, out: &mut [f32]) {
    out.fill(0.0);
    if channels < 4 {
        return;
    }
    for (frame, o) in frames.iter().zip(out.chunks_exact_mut(channels)) {
        o[2] = (frame[0] * gain).clamp(-1.0, 1.0);
        o[3] = (frame[1] * gain).clamp(-1.0, 1.0);
    }
}

const GAIN_DB_RANGE: std::ops::RangeInclusive<f32> = -24.0..=24.0;

fn linear_gain(db: f32) -> Option<f32> {
    db.is_finite().then(|| {
        10f32.powf(db.clamp(*GAIN_DB_RANGE.start(), *GAIN_DB_RANGE.end()) / 20.0)
    })
}

fn gain_from_text(text: Option<&str>) -> f32 {
    let db = text
        .and_then(|v| v.trim().parse::<f32>().ok())
        .filter(|db| db.is_finite());
    if let Some(db) = db.filter(|db| !GAIN_DB_RANGE.contains(db)) {
        tracing::warn!(db, "LARP_HAPTICS_GAIN_DB is outside -24..+24 dB; clamped");
    }
    db.and_then(linear_gain)
        .unwrap_or_else(|| 10f32.powf(DEFAULT_GAIN_DB / 20.0))
}

fn start_gain(text: Option<&str>, ps5_group: bool) -> f32 {
    if text.is_none() && !ps5_group {
        return 10f32.powf(XBOX_GROUP_GAIN_DB / 20.0);
    }
    gain_from_text(text)
}

unsafe fn pad_haptics_group(base: usize) -> Option<usize> {
    // SAFETY: globals of the mapped image; the manager and its groups are the
    // title's, alive while its mixer runs.
    unsafe {
        let manager = std::ptr::read_volatile((base + MANAGER) as *const usize);
        if manager == 0 {
            return None;
        }
        let id = std::ptr::read_volatile((base + PAD_HAPTICS_ID) as *const u16);
        let count = std::ptr::read_volatile((manager + GROUP_COUNT) as *const u32);
        let groups = std::ptr::read_volatile((manager + GROUPS) as *const usize);
        (id != 0xffff && u32::from(id) < count && groups != 0)
            .then(|| groups + usize::from(id) * GROUP_SIZE)
    }
}

#[unsafe(naked)]
extern "system" fn mixer_gate() {
    core::arch::naked_asm!(
        "cmp byte ptr [rip + {active}], 0",
        "jne {hook}",
        "cmp dword ptr [rip + {armed}], 0",
        "jne {hook}",
        "jmp qword ptr [rip + {title}]",
        active = sym ACTIVE,
        armed = sym crate::speaker::ARMED,
        hook = sym output_step,
        title = sym TRAMPOLINE,
    )
}

#[cfg(test)]
static STEPS: AtomicU32 = AtomicU32::new(0);

unsafe extern "system" fn output_step(group: usize) -> usize {
    #[cfg(test)]
    STEPS.fetch_add(1, Ordering::Relaxed);
    let feedback = crate::feedback::Feedback::current();
    if feedback.enabled() && ACTIVE.load(Ordering::Relaxed) {
        let base = IMAGE.load(Ordering::Relaxed);
        // SAFETY: the title's group, on its mixer thread.
        unsafe {
            if pad_haptics_group(base) == Some(group) {
                take(group, feedback);
            }
        }
    }
    if crate::speaker::armed() {
        // SAFETY: the mapped image and a live group on the title's mixer thread.
        unsafe {
            if crate::speaker::is_pad(group) {
                crate::speaker::take(group);
            } else if let Some(bus) = crate::speaker::bus(IMAGE.load(Ordering::Relaxed), group) {
                crate::speaker::take_bus(group, bus);
            }
        }
    }
    let original = TRAMPOLINE.load(Ordering::Relaxed);
    // SAFETY: trampoline executes the displaced prologue and jumps back.
    unsafe {
        std::mem::transmute::<usize, unsafe extern "system" fn(usize) -> usize>(original)(group)
    }
}

unsafe fn take(group: usize, feedback: crate::feedback::Feedback) {
    // SAFETY: fields of the title's group; buffers hold FRAME floats each.
    unsafe {
        let channels = std::ptr::read_volatile((group + GROUP_CHANNELS) as *const u32) as usize;
        let buffers = (group + GROUP_BUFFERS) as *const *const f32;
        if LOG.load(Ordering::Relaxed) && !DESCRIBED.swap(true, Ordering::Relaxed) {
            tracing::info!(
                group = format_args!("{group:#x}"),
                channels,
                output = format_args!(
                    "{:#x}",
                    std::ptr::read_volatile((group + GROUP_OUTPUT) as *const usize)
                ),
                sends = std::ptr::read_volatile((group + GROUP_SENDS) as *const u32),
                "haptics: first PadHaptics frame"
            );
        }
        if channels == 0 {
            return;
        }
        let left = *buffers;
        let right = if channels >= 2 { *buffers.add(1) } else { left };
        if left.is_null() || right.is_null() {
            return;
        }
        let left = std::slice::from_raw_parts(left, FRAME);
        let right = std::slice::from_raw_parts(right, FRAME);
        if let Some(ring) = lock().as_mut()
            && feedback.allows()
        {
            ring.push(left, right);
        }
    }
}

fn start_player() {
    if STOPPING.load(Ordering::Acquire) || PLAYER_STARTED.swap(true, Ordering::AcqRel) {
        return;
    }
    *lock() = Some(Ring::new(RING));
    follow_pad(|| WANTED.store(true, Ordering::Release));
    if let Err(e) = std::thread::Builder::new()
        .name("larp-haptics".into())
        .spawn(player::run)
    {
        follow_pad(|| WANTED.store(false, Ordering::Release));
        PLAYER_STARTED.store(false, Ordering::Release);
        tracing::warn!(error = %e, "haptics: the player thread did not start");
        return;
    }
    tracing::info!(
        gain_db = format_args!(
            "{:.1}",
            20.0 * f32::from_bits(GAIN.load(Ordering::Relaxed)).log10()
        ),
        log = LOG.load(Ordering::Relaxed),
        "haptics: PadHaptics + speaker active for DualSense (LARP_DS_HAPTICS, LARP_HAPTICS_GAIN_DB, LARP_HAPTICS_LOG)"
    );
}

static WAKE_SEQ: Mutex<u64> = Mutex::new(0);
static WAKE: Condvar = Condvar::new();

fn wake_seq() -> u64 {
    *WAKE_SEQ
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn wake_player() {
    let mut seq = WAKE_SEQ
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    *seq = seq.wrapping_add(1);
    WAKE.notify_all();
}

fn wait_for_retry(since_seq: u64, timeout: Duration) {
    let guard = WAKE_SEQ
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let _ = WAKE.wait_timeout_while(guard, timeout, |seq| {
        *seq == since_seq && !STOPPING.load(Ordering::Acquire)
    });
}

/// Called by [`crate::playstation`] when a DualSense connects after launch.
pub(crate) fn on_dualsense_connected() {
    if HOOKED.load(Ordering::Acquire)
        && !STOPPING.load(Ordering::Acquire)
        && !LIVE_DISABLED.load(Ordering::Acquire)
    {
        start_player();
        follow_pad(|| WANTED.store(true, Ordering::Release));
        wake_player();
    }
}

pub(crate) fn clear_pending() {
    if let Some(ring) = lock().as_mut() {
        ring.clear();
    }
}

pub(crate) fn stop() {
    STOPPING.store(true, Ordering::Release);
    follow_pad(|| WANTED.store(false, Ordering::Release));
    clear_pending();
    wake_player();
}

#[cfg(test)]
pub(crate) fn player_started_for_test() -> bool {
    PLAYER_STARTED.load(Ordering::Acquire)
}

#[cfg(test)]
pub(crate) fn reset_for_test() {
    STOPPING.store(false, Ordering::Release);
    follow_pad(|| {
        WANTED.store(false, Ordering::Release);
        PLAYING.store(false, Ordering::Release);
        LOST.store(true, Ordering::Release);
    });
    LIVE_DISABLED.store(false, Ordering::Release);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HookDisabledBy {
    Haptics,
    DualSense,
}

fn hook_disabled_by(
    setting: HapticsSetting,
    mode: impl FnOnce() -> crate::playstation::Mode,
) -> Option<HookDisabledBy> {
    match setting {
        HapticsSetting::Off => Some(HookDisabledBy::Haptics),
        HapticsSetting::Auto if mode() == crate::playstation::Mode::Off => {
            Some(HookDisabledBy::DualSense)
        }
        HapticsSetting::Auto | HapticsSetting::ForceOn => None,
    }
}

unsafe fn patch_gain(base: usize, size: usize) -> Result<(), String> {
    if GAIN_NAME + XBOX_GAIN.len() > size {
        return Err("the image is too small".into());
    }
    // SAFETY: caller's promise; bytes compared first.
    unsafe { larp_loader::patch(base + GAIN_NAME, &XBOX_GAIN, &PS5_GAIN) }.map_err(|e| e.to_string())
}

/// Hooks the mixer's output step, patches `Haptics_PS5_Gain`, installs vehicle
/// engine haptics (`engine_haptics`) and the DualSense speaker hooks (`speaker`).
///
/// # Safety
/// The title image of `size` bytes is mapped at `base` and no title thread runs yet.
pub(crate) unsafe fn install(base: usize, size: usize) {
    use windows_sys::Win32::System::Memory::{
        MEM_COMMIT, MEM_RESERVE, PAGE_EXECUTE_READWRITE, VirtualAlloc, VirtualProtect,
    };
    static INSTALLED: AtomicBool = AtomicBool::new(false);
    if INSTALLED.swap(true, Ordering::AcqRel) {
        return;
    }
    let setting = parse_haptics_setting(std::env::var("LARP_DS_HAPTICS").ok().as_deref());
    match hook_disabled_by(setting, crate::playstation::mode) {
        Some(HookDisabledBy::Haptics) => {
            tracing::debug!("haptics: disabled by LARP_DS_HAPTICS=0");
            return;
        }
        Some(HookDisabledBy::DualSense) => {
            tracing::debug!("haptics: skipped because LARP_DUALSENSE=0");
            return;
        }
        None if crate::playstation::mode() == crate::playstation::Mode::Off => {
            tracing::warn!(
                "haptics: LARP_DUALSENSE=0 opens no DualSense, so none are played; restore Auto for DualSense and restart"
            );
        }
        None => {}
    }
    LOG.store(
        crate::playstation::env_flag("LARP_HAPTICS_LOG"),
        Ordering::Relaxed,
    );
    if OUTPUT_STEP + OUTPUT_PROLOGUE.len() > size {
        return;
    }
    let at = base + OUTPUT_STEP;
    // SAFETY: inside the mapped image (checked above); nothing runs yet.
    let found = unsafe { std::slice::from_raw_parts(at as *const u8, OUTPUT_PROLOGUE.len()) };
    if found != OUTPUT_PROLOGUE {
        tracing::warn!(
            "haptics: not hooked, the mixer's output step is not the expected code (another build?)"
        );
        return;
    }
    let jump = |to: usize| -> [u8; 14] {
        let mut j = [0xff, 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        j[6..].copy_from_slice(&(to as u64).to_le_bytes());
        j
    };
    // SAFETY: fresh executable page for our trampoline.
    let trampoline = unsafe {
        VirtualAlloc(
            std::ptr::null(),
            64,
            MEM_COMMIT | MEM_RESERVE,
            PAGE_EXECUTE_READWRITE,
        )
    }
    .cast::<u8>();
    if trampoline.is_null() {
        return;
    }
    // SAFETY: trampoline page holds displaced prologue + jump back.
    unsafe {
        std::ptr::copy_nonoverlapping(OUTPUT_PROLOGUE.as_ptr(), trampoline, OUTPUT_PROLOGUE.len());
        let back = jump(at + OUTPUT_PROLOGUE.len());
        std::ptr::copy_nonoverlapping(
            back.as_ptr(),
            trampoline.add(OUTPUT_PROLOGUE.len()),
            back.len(),
        );
    }
    let ps5_group = setting == HapticsSetting::ForceOn || crate::playstation::dualsense_present();
    GAIN.store(
        start_gain(
            std::env::var("LARP_HAPTICS_GAIN_DB").ok().as_deref(),
            ps5_group,
        )
        .to_bits(),
        Ordering::Relaxed,
    );
    TRAMPOLINE.store(trampoline as usize, Ordering::Relaxed);
    IMAGE.store(base, Ordering::Relaxed);
    let mut patch = [0x90u8; OUTPUT_PROLOGUE.len()];
    patch[..14].copy_from_slice(&jump(mixer_gate as *const () as usize));
    let mut old = 0;
    // SAFETY: verified function entry, temporarily writable.
    unsafe {
        if VirtualProtect(
            at as *const _,
            patch.len(),
            PAGE_EXECUTE_READWRITE,
            &mut old,
        ) == 0
        {
            tracing::warn!("haptics: not hooked, the mixer's code would not become writable");
            return;
        }
        std::ptr::copy_nonoverlapping(patch.as_ptr(), at as *mut u8, patch.len());
        VirtualProtect(at as *const _, patch.len(), old, &mut old);
    }
    HOOKED.store(true, Ordering::Release);
    // SAFETY: caller's contract (verified 1.0.2.1 build, before title threads start).
    unsafe { install_parts(base, size, ps5_group) };
    if setting == HapticsSetting::ForceOn || crate::playstation::dualsense_present() {
        start_player();
    } else {
        tracing::info!(
            "haptics: mixer hook ready in standby (will start automatically when a DualSense connects; LARP_DS_HAPTICS=0 disables)"
        );
    }
}

unsafe fn install_parts(base: usize, size: usize, ps5_group: bool) {
    // SAFETY: caller's contract.
    let gain = ps5_group.then(|| ("gain", unsafe { patch_gain(base, size) }));
    // SAFETY: caller's contract.
    let engine = (
        "engine settings",
        unsafe { crate::engine_haptics::install(base, size) },
    );
    for (what, result) in gain.into_iter().chain([engine]) {
        match result {
            Ok(()) => tracing::info!("haptics: {what}: as on the PS5"),
            Err(why) => tracing::warn!("haptics: {what}: not placed: {why}"),
        }
    }
    // SAFETY: caller's contract.
    match unsafe { crate::speaker::install(base, size) } {
        Ok(()) => tracing::info!(
            "controller speaker: ready (phone, calls and police radio play on a DualSense over USB; LARP_DS_SPEAKER=both adds the main output, 0 disables)"
        ),
        Err(why) => tracing::warn!("controller speaker: not installed: {why}"),
    }
}

mod player {
    use std::sync::atomic::Ordering;
    use std::time::{Duration, Instant};

    use windows::Win32::Foundation::PROPERTYKEY;
    use windows::Win32::Media::Audio::{
        AUDCLNT_E_DEVICE_INVALIDATED, AUDCLNT_SHAREMODE_SHARED, DEVICE_STATE_ACTIVE, IAudioClient,
        IAudioRenderClient, IMMDevice, IMMDeviceEnumerator, MMDeviceEnumerator, eRender,
    };
    use windows::Win32::System::Com::StructuredStorage::PropVariantClear;
    use windows::Win32::System::Com::{
        CLSCTX_ALL, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemFree,
        STGM_READ,
    };
    use windows::Win32::System::Variant::{VT_LPWSTR, VT_UI4};
    use windows::core::GUID;

    use super::{
        Band, GAIN, LOG, LOW, RATE, STOPPING, Stream, TARGET, TOP_UP, excess, interleave, lock,
        set_playing, usb,
    };
    use crate::endpoint::{Container, container, dualsense};
    use crate::{playstation, speaker};

    const FRIENDLY_NAME: PROPERTYKEY = PROPERTYKEY {
        fmtid: GUID::from_u128(0xa45c254e_df1c_4efd_8020_67d146a850e0),
        pid: 14,
    };
    const DISABLE_SYSFX: PROPERTYKEY = PROPERTYKEY {
        fmtid: GUID::from_u128(0x1da5d803_d492_4edd_8c23_e0c0ffee7f0e),
        pid: 5,
    };
    const BUFFER_HNS: i64 = 400_000;
    const AGAIN: Duration = Duration::from_millis(250);
    const AGAIN_MOST: Duration = Duration::from_secs(8);

    pub(super) fn next_wait(wait: Duration, played: Duration) -> Duration {
        if played >= Duration::from_secs(5) {
            AGAIN
        } else {
            (wait * 2).min(AGAIN_MOST)
        }
    }

    const FADE: u32 = 480;
    const FLOAT_TAG: u16 = 3;
    const EXTENSIBLE_TAG: u16 = 0xfffe;
    const FLOAT_SUBTYPE: GUID = GUID::from_u128(0x00000003_0000_0010_8000_00aa00389b71);

    pub fn run() {
        // SAFETY: COM initialization on our dedicated player thread.
        if let Err(e) = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.ok() {
            tracing::warn!(error = %e, "haptics: no COM; not played");
            return;
        }
        let mut announced = false;
        let mut soon = 0u32;
        let mut stops = 0u32;
        let mut given_up = None;
        let mut tried = None;
        let mut again = AGAIN;
        while !STOPPING.load(Ordering::Acquire) {
            let before_probe = super::wake_seq();
            if let Some(id) = playstation::media_pad() {
                if given_up != Some(id) {
                    announced = false;
                    soon = 20;
                    if tried != Some(id) {
                        tried = Some(id);
                        again = AGAIN;
                    }
                    let began = Instant::now();
                    let played = super::bluetooth::play(id);
                    let pause = again;
                    again = next_wait(again, began.elapsed());
                    speaker::route(None);
                    set_playing(false);
                    if let Err(why) = played {
                        given_up = Some(id);
                        tracing::warn!(
                            why,
                            "haptics: this Bluetooth link does not carry them; falling back to classic rumble until reconnect"
                        );
                    }
                    super::clear_pending();
                    super::wait_for_retry(before_probe, pause);
                    continue;
                }
                super::clear_pending();
                super::wait_for_retry(before_probe, Duration::from_secs(1));
                continue;
            }
            // SAFETY: COM enumeration on our COM-initialized thread.
            match unsafe { find() } {
                Ok(Some(((device, container), name))) => {
                    announced = false;
                    let began = Instant::now();
                    // SAFETY: COM audio playback on our thread.
                    let played = unsafe { play(&device, &name, container) };
                    if began.elapsed() >= Duration::from_secs(5) {
                        soon = 10;
                    }
                    speaker::route(None);
                    set_playing(false);
                    if let Err(e) = played {
                        stops += 1;
                        if !STOPPING.load(Ordering::Acquire) && (stops <= 20 || stops % 100 == 0) {
                            tracing::warn!(
                                error = %e,
                                times = stops,
                                "haptics: playback stopped; looking for the controller again"
                            );
                        }
                    }
                }
                Ok(None) if !announced => {
                    tracing::warn!(
                        "haptics: no DualSense to play on yet (USB or Bluetooth); looking again every few seconds"
                    );
                    announced = true;
                }
                Ok(None) => {}
                Err(e) => tracing::warn!(error = %e, "haptics: could not list audio endpoints"),
            }
            if let Some(ring) = lock().as_mut() {
                ring.clear();
            }
            if STOPPING.load(Ordering::Acquire) {
                break;
            }
            if playstation::media_pad().is_some() {
                continue;
            }
            let pause = if soon > 0 {
                Duration::from_millis(300)
            } else {
                Duration::from_secs(3)
            };
            soon = soon.saturating_sub(1);
            super::wait_for_retry(before_probe, pause);
        }
    }

    #[derive(Default)]
    pub(super) struct Bound(Option<u64>);

    impl Bound {
        pub(super) fn turn(&mut self, owner: Option<u64>) -> Result<Option<u64>, ()> {
            if let Some(now) = owner
                && *self.0.get_or_insert(now) != now
            {
                return Err(());
            }
            Ok(owner)
        }
    }

    pub(super) fn select_endpoint<D, E, I, F>(
        candidates: I,
        mut probe_channels: F,
    ) -> Option<(D, String)>
    where
        I: IntoIterator<Item = (D, String)>,
        F: FnMut(&D, &str) -> Result<u16, E>,
        E: std::fmt::Display,
    {
        for (device, name) in candidates {
            match probe_channels(&device, &name) {
                Ok(4) => return Some((device, name)),
                Ok(channels) => {
                    tracing::debug!(
                        name,
                        channels,
                        "haptics: skipping non-4-channel controller endpoint"
                    );
                }
                Err(error) => {
                    tracing::debug!(
                        name,
                        %error,
                        "haptics: skipping unavailable controller endpoint"
                    );
                }
            }
        }
        None
    }

    type Output = (IMMDevice, Container);

    pub(super) fn playable(container: Option<Container>) -> Option<Container> {
        container.filter(|&container| playstation::on_cable(container))
    }

    unsafe fn find() -> windows::core::Result<Option<(Output, String)>> {
        // SAFETY: COM calls on our thread; PropVariant and CoTaskMem freed after reading.
        unsafe {
            let devices: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
            let list = devices.EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE)?;
            let count = list.GetCount()?;
            let mut candidates = Vec::with_capacity(count as usize);
            for i in 0..count {
                let Ok(device) = list.Item(i) else {
                    continue;
                };
                let Ok(store) = device.OpenPropertyStore(STGM_READ) else {
                    continue;
                };
                let Ok(mut value) = store.GetValue(&FRIENDLY_NAME) else {
                    continue;
                };
                let inner = &value.Anonymous.Anonymous;
                let name = if inner.vt == VT_LPWSTR && !inner.Anonymous.pwszVal.is_null() {
                    inner.Anonymous.pwszVal.to_string().unwrap_or_default()
                } else {
                    String::new()
                };
                let _ = PropVariantClear(&mut value);
                if !dualsense(&device, &name) {
                    continue;
                }
                let container = container(&device);
                if let Some(container) = playable(container) {
                    candidates.push(((device, container), name));
                } else {
                    tracing::debug!(
                        name,
                        ?container,
                        "haptics: skipping an output not known to be a wired open DualSense"
                    );
                }
            }
            Ok(select_endpoint(candidates, |(device, _), _| {
                let client: IAudioClient = device.Activate(CLSCTX_ALL, None)?;
                let format = client.GetMixFormat()?;
                if format.is_null() {
                    return Ok(0);
                }
                let channels = (*format).nChannels;
                CoTaskMemFree(Some(format as *const _));
                Ok::<u16, windows::core::Error>(channels)
            }))
        }
    }

    unsafe fn check_endpoint(device: &IMMDevice, name: &str) {
        // SAFETY: COM property query on active endpoint.
        unsafe {
            let enhanced = device.OpenPropertyStore(STGM_READ).ok().and_then(|store| {
                let mut value = store.GetValue(&DISABLE_SYSFX).ok()?;
                let inner = &value.Anonymous.Anonymous;
                let on = (inner.vt == VT_UI4).then(|| inner.Anonymous.ulVal == 0);
                let _ = PropVariantClear(&mut value);
                on
            });
            if enhanced == Some(true) {
                tracing::warn!(
                    "haptics: Windows audio enhancements are on for \"{name}\" and may reshape the haptics: turn them off (Sound settings)"
                );
            }
        }
    }

    unsafe fn put(out: &[f32], data: *mut u8, float: bool) {
        // SAFETY: `data` has capacity for `out.len()` float or i16 samples.
        unsafe {
            if float {
                std::ptr::copy_nonoverlapping(out.as_ptr(), data.cast::<f32>(), out.len());
            } else {
                let data = std::slice::from_raw_parts_mut(data.cast::<i16>(), out.len());
                for (d, &s) in data.iter_mut().zip(out.iter()) {
                    *d = (s * 32767.0).round() as i16;
                }
            }
        }
    }

    unsafe fn play(
        device: &IMMDevice,
        name: &str,
        container: Container,
    ) -> windows::core::Result<()> {
        // SAFETY: COM calls on our thread; WASAPI buffers written strictly between GetBuffer and ReleaseBuffer.
        unsafe {
            let client: IAudioClient = device.Activate(CLSCTX_ALL, None)?;
            let format = client.GetMixFormat()?;
            if format.is_null() {
                tracing::warn!(name, "haptics: controller returned null mix format; retrying");
                return Ok(());
            }
            let f = *format;
            let float = f.wFormatTag == FLOAT_TAG
                || (f.wFormatTag == EXTENSIBLE_TAG && f.cbSize >= 22 && {
                    let sub = (format as *const u8)
                        .add(24)
                        .cast::<GUID>()
                        .read_unaligned();
                    sub == FLOAT_SUBTYPE
                });
            let channels = usize::from(f.nChannels);
            let rate = f.nSamplesPerSec;
            let bits = f.wBitsPerSample;
            let result =
                client.Initialize(AUDCLNT_SHAREMODE_SHARED, 0, BUFFER_HNS, 0, format, None);
            CoTaskMemFree(Some(format as *const _));
            result?;
            if !(float && bits == 32 || !float && bits == 16) {
                tracing::warn!(
                    bits,
                    float,
                    "haptics: the controller's mix format is not 32-bit float or 16-bit; not played"
                );
                return Ok(());
            }
            if rate != RATE {
                tracing::warn!(
                    rate,
                    "haptics: the controller's rate is not 48 kHz; haptics will play off pitch"
                );
            }
            check_endpoint(device, name);
            let size = client.GetBufferSize()?;
            let render: IAudioRenderClient = client.GetService()?;
            client.Start()?;
            set_playing(true);
            let (mut haptics, mut voice) = (Stream::default(), Stream::default());
            let mut band = Band::new();
            let (mut rise, mut settle, mut strength) = (
                usb::Rise::default(),
                usb::Rise::default(),
                usb::Strength::new(usb::strength()),
            );
            let mut flow = usb::Flow::new(Instant::now());
            let mut bound = Bound::default();
            tracing::info!(
                name,
                channels,
                rate,
                bits,
                buffer = size,
                "haptics: playing on the controller's channels 3 and 4, its speaker on channel 2"
            );
            let target = TARGET.min(size);
            let mut frames = vec![[0f32; 2]; size as usize];
            let mut spoken = vec![0f32; size as usize];
            let mut mixed = vec![0f32; size as usize * channels];
            let mut logged = Instant::now();
            let (mut played, mut voiced) = (0u64, 0u64);
            static QUIET_LINES: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
            let (mut window, mut felt, mut said_all, mut peak) =
                (Instant::now(), 0u64, 0u64, 0f32);
            let mut lost = lock().as_ref().map_or(0, |ring| ring.dropped);
            while !STOPPING.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_millis(2));
                if STOPPING.load(Ordering::Acquire) {
                    break;
                }
                if playstation::media_pad().is_some() {
                    let padding = client.GetCurrentPadding()?;
                    let n = FADE.min(size.saturating_sub(padding)) as usize;
                    if (haptics.playing || band.rumbling()) && n > 0 {
                        frames[..n].fill([0.0; 2]);
                        if let Some(ring) = lock().as_mut() {
                            ring.pop_into(&mut frames[..n]);
                        }
                        let gain = f32::from_bits(GAIN.load(Ordering::Relaxed));
                        let asked = usb::strength();
                        for frame in &mut frames[..n] {
                            *frame = settle.push(strength.push(
                                band.push(rise.push(*frame).map(|x| x * gain)),
                                asked,
                            ));
                        }
                        usb::fade_out(&mut frames[..n]);
                        let data = render.GetBuffer(n as u32)?;
                        let out = &mut mixed[..n * channels];
                        interleave(&frames[..n], 1.0, channels, out);
                        put(out, data, float);
                        render.ReleaseBuffer(n as u32, 0)?;
                        let began = Instant::now();
                        while client.GetCurrentPadding()? > 0
                            && began.elapsed() < Duration::from_millis(60)
                        {
                            std::thread::sleep(Duration::from_millis(2));
                        }
                    }
                    break;
                }
                if !playstation::on_cable(container) {
                    break;
                }
                let Ok(pad) = bound.turn(speaker::usb_owner(container)) else {
                    break;
                };
                speaker::route(pad);
                if LOG.load(Ordering::Relaxed) && logged.elapsed() >= Duration::from_secs(5) {
                    let secs = logged.elapsed().as_secs_f32();
                    if let Some(ring) = lock().as_mut() {
                        tracing::info!(
                            mixer_frames_per_s = ring.frames as f32 / secs,
                            dropped = ring.dropped,
                            peak_db = 20.0 * ring.peak.max(1e-9).log10(),
                            played_per_s = played as f32 / secs,
                            spoken_per_s = voiced as f32 / secs,
                            "haptics: levels"
                        );
                        (ring.frames, ring.dropped, ring.peak) = (0, 0, 0.0);
                        lost = 0;
                    }
                    logged = Instant::now();
                    (played, voiced) = (0, 0);
                }
                let padding = client.GetCurrentPadding()?;
                if flow.stopped(padding, Instant::now()) {
                    let _ = client.Stop();
                    return Err(windows::core::Error::new(
                        AUDCLNT_E_DEVICE_INVALIDATED,
                        "Windows took the controller's sound and did not play it",
                    ));
                }
                let room = target.saturating_sub(padding) as usize;
                let haptic_frames = {
                    let mut guard = lock();
                    let Some(ring) = guard.as_mut() else {
                        return Ok(());
                    };
                    if haptics.ready(ring.len) {
                        ring.trim(ring.len - excess(ring.len, padding));
                        ring.len
                    } else {
                        0
                    }
                };
                let speaker_frames = if voice.ready(speaker::queued()) {
                    speaker::drop_oldest(excess(speaker::queued(), padding));
                    speaker::queued()
                } else {
                    0
                };
                let n = match speaker::together(haptic_frames, speaker_frames).min(room) {
                    0 if (haptics.playing || voice.playing || band.rumbling()) && padding < LOW => {
                        ((LOW + TOP_UP - padding) as usize).min(room)
                    }
                    n => n,
                };
                if n == 0 {
                    continue;
                }
                let real = match lock().as_mut() {
                    Some(ring) if haptics.playing => ring.pop_into(&mut frames[..n]),
                    _ => 0,
                };
                frames[real..n].fill([0.0; 2]);
                let said = if voice.playing {
                    speaker::drain_into(&mut spoken[..n])
                } else {
                    0
                };
                if haptics.playing || band.rumbling() {
                    let gain = f32::from_bits(GAIN.load(Ordering::Relaxed));
                    for frame in &mut frames[..n] {
                        *frame = band.push(rise.push(*frame).map(|x| x * gain));
                    }
                }
                let asked = usb::strength();
                for frame in &mut frames[..n] {
                    *frame = settle.push(strength.push(*frame, asked));
                }
                let data = render.GetBuffer(n as u32)?;
                let out = &mut mixed[..n * channels];
                interleave(&frames[..n], 1.0, channels, out);
                speaker::interleave(&spoken[..said], channels, out);
                put(out, data, float);
                render.ReleaseBuffer(n as u32, 0)?;
                flow.gave(n);
                played += real as u64;
                voiced += said as u64;
                felt += real as u64;
                said_all += said as u64;
                peak = frames[..n]
                    .iter()
                    .flatten()
                    .fold(peak, |m, x| m.max(x.abs()));
                if window.elapsed() >= Duration::from_secs(10) {
                    speaker::tell_first_sounds();
                    let (speaker_over, speaker_gaps) = speaker::trouble();
                    let dropped = lock().as_ref().map_or(0, |ring| ring.dropped);
                    let haptics_lost = dropped.saturating_sub(std::mem::replace(&mut lost, dropped));
                    let trouble = speaker_gaps > 0 || haptics_lost > u64::from(RATE / 10);
                    if trouble || QUIET_LINES.fetch_add(1, Ordering::Relaxed) < 30 {
                        tracing::info!(
                            haptics_ms = felt / 48,
                            speaker_ms = said_all / 48,
                            haptics_peak = peak,
                            haptics_lost_ms = haptics_lost / 48,
                            speaker_over,
                            speaker_gaps,
                            "haptics: USB, the last 10 s"
                        );
                    }
                    (window, felt, said_all, peak) = (Instant::now(), 0, 0, 0.0);
                }
                if haptics.playing && !haptics.played(n, real) && !band.rumbling() {
                    band.reset();
                }
                if voice.playing {
                    voice.played(n, said);
                }
            }
            let _ = client.Stop();
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_mixer_is_the_titles_own_without_a_dualsense() {
        extern "system" fn titles(group: usize) -> usize {
            group + 1
        }
        let _routing = crate::speaker::ROUTING
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        TRAMPOLINE.store(titles as *const () as usize, Ordering::Release);
        let manager = 0usize;
        IMAGE.store(
            (&raw const manager as usize).wrapping_sub(MANAGER),
            Ordering::Release,
        );
        // SAFETY: `mixer_gate` has the output step's signature.
        let gate: extern "system" fn(usize) -> usize =
            unsafe { std::mem::transmute(mixer_gate as *const ()) };
        let hooked = || {
            let before = STEPS.load(Ordering::Relaxed);
            assert_eq!(gate(0x1000), 0x1001);
            STEPS.load(Ordering::Relaxed) != before
        };
        let want = |on| follow_pad(|| WANTED.store(on, Ordering::Release));
        *lock() = Some(Ring::new(8));
        assert!(!hooked());
        want(true);
        assert!(!hooked() && !playing());
        set_playing(true);
        assert!(!hooked() && !playing());
        set_playing(false);
        dualsense_open(true);
        assert!(!hooked());
        set_playing(true);
        assert!(hooked());
        lock().as_mut().unwrap().push(&[1.0], &[1.0]);
        dualsense_open(false);
        assert!(!hooked() && !playing());
        assert_eq!(lock().as_ref().unwrap().len, 0);
        dualsense_open(true);
        assert!(hooked());
        dualsense_open(false);
        set_playing(false);
        want(false);
    }

    #[test]
    fn filter_passes_low_tones_and_blocks_aliasing_above_1500_hz() {
        let measure = |hz: f64| -> f64 {
            let mut band = Band::new();
            let mut peak = 0.0f32;
            for i in 0..4800 {
                let s = (std::f64::consts::TAU * hz * i as f64 / f64::from(RATE)).sin() as f32 * 0.25;
                let y = band.push([s, s])[0];
                if i > 1000 {
                    peak = peak.max(y.abs());
                }
            }
            f64::from(peak) / 0.25
        };
        let pass = measure(120.0);
        let stop = measure(2500.0);
        assert!(pass > 0.85, "120 Hz gain {pass}");
        assert!(stop < 0.01, "2500 Hz leak {stop}");
    }

    #[test]
    fn limiter_and_fuller_keep_strong_signals_bounded() {
        let mut lim = Limit::<1>::new(LIMIT);
        for i in 0..4800 {
            let s = 4.0 * (i as f32 * 0.02).sin();
            let ([y], g) = lim.push([s]);
            if i > LOOK + 100 {
                assert!(y.abs() <= 1.0, "i={i} y={y}");
                let f = fuller(y, g);
                assert!(f.abs() <= 1.05, "i={i} f={f}");
            }
        }
    }

    #[test]
    fn ring_and_interleave_and_stream_behave() {
        let mut ring = Ring::new(4);
        ring.push(&[0.1, 0.2, 0.3], &[0.4, 0.5, 0.6]);
        assert_eq!(ring.len, 3);
        let mut out = [[0.0; 2]; 2];
        assert_eq!(ring.pop_into(&mut out), 2);
        assert_eq!(out, [[0.1, 0.4], [0.2, 0.5]]);
        ring.trim(0);
        assert_eq!(ring.len, 0);

        let mut interleaved = [0.0; 8];
        interleave(&[[0.5, -0.25], [2.0, -2.0]], 1.0, 4, &mut interleaved);
        assert_eq!(interleaved, [0.0, 0.0, 0.5, -0.25, 0.0, 0.0, 1.0, -1.0]);

        assert_eq!(excess(1000, 1000), 0);
        assert_eq!(excess(2500, 1000), 2500);
        assert_eq!(excess(2500, 500), 2500 + 500 - START);
        assert_eq!(
            player::next_wait(Duration::from_millis(250), Duration::from_secs(1)),
            Duration::from_millis(500)
        );
        assert_eq!(
            player::next_wait(Duration::from_secs(4), Duration::from_secs(10)),
            Duration::from_millis(250)
        );
    }

    #[test]
    fn setting_and_gain_parsing() {
        assert_eq!(parse_haptics_setting(None), HapticsSetting::Auto);
        assert_eq!(parse_haptics_setting(Some("0")), HapticsSetting::Off);
        assert_eq!(parse_haptics_setting(Some("1")), HapticsSetting::ForceOn);
        assert_eq!(
            hook_disabled_by(HapticsSetting::Auto, || crate::playstation::Mode::Off),
            Some(HookDisabledBy::DualSense)
        );
        assert_eq!(
            hook_disabled_by(HapticsSetting::ForceOn, || crate::playstation::Mode::Off),
            None
        );
        assert!((start_gain(None, true) - 1.0).abs() < 1e-5);
        assert!((start_gain(None, false) - 10f32.powf(8.0 / 20.0)).abs() < 1e-5);
    }
}
