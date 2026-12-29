//! Ultra GI reflection ranges, adapted from aqu1nex (VODKA #533),
//! Nerr/larp-nerr f73e22b and sov87's larp-rt-ultra.
//! Each frame reset computes reciprocals of the three range lengths.
//! The unused Ultra preset ships with three zero denominators.
//!
//! The same table says at which levels reflections are traced on half the grid. Full-detail
//! reflections (`full_reflections`) take that one choice of Ultra's for the levels below it:
//! no other cost of Ultra's, no code of the title's and no shader changed. The switches were
//! found by Beer and came by way of larp-more-better and @freyandere (VODKA #5090).

pub(super) const BUILD: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";
pub(super) const TABLE: u32 = 0x06b4_d760;
const ROW: usize = 0x100;
pub(super) const SIZE: usize = ROW * 4;
const RANGES: [usize; 3] = [0x80, 0x90, 0xa0];
const SHIPPED: [[f32; 4]; 4] = [
    [0.5, 1.0, 0.5, 0.5],
    [0.75, 1.0, 0.75, 0.75],
    [0.0, 0.25, 0.0, 0.0],
    [1.0; 4],
];

/// Validate all twelve entries before changing the prepared copy. Use the
/// console's Medium ranges without touching Ultra's resolution or ray count.
pub(super) fn repair(table: &mut [u8]) -> bool {
    if table.len() != SIZE {
        return false;
    }
    for (row, expected) in SHIPPED.iter().enumerate() {
        for range in RANGES {
            for (word, value) in expected.iter().enumerate() {
                let at = row * ROW + range + word * 4;
                if table[at..at + 4] != value.to_le_bytes() {
                    return false;
                }
            }
        }
    }
    for range in RANGES {
        let start = ROW + range;
        table.copy_within(start..start + 16, 3 * ROW + range);
    }
    true
}

/// A level's three switches for the half grid, one for each kind of surface:
/// `+0x20` opaque, `+0x24` alpha/glass, `+0x28` water.
const HALF_GRID: usize = 0x20;
const HALF: [u8; 12] = [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0];
const FULL: [u8; 12] = [0; 12];
const OPAQUE_HALF: [u8; 4] = [1, 0, 0, 0];
const OPAQUE_FULL: [u8; 4] = [0; 4];

/// Retail build (`b99f876b`) globals and resolve-pick comparison sites adapted from
/// Larp More Better v0.9.1 (`8e9044a`, `rtultra.rs`, GPL-3.0-or-later; see ATTRIBUTION.md and LICENSE).
const GI_TIER: usize = 0x06B4_DEF4;
const SR_UPSCALE: usize = 0x06B4_DF58;
const ALPHA_RESOLVE_PICK: usize = 0x004D_773E;
const WATER_RESOLVE_PICK: usize = 0x004D_75D3;
const FULL_GRID_TIER: u8 = 3;

const fn compare_global_byte(site: usize, global: usize, value: u8) -> [u8; 7] {
    let [a, b, c, d] = (global.wrapping_sub(site + 7) as i32).to_le_bytes();
    [0x80, 0x3D, a, b, c, d, value]
}

/// Resolves whether auto full-rate opaque reflections should arm under RR.
/// - Explicit `LARP_FULL_REFLECTIONS=0`/`off`/`false` opts out cleanly.
/// - `LARP_RR_FULL_RATE`: `1`/`full`/`grid` forces on; `0`/`off`/`false`/`no`/`half` disables;
///   unset/`auto`/`default` arms automatically when Ray Reconstruction is active at boot.
fn auto_opaque_full_rate(rr_full_rate_env: Option<&str>, full_refl_env: Option<&str>, rr_at_start: bool) -> bool {
    if let Some(v) = full_refl_env.map(|s| s.trim().to_ascii_lowercase())
        && matches!(v.as_str(), "0" | "off" | "false" | "no")
    {
        return false;
    }
    match rr_full_rate_env.unwrap_or_default().trim().to_ascii_lowercase().as_str() {
        "1" | "full" | "grid" | "on" | "true" => true,
        "" | "auto" | "default" => rr_at_start,
        "0" | "off" | "false" | "no" | "half" => false,
        other => {
            tracing::warn!("LARP_RR_FULL_RATE={other} is not half, full, grid or auto; keeping half rate");
            false
        }
    }
}

