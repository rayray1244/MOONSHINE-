// VODKA Continued, 2026-12-27. Native rendering and settings integration for PR #340. See native/NOTICE.md for credits.
// MOONSHINE v0.13.0: NVIDIA auto mip-bias curve (+0.05 epsilon, 0.99..0.85 DLAA ramp) and title
// sampler mip-bias hooks (0x28F_19D0, 0x12B_9680) adapted from Larp More Better v0.9.1 (8e9044a),
// GPL-3.0-or-later. See ATTRIBUTION.md and LICENSE.
//! Extra bias for dynamic samplers (texture_bias, LARP_MIP_BIAS) and the title's own upscaler
//! mip-bias calculation. Automatic modes fill in the upscaler bias only where the title did not
//! supply it. A number shifts even a material sampler that already took word 12.
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering::Relaxed};

use larp_game::settings::{MIP_BIAS_AUTO, MIP_BIAS_AUTO_SOFT};
use windows::Win32::Graphics::Direct3D12::*;

const BUILD: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";
const UPSCALER_MIP_BIAS_RVA: usize = 0x28F_19D0;
const UPSCALER_MIP_BIAS_ENTRY: &[u8] = &[0x48, 0x83, 0xEC, 0x28, 0xC5, 0xFA, 0x2A, 0xC1];
const SAMPLER_KEY_BIAS_RVA: usize = 0x12B_9680;
const SAMPLER_KEY_BIAS_ENTRY: &[u8] = &[
    0x80, 0x39, 0x00, 0x74, 0x14, 0xC5, 0xFA, 0x10, 0x05, 0x93, 0x9A, 0x2F, 0x06,
];
const SAMPLER_ELIGIBILITY_RVA: usize = 0x75B_311C;
const SAMPLER_GLOBAL_BIAS_RVA: usize = 0x75B_3120;

/// NVIDIA DLSS Programming Guide mip LOD bias constants (adapted from LMB v0.9.1 `sampler.rs`).
const DLAA_SCALE: f32 = 0.99;
const FULL_BIAS_SCALE: f32 = 0.85;
const DLSS_MIP_BIAS_EPSILON: f32 = 0.05;
const SHARPEST_BIAS: f32 = -3.0;
const AUTO_BIAS_FLOOR: f32 = -1.0;

static ASKED: AtomicU64 = AtomicU64::new(0);
static RATIO: AtomicU32 = AtomicU32::new(0);
static TITLE_BASE: AtomicUsize = AtomicUsize::new(0);
static NATIVE_AUTO_BIAS: AtomicBool = AtomicBool::new(false);

#[derive(Clone, Copy, Debug, PartialEq)]
enum Mode {
    Off,
    Auto,
    AutoSoft,
    Offset(f32),
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum TitleCurve {
    Stock,
    Nvidia,
    Nyquist,
    Fixed(f32),
}

fn parse_title_curve(raw: Option<&str>, disable_flag: Option<&str>) -> TitleCurve {
    if disable_flag.is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false" | "no")) {
        return TitleCurve::Stock;
    }
    match raw.map(str::trim).filter(|s| !s.is_empty()) {
        None => TitleCurve::Nvidia,
        Some(v) if v.eq_ignore_ascii_case("stock") => TitleCurve::Stock,
        Some(v) if v.eq_ignore_ascii_case("nvidia") || v.eq_ignore_ascii_case("auto") => TitleCurve::Nvidia,
        Some(v) if v.eq_ignore_ascii_case("nyquist") || v.eq_ignore_ascii_case("soft") => TitleCurve::Nyquist,
        Some(v) => v
            .parse::<f32>()
            .ok()
            .filter(|n| n.is_finite())
            .map_or(TitleCurve::Nvidia, |n| TitleCurve::Fixed(n.clamp(0.0, 2.0))),
    }
}

