//! How large the title draws its world under its own temporal upscaler
//! (`LARP_PC_SCALE`, or `upscaler=off` + `upscaler_mode=native`).
//!
//! Ported from `native/crates/hustler-pc/src/scale.rs`.
//!
//! The title draws at two thirds of the output's width and height and leaves the
//! rest to its built-in TAAU: a float immediate in the code that sets that
//! upscaler up (`mov dword ptr [rcx + 0x90], 0.6667` at `+0x28F_1E78`). At
//! 3840x2160 that renders 2560x1440 internally; at 2560x1440 it renders
//! 1706x960. With `LARP_PC_SCALE=1` (or `upscaler=off` + `upscaler_mode=native`),
//! the title draws every pixel of the output natively (`1.0x`) without running
//! an external FSR/DLSS Native AA pass.
//!
//! Not set, nothing is changed.

use std::path::Path;

/// Retail `1.0.2.1` executable BLAKE3 digest (`larp_game::hooks`).
const RETAIL_1_0_2_1_BLAKE3: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";

/// The upscaler's settings: `mov dword ptr [rcx + 0x90], 0.6667`, in retail `1.0.2.1`.
const SETTING: usize = 0x28F_1E78;
const TWO_THIRDS: f32 = f32::from_bits(0x3F2A_AAAB);
/// What the title itself cuts a scale to.
const LEAST: f32 = 0.2;

/// The instruction that sets `scale`.
fn sets(scale: f32) -> [u8; 10] {
    let mut code = [0xC7, 0x81, 0x90, 0, 0, 0, 0, 0, 0, 0];
    code[6..].copy_from_slice(&scale.to_bits().to_le_bytes());
    code
}

/// What `LARP_PC_SCALE` asks for; `None`: unset or blank.
fn asked_env(value: Option<&str>) -> Result<Option<f32>, String> {
    let Some(value) = value.map(str::trim).filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    match value.parse::<f32>() {
        Ok(scale) if (LEAST..=1.0).contains(&scale) => Ok(Some(scale)),
        _ => Err(format!("LARP_PC_SCALE={value}: a scale is a number from {LEAST} to 1")),
    }
}

/// Extracts `(upscaler, upscaler_mode)` from `settings.ini` text, ignoring
/// `;` / `#` comments and blank lines.
fn parse_ini_upscaler(ini: &str) -> (Option<String>, Option<String>) {
    let mut upscaler = None;
    let mut mode = None;
    for line in ini.lines() {
        let stripped = line.split([';', '#']).next().unwrap_or("").trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
        let Some((key, val)) = stripped.split_once('=') else {
            continue;
        };
        let key = key.trim();
        let val = val.trim();
        if val.is_empty() {
            continue;
        }
        if key.eq_ignore_ascii_case("upscaler") {
            upscaler = Some(val.to_owned());
        } else if key.eq_ignore_ascii_case("upscaler_mode") {
            mode = Some(val.to_owned());
        }
    }
    (upscaler, mode)
}

fn is_upscaler_off(value: &str) -> bool {
    let v = value.trim();
    v == "0" || v.eq_ignore_ascii_case("off")
}

fn is_native_mode(value: &str) -> bool {
    let v = value.trim();
    v.eq_ignore_ascii_case("native") || v.parse::<f32>().ok().is_some_and(|s| (s - 1.0).abs() < 1e-6)
}

/// Resolves the requested built-in TAAU internal scale:
/// 1. Explicit `LARP_PC_SCALE` (`0.2..=1.0`) always wins.
/// 2. Otherwise, `upscaler=off` + `upscaler_mode=native` (env overrides
///    `settings.ini`) requests true native `1.0`.
fn resolve_scale(
    pc_scale: Option<&str>,
    upscaler_env: Option<&str>,
    mode_env: Option<&str>,
    ini_text: Option<&str>,
) -> Result<Option<(f32, &'static str)>, String> {
    if let Some(scale) = asked_env(pc_scale)? {
        return Ok(Some((scale, "LARP_PC_SCALE")));
    }
    let (ini_up, ini_mode) = ini_text.map(parse_ini_upscaler).unwrap_or((None, None));
    let upscaler = upscaler_env
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .or(ini_up.as_deref());
    let mode = mode_env
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .or(ini_mode.as_deref());
    if upscaler.is_some_and(is_upscaler_off) && mode.is_some_and(is_native_mode) {
        return Ok(Some((1.0, "upscaler=off + upscaler_mode=native")));
    }
    Ok(None)
}

fn read_settings_ini(path: &Path) -> Option<String> {
    std::fs::read_to_string(path).ok()
}