/// Patches `ALPHA_RESOLVE_PICK` (`0x004D_773E`) and `WATER_RESOLVE_PICK` (`0x004D_75D3`)
/// from `cmp byte ptr [SR_UPSCALE], 0` to `cmp byte ptr [GI_TIER], 3` so glass and water
/// resolves continue following the GI quality tier when only opaque reflections run at full rate.
/// Rolls back the first site if the second fails.
unsafe fn pick_resolves_by_grid(base: usize) -> bool {
    let alpha_old = compare_global_byte(ALPHA_RESOLVE_PICK, SR_UPSCALE, 0);
    let alpha_new = compare_global_byte(ALPHA_RESOLVE_PICK, GI_TIER, FULL_GRID_TIER);
    let water_old = compare_global_byte(WATER_RESOLVE_PICK, SR_UPSCALE, 0);
    let water_new = compare_global_byte(WATER_RESOLVE_PICK, GI_TIER, FULL_GRID_TIER);
    // SAFETY: caller guarantees `base` is the verified retail image before title threads start.
    if let Err(e) = unsafe { larp_loader::patch(base + ALPHA_RESOLVE_PICK, &alpha_old, &alpha_new) } {
        tracing::warn!("reflections: alpha resolve-pick patch skipped ({e}); leaving opaque grid at half rate");
        return false;
    }
    if let Err(e) = unsafe { larp_loader::patch(base + WATER_RESOLVE_PICK, &water_old, &water_new) } {
        let _ = unsafe { larp_loader::patch(base + ALPHA_RESOLVE_PICK, &alpha_new, &alpha_old) };
        tracing::warn!("reflections: water resolve-pick patch skipped ({e}); rolled back alpha site and kept half rate");
        return false;
    }
    true
}

/// The places in `table` to write [`FULL`] over [`HALF`]: every level below Ultra. None if a
/// level is not as shipped.
fn half_grids(table: &[u8]) -> Option<[usize; 3]> {
    let at = |row: usize| row * ROW + HALF_GRID;
    let is = |row: usize, grid: [u8; 12]| table.get(at(row)..at(row) + grid.len()) == Some(&grid[..]);
    ((0..3).all(|row| is(row, HALF)) && is(3, FULL)).then_some([at(0), at(1), at(2)])
}

/// Has reflections traced on the full grid at every level when explicitly requested
/// (`full_reflections`, `LARP_FULL_REFLECTIONS=1`), or automatically traces opaque reflections
/// at full rate under DLSS Ray Reconstruction (`LARP_RR_FULL_RATE=auto`) while patching
/// `ALPHA_RESOLVE_PICK` (`0x004D_773E`) and `WATER_RESOLVE_PICK` (`0x004D_75D3`) so glass and
/// water resolves keep following `GI_TIER`.
///
/// # Safety
/// `base` is the title's mapped image with the hash `hash`; none of its threads runs yet.
#[allow(dead_code)]
pub(super) unsafe fn full_reflections(hash: &str, base: usize) {
    let rr_at_start =
        larp_hle::dlss::answers() && larp_hle::dlss::rr_at_start() && larp_hle::rr::asked();
    // SAFETY: forwarded from caller contract.
    unsafe { full_reflections_for(hash, base, rr_at_start) };
}