fn title_curve() -> TitleCurve {
    static CURVE: OnceLock<TitleCurve> = OnceLock::new();
    *CURVE.get_or_init(|| {
        parse_title_curve(
            std::env::var("LARP_TEXTURE_BIAS").ok().as_deref(),
            std::env::var("LARP_NVIDIA_MIP_BIAS").ok().as_deref(),
        )
    })
}

pub(crate) fn ask(value: f64) {
    ASKED.store(value.to_bits(), Relaxed);
}

fn mode() -> Mode {
    match f64::from_bits(ASKED.load(Relaxed)) {
        MIP_BIAS_AUTO => Mode::Auto,
        MIP_BIAS_AUTO_SOFT => Mode::AutoSoft,
        0.0 => Mode::Off,
        v if (-16.0..=16.0).contains(&v) => Mode::Offset(v as f32),
        _ => Mode::Off,
    }
}

/// Render width over output width, or none while DLSS is off.
pub(super) fn set_scale(ratio: Option<f32>) {
    RATIO.store(
        ratio
            .filter(|r| r.is_finite() && *r > 0.0)
            .map_or(0, f32::to_bits),
        Relaxed,
    );
}

pub(super) fn render_ratio() -> f32 {
    f32::from_bits(RATIO.load(Relaxed))
}

/// NVIDIA DLSS Programming Guide mip-bias curve with `+0.05` epsilon and `0.99..0.85` DLAA ease-in
/// ramp. Eliminates curved-surface moiré rings and `-1.0` oversharpening at DLAA.
fn nvidia_mip_bias(ratio: f32) -> f32 {
    if !ratio.is_finite() || ratio <= 0.0 {
        return 0.0;
    }
    if ratio >= DLAA_SCALE {
        return 0.0;
    }
    let ramp = ((DLAA_SCALE - ratio) / (DLAA_SCALE - FULL_BIAS_SCALE)).clamp(0.0, 1.0);
    (ratio.log2() - ramp * (1.0 - DLSS_MIP_BIAS_EPSILON)).max(SHARPEST_BIAS)
}

fn title_mip_bias(curve: TitleCurve, render_w: i32, output_w: i32) -> f32 {
    if render_w <= 0 || output_w <= 0 {
        return 0.0;
    }
    let scale = render_w as f32 / output_w as f32;
    let log2 = scale.log2();
    match curve {
        TitleCurve::Stock => (log2 - 1.0).clamp(-2.0, 0.0),
        TitleCurve::Fixed(offset) => ((log2 - 1.0).clamp(-2.0, 0.0) + offset).clamp(SHARPEST_BIAS, 0.0),
        TitleCurve::Nyquist => {
            if scale >= DLAA_SCALE {
                0.0
            } else {
                log2.max(AUTO_BIAS_FLOOR)
            }
        }
        TitleCurve::Nvidia => nvidia_mip_bias(scale),
    }
}

fn native_auto_bias(curve: TitleCurve, render_w: i32, output_w: i32) -> bool {
    !matches!(curve, TitleCurve::Fixed(_)) && render_w > 0 && render_w == output_w
}

fn replacing_authored_bias(bias: f32, render_w: i32, output_w: i32) -> f32 {
    if bias == 0.0 && render_w > 0 && output_w > 0 {
        -f32::MIN_POSITIVE
    } else {
        bias
    }
}

fn eligible_secondary_mip_bias(authored: f32, global: f32, native_auto: bool) -> f32 {
    if global != 0.0 {
        global
    } else if native_auto && authored.is_finite() && authored < 0.0 {
        // Clamp the console's signed 1.4 secondary field, then ease by one mip at native scale.
        (authored.max(-2.0) + 1.0).min(0.0)
    } else {
        authored
    }
}

