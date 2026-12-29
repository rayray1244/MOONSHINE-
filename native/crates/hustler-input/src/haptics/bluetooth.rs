//! DualSense HD haptics over Bluetooth (pure-Rust `0x32` reports, zero
//! external codec dependencies).
//!
//! Over USB the DualSense exposes a 4-channel USB audio endpoint; over
//! Bluetooth it takes HD haptics inside HID output report `0x32` (142 bytes):
//! one block of 32 stereo signed 8-bit samples at 3 kHz (10.667 ms per block,
//! matching 512 mixer frames at 48 kHz), preceded by stream packet `0x11` and
//! terminated with the Bluetooth HID CRC-32 (seed `0xA2`).
//!
//! Controller speaker routing over Bluetooth requires Opus CELT framing
//! (`0x39`), which is omitted in the offline `--locked` native workspace so
//! phone/GPS/cop-scanner audio seamlessly stays on the main output while
//! wireless HD haptics run at full PS5 DSP quality (and plays on the built-in
//! DualSense speaker over USB).
//!
//! Report layout, buffer depths and timing follow vingt-2/dualsense-companion
//! (MIT) and egormanga/SAxense.

use std::time::Duration;

/// Mixer frames in a block of haptics, and its stereo frames at 3 kHz.
const BLOCK: usize = 512;
const STEP: usize = 16;
const BLOCK_BYTES: usize = BLOCK / STEP * 2;
/// A block's time (512 / 48000 s).
const PERIOD: Duration = Duration::from_nanos(10_666_667);

const HAPTICS_SIZE: usize = 142;
/// The pad's default haptics buffer depth, roughly in ms (`LARP_DS_BT_BUFFER`).
const DEPTH: u8 = 0x20;

/// Adaptive buffer depth levels for Bluetooth links that stall under load.
const DEPTHS: [u8; 2] = [DEPTH, 0x40];

/// The Bluetooth adapter, as its driver describes it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Adapter {
    /// The Bluetooth SIG's company number.
    maker: u16,
    /// The core specification's: 6 is 4.0, 9 is 5.0, 12 is 5.3.
    version: u8,
    /// Its fastest packets for classic Bluetooth, in Mbit/s.
    mbit: u8,
}

impl Adapter {
    /// From a `BTH_LOCAL_RADIO_INFO`: a `BTH_DEVICE_INFO`, flags (u32), HCI
    /// revision (u16) and version (u8), then LMP features (u64), maker and
    /// LMP revision (u16) and LMP version (u8), aligned or packed by its size.
    fn read(info: &[u8]) -> Option<Adapter> {
        let features = match info.len() {
            296 => 280,
            292 => 279,
            280 => 267,
            _ => return None,
        };
        let bits = u64::from_le_bytes(info[features..features + 8].try_into().ok()?);
        let maker = u16::from_le_bytes([info[features + 8], info[features + 9]]);
        let version = info[features + 12];
        // Enhanced data rate at 2 and at 3 Mbit/s.
        let mbit = match ((bits >> 25) & 1, (bits >> 26) & 1) {
            (0, _) => 1,
            (_, 0) => 2,
            _ => 3,
        };
        (bits != 0 && (1..=32).contains(&version)).then_some(Adapter {
            maker,
            version,
            mbit,
        })
    }

    /// Starting level in [`DEPTHS`]: older pre-4.0 or 1 Mbit/s adapters start
    /// with the deeper buffer.
    fn level(self) -> usize {
        match self {
            Adapter { mbit: 1, .. } | Adapter { version: ..6, .. } => 1,
            _ => 0,
        }
    }

    fn maker_name(self) -> &'static str {
        match self.maker {
            2 => "Intel",
            10 => "Qualcomm (CSR)",
            15 => "Broadcom",
            29 | 69 => "Qualcomm",
            70 => "MediaTek",
            93 => "Realtek",
            _ => "other",
        }
    }
}

/// The vendor and product in a USB device's path, and nothing else of it.
fn usb_id(path: &str) -> Option<&str> {
    let at = path.to_ascii_lowercase().find("vid_")?;
    path.get(at..at + 17).filter(|id| id.is_ascii())
}

