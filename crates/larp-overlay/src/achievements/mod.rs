//! Shared Xbox-style 54 GTA VI achievements core:
//! - [`catalog`]: exact 54 binary achievement definitions (`1..=54`, 1000G) + optional JSON overrides
//! - [`store`]: atomic `<data_dir>/7952987A/achievements.json` persistence & global deduplicated hub
//! - [`chime`]: procedural 48 kHz 16-bit stereo Xbox achievement chime synthesizer & playback
//! - [`toast`]: D3D12 overlay [`Picture`](crate::Picture) toast renderer & shared [`ToastAnim`] easing

pub mod catalog;
pub mod chime;
pub mod store;
pub mod toast;

pub use catalog::{
    AchievementDef, AchievementOverride, CATALOG, CatalogOverrides, ResolvedAchievement, TITLE_ID,
    by_hash, by_id, total_gamerscore,
};
pub use chime::{play as play_chime, synthesize_wav};
pub use store::{
    AchievementHub, AchievementProgress, STORE_VERSION, StoreData, ToastCorner, ToastItem,
    ToastSettings, catalog_override_path, now_iso8601_utc, store_path,
};
pub use toast::{
    TOAST_SIZE, ToastAnim, apply_alpha, toast_origin, toast_picture, toast_picture_scaled,
};

use std::path::Path;

/// Bind the global [`AchievementHub`] to `<data_dir>/7952987A/achievements.json`.
pub fn init(data_dir: impl AsRef<Path>) {
    AchievementHub::global().init(data_dir);
}

/// Snapshot the global achievement store document.
pub fn snapshot() -> StoreData {
    AchievementHub::global().snapshot()
}

/// Record monotonic progress on the global hub (`id: 1..=54`).
/// Returns `true` at most once when the achievement unlocks (reaches 100%).
pub fn record_progress(id: u8, percent: u8, current: u32, target: u32) -> bool {
    AchievementHub::global().record_progress(id, percent, current, target)
}

/// Record monotonic progress on the global hub by binary JOAAT hash.
pub fn record_progress_by_hash(hash: u32, percent: u8, current: u32, target: u32) -> bool {
    AchievementHub::global().record_progress_by_hash(hash, percent, current, target)
}

/// Pop the next queued achievement toast (FIFO) from the global hub.
pub fn pop_next_toast() -> Option<ToastItem> {
    AchievementHub::global().pop_next_toast()
}

/// Enqueue a preview toast (`rare = false` for standard emerald, `true` for rare 50G+ gold)
/// on the global hub for instant overlay/chime testing.
pub fn trigger_test_toast(rare: bool) -> ToastItem {
    AchievementHub::global().trigger_test_toast(rare)
}