/// Replacement for the title's upscaler mip-bias calculator (`0x28F_19D0`).
pub extern "system" fn upscaler_mip_bias(render_w: i32, output_w: i32) -> f32 {
    static LAST: AtomicU32 = AtomicU32::new(u32::MAX);
    let curve = title_curve();
    let bias = title_mip_bias(curve, render_w, output_w);
    if LAST.swap(bias.to_bits(), Relaxed) != bias.to_bits() {
        tracing::info!(render_w, output_w, bias, ?curve, "samplers: upscaler texture mip LOD bias");
    }
    let native_auto = native_auto_bias(curve, render_w, output_w);
    NATIVE_AUTO_BIAS.store(native_auto, Relaxed);
    if native_auto {
        0.0
    } else {
        replacing_authored_bias(bias, render_w, output_w)
    }
}

/// Replacement for the title's sampler-key secondary bias rewrite (`0x12B_9680`).
unsafe extern "system" fn sampler_key_bias(key: *mut u8) {
    let base = TITLE_BASE.load(Relaxed);
    // SAFETY: the matched title function receives a writable 36-byte sampler key,
    // and these image globals are the exact operands of the replaced function.
    unsafe {
        if key.read() == 0
            || ((base + SAMPLER_ELIGIBILITY_RVA) as *const u8).read_volatile() == 1
                && key.add(8).read() & 0x20 == 0
        {
            return;
        }
        let global = ((base + SAMPLER_GLOBAL_BIAS_RVA) as *const f32).read_volatile();
        let secondary = key.add(4).cast::<f32>();
        let authored = secondary.read_unaligned();
        secondary.write_unaligned(eligible_secondary_mip_bias(
            authored,
            global,
            NATIVE_AUTO_BIAS.load(Relaxed),
        ));
    }
}

/// Installs the NVIDIA auto mip-bias curve hooks (`0x28F_19D0` and `0x12B_9680`) in the title
/// image before any title thread starts. Disabled with `LARP_NVIDIA_MIP_BIAS=0` or `LARP_TEXTURE_BIAS=stock`.
///
/// # Safety
/// `base` is the mapped retail image and no title thread is running yet.
#[allow(dead_code)]
pub(crate) unsafe fn install(base: usize) -> Result<(), String> {
    if crate::title::BUILD != BUILD {
        return Ok(());
    }
    let curve = title_curve();
    if curve == TitleCurve::Stock {
        tracing::info!("samplers: stock title mip-bias curve kept (LARP_NVIDIA_MIP_BIAS=0 / stock)");
        return Ok(());
    }
    // SAFETY: verified entry bytes for retail build b99f876b before any title thread runs.
    if let Err(e) = unsafe {
        larp_loader::replace(
            base + UPSCALER_MIP_BIAS_RVA,
            UPSCALER_MIP_BIAS_ENTRY,
            upscaler_mip_bias as *const () as usize,
        )
    } {
        tracing::warn!("samplers: upscaler mip-bias hook at +{UPSCALER_MIP_BIAS_RVA:#x} skipped: {e}");
        return Ok(());
    }
    TITLE_BASE.store(base, Relaxed);
    // SAFETY: verified entry bytes for retail build b99f876b before any title thread runs.
    if let Err(e) = unsafe {
        larp_loader::replace(
            base + SAMPLER_KEY_BIAS_RVA,
            SAMPLER_KEY_BIAS_ENTRY,
            sampler_key_bias as *const () as usize,
        )
    } {
        tracing::warn!("samplers: sampler key bias hook at +{SAMPLER_KEY_BIAS_RVA:#x} skipped: {e}");
    } else {
        tracing::info!(?curve, "samplers: installed NVIDIA auto mip-bias curve hooks (0x28F_19D0, 0x12B_9680)");
    }
    Ok(())
}

fn offset(mode: Mode, ratio: f32) -> f32 {
    let v = match mode {
        Mode::Off => 0.0,
        Mode::Offset(v) => v,
        _ if !ratio.is_finite() || ratio <= 0.0 => 0.0,
        Mode::Auto => nvidia_mip_bias(ratio),
        Mode::AutoSoft => ratio.log2().clamp(SHARPEST_BIAS, 0.0),
    };
    if v.is_finite() {
        v.clamp(-16.0, 16.0)
    } else {
        0.0
    }
}