fn seal(mut report: Vec<u8>, size: usize) -> Vec<u8> {
    report.resize(size - 4, 0);
    let crc = crate::playstation::crc32(&[&[0xA2], &report]);
    report.extend_from_slice(&crc.to_le_bytes());
    report
}

/// Report `0x32`: one block of 32 stereo signed 8-bit 3 kHz haptics samples.
fn haptics_report(block: &[u8; BLOCK_BYTES], counter: u8, depth: u8) -> Vec<u8> {
    let mut r = vec![
        0x32,
        counter << 4,
        0x80 | 0x11,
        7,
        0xFE,
        0,
        0,
        0,
        0,
        depth,
        counter,
    ];
    r.extend_from_slice(&[0x80 | 0x12, BLOCK_BYTES as u8]);
    r.extend_from_slice(block);
    seal(r, HAPTICS_SIZE)
}

/// A strength in percent, from 25 to 500, as a factor.
fn parse_strength(text: &str) -> Option<f32> {
    let text = text
        .trim()
        .trim_start_matches('\u{feff}')
        .trim_end_matches('%')
        .trim();
    text.parse::<f32>()
        .ok()
        .filter(|p| p.is_finite())
        .map(|percent| percent.clamp(25.0, 500.0) / 100.0)
}

/// Vibration Strength's default, its strongest step: what a PS5 sends at its
/// own default, "Strong (Standard)". Haptics Boost goes up to ten times that.
pub(super) const STRENGTH: f32 = 1.0;

/// Vibration Strength step corresponding to legacy `LARP_DS_BT_HAPTICS` percent
/// (`200` -> `1.0`, `100` -> `0.5`, clamped to `0.1..=1.0`).
fn strength_step(text: &str) -> Option<f32> {
    let step = ((parse_strength(text)? * 5.0).round() as usize).clamp(1, 10);
    Some(step as f32 / 10.0)
}

/// The strength where the menu does not say: the step that
/// `LARP_DS_BT_HAPTICS` asks for in percent, else [`STRENGTH`].
pub(crate) fn strength() -> f32 {
    static ASKED: std::sync::OnceLock<f32> = std::sync::OnceLock::new();
    *ASKED.get_or_init(|| {
        std::env::var("LARP_DS_BT_HAPTICS")
            .ok()
            .as_deref()
            .and_then(strength_step)
            .unwrap_or(STRENGTH)
    })
}

/// A filtered sample as the pad takes it.
fn to_i8(x: f32) -> u8 {
    (x * 127.0).round().clamp(-127.0, 127.0) as i8 as u8
}

/// What the pad takes of filtered mixer frames: every 16th sample into one 64-byte block.
fn pack_one(frames: &[[f32; 2]]) -> [u8; BLOCK_BYTES] {
    let mut block = [0u8; BLOCK_BYTES];
    for (out, frame) in block.chunks_exact_mut(2).zip(frames.chunks_exact(STEP)) {
        let [l, r] = frame[STEP - 1];
        (out[0], out[1]) = (to_i8(l), to_i8(r));
    }
    block
}

/// Mixer frames kept ready beyond a report's own (the mixer works in bursts
/// of 256), and the most: past it the oldest are dropped.
const SPARE: usize = 256;
const MOST_SPARE: usize = 1536;

/// How many of `queued` to drop before a report takes `need`.
fn surplus(queued: usize, need: usize) -> usize {
    if queued > need + MOST_SPARE {
        queued - need - SPARE
    } else {
        0
    }
}

/// Whether a sound that has `queued` frames, the first for `waited`, starts in
/// a report that takes `need`: enough of it is there, or no more is coming.
fn starts(queued: usize, waited: Duration, need: usize) -> bool {
    queued >= need + SPARE || waited.as_secs_f32() * 48_000.0 >= (need + 2 * SPARE) as f32
}

pub(super) use stream::play;

mod stream {
    use std::sync::atomic::Ordering;
    use std::time::{Duration, Instant};