/// Changes the built-in TAAU render scale, if asked for via `LARP_PC_SCALE` or
/// `upscaler=off` + `upscaler_mode=native`.
///
/// # Safety
/// The image at `base` is mapped and none of its code runs yet.
pub unsafe fn install(blake3_hex: &str, base: usize) -> Result<(), String> {
    let pc_scale = std::env::var("LARP_PC_SCALE").ok();
    let upscaler_env = std::env::var("LARP_UPSCALER").ok();
    let mode_env = std::env::var("LARP_UPSCALER_SCALE").ok();
    let ini = read_settings_ini(&larp_hle::runtime::title().settings_file());
    let Some((scale, source)) = resolve_scale(
        pc_scale.as_deref(),
        upscaler_env.as_deref(),
        mode_env.as_deref(),
        ini.as_deref(),
    )?
    else {
        return Ok(());
    };
    if !blake3_hex.eq_ignore_ascii_case(RETAIL_1_0_2_1_BLAKE3) {
        tracing::warn!("scale: unsupported build ({blake3_hex}); leaving built-in TAAU scale unchanged");
        return Ok(());
    }
    // Wait for VI-Ultrawide (if active) so we never race on `+0x28F_1E78`
    // (`larp_ultrawide::patches::full_render_scale`).
    let _ = larp_ultrawide::settle();
    // SAFETY: the caller's; bytes are compared against stock 2/3 or ultrawide 1.0 first.
    unsafe { apply_at(base + SETTING, scale) }?;
    tracing::info!(
        "scale: title draws its world at {scale} of the output's width and height via {source} (stock: {TWO_THIRDS})"
    );
    Ok(())
}

unsafe fn apply_at(at: usize, scale: f32) -> Result<(), String> {
    let target = sets(scale);
    // SAFETY: mapped image code at verified retail RVA.
    let cur = unsafe { std::slice::from_raw_parts(at as *const u8, 10) };
    if cur == target {
        return Ok(());
    }
    let expected = if cur == sets(1.0) { sets(1.0) } else { sets(TWO_THIRDS) };
    // SAFETY: bytes verified against `expected`; image is not running yet.
    unsafe { larp_loader::patch(at, &expected, &target) }.map_err(|e| format!("the title's scale: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_scale_the_title_keeps_is_taken() {
        assert_eq!(asked_env(None), Ok(None));
        assert_eq!(asked_env(Some("  ")), Ok(None));
        assert_eq!(asked_env(Some(" 1 ")), Ok(Some(1.0)));
        assert_eq!(asked_env(Some("0.77")), Ok(Some(0.77)));
        assert_eq!(asked_env(Some("0.2")), Ok(Some(0.2)));
        for wrong in ["1.5", "0", "0.1", "-1", "NaN", "inf", "full"] {
            assert!(asked_env(Some(wrong)).is_err(), "{wrong}");
        }
    }

    #[test]
    fn the_instruction_is_the_title_s_with_another_number() {
        assert_eq!(sets(TWO_THIRDS), [0xC7, 0x81, 0x90, 0x00, 0x00, 0x00, 0xAB, 0xAA, 0x2A, 0x3F]);
        assert_eq!(sets(1.0), [0xC7, 0x81, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80, 0x3F]);
    }

    #[test]
    fn patch_accepts_stock_or_ultrawide_full_scale() {
        let mut buf = sets(TWO_THIRDS);
        // SAFETY: local mutable buffer of 10 bytes.
        unsafe { apply_at(buf.as_mut_ptr() as usize, 1.0) }.unwrap();
        assert_eq!(buf, sets(1.0));
        // Already 1.0 (e.g. ultrawide ran first): idempotent no-op.
        unsafe { apply_at(buf.as_mut_ptr() as usize, 1.0) }.unwrap();
        assert_eq!(buf, sets(1.0));
        // Ultrawide 1.0 -> custom scale succeeds.
        unsafe { apply_at(buf.as_mut_ptr() as usize, 0.8) }.unwrap();
        assert_eq!(buf, sets(0.8));
        // Unknown bytes fail closed.
        assert!(unsafe { apply_at(buf.as_mut_ptr() as usize, 0.75) }.is_err());
    }

    #[test]
    fn upscaler_off_with_native_mode_selects_full_scale() {
        let ini = "upscaler = off ; use built-in TAAU\nupscaler_mode = native\n";
        assert_eq!(
            resolve_scale(None, None, None, Some(ini)),
            Ok(Some((1.0, "upscaler=off + upscaler_mode=native")))
        );
        // Env vars override settings.ini.
        assert_eq!(resolve_scale(None, Some("dlss"), None, Some(ini)), Ok(None));
        assert_eq!(resolve_scale(None, None, Some("quality"), Some(ini)), Ok(None));
        assert_eq!(
            resolve_scale(None, Some("0"), Some("1"), None),
            Ok(Some((1.0, "upscaler=off + upscaler_mode=native")))
        );
        assert_eq!(
            resolve_scale(None, Some("OFF"), Some("Native"), None),
            Ok(Some((1.0, "upscaler=off + upscaler_mode=native")))
        );
        // Non-off upscaler with native mode does not touch built-in TAAU.
        assert_eq!(resolve_scale(None, Some("fsr"), Some("native"), None), Ok(None));
        // Off upscaler without native mode keeps stock 2/3.
        assert_eq!(resolve_scale(None, Some("off"), Some("quality"), None), Ok(None));
        assert_eq!(resolve_scale(None, Some("off"), None, None), Ok(None));
        // Explicit LARP_PC_SCALE always takes precedence.
        assert_eq!(
            resolve_scale(Some("0.85"), Some("dlss"), Some("quality"), Some(ini)),
            Ok(Some((0.85, "LARP_PC_SCALE")))
        );
    }
}