fn offset_beside(mode: Mode, ratio: f32, biased: bool) -> f32 {
    match mode {
        Mode::Auto | Mode::AutoSoft if biased => 0.0,
        _ => offset(mode, ratio),
    }
}

fn apply(mut desc: D3D12_SAMPLER_DESC, offset: f32) -> D3D12_SAMPLER_DESC {
    // Filter names comparison and min/max reduction. A plain sampler can
    // have an unused ComparisonFunc. Keep flat ranges and point reads too.
    let filter = desc.Filter.0;
    let reduction = (filter >> 7) & 3;
    if offset == 0.0
        || reduction != 0
        || desc.MinLOD >= desc.MaxLOD
        || (filter & 0x40 == 0 && filter & 0x14 == 0)
    {
        return desc;
    }
    let bias = if desc.MipLODBias.is_nan() {
        0.0
    } else {
        desc.MipLODBias
    };
    desc.MipLODBias = (bias + offset).clamp(D3D12_MIP_LOD_BIAS_MIN, D3D12_MIP_LOD_BIAS_MAX);
    desc
}

pub(super) fn adjust_beside(desc: D3D12_SAMPLER_DESC, biased: bool) -> D3D12_SAMPLER_DESC {
    apply(desc, offset_beside(mode(), render_ratio(), biased))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_two_automatic_offsets_need_a_scale_and_no_bias_from_the_title() {
        for ratio in [0.0, -1.0, f32::NAN, f32::INFINITY] {
            assert_eq!(offset(Mode::Auto, ratio), 0.0);
            assert_eq!(offset(Mode::AutoSoft, ratio), 0.0);
        }
        // NVIDIA auto curve: 0.0 at DLAA (>=0.99), smooth 0.99..0.85 ramp, +0.05 epsilon, -3.0 floor.
        for (ratio, nvidia, soft) in [
            (1.0, 0.0, 0.0),
            (0.99, 0.0, 0.99f32.log2()),
            (0.92, 0.92f32.log2() - 0.5 * 0.95, 0.92f32.log2()),
            (0.85, 0.85f32.log2() - 0.95, 0.85f32.log2()),
            (2.0 / 3.0, (2.0f32 / 3.0).log2() - 0.95, (2.0f32 / 3.0).log2()),
            (0.5, -1.95, -1.0),
            (1.0 / 3.0, (1.0f32 / 3.0).log2() - 0.95, (1.0f32 / 3.0).log2()),
            (0.15, SHARPEST_BIAS, 0.15f32.log2()),
        ] {
            for (mode, want) in [(Mode::Auto, nvidia), (Mode::AutoSoft, soft)] {
                assert!(
                    (offset_beside(mode, ratio, false) - want).abs() < 1e-5,
                    "{mode:?} at {ratio}: got {}, want {want}",
                    offset_beside(mode, ratio, false)
                );
                assert_eq!(offset_beside(mode, ratio, true), 0.0);
            }
        }
        for biased in [true, false] {
            assert_eq!(offset_beside(Mode::Off, 0.5, biased), 0.0);
            assert_eq!(offset_beside(Mode::Offset(-0.35), 0.0, biased), -0.35);
        }
    }

    #[test]
    fn title_curve_and_secondary_easing_match_nvidia_guide() {
        assert_eq!(title_mip_bias(TitleCurve::Nvidia, 0, 3840), 0.0);
        assert_eq!(title_mip_bias(TitleCurve::Nvidia, 3840, 0), 0.0);
        assert_eq!(title_mip_bias(TitleCurve::Nvidia, 3840, 3840), 0.0);
        assert!((title_mip_bias(TitleCurve::Nvidia, 2560, 3840) - (-1.5349625)).abs() < 1e-5);
        assert!((title_mip_bias(TitleCurve::Nvidia, 1920, 3840) - (-1.95)).abs() < 1e-5);
        assert!((title_mip_bias(TitleCurve::Nvidia, 1280, 3840) - (-2.5349625)).abs() < 1e-5);
        assert_eq!(title_mip_bias(TitleCurve::Nyquist, 1920, 3840), -1.0);
        assert_eq!(title_mip_bias(TitleCurve::Nyquist, 1280, 3840), -1.0);
        assert_eq!(title_mip_bias(TitleCurve::Nyquist, 3840, 3840), 0.0);
        assert_eq!(title_mip_bias(TitleCurve::Stock, 3840, 3840), -1.0);
        assert!((title_mip_bias(TitleCurve::Fixed(0.5), 2560, 3840) - (-1.0849625)).abs() < 1e-5);

        // Secondary key bias policy: global replaces authored; native-auto eases negative authored by +1 mip.
        assert_eq!(eligible_secondary_mip_bias(-2.0, -1.535, false), -1.535);
        assert_eq!(eligible_secondary_mip_bias(-2.0, 0.0, true), -1.0);
        assert_eq!(eligible_secondary_mip_bias(-2.5, 0.0, true), -1.0);
        assert_eq!(eligible_secondary_mip_bias(-0.5, 0.0, true), 0.0);
        assert_eq!(eligible_secondary_mip_bias(0.5, 0.0, true), 0.5);
        assert_eq!(eligible_secondary_mip_bias(-1.5, 0.0, false), -1.5);
        assert_eq!(replacing_authored_bias(0.0, 3820, 3840), -f32::MIN_POSITIVE);
        assert_eq!(replacing_authored_bias(-1.5, 2560, 3840), -1.5);

        assert_eq!(parse_title_curve(None, None), TitleCurve::Nvidia);
        assert_eq!(parse_title_curve(None, Some("0")), TitleCurve::Stock);
        assert_eq!(parse_title_curve(Some("stock"), None), TitleCurve::Stock);
        assert_eq!(parse_title_curve(Some("nyquist"), None), TitleCurve::Nyquist);
        assert_eq!(parse_title_curve(Some("0.25"), None), TitleCurve::Fixed(0.25));
    }

    #[test]
    fn only_mip_filtered_colour_reads_get_the_extra_offset() {
        let d = D3D12_SAMPLER_DESC {
            Filter: D3D12_FILTER_MIN_MAG_MIP_LINEAR,
            ComparisonFunc: D3D12_COMPARISON_FUNC_ALWAYS,
            MipLODBias: -0.5,
            MaxLOD: 12.0,
            ..Default::default()
        };
        for filter in [
            D3D12_FILTER_COMPARISON_MIN_MAG_MIP_LINEAR,
            D3D12_FILTER_MINIMUM_MIN_MAG_MIP_LINEAR,
            D3D12_FILTER_MAXIMUM_ANISOTROPIC,
            D3D12_FILTER_MIN_MAG_MIP_POINT,
            D3D12_FILTER_MIN_MAG_POINT_MIP_LINEAR,
        ] {
            let kept = D3D12_SAMPLER_DESC {
                Filter: filter,
                ..d
            };
            assert_eq!(apply(kept, -1.0), kept);
        }
        for max in [0.0, -1.0] {
            let flat = D3D12_SAMPLER_DESC { MaxLOD: max, ..d };
            assert_eq!(apply(flat, -1.0), flat);
        }
        assert_eq!(apply(d, 0.0), d);
        assert_eq!(apply(d, -1.0).MipLODBias, -1.5);
        let aniso = D3D12_SAMPLER_DESC {
            Filter: D3D12_FILTER_ANISOTROPIC,
            ..d
        };
        assert_eq!(apply(aniso, 0.25).MipLODBias, -0.25);
        let positive = D3D12_SAMPLER_DESC {
            MipLODBias: 1.0,
            ..d
        };
        assert_eq!(apply(d, -16.0).MipLODBias, D3D12_MIP_LOD_BIAS_MIN);
        assert_eq!(apply(positive, 16.0).MipLODBias, D3D12_MIP_LOD_BIAS_MAX);
    }
}