    use super::super::{Band, GAIN, LOG, STOPPING, lock, rumble, set_playing, usb};
    use super::{
        Adapter, BLOCK, DEPTHS, HAPTICS_SIZE, PERIOD, haptics_report, pack_one, starts, strength,
        surplus, usb_id,
    };
    use crate::{playstation, speaker};

    /// Silence sent after the haptics end: the pad plays out what it holds,
    /// and starts a short effect only once some 80 ms are queued.
    const HAPTICS_TAIL: usize = 24;
    /// Quieter than this is silence.
    const FLOOR: f32 = 1e-4;
    /// Later than this, the clock starts again from now.
    const LATE: Duration = Duration::from_millis(60);
    /// So many stalls/failures in [`WINDOW`] step down the buffer depth; past
    /// the last level, or with `MOST_FAILED` consecutive failed writes, fall
    /// back to classic rumble until reconnect.
    const MOST_STALLS: u32 = 6;
    const MOST_FAILED: u32 = 8;
    const WINDOW: Duration = Duration::from_secs(10);

    #[derive(Default)]
    struct Stats {
        reports: u32,
        failed: u32,
        stalls: u32,
        short: u32,
        dropped: usize,
        slowest: Duration,
        writing: Duration,
        peak: u8,
    }

    /// Raises this thread's priority while timed `0x32` reports go out.
    struct Highest(i32);

    impl Highest {
        fn set() -> Highest {
            use windows_sys::Win32::System::Threading::{
                GetCurrentThread, GetThreadPriority, SetThreadPriority, THREAD_PRIORITY_HIGHEST,
            };
            // SAFETY: this thread's own pseudo handle.
            unsafe {
                let before = GetThreadPriority(GetCurrentThread());
                SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
                Highest(before)
            }
        }
    }

    impl Drop for Highest {
        fn drop(&mut self) {
            use windows_sys::Win32::System::Threading::{GetCurrentThread, SetThreadPriority};
            if self.0 != i32::MAX {
                // SAFETY: this thread's own pseudo handle.
                unsafe { SetThreadPriority(GetCurrentThread(), self.0) };
            }
        }
    }

    /// Plays `0x32` HD haptics on Bluetooth pad `id` until it disconnects or
    /// USB takes over (`Ok`), or `Err` when its link cannot carry the stream.
    pub(in super::super) fn play(id: u64) -> Result<(), String> {
        let Some(out) = playstation::media_out(id) else {
            return Ok(());
        };
        if out.length() < HAPTICS_SIZE {
            return Err(format!("its output reports hold {} bytes", out.length()));
        }
        let asked_depth = std::env::var("LARP_DS_BT_BUFFER")
            .ok()
            .and_then(|v| v.trim().parse::<u8>().ok())
            .map(|v| v.clamp(8, 127));
        let level = match playstation::bluetooth_radio() {
            Some((path, info)) => {
                let adapter = Adapter::read(&info);
                let start = adapter.map_or(0, Adapter::level);
                tracing::info!(
                    usb = usb_id(&path).unwrap_or("not USB"),
                    maker = adapter.map_or("unknown", Adapter::maker_name),
                    ?adapter,
                    start,
                    "haptics: Bluetooth adapter found"
                );
                start
            }
            None => 0,
        };
        let _priority = Highest::set();
        // Keep phone/GPS/cop-scanner audio on the main output over Bluetooth.
        speaker::route(None);
        set_playing(true);
        stream(
            level,
            asked_depth,
            || playstation::media_pad() == Some(id),
            |report| out.write(report),
        )
    }