/// [`full_reflections`] with an explicit `rr_at_start` flag from boot upscaler setup.
///
/// # Safety
/// `base` is the title's mapped image with the hash `hash`; none of its threads runs yet.
pub(super) unsafe fn full_reflections_for(hash: &str, base: usize, rr_at_start: bool) {
    // Raw reflections have the full grid at every level already.
    if larp_hle::beer::armed() {
        return;
    }
    let all_surfaces = larp_hle::settings::full_reflections();
    let opaque_auto = !all_surfaces
        && auto_opaque_full_rate(
            std::env::var("LARP_RR_FULL_RATE").ok().as_deref(),
            std::env::var("LARP_FULL_REFLECTIONS").ok().as_deref(),
            rr_at_start,
        );
    if !all_surfaces && !opaque_auto {
        return;
    }
    if hash != BUILD {
        tracing::warn!("reflections: full detail is not known for this game version");
        return;
    }
    let start = base + TABLE as usize;
    // SAFETY: the table is in the image, by contract; nothing writes it.
    let places = half_grids(unsafe { std::slice::from_raw_parts(start as *const u8, SIZE) });
    let Some(places) = places else {
        tracing::warn!("reflections: unrecognized quality table, left as it is");
        return;
    };
    if all_surfaces {
        // Explicit `full_reflections`: all 3 surface shifts (opaque, glass, water) move to full grid.
        // SAFETY: as above.
        match places.iter().try_for_each(|at| unsafe { larp_loader::patch(start + at, &HALF, &FULL) }) {
            Ok(()) => tracing::info!("reflections: full detail at every quality level"),
            Err(e) => tracing::warn!("reflections: full detail not set at every level: {e}"),
        }
        return;
    }
    // Auto full-rate opaque reflections under RR: decouple glass/water resolve picks first so
    // clearing opaque half-grid (`SR_UPSCALE = 0`) does not misconfigure half-grid glass/water.
    // SAFETY: as above.
    if !unsafe { pick_resolves_by_grid(base) } {
        return;
    }
    // SAFETY: as above; patch only the opaque shift (+0x20, 4 bytes) per tier below Ultra.
    match places.iter().try_for_each(|at| unsafe { larp_loader::patch(start + at, &OPAQUE_HALF, &OPAQUE_FULL) }) {
        Ok(()) => tracing::info!(
            "reflections: auto full-rate opaque reflections active with GI-tier glass/water resolve picks"
        ),
        Err(e) => tracing::warn!("reflections: opaque full rate not set at every level: {e}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_detail_changes_only_the_half_grids_below_ultra() {
        let mut table = fixture();
        assert_eq!(half_grids(&table), None, "not as shipped");
        for row in 0..4 {
            let at = row * ROW + HALF_GRID;
            table[at..at + 12].copy_from_slice(if row < 3 { &HALF } else { &FULL });
        }
        assert_eq!(half_grids(&table), Some([0x20, 0x120, 0x220]));
        assert_eq!(half_grids(&table[..SIZE - ROW]), None);
        for row in 0..4 {
            let mut other = table;
            other[row * ROW + HALF_GRID + 4] ^= 1;
            assert_eq!(half_grids(&other), None, "level {row}");
        }
        // The ranges repaired above are elsewhere, in either order.
        assert!(repair(&mut table));
        assert_eq!(half_grids(&table), Some([0x20, 0x120, 0x220]));
    }

    #[test]
    fn auto_opaque_full_rate_follows_rr_and_respects_kill_switches() {
        assert!(auto_opaque_full_rate(None, None, true));
        assert!(!auto_opaque_full_rate(None, None, false));
        assert!(auto_opaque_full_rate(Some("auto"), None, true));
        assert!(!auto_opaque_full_rate(Some("auto"), None, false));
        assert!(auto_opaque_full_rate(Some("full"), None, false));
        assert!(auto_opaque_full_rate(Some("grid"), None, false));
        assert!(!auto_opaque_full_rate(Some("0"), None, true));
        assert!(!auto_opaque_full_rate(Some("half"), None, true));
        assert!(!auto_opaque_full_rate(None, Some("0"), true));
        assert!(!auto_opaque_full_rate(Some("full"), Some("off"), true));
    }

    #[test]
    fn resolve_pick_comparison_bytes_match_retail_rvas() {
        assert_eq!(
            compare_global_byte(ALPHA_RESOLVE_PICK, SR_UPSCALE, 0),
            [0x80, 0x3D, 0x13, 0x68, 0x67, 0x06, 0x00]
        );
        assert_eq!(
            compare_global_byte(ALPHA_RESOLVE_PICK, GI_TIER, FULL_GRID_TIER),
            [0x80, 0x3D, 0xAF, 0x67, 0x67, 0x06, 0x03]
        );
        assert_eq!(
            compare_global_byte(WATER_RESOLVE_PICK, SR_UPSCALE, 0),
            [0x80, 0x3D, 0x7E, 0x69, 0x67, 0x06, 0x00]
        );
        assert_eq!(
            compare_global_byte(WATER_RESOLVE_PICK, GI_TIER, FULL_GRID_TIER),
            [0x80, 0x3D, 0x1A, 0x69, 0x67, 0x06, 0x03]
        );
    }

    fn fixture() -> [u8; SIZE] {
        let mut table = [0xa5; SIZE];
        for (row, values) in SHIPPED.iter().enumerate() {
            for range in RANGES {
                for (word, value) in values.iter().enumerate() {
                    let at = row * ROW + range + word * 4;
                    table[at..at + 4].copy_from_slice(&value.to_le_bytes());
                }
            }
        }
        table
    }

    #[test]
    fn only_the_three_empty_ultra_ranges_change() {
        let mut table = fixture();
        let old = table;
        assert!(repair(&mut table));
        for offset in 0..SIZE {
            let expected = if (0x380..0x3b0).contains(&offset) {
                old[offset - 2 * ROW]
            } else {
                old[offset]
            };
            assert_eq!(table[offset], expected);
        }
        for range in RANGES {
            let at = 3 * ROW + range;
            let read = |i: usize| f32::from_le_bytes(table[i..i + 4].try_into().unwrap());
            assert_eq!((read(at + 4) - read(at)).recip(), 4.0);
        }
        let repaired = table;
        assert!(!repair(&mut table));
        assert_eq!(table, repaired);
    }

    #[test]
    fn unexpected_or_truncated_tables_remain_intact() {
        let mut table = fixture();
        assert!(!repair(&mut table[..SIZE - 1]));
        assert_eq!(table, fixture());
        for row in 0..4 {
            for range in RANGES {
                let mut table = fixture();
                table[row * ROW + range + 15] ^= 0x80;
                let before = table;
                assert!(!repair(&mut table));
                assert_eq!(table, before);
            }
        }
    }
}
