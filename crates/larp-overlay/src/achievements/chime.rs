//! Procedural Xbox-style achievement chime synthesizer (48 kHz 16-bit stereo WAV)
//! with zero-dependency non-blocking Windows `winmm.dll` `PlaySoundW` playback.

use std::f64::consts::TAU;
use std::sync::atomic::{AtomicUsize, Ordering};

/// Sample rate of synthesized chimes (48 kHz stereo).
pub const SAMPLE_RATE: u32 = 48_000;
/// Stereo channels.
pub const CHANNELS: u16 = 2;
/// 16-bit signed PCM.
pub const BITS_PER_SAMPLE: u16 = 16;

/// Duration of the standard (<50G) 2-note Xbox-style chime in seconds.
pub const STANDARD_DURATION_SECS: f64 = 0.95;
/// Duration of the rare (50G+) golden diamond arpeggio chime in seconds.
pub const RARE_DURATION_SECS: f64 = 1.35;

/// Synthesize a complete in-memory 48 kHz 16-bit stereo RIFF/WAVE buffer.
///
/// - `rare == false`: warm 2-note Xbox-style bell/marimba chime (`E5 -> B5`, ~0.95s)
/// - `rare == true`: radiant 4-note golden diamond arpeggio (`E5 -> G#5 -> B5 -> E6`, ~1.35s)
/// - `volume`: `0..=100` (clamped); `0` yields valid silent PCM samples.
pub fn synthesize_wav(rare: bool, volume: u8) -> Vec<u8> {
    let duration = if rare {
        RARE_DURATION_SECS
    } else {
        STANDARD_DURATION_SECS
    };
    let frames = (duration * f64::from(SAMPLE_RATE)).round() as usize;
    let data_bytes = frames * usize::from(CHANNELS) * usize::from(BITS_PER_SAMPLE / 8);

    let mut buf = Vec::with_capacity(44 + data_bytes);
    write_wav_header(&mut buf, data_bytes as u32);

    let clamped_vol = volume.min(100);
    if clamped_vol == 0 {
        buf.resize(44 + data_bytes, 0);
        return buf;
    }

    let gain = f64::from(clamped_vol) / 100.0;
    let sr = f64::from(SAMPLE_RATE);
    let fade_out_secs = if rare { 0.040 } else { 0.030 };
    let fade_start = duration - fade_out_secs;

    for frame in 0..frames {
        let t = frame as f64 / sr;
        let (mut left, mut right) = if rare {
            sample_rare(t)
        } else {
            sample_standard(t)
        };

        // Smooth end-of-buffer cosine fade-out so playback never clicks.
        if t >= fade_start {
            let u = ((t - fade_start) / fade_out_secs).clamp(0.0, 1.0);
            let env = 0.5 * (1.0 + (std::f64::consts::PI * u).cos());
            left *= env;
            right *= env;
        }

        // Soft limiter + volume scaling (keeps peaks lush & glitch-free below full scale).
        let l = (left * gain * 0.85).tanh();
        let r = (right * gain * 0.85).tanh();

        let li = (l * 32_767.0).round().clamp(-32_767.0, 32_767.0) as i16;
        let ri = (r * 32_767.0).round().clamp(-32_767.0, 32_767.0) as i16;
        buf.extend_from_slice(&li.to_le_bytes());
        buf.extend_from_slice(&ri.to_le_bytes());
    }

    buf
}