    /// Sends timed `0x32` haptics reports with `write` while `there()` holds.
    pub(super) fn stream(
        mut level: usize,
        asked_depth: Option<u8>,
        there: impl Fn() -> bool,
        mut write: impl FnMut(&[u8]) -> bool,
    ) -> Result<(), String> {
        let depth_for = |lvl: usize| {
            let base = DEPTHS[lvl];
            asked_depth.map_or(base, |asked| if lvl == 0 { asked } else { asked.max(base) })
        };
        let mut depth = depth_for(level);
        tracing::info!(
            level,
            depth,
            speaker = false,
            "haptics: playing HD haptics (0x32) over Bluetooth"
        );
        tracing::info!(
            percent = strength() * 100.0,
            "haptics: strength over Bluetooth, where the menu does not say"
        );
        let mut band = Band::new();
        let (mut rise, mut settle, mut louder) = (
            usb::Rise::default(),
            usb::Rise::default(),
            usb::Strength::new(usb::strength()),
        );
        let mut felt = 0usize;
        let mut flowing = false;
        let mut felt_since: Option<Instant> = None;
        let mut next: Option<Instant> = None;
        let mut counter = 0u8;
        let mut failed = 0;
        let mut stats = Stats::default();
        let mut window = Instant::now();
        loop {
            let last = !there();
            if STOPPING.load(Ordering::Acquire) || last && felt == 0 {
                return Ok(());
            }
            match next {
                Some(at) => {
                    let now = Instant::now();
                    if at > now {
                        std::thread::sleep(at - now);
                    } else if now - at > LATE {
                        stats.stalls += 1;
                        next = Some(now);
                    }
                }
                None => std::thread::sleep(Duration::from_millis(2)),
            }
            let strength = usb::strength();
            let gain = f32::from_bits(GAIN.load(Ordering::Relaxed));
            if felt == 0 {
                let mut ring = lock();
                let Some(ring) = ring.as_mut() else {
                    return Ok(());
                };
                if ring.len == 0 || ring.silent(FLOOR / gain.max(1e-3)) {
                    ring.clear();
                    felt_since = None;
                } else if starts(
                    ring.len,
                    felt_since.get_or_insert_with(Instant::now).elapsed(),
                    BLOCK,
                ) {
                    felt = HAPTICS_TAIL;
                    felt_since = None;
                    flowing = true;
                    band.reset();
                } else if rumble::on() {
                    felt = HAPTICS_TAIL;
                    flowing = false;
                    band.reset();
                }
            } else if !flowing {
                let mut ring = lock();
                let Some(ring) = ring.as_mut() else {
                    return Ok(());
                };
                if ring.len == 0 {
                    felt_since = None;
                } else if starts(
                    ring.len,
                    felt_since.get_or_insert_with(Instant::now).elapsed(),
                    BLOCK,
                ) {
                    flowing = true;
                    felt_since = None;
                }
            }

            if felt == 0 {
                next = None;
            } else {
                if next.is_none() {
                    counter = 0;
                    next = Some(Instant::now());
                }
                let mut frames = [[0f32; 2]; BLOCK];
                if flowing {
                    let mut ring = lock();
                    let Some(ring) = ring.as_mut() else {
                        return Ok(());
                    };
                    let over = surplus(ring.len, BLOCK);
                    ring.trim(ring.len - over);
                    stats.dropped += over;
                    let got = ring.pop_into(&mut frames);
                    stats.short += u32::from(got > 0 && got < BLOCK);
                }
                for frame in &mut frames {
                    *frame = settle.push(
                        louder.push(band.push(rise.push(*frame).map(|x| x * gain)), strength),
                    );
                }
                if last {
                    usb::fade_out(&mut frames);
                }
                let mut block = pack_one(&frames);
                let loudest = block
                    .iter()
                    .map(|&b| (b as i8).unsigned_abs())
                    .max()
                    .unwrap_or(0);
                stats.peak = stats.peak.max(loudest);
                let noise = strength.max(1.0);
                felt = if f32::from(loudest) > noise {
                    HAPTICS_TAIL
                } else {
                    felt.saturating_sub(1)
                };
                if f32::from(loudest) <= noise {
                    block = [0; super::BLOCK_BYTES];
                }
                let report = haptics_report(&block, counter, depth);
                counter = counter.wrapping_add(1);
                let began = Instant::now();
                let went = write(&report);
                if last {
                    return Ok(());
                }
                let took = began.elapsed();
                stats.reports += 1;
                stats.writing += took;
                stats.slowest = stats.slowest.max(took);
                if went {
                    failed = 0;
                } else {
                    failed += 1;
                    stats.failed += 1;
                    if failed >= MOST_FAILED {
                        return Err(format!("{failed} reports in a row did not go out"));
                    }
                }
                next = next.map(|at| at + PERIOD);
            }

            if window.elapsed() >= WINDOW {
                if stats.reports > 0 {
                    let trouble = stats.failed + stats.stalls + stats.short > 0 || stats.dropped > 0;
                    static QUIET_LINES: std::sync::atomic::AtomicU32 =
                        std::sync::atomic::AtomicU32::new(0);
                    if trouble
                        || LOG.load(Ordering::Relaxed)
                        || QUIET_LINES.fetch_add(1, Ordering::Relaxed) < 30
                    {
                        tracing::info!(
                            reports = stats.reports,
                            failed = stats.failed,
                            stalls = stats.stalls,
                            short = stats.short,
                            dropped_ms = stats.dropped as f32 / 48.0,
                            write_ms = stats.writing.as_secs_f32() * 1000.0 / stats.reports as f32,
                            slowest_ms = stats.slowest.as_secs_f32() * 1000.0,
                            haptics_peak = stats.peak,
                            "haptics: Bluetooth 0x32, the last 10 s"
                        );
                    }
                }
                if stats.stalls + stats.failed >= MOST_STALLS {
                    level += 1;
                    if level >= DEPTHS.len() {
                        return Err(format!(
                            "{} stalls and {} failed reports in 10 s",
                            stats.stalls, stats.failed
                        ));
                    }
                    depth = depth_for(level);
                    tracing::info!(
                        level,
                        depth,
                        "haptics: this Bluetooth link struggles; increasing buffer depth"
                    );
                }
                stats = Stats::default();
                window = Instant::now();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn crc_holds(report: &[u8]) -> bool {
        let (body, crc) = report.split_at(report.len() - 4);
        crate::playstation::crc32(&[&[0xA2], body]).to_le_bytes() == crc
    }

    #[test]
    fn of_an_adapters_path_only_its_usb_id_is_told() {
        assert_eq!(
            usb_id(r"\\?\usb#vid_8087&pid_0026#5&abcdef&0&14#{0850302a}"),
            Some("vid_8087&pid_0026")
        );
        assert_eq!(usb_id(r"\\?\pci#ven_8086"), None);
        assert_eq!(usb_id("vid_80"), None);
    }

    #[test]
    fn haptics_report_as_the_pad_takes_it() {
        let block: [u8; BLOCK_BYTES] = std::array::from_fn(|i| i as u8);
        let r = haptics_report(&block, 0x12, 0x20);
        assert_eq!(r.len(), 142);
        assert_eq!(
            r[..13],
            [0x32, 0x20, 0x91, 7, 0xFE, 0, 0, 0, 0, 0x20, 0x12, 0x92, 64]
        );
        assert_eq!(r[13..77], block);
        assert!(r[77..138].iter().all(|&b| b == 0));
        assert!(crc_holds(&r));
    }

    #[test]
    fn the_adapter_sets_the_start() {
        let info = |size: usize, at: usize, features: u64, version: u8| {
            let mut info = vec![0u8; size];
            info[at..at + 8].copy_from_slice(&features.to_le_bytes());
            info[at + 8..at + 10].copy_from_slice(&2u16.to_le_bytes());
            info[at + 12] = version;
            info
        };
        let modern = Adapter {
            maker: 2,
            version: 12,
            mbit: 3,
        };
        let features = 0x877b_ffdb_fe0f_febf;
        assert_eq!(Adapter::read(&info(296, 280, features, 12)), Some(modern));
        assert_eq!(Adapter::read(&info(292, 279, features, 12)), Some(modern));
        assert_eq!(modern.level(), 0);
        let slow = Adapter::read(&info(296, 280, features & !(3 << 25), 12)).unwrap();
        assert_eq!((slow.mbit, slow.level()), (1, 1));
        assert_eq!(Adapter { version: 4, ..modern }.level(), 1);
        assert_eq!(Adapter::read(&[]), None);
        assert_eq!(Adapter::read(&[0; 296]), None);
    }

    #[test]
    fn queues_start_and_stay_short() {
        assert!(!starts(512, Duration::ZERO, 512));
        assert!(starts(768, Duration::ZERO, 512));
        assert!(starts(256, Duration::from_millis(25), 512));
        assert_eq!(surplus(2048, 512), 0);
        assert_eq!(surplus(2049, 512), 2049 - 768);
    }

    #[test]
    fn the_strength_reads_from_a_string() {
        assert_eq!(strength_step("200"), Some(1.0));
        assert_eq!(strength_step("\u{feff}100%\r\n"), Some(0.5));
        assert_eq!(strength_step("9000"), Some(STRENGTH));
        assert_eq!(strength_step("strong"), None);
    }

    #[test]
    fn usb_and_bluetooth_match_at_every_step() {
        use super::super::{Band, interleave, usb};
        const N: usize = 48 * BLOCK;
        let signal = |most: f32| -> Vec<[f32; 2]> {
            let mut band = Band::new();
            (0..N)
                .map(|i| {
                    let t = i as f32 * std::f32::consts::TAU / 48_000.0;
                    let x = most
                        * (0.7 * (t * 110.0).sin() + 0.3 * (t * 290.0).sin())
                        * i as f32
                        / N as f32;
                    band.push([x, -0.5 * x])
                })
                .collect()
        };
        let louder = |signal: &[[f32; 2]], by: f32| -> Vec<[f32; 2]> {
            let mut s = usb::Strength::new(by);
            signal.iter().map(|&f| s.push(f, by)).collect()
        };
        let over_usb = |signal: &[[f32; 2]], by: f32| -> Vec<f32> {
            let mut out = vec![0.0; N * 4];
            interleave(&louder(signal, by), 1.0, 4, &mut out);
            out.chunks_exact(4)
                .skip(STEP - 1)
                .step_by(STEP)
                .flat_map(|f| [f[2], f[3]])
                .collect()
        };
        let over_bluetooth = |signal: &[[f32; 2]], by: f32| -> Vec<f32> {
            let blocks = louder(signal, by);
            blocks
                .chunks_exact(BLOCK)
                .flat_map(pack_one)
                .map(|b| f32::from(b as i8) / 127.0)
                .collect()
        };
        const ROUND: f32 = 0.5 / 127.0 + 1e-5;
        let mut before = (0.0, 0.0);
        for step in 1..=10 {
            let by = step as f32 * 0.5;
            let weak = signal(0.45 / by.max(0.5));
            let (u, b) = (over_usb(&weak, by), over_bluetooth(&weak, by));
            assert_eq!(u.len(), b.len());
            for (u, b) in u.iter().zip(&b) {
                assert!(
                    (b - u).abs() <= ROUND,
                    "step {step}: {u} over USB, {b} over Bluetooth"
                );
            }
            let full = signal(1.0);
            let (u, b) = (over_usb(&full, by), over_bluetooth(&full, by));
            for (u, b) in u.iter().zip(&b) {
                assert!(
                    (u - b).abs() <= ROUND,
                    "step {step}: {u} over USB, {b} over Bluetooth at full"
                );
            }
            let power = |x: &[f32]| (x.iter().map(|x| x * x).sum::<f32>() / x.len() as f32).sqrt();
            let now = (power(&u), power(&b));
            assert!(
                now.0 > before.0 && now.1 > before.1,
                "step {step}: {before:?} {now:?}"
            );
            assert!(u.iter().chain(&b).all(|x| x.abs() <= 1.0));
            before = now;
        }
    }

    #[test]
    fn samples_round_to_the_nearest_step() {
        assert_eq!(to_i8(1.0) as i8, 127);
        assert_eq!(to_i8(-2.0) as i8, -127);
        assert_eq!(to_i8(0.006) as i8, 1);
        assert_eq!(to_i8(-0.003) as i8, 0);
    }
}
