// VODKA Continued, 2026-12-27. Native rendering and settings integration for PR #340. See native/NOTICE.md for credits.
// MOONSHINE v0.13.0: Auto full-rate opaque reflections under DLSS RR and glass/water resolve-pick
// decoupling adapted from Larp More Better v0.9.1 (8e9044a), GPL-3.0-or-later. See ATTRIBUTION.md and LICENSE.
//! Adapted from gi_ultra.rs (GPL-3.0-or-later). Range repair by aqu1nex
//! (VODKA #533), Nerr/larp-nerr f73e22b and sov87's larp-rt-ultra.
//! Half-grid switches found by Beer, via larp-more-better and @freyandere
//! (VODKA #5090). Only the reset thread changes them after installation.
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::{Mutex, OnceLock, PoisonError};
use windows::Win32::System::Memory::{PAGE_PROTECTION_FLAGS, PAGE_READWRITE, VirtualProtect};

const BUILD: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";
const TABLE: usize = 0x06b4_d760;
const ROW: usize = 0x100;
const SIZE: usize = ROW * 4;
const RANGES: [usize; 3] = [0x80, 0x90, 0xa0];
const SHIPPED: [[f32; 4]; 4] = [[0.5, 1.0, 0.5, 0.5], [0.75, 1.0, 0.75, 0.75], [0.0, 0.25, 0.0, 0.0], [1.0; 4]];

// Retail build globals and resolve-pick sites for decoupling glass/water resolves from opaque grid.
const GI_TIER: usize = 0x06B4_DEF4;
const SR_UPSCALE: usize = 0x06B4_DF58;
const ALPHA_RESOLVE_PICK: usize = 0x004D_773E;
const WATER_RESOLVE_PICK: usize = 0x004D_75D3;
const RESOLVE_PICKS: [usize; 2] = [ALPHA_RESOLVE_PICK, WATER_RESOLVE_PICK];
const FULL_GRID_TIER: u8 = 3;

/// `cmp byte ptr [rip + (global - (site + 7))], value`.
const fn compare_global_byte(site: usize, global: usize, value: u8) -> [u8; 7] {
    let [a, b, c, d] = (global.wrapping_sub(site + 7) as i32).to_le_bytes();
    [0x80, 0x3D, a, b, c, d, value]
}