/// Play the procedural Xbox achievement chime asynchronously on a detached thread.
///
/// Safe no-op when `volume == 0` or if Windows audio playback is unavailable.
pub fn play(rare: bool, volume: u8) {
    let clamped = volume.min(100);
    if clamped == 0 {
        return;
    }

    // Bound concurrent chime worker threads against rapid test-button spam.
    static ACTIVE_THREADS: AtomicUsize = AtomicUsize::new(0);
    if ACTIVE_THREADS.fetch_add(1, Ordering::AcqRel) >= 2 {
        ACTIVE_THREADS.fetch_sub(1, Ordering::AcqRel);
        return;
    }

    let spawned = std::thread::Builder::new()
        .name("moonshine-chime".to_owned())
        .spawn(move || {
            let wav = synthesize_wav(rare, clamped);
            platform::play_wav_blocking(&wav);
            ACTIVE_THREADS.fetch_sub(1, Ordering::AcqRel);
        });

    if spawned.is_err() {
        ACTIVE_THREADS.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Musical pitches (A4 = 440 Hz).
const E4: f64 = 329.627_556_912_869_9;
const B4: f64 = 493.883_301_256_124_1;
const E5: f64 = 659.255_113_825_739_8;
const GS5: f64 = 830.609_395_159_890_3;
const B5: f64 = 987.766_602_512_248_3;
const E6: f64 = 1_318.510_227_651_479_7;

/// Warm 2-note Xbox-style harmonic bell/marimba chime (`E5 -> B5`).
fn sample_standard(t: f64) -> (f64, f64) {
    let (mut l, mut r) = (0.0, 0.0);
    add_bell(&mut l, &mut r, t, 0.000, E5, 0.28, 0.56, -0.18, 0.40);
    add_warm_pad(&mut l, &mut r, t, 0.000, E4, 0.012, 0.22, 0.14);
    add_bell(&mut l, &mut r, t, 0.145, B5, 0.36, 0.66, 0.18, 0.55);
    add_bell(&mut l, &mut r, t, 0.145, E6, 0.28, 0.13, 0.00, 0.90);
    (l, r)
}

/// Radiant golden diamond arpeggio (`E5 -> G#5 -> B5 -> E6`) with crystalline shimmer swell.
fn sample_rare(t: f64) -> (f64, f64) {
    let (mut l, mut r) = (0.0, 0.0);
    // Warm golden harmonic bed swelling under the arpeggio.
    add_warm_pad(&mut l, &mut r, t, 0.000, E4, 0.14, 0.72, 0.13);
    add_warm_pad(&mut l, &mut r, t, 0.040, B4, 0.16, 0.74, 0.10);

    // Ascending E-major diamond bell arpeggio panning smoothly left -> right.
    add_bell(&mut l, &mut r, t, 0.000, E5, 0.34, 0.48, -0.30, 0.45);
    add_bell(&mut l, &mut r, t, 0.110, GS5, 0.36, 0.50, -0.10, 0.55);
    add_bell(&mut l, &mut r, t, 0.220, B5, 0.42, 0.54, 0.12, 0.65);
    add_bell(&mut l, &mut r, t, 0.340, E6, 0.54, 0.60, 0.24, 1.35);

    // High crystalline sparkle chorus on the diamond peak.
    if t >= 0.340 {
        let dt = t - 0.340;
        let attack = smooth_attack(dt, 0.025);
        let decay = (-dt / 0.46).exp();
        let env = attack * decay * 0.14;
        let shimmer_l = (TAU * (E6 * 2.0 + 1.4) * dt).sin();
        let shimmer_r = (TAU * (E6 * 2.0 - 1.4) * dt).sin();
        l += shimmer_l * env;
        r += shimmer_r * env;
    }

    (l, r)
}

#[allow(clippy::too_many_arguments)]
fn add_bell(
    left: &mut f64,
    right: &mut f64,
    t: f64,
    onset: f64,
    freq: f64,
    tau: f64,
    amp: f64,
    pan: f64,
    detune_hz: f64,
) {
    if t < onset {
        return;
    }
    let dt = t - onset;
    let attack = smooth_attack(dt, 0.006);

    // Fundamental + octave bell + crisp 3rd partial + stereo shimmer 4th partial.
    let p1 = (TAU * freq * dt).sin() * (-dt / tau).exp() * 0.62;
    let p2 = (TAU * (freq * 2.0) * dt).sin() * (-dt / (tau * 0.58)).exp() * 0.24;
    let p3 = (TAU * (freq * 3.0) * dt).sin() * (-dt / (tau * 0.34)).exp() * 0.09;
    let p4_l = (TAU * (freq * 4.0 + detune_hz) * dt).sin() * (-dt / (tau * 0.46)).exp() * 0.05;
    let p4_r = (TAU * (freq * 4.0 - detune_hz) * dt).sin() * (-dt / (tau * 0.46)).exp() * 0.05;

    let base = p1 + p2 + p3;
    let (gain_l, gain_r) = pan_gains(pan);
    let scale = amp * attack;
    *left += (base + p4_l) * scale * gain_l;
    *right += (base + p4_r) * scale * gain_r;
}

fn add_warm_pad(
    left: &mut f64,
    right: &mut f64,
    t: f64,
    onset: f64,
    freq: f64,
    attack_secs: f64,
    tau: f64,
    amp: f64,
) {
    if t < onset {
        return;
    }
    let dt = t - onset;
    let env = smooth_attack(dt, attack_secs) * (-dt / tau).exp() * amp;
    let tone = (TAU * freq * dt).sin() * 0.8 + (TAU * (freq * 2.0) * dt).sin() * 0.2;
    *left += tone * env;
    *right += tone * env;
}

fn smooth_attack(dt: f64, attack_secs: f64) -> f64 {
    if dt >= attack_secs {
        1.0
    } else {
        let u = (dt / attack_secs).clamp(0.0, 1.0);
        0.5 * (1.0 - (std::f64::consts::PI * u).cos())
    }
}

fn pan_gains(pan: f64) -> (f64, f64) {
    let angle = (pan.clamp(-1.0, 1.0) + 1.0) * std::f64::consts::FRAC_PI_4;
    (angle.cos() * std::f64::consts::SQRT_2, angle.sin() * std::f64::consts::SQRT_2)
}

fn write_wav_header(buf: &mut Vec<u8>, data_bytes: u32) {
    let byte_rate = SAMPLE_RATE * u32::from(CHANNELS) * u32::from(BITS_PER_SAMPLE / 8);
    let block_align = CHANNELS * (BITS_PER_SAMPLE / 8);

    buf.extend_from_slice(b"RIFF");
    buf.extend_from_slice(&data_bytes.saturating_add(36).to_le_bytes());
    buf.extend_from_slice(b"WAVE");

    buf.extend_from_slice(b"fmt ");
    buf.extend_from_slice(&16u32.to_le_bytes()); // PCM fmt chunk length
    buf.extend_from_slice(&1u16.to_le_bytes()); // WAVE_FORMAT_PCM
    buf.extend_from_slice(&CHANNELS.to_le_bytes());
    buf.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    buf.extend_from_slice(&byte_rate.to_le_bytes());
    buf.extend_from_slice(&block_align.to_le_bytes());
    buf.extend_from_slice(&BITS_PER_SAMPLE.to_le_bytes());

    buf.extend_from_slice(b"data");
    buf.extend_from_slice(&data_bytes.to_le_bytes());
}

#[cfg(windows)]
mod platform {
    use std::ffi::c_void;
    use std::sync::{Mutex, OnceLock};

    type HModule = *mut c_void;
    type FarProc = *const c_void;
    type PlaySoundWFn = unsafe extern "system" fn(*const u8, HModule, u32) -> i32;

    const SND_SYNC: u32 = 0x0000;
    const SND_NODEFAULT: u32 = 0x0002;
    const SND_MEMORY: u32 = 0x0004;

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn LoadLibraryA(lp_lib_file_name: *const u8) -> HModule;
        fn GetProcAddress(h_module: HModule, lp_proc_name: *const u8) -> FarProc;
    }

    fn resolve_play_sound() -> Option<PlaySoundWFn> {
        static FN: OnceLock<Option<PlaySoundWFn>> = OnceLock::new();
        *FN.get_or_init(|| {
            // SAFETY: Null-terminated ASCII module/symbol names; winmm.dll remains loaded
            // for the lifetime of the process so the function pointer stays valid.
            unsafe {
                let module = LoadLibraryA(b"winmm.dll\0".as_ptr());
                if module.is_null() {
                    return None;
                }
                let proc = GetProcAddress(module, b"PlaySoundW\0".as_ptr());
                if proc.is_null() {
                    return None;
                }
                Some(std::mem::transmute::<FarProc, PlaySoundWFn>(proc))
            }
        })
    }

    pub fn play_wav_blocking(wav: &[u8]) {
        if wav.len() < 44 {
            return;
        }
        static PLAY_LOCK: Mutex<()> = Mutex::new(());
        let _guard = PLAY_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(play_sound) = resolve_play_sound() {
            // SAFETY: `wav` is an immutable valid RIFF/WAVE memory buffer that stays alive
            // for the entire synchronous `SND_SYNC` call.
            unsafe {
                let _ = play_sound(
                    wav.as_ptr(),
                    std::ptr::null_mut(),
                    SND_MEMORY | SND_SYNC | SND_NODEFAULT,
                );
            }
        }
    }
}

#[cfg(not(windows))]
mod platform {
    pub fn play_wav_blocking(_wav: &[u8]) {}
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pcm_energy(wav: &[u8]) -> (f64, i16) {
        let mut sum_sq = 0.0f64;
        let mut peak = 0i16;
        for chunk in wav[44..].chunks_exact(2) {
            let sample = i16::from_le_bytes([chunk[0], chunk[1]]);
            sum_sq += f64::from(sample) * f64::from(sample);
            peak = peak.max(sample.saturating_abs());
        }
        let rms = (sum_sq / ((wav.len() - 44) / 2) as f64).sqrt();
        (rms, peak)
    }

    fn verify_wav_header(wav: &[u8]) {
        assert!(wav.len() > 44);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(&wav[8..12], b"WAVE");
        assert_eq!(&wav[12..16], b"fmt ");
        assert_eq!(&wav[36..40], b"data");

        let riff_size = u32::from_le_bytes(wav[4..8].try_into().unwrap());
        let data_size = u32::from_le_bytes(wav[40..44].try_into().unwrap());
        assert_eq!(riff_size as usize + 8, wav.len());
        assert_eq!(data_size as usize + 44, wav.len());

        let format = u16::from_le_bytes(wav[20..22].try_into().unwrap());
        let channels = u16::from_le_bytes(wav[22..24].try_into().unwrap());
        let sample_rate = u32::from_le_bytes(wav[24..28].try_into().unwrap());
        let bits = u16::from_le_bytes(wav[34..36].try_into().unwrap());
        assert_eq!(format, 1);
        assert_eq!(channels, 2);
        assert_eq!(sample_rate, 48_000);
        assert_eq!(bits, 16);
    }

    #[test]
    fn wav_synthesizer_produces_valid_standard_and_rare_chimes() {
        let std_wav = synthesize_wav(false, 80);
        let rare_wav = synthesize_wav(true, 80);

        verify_wav_header(&std_wav);
        verify_wav_header(&rare_wav);
        assert!(rare_wav.len() > std_wav.len(), "rare chime should be longer than standard");

        let (std_rms, std_peak) = pcm_energy(&std_wav);
        let (rare_rms, rare_peak) = pcm_energy(&rare_wav);
        assert!(std_rms > 500.0 && std_peak > 4_000, "standard chime energy too low: rms={std_rms} peak={std_peak}");
        assert!(rare_rms > 500.0 && rare_peak > 4_000, "rare chime energy too low: rms={rare_rms} peak={rare_peak}");

        // Volume scaling monotonic: 100 > 40 > 0.
        let (rms_40, _) = pcm_energy(&synthesize_wav(false, 40));
        let (rms_100, _) = pcm_energy(&synthesize_wav(false, 100));
        assert!(rms_100 > std_rms && std_rms > rms_40);

        // Tail fades cleanly to near-zero (no click at end of buffer).
        let tail = &std_wav[std_wav.len() - 8..];
        for pair in tail.chunks_exact(2) {
            let s = i16::from_le_bytes([pair[0], pair[1]]);
            assert!(s.abs() < 32, "non-zero tail sample {s}");
        }
    }

    #[test]
    fn wav_volume_zero_produces_valid_silence() {
        for rare in [false, true] {
            let silent = synthesize_wav(rare, 0);
            verify_wav_header(&silent);
            let (rms, peak) = pcm_energy(&silent);
            assert_eq!(rms, 0.0);
            assert_eq!(peak, 0);
        }
    }
}