/// Validate all twelve entries before changing the prepared copy. Use the
/// console's Medium ranges without touching Ultra's resolution or ray count.
fn repair(table: &mut [u8]) -> bool {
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

/// A level's three switches for the half grid, one for each kind of surface: opaque, glass, water.
const HALF_GRID: usize = 0x20;
const HALF: [u8; 12] = [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0];
const OPAQUE_FULL: [u8; 12] = [0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0];
const FULL: [u8; 12] = [0; 12];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum GridMode {
    /// Stock console half-grid on Low/Medium/High, full-grid on Ultra.
    Half,
    /// Full-rate opaque reflections on Low/Medium/High, keeping glass/water on their stock
    /// grid with `ALPHA_RESOLVE_PICK` / `WATER_RESOLVE_PICK` decoupled to `GI_TIER == 3`.
    OpaqueFull,
    /// Explicit `full_reflections = on`: opaque, glass, and water all full-rate on every tier.
    AllFull,
}

impl GridMode {
    const fn bytes(self) -> [u8; 12] {
        match self {
            Self::Half => HALF,
            Self::OpaqueFull => OPAQUE_FULL,
            Self::AllFull => FULL,
        }
    }

    /// Glass and water are full-rate iff `GI_TIER == 3` in `Half`/`OpaqueFull`, and at every tier
    /// (matching `SR_UPSCALE == 0`) in `AllFull`.
    const fn resolves_by_grid(self) -> bool {
        !matches!(self, Self::AllFull)
    }

    const fn as_str(self) -> &'static str {
        match self {
            Self::Half => "half",
            Self::OpaqueFull => "opaque-full",
            Self::AllFull => "full",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EnvFullRate {
    Auto,
    ForceOpaque,
    Off,
}

fn parse_env_full_rate(raw: Option<&str>) -> EnvFullRate {
    match raw.unwrap_or_default().trim().to_ascii_lowercase().as_str() {
        "1" | "full" | "grid" | "on" | "true" => EnvFullRate::ForceOpaque,
        "0" | "off" | "false" | "no" | "half" => EnvFullRate::Off,
        "" | "auto" | "default" => EnvFullRate::Auto,
        other => {
            tracing::warn!("LARP_RR_FULL_RATE={other} is not half, full, grid or auto; using auto");
            EnvFullRate::Auto
        }
    }
}

fn env_full_rate() -> EnvFullRate {
    static RATE: OnceLock<EnvFullRate> = OnceLock::new();
    *RATE.get_or_init(|| parse_env_full_rate(std::env::var("LARP_RR_FULL_RATE").ok().as_deref()))
}

fn env_full_reflections_forced_off(raw: Option<&str>) -> bool {
    raw.is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false" | "no"))
}

fn full_reflections_forced_off() -> bool {
    static OFF: OnceLock<bool> = OnceLock::new();
    *OFF.get_or_init(|| env_full_reflections_forced_off(std::env::var("LARP_FULL_REFLECTIONS").ok().as_deref()))
}

fn desired_mode(all_full: bool, rr_active: bool, env_rate: EnvFullRate, full_env_off: bool, resolves_ok: bool) -> GridMode {
    if all_full {
        return GridMode::AllFull;
    }
    if full_env_off || env_rate == EnvFullRate::Off || !resolves_ok {
        return GridMode::Half;
    }
    if env_rate == EnvFullRate::ForceOpaque || rr_active {
        GridMode::OpaqueFull
    } else {
        GridMode::Half
    }
}

/// The places in `table` to write [`FULL`] over [`HALF`]: every level below Ultra. None if a
/// level is not as shipped.
fn half_grids(table: &[u8]) -> Option<[usize; 3]> {
    let at = |row: usize| row * ROW + HALF_GRID;
    let is = |row: usize, grid: [u8; 12]| table.get(at(row)..at(row) + grid.len()) == Some(&grid[..]);
    ((0..3).all(|row| is(row, HALF)) && is(3, FULL)).then_some([at(0), at(1), at(2)])
}

static BASE_AT: OnceLock<usize> = OnceLock::new();
static TABLE_AT: OnceLock<usize> = OnceLock::new();
static PENDING: AtomicBool = AtomicBool::new(false);

struct Detail {
    all_full: bool,
    rr_active: bool,
    applied: GridMode,
    resolves_ok: bool,
    resolves_by_grid: bool,
}

impl Detail {
    fn desired(&self) -> GridMode {
        desired_mode(self.all_full, self.rr_active, env_full_rate(), full_reflections_forced_off(), self.resolves_ok)
    }
}

static DETAIL: Mutex<Detail> = Mutex::new(Detail {
    all_full: false,
    rr_active: false,
    applied: GridMode::Half,
    resolves_ok: false,
    resolves_by_grid: false,
});

pub(crate) fn choose(full: bool) {
    let mut detail = DETAIL.lock().unwrap_or_else(PoisonError::into_inner);
    detail.all_full = full;
    PENDING.store(detail.desired() != detail.applied, Relaxed);
}

/// Auto-arm or disarm full-rate opaque reflections as DLSS Ray Reconstruction turns on or off.
pub(crate) fn follow_rr(active: bool) {
    let mut detail = DETAIL.lock().unwrap_or_else(PoisonError::into_inner);
    detail.rr_active = active;
    PENDING.store(detail.desired() != detail.applied, Relaxed);
}

pub(crate) fn pending() -> bool {
    PENDING.load(Relaxed)
}

// Older prepared images already have Medium's three ranges in Ultra.
// Accept only a complete repair and still check the other nine entries.
fn prepare(table: &mut [u8; SIZE]) -> bool {
    if half_grids(table).is_none() {
        return false;
    }
    if repair(table) {
        return true;
    }
    // Reconstruct the shipped Ultra row in a scratch copy. Repair checks
    // all lower levels, then equality proves every Ultra range was repaired.
    let mut copy = *table;
    for range in RANGES {
        let at = 3 * ROW + range;
        for word in copy[at..at + 16].chunks_exact_mut(4) {
            word.copy_from_slice(&1.0f32.to_le_bytes());
        }
    }
    repair(&mut copy) && copy == *table
}

/// # Safety
/// `base` is the mapped title image; both resolve-pick sites lie in mapped code.
unsafe fn resolve_picks_stock(base: usize) -> bool {
    RESOLVE_PICKS.into_iter().all(|site| {
        // SAFETY: seven bytes of mapped code in this build.
        unsafe { crate::title::get::<[u8; 7]>(base + site) == compare_global_byte(site, SR_UPSCALE, 0) }
    })
}

/// Switches `ALPHA_RESOLVE_PICK` and `WATER_RESOLVE_PICK` between `cmp [SR_UPSCALE], 0`
/// (`by_grid == false`) and `cmp [GI_TIER], 3` (`by_grid == true`).
///
/// # Safety
/// `base` is the mapped title image and no rendering thread executes these sites.
unsafe fn set_resolve_picks(base: usize, from_by_grid: bool, to_by_grid: bool) -> Result<(), String> {
    if from_by_grid == to_by_grid {
        return Ok(());
    }
    let bytes = |site: usize, by_grid: bool| {
        if by_grid {
            compare_global_byte(site, GI_TIER, FULL_GRID_TIER)
        } else {
            compare_global_byte(site, SR_UPSCALE, 0)
        }
    };
    // Verify both sites before patching either so they never diverge.
    for site in RESOLVE_PICKS {
        // SAFETY: mapped code in this build.
        let current = unsafe { crate::title::get::<[u8; 7]>(base + site) };
        if current != bytes(site, from_by_grid) {
            return Err(format!("reflections: unexpected resolve pick at +{site:#x}"));
        }
    }
    for site in RESOLVE_PICKS {
        let old = bytes(site, from_by_grid);
        let new = bytes(site, to_by_grid);
        // SAFETY: the caller's; bytes verified above and instruction cache flushed by larp_loader::patch.
        unsafe { super::change(base, site, &old, &new, "reflection resolve pick")? };
    }
    Ok(())
}

/// # Safety
/// See super::install.
pub(super) unsafe fn install(base: usize) -> Result<(), String> {
    if crate::title::BUILD != BUILD {
        return Err("reflections: unsupported build".into());
    }
    let start = base + TABLE;
    // SAFETY: this build's table, before any thread of the title runs.
    let old = unsafe { crate::title::get::<[u8; SIZE]>(start) };
    let mut new = old;
    if !prepare(&mut new) {
        return Err("reflections: unrecognized quality table".into());
    }
    // SAFETY: this build's code, before any thread of the title runs.
    let resolves_ok = unsafe { resolve_picks_stock(base) };
    if !resolves_ok {
        tracing::warn!("reflections: resolve-pick sites do not match stock; keeping glass/water coupled to opaque grid");
    }
    let mut detail = DETAIL.lock().unwrap_or_else(PoisonError::into_inner);
    detail.rr_active = crate::render::dlss::rr_requested();
    detail.resolves_ok = resolves_ok;
    let mode = detail.desired();
    let grid_bytes = mode.bytes();
    if mode != GridMode::Half {
        for at in half_grids(&new).unwrap() {
            new[at..at + grid_bytes.len()].copy_from_slice(&grid_bytes);
        }
    }
    // SAFETY: as above. Compare the entire original before writing any change.
    unsafe { super::change(base, TABLE, &old, &new, "reflection quality")? };
    let mut resolves_by_grid = false;
    if resolves_ok && mode.resolves_by_grid() {
        // SAFETY: before any thread of the title runs.
        match unsafe { set_resolve_picks(base, false, true) } {
            Ok(()) => resolves_by_grid = true,
            Err(e) => {
                tracing::warn!("{e}; reverting opaque grid to half rate");
                if mode == GridMode::OpaqueFull {
                    // SAFETY: table was just patched above; revert rows 0..3 to HALF.
                    let _ = unsafe { switch_grids(start, GridMode::OpaqueFull, GridMode::Half) };
                    detail.resolves_ok = false;
                    detail.applied = GridMode::Half;
                    detail.resolves_by_grid = false;
                    let _ = BASE_AT.set(base);
                    TABLE_AT.set(start).map_err(|_| "reflections: already installed")?;
                    PENDING.store(false, Relaxed);
                    return Ok(());
                }
            }
        }
    }
    let _ = BASE_AT.set(base);
    TABLE_AT.set(start).map_err(|_| "reflections: already installed")?;
    detail.applied = mode;
    detail.resolves_by_grid = resolves_by_grid;
    PENDING.store(false, Relaxed);
    tracing::info!(
        mode = mode.as_str(),
        resolves_by_grid,
        rr_active = detail.rr_active,
        "reflections: installed quality table and resolve picks"
    );
    Ok(())
}

/// # Safety
/// The mapped table at start is idle until the reset reads it.
unsafe fn switch_grids(start: usize, from_mode: GridMode, to_mode: GridMode) -> Result<(), String> {
    let (from, to) = (from_mode.bytes(), to_mode.bytes());
    let offsets = [0, ROW, 2 * ROW].map(|row| row + HALF_GRID);
    for at in offsets.into_iter().chain([3 * ROW + HALF_GRID]) {
        // SAFETY: the four grid entries in the installed table.
        let grid = unsafe { crate::title::get::<[u8; 12]>(start + at) };
        let expected = if at < 3 * ROW { from } else { FULL };
        if grid != expected {
            return Err("reflections: unexpected grid".into());
        }
    }
    // All three grids lie on one data page. Acquire write access once,
    // before touching any row, and leave the intervening data alone.
    const _: () = assert!(TABLE % 4096 + SIZE <= 4096);
    let mut before = PAGE_PROTECTION_FLAGS::default();
    // SAFETY: the installed table is idle through the reset callback.
    unsafe {
        VirtualProtect(start as *const _, SIZE, PAGE_READWRITE, &mut before).map_err(|e| format!("reflection grid: {e}"))?;
        for at in offsets {
            crate::title::put(start + at, to);
        }
        if let Err(e) = VirtualProtect(start as *const _, SIZE, before, &mut before) {
            tracing::error!("reflections: restoring page protection failed: {e}");
        }
    }
    Ok(())
}

/// The first reset callback after committing settings, before rebuilding pictures.
pub(crate) fn reset() {
    let (Some(&start), Some(&base)) = (TABLE_AT.get(), BASE_AT.get()) else { return };
    let mut detail = DETAIL.lock().unwrap_or_else(PoisonError::into_inner);
    let wanted = detail.desired();
    if wanted != detail.applied {
        let want_by_grid = detail.resolves_ok && wanted.resolves_by_grid();
        let previous = detail.applied;
        // SAFETY: the title owns this reset, and the installed table lives for the process.
        match unsafe { switch_grids(start, previous, wanted) } {
            Ok(()) => {
                if detail.resolves_ok && want_by_grid != detail.resolves_by_grid {
                    // SAFETY: render jobs are quiescent during the reset callback.
                    match unsafe { set_resolve_picks(base, detail.resolves_by_grid, want_by_grid) } {
                        Ok(()) => {
                            detail.resolves_by_grid = want_by_grid;
                            detail.applied = wanted;
                            tracing::info!(
                                mode = wanted.as_str(),
                                resolves_by_grid = detail.resolves_by_grid,
                                "reflections: grid mode updated"
                            );
                        }
                        Err(e) => {
                            // Keep table and resolve picks consistent if code patching fails.
                            let _ = unsafe { switch_grids(start, wanted, previous) };
                            tracing::warn!("{e}; reflection detail unchanged");
                        }
                    }
                } else {
                    detail.applied = wanted;
                    tracing::info!(
                        mode = wanted.as_str(),
                        resolves_by_grid = detail.resolves_by_grid,
                        "reflections: grid mode updated"
                    );
                }
            }
            Err(e) => tracing::warn!("{e}; reflection detail unchanged"),
        }
    }
    // A rejected change must not trigger a reset loop. A later choice can retry.
    PENDING.store(false, Relaxed);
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

    fn shipped() -> [u8; SIZE] {
        let mut table = fixture();
        for row in 0..4 {
            let at = row * ROW + HALF_GRID;
            table[at..at + 12].copy_from_slice(if row < 3 { &HALF } else { &FULL });
        }
        table
    }

    #[test]
    fn installation_rejects_mixed_or_corrupted_tables() {
        for at in [0x20, 0x180, 0x290, 0x320, 0x3a0] {
            let mut table = shipped();
            table[at] ^= 1;
            let before = table;
            assert!(!prepare(&mut table));
            assert_eq!(table, before);
        }
        let mut mixed = shipped();
        mixed.copy_within(0x180..0x190, 0x380);
        assert!(!prepare(&mut mixed));
    }

    #[test]
    fn grids_round_trip_and_reject_damage_before_writing() {
        let mut table = shipped();
        assert!(prepare(&mut table));
        let off = table;
        assert!(prepare(&mut table));
        assert_eq!(table, off);
        let mut current = GridMode::Half;
        for next in [GridMode::OpaqueFull, GridMode::AllFull, GridMode::Half, GridMode::AllFull, GridMode::OpaqueFull] {
            // SAFETY: private writable fixture.
            unsafe { switch_grids(table.as_mut_ptr() as usize, current, next) }.unwrap();
            current = next;
            let mut expected = off;
            for at in [0x20, 0x120, 0x220] {
                expected[at..at + 12].copy_from_slice(&next.bytes());
            }
            assert_eq!(table, expected, "{next:?}");
        }
        for row in 0..4 {
            let mut damaged = table;
            damaged[row * ROW + HALF_GRID + 8] = 7;
            let before = damaged;
            // SAFETY: private writable fixture.
            assert!(unsafe { switch_grids(damaged.as_mut_ptr() as usize, current, GridMode::Half) }.is_err());
            assert_eq!(damaged, before);
        }
    }

    #[test]
    fn auto_full_rate_arms_opaque_only_under_rr_when_resolves_are_safe() {
        use EnvFullRate::*;
        use GridMode::*;
        // Explicit full_reflections always wins regardless of RR or resolve picks.
        assert_eq!(desired_mode(true, false, Off, true, false), AllFull);
        assert_eq!(desired_mode(true, true, Auto, false, true), AllFull);
        // Auto mode enables OpaqueFull when RR is active and resolve picks were verified.
        assert_eq!(desired_mode(false, true, Auto, false, true), OpaqueFull);
        assert_eq!(desired_mode(false, false, Auto, false, true), Half);
        // Kill switches and missing resolve picks keep Half.
        assert_eq!(desired_mode(false, true, Off, false, true), Half);
        assert_eq!(desired_mode(false, true, Auto, true, true), Half);
        assert_eq!(desired_mode(false, true, Auto, false, false), Half);
        // Forced opaque via LARP_RR_FULL_RATE=full works even without RR when resolves are safe.
        assert_eq!(desired_mode(false, false, ForceOpaque, false, true), OpaqueFull);
        assert_eq!(desired_mode(false, false, ForceOpaque, false, false), Half);
        assert_eq!(parse_env_full_rate(None), Auto);
        assert_eq!(parse_env_full_rate(Some("auto")), Auto);
        assert_eq!(parse_env_full_rate(Some("full")), ForceOpaque);
        assert_eq!(parse_env_full_rate(Some("0")), Off);
        assert_eq!(parse_env_full_rate(Some("half")), Off);
        assert!(env_full_reflections_forced_off(Some("0")));
        assert!(env_full_reflections_forced_off(Some("off")));
        assert!(!env_full_reflections_forced_off(None));
        assert!(!env_full_reflections_forced_off(Some("1")));
    }

    #[test]
    fn resolve_pick_instruction_encoding_targets_exact_globals() {
        let alpha_stock = compare_global_byte(ALPHA_RESOLVE_PICK, SR_UPSCALE, 0);
        let alpha_grid = compare_global_byte(ALPHA_RESOLVE_PICK, GI_TIER, FULL_GRID_TIER);
        assert_eq!((alpha_stock[0], alpha_stock[1], alpha_stock[6]), (0x80, 0x3D, 0));
        assert_eq!((alpha_grid[0], alpha_grid[1], alpha_grid[6]), (0x80, 0x3D, 3));
        let disp_stock = i32::from_le_bytes(alpha_stock[2..6].try_into().unwrap()) as isize;
        let disp_grid = i32::from_le_bytes(alpha_grid[2..6].try_into().unwrap()) as isize;
        assert_eq!((ALPHA_RESOLVE_PICK + 7).wrapping_add_signed(disp_stock), SR_UPSCALE);
        assert_eq!((ALPHA_RESOLVE_PICK + 7).wrapping_add_signed(disp_grid), GI_TIER);

        let water_stock = compare_global_byte(WATER_RESOLVE_PICK, SR_UPSCALE, 0);
        let water_grid = compare_global_byte(WATER_RESOLVE_PICK, GI_TIER, FULL_GRID_TIER);
        let disp_w_stock = i32::from_le_bytes(water_stock[2..6].try_into().unwrap()) as isize;
        let disp_w_grid = i32::from_le_bytes(water_grid[2..6].try_into().unwrap()) as isize;
        assert_eq!((WATER_RESOLVE_PICK + 7).wrapping_add_signed(disp_w_stock), SR_UPSCALE);
        assert_eq!((WATER_RESOLVE_PICK + 7).wrapping_add_signed(disp_w_grid), GI_TIER);
    }

    #[test]
    fn original_image_when_available() {
        assert_eq!(crate::title::BUILD, BUILD);
        let Some(dir) = std::env::var_os("LARP_GAME_DIR") else { return };
        let path = std::path::PathBuf::from(dir).join(crate::title::PROGRAM);
        let data = std::fs::read(path).unwrap();
        assert_eq!(blake3::hash(&data).to_hex().as_str(), BUILD);
        let image = larp_pe::ImageInfo::parse(&data).unwrap();
        let at = image.rva_to_file_offset(TABLE as u32).unwrap() as usize;
        let mut table: [u8; SIZE] = data[at..at + SIZE].try_into().unwrap();
        assert_eq!(half_grids(&table), Some([0x20, 0x120, 0x220]));
        assert!(repair(&mut table));
        for site in RESOLVE_PICKS {
            let off = image.rva_to_file_offset(site as u32).unwrap() as usize;
            assert_eq!(&data[off..off + 7], &compare_global_byte(site, SR_UPSCALE, 0), "resolve pick at {site:#x}");
        }
    }
}
