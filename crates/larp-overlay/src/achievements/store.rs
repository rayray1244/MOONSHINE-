//! Atomic persistent achievement store (`<data_dir>/7952987A/achievements.json`),
//! zero-dependency RFC-8259 JSON codec, and global thread-safe runtime queue.

use std::collections::{BTreeMap, HashSet, VecDeque};
use std::fmt::Write as _;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use super::catalog::{self, CatalogOverrides, ResolvedAchievement, TITLE_ID};

/// Schema version written into `achievements.json`.
pub const STORE_VERSION: u32 = 1;

/// Relative store path under `data_dir`: `<data_dir>/7952987A/achievements.json`.
pub fn store_path(data_dir: &Path) -> PathBuf {
    data_dir.join(TITLE_ID).join("achievements.json")
}

/// Optional external catalog override path: `<data_dir>/7952987A/achievements_catalog.json`.
pub fn catalog_override_path(data_dir: &Path) -> PathBuf {
    data_dir.join(TITLE_ID).join("achievements_catalog.json")
}

/// Screen anchor corner for the Xbox-style achievement toast.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ToastCorner {
    #[default]
    BottomCenter,
    BottomRight,
    BottomLeft,
    TopRight,
    TopLeft,
    TopCenter,
}

impl ToastCorner {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::BottomCenter => "bottom-center",
            Self::BottomRight => "bottom-right",
            Self::BottomLeft => "bottom-left",
            Self::TopRight => "top-right",
            Self::TopLeft => "top-left",
            Self::TopCenter => "top-center",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "bottom-center" | "bottomcenter" | "bottom_center" => Some(Self::BottomCenter),
            "bottom-right" | "bottomright" | "bottom_right" => Some(Self::BottomRight),
            "bottom-left" | "bottomleft" | "bottom_left" => Some(Self::BottomLeft),
            "top-right" | "topright" | "top_right" => Some(Self::TopRight),
            "top-left" | "topleft" | "top_left" => Some(Self::TopLeft),
            "top-center" | "topcenter" | "top_center" => Some(Self::TopCenter),
            _ => None,
        }
    }
}

/// User-configurable toast display & sound preferences persisted in `achievements.json`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToastSettings {
    pub enabled: bool,
    pub corner: ToastCorner,
    /// Scale percentage clamped to `75..=150`.
    pub scale: u16,
    pub sound: bool,
    /// Chime volume clamped to `0..=100`.
    pub volume: u8,
    /// Render toast kicker & title in Russian when true, English when false.
    pub russian: bool,
}

impl Default for ToastSettings {
    fn default() -> Self {
        Self {
            enabled: true,
            corner: ToastCorner::BottomCenter,
            scale: 100,
            sound: true,
            volume: 80,
            russian: false,
        }
    }
}

impl ToastSettings {
    /// Return a copy with `scale` clamped to `75..=150` and `volume` clamped to `0..=100`.
    pub fn sanitized(&self) -> Self {
        Self {
            enabled: self.enabled,
            corner: self.corner,
            scale: self.scale.clamp(75, 150),
            sound: self.sound,
            volume: self.volume.clamp(0, 100),
            russian: self.russian,
        }
    }
}

/// Persistent progress state for a single achievement ID.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AchievementProgress {
    /// Completion percentage `0..=100`.
    pub progress: u8,
    pub current: u32,
    pub target: u32,
    /// UTC ISO-8601 unlock timestamp (e.g. `"2026-12-29T15:39:46Z"`), if unlocked.
    pub unlocked_at: Option<String>,
}

impl AchievementProgress {
    pub fn is_unlocked(&self) -> bool {
        self.progress >= 100 || self.unlocked_at.is_some()
    }
}

/// Root JSON document persisted to `<data_dir>/7952987A/achievements.json`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoreData {
    pub version: u32,
    pub title_id: String,
    pub toast: ToastSettings,
    pub achievements: BTreeMap<u8, AchievementProgress>,
}

impl Default for StoreData {
    fn default() -> Self {
        Self {
            version: STORE_VERSION,
            title_id: TITLE_ID.to_owned(),
            toast: ToastSettings::default(),
            achievements: BTreeMap::new(),
        }
    }
}

impl StoreData {
    /// Serialize to formatted UTF-8 JSON matching the launcher/Tauri `serde_json` schema.
    pub fn to_json(&self) -> String {
        let toast = self.toast.sanitized();
        let mut out = String::with_capacity(512 + self.achievements.len() * 128);
        out.push_str("{\n");
        let _ = writeln!(out, "  \"version\": {},", self.version);
        out.push_str("  \"titleId\": ");
        json::write_escaped_string(&mut out, &self.title_id);
        out.push_str(",\n");

        out.push_str("  \"toast\": {\n");
        let _ = writeln!(out, "    \"enabled\": {},", toast.enabled);
        out.push_str("    \"corner\": ");
        json::write_escaped_string(&mut out, toast.corner.as_str());
        out.push_str(",\n");
        let _ = writeln!(out, "    \"scale\": {},", toast.scale);
        let _ = writeln!(out, "    \"sound\": {},", toast.sound);
        let _ = writeln!(out, "    \"volume\": {},", toast.volume);
        let _ = writeln!(out, "    \"russian\": {}", toast.russian);
        out.push_str("  },\n");

        if self.achievements.is_empty() {
            out.push_str("  \"achievements\": {}\n");
        } else {
            out.push_str("  \"achievements\": {\n");
            let total = self.achievements.len();
            for (idx, (&id, entry)) in self.achievements.iter().enumerate() {
                let _ = writeln!(out, "    \"{id}\": {{");
                let _ = writeln!(out, "      \"progress\": {},", entry.progress.min(100));
                let _ = writeln!(out, "      \"current\": {},", entry.current);
                let _ = writeln!(out, "      \"target\": {},", entry.target.max(1));
                out.push_str("      \"unlockedAt\": ");
                match &entry.unlocked_at {
                    Some(ts) => json::write_escaped_string(&mut out, ts),
                    None => out.push_str("null"),
                }
                out.push('\n');
                if idx + 1 < total {
                    out.push_str("    },\n");
                } else {
                    out.push_str("    }\n");
                }
            }
            out.push_str("  }\n");
        }
        out.push_str("}\n");
        out
    }

    /// Parse `StoreData` from JSON text. Unknown fields are ignored gracefully;
    /// numeric settings are sanitized into valid bounds.
    pub fn from_json(raw: &str) -> Result<Self, String> {
        let root = json::parse(raw)?;
        let obj = root
            .as_object()
            .ok_or_else(|| "achievements.json root must be a JSON object".to_owned())?;

        let version = obj
            .get("version")
            .and_then(json::JsonValue::as_u64)
            .and_then(|v| u32::try_from(v).ok())
            .unwrap_or(STORE_VERSION);

        let title_id = obj
            .get("titleId")
            .or_else(|| obj.get("title_id"))
            .and_then(json::JsonValue::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(TITLE_ID)
            .to_owned();

        let mut toast = ToastSettings::default();
        if let Some(t) = obj.get("toast").and_then(json::JsonValue::as_object) {
            if let Some(v) = t.get("enabled").and_then(json::JsonValue::as_bool) {
                toast.enabled = v;
            }
            if let Some(c) = t.get("corner").and_then(json::JsonValue::as_str).and_then(ToastCorner::parse) {
                toast.corner = c;
            }
            if let Some(v) = t.get("scale").and_then(json::JsonValue::as_u64) {
                toast.scale = v.min(u64::from(u16::MAX)) as u16;
            }
            if let Some(v) = t.get("sound").and_then(json::JsonValue::as_bool) {
                toast.sound = v;
            }
            if let Some(v) = t.get("volume").and_then(json::JsonValue::as_u64) {
                toast.volume = v.min(u64::from(u8::MAX)) as u8;
            }
            if let Some(v) = t.get("russian").and_then(json::JsonValue::as_bool) {
                toast.russian = v;
            }
        }
        let toast = toast.sanitized();

        let mut achievements = BTreeMap::new();
        if let Some(map) = obj.get("achievements").and_then(json::JsonValue::as_object) {
            for (key, value) in map {
                let Ok(id) = key.parse::<u8>() else { continue };
                let Some(def) = catalog::by_id(id) else { continue };
                let Some(item) = value.as_object() else { continue };

                let target = item
                    .get("target")
                    .and_then(json::JsonValue::as_u64)
                    .and_then(|v| u32::try_from(v).ok())
                    .filter(|&v| v > 0)
                    .unwrap_or(def.target.max(1));

                let current = item
                    .get("current")
                    .and_then(json::JsonValue::as_u64)
                    .and_then(|v| u32::try_from(v).ok())
                    .unwrap_or(0)
                    .min(target);

                let mut progress = item
                    .get("progress")
                    .and_then(json::JsonValue::as_u64)
                    .map(|v| v.min(100) as u8)
                    .unwrap_or(0);

                let unlocked_at = item
                    .get("unlockedAt")
                    .or_else(|| item.get("unlocked_at"))
                    .and_then(json::JsonValue::as_str)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);

                if unlocked_at.is_some() {
                    progress = 100;
                }

                achievements.insert(
                    id,
                    AchievementProgress {
                        progress,
                        current: if progress >= 100 { target } else { current },
                        target,
                        unlocked_at,
                    },
                );
            }
        }

        Ok(Self {
            version,
            title_id,
            toast,
            achievements,
        })
    }

    /// Load `StoreData` from disk.
    pub fn load_from_file(path: &Path) -> io::Result<Self> {
        let raw = fs::read_to_string(path)?;
        Self::from_json(&raw).map_err(|msg| io::Error::new(io::ErrorKind::InvalidData, msg))
    }

    /// Atomically persist `StoreData` via `<path>.tmp` -> `fs::rename`.
    pub fn save_atomic(&self, path: &Path) -> io::Result<()> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let tmp = tmp_path_for(path);
        let payload = self.to_json();
        fs::write(&tmp, payload.as_bytes())?;

        // Rename atomically over the destination; retry briefly on transient
        // Windows sharing violations if the launcher is reading the file.
        let mut last_err = None;
        for attempt in 0..4 {
            match fs::rename(&tmp, path) {
                Ok(()) => return Ok(()),
                Err(err) => {
                    last_err = Some(err);
                    if attempt < 3 {
                        std::thread::sleep(std::time::Duration::from_millis(10));
                    }
                }
            }
        }
        let _ = fs::remove_file(&tmp);
        Err(last_err.unwrap_or_else(|| io::Error::other("atomic rename failed")))
    }
}

fn tmp_path_for(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(".tmp");
    PathBuf::from(name)
}

/// A resolved achievement toast queued for on-screen display.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToastItem {
    pub id: u8,
    pub title_en: String,
    pub title_ru: String,
    pub desc_en: String,
    pub desc_ru: String,
    pub gamerscore: u16,
    pub rare: bool,
}

impl ToastItem {
    pub fn from_resolved(resolved: &ResolvedAchievement) -> Self {
        Self {
            id: resolved.id,
            title_en: resolved.title_en.clone(),
            title_ru: resolved.title_ru.clone(),
            desc_en: resolved.desc_en.clone(),
            desc_ru: resolved.desc_ru.clone(),
            gamerscore: resolved.gamerscore,
            rare: resolved.rare,
        }
    }

    /// Construct a realistic preview toast for testing the overlay & chime.
    pub fn test_toast(rare: bool) -> Self {
        if rare {
            Self {
                id: 13,
                title_en: "Vice City Legend".to_owned(),
                title_ru: "Легенда Вайс-Сити".to_owned(),
                desc_en: "Preview rare 50G+ achievement notification.".to_owned(),
                desc_ru: "Тестовое редкое достижение (50G+).".to_owned(),
                gamerscore: 100,
                rare: true,
            }
        } else {
            Self {
                id: 1,
                title_en: "Welcome to Leonida".to_owned(),
                title_ru: "Добро пожаловать в Леониду".to_owned(),
                desc_en: "Preview standard achievement notification.".to_owned(),
                desc_ru: "Тестовое стандартное достижение.".to_owned(),
                gamerscore: 25,
                rare: false,
            }
        }
    }

    pub fn title(&self, russian: bool) -> &str {
        if russian {
            &self.title_ru
        } else {
            &self.title_en
        }
    }

    pub fn description(&self, russian: bool) -> &str {
        if russian {
            &self.desc_ru
        } else {
            &self.desc_en
        }
    }
}

/// Maximum simultaneous pending unlock toasts queued before save-load burst coalescing kicks in.
/// Normal gameplay unlocks (1-2 at once) always display in full; loading an existing save with
/// 20+ historical achievements still records 100% of unlocks to `achievements.json` while keeping
/// the visual toast queue concise (upgrading queued slots to preserve rare / highest-G unlocks).
const MAX_BURST_TOASTS: usize = 2;

fn burst_cap_enabled() -> bool {
    !std::env::var("LARP_ACHIEVEMENT_SYNC_QUIET")
        .ok()
        .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "off" | "no"))
}

fn detect_default_russian_locale() -> bool {
    for key in ["LARP_LOCALE", "LARP_LANGUAGE", "LANG"] {
        if let Ok(val) = std::env::var(key) {
            let v = val.trim().to_ascii_lowercase();
            if !v.is_empty() {
                return v.starts_with("ru");
            }
        }
    }
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        unsafe extern "system" {
            fn GetUserDefaultUILanguage() -> u16;
        }
        // Primary language ID 0x19 == LANG_RUSSIAN.
        let lang_id = unsafe { GetUserDefaultUILanguage() };
        return (lang_id & 0x03FF) == 0x19;
    }
    #[cfg(not(windows))]
    {
        false
    }
}

#[derive(Default)]
struct HubState {
    data_dir: Option<PathBuf>,
    data: StoreData,
    overrides: CatalogOverrides,
    notified_ids: HashSet<u8>,
    toast_queue: VecDeque<ToastItem>,
}

/// Thread-safe achievement progression hub, persistent store, and deduplicated toast queue.
pub struct AchievementHub {
    state: Mutex<HubState>,
}

impl Default for AchievementHub {
    fn default() -> Self {
        Self::new()
    }
}

impl AchievementHub {
    /// Create a fresh in-memory hub (no backing disk directory until [`Self::init`] is called).
    pub fn new() -> Self {
        Self {
            state: Mutex::new(HubState::default()),
        }
    }

    /// Create a hub immediately bound to `data_dir`.
    pub fn with_data_dir(data_dir: impl AsRef<Path>) -> Self {
        let hub = Self::new();
        hub.init(data_dir);
        hub
    }

    /// Process-wide singleton hub shared by gameplay hooks and the overlay compositor.
    pub fn global() -> &'static Self {
        static GLOBAL: OnceLock<AchievementHub> = OnceLock::new();
        GLOBAL.get_or_init(AchievementHub::new)
    }

    /// Bind (or rebind) this hub to `<data_dir>/7952987A/achievements.json`, loading
    /// any existing progress, settings, and optional `achievements_catalog.json` overrides.
    pub fn init(&self, data_dir: impl AsRef<Path>) {
        let data_dir = data_dir.as_ref().to_path_buf();
        let file_path = store_path(&data_dir);
        let override_path = catalog_override_path(&data_dir);

        let loaded = StoreData::load_from_file(&file_path);
        let overrides = CatalogOverrides::load_file(&override_path);

        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.data_dir = Some(data_dir);
        guard.overrides = overrides;
        guard.toast_queue.clear();
        guard.notified_ids.clear();

        match loaded {
            Ok(data) => {
                for (&id, entry) in &data.achievements {
                    if entry.is_unlocked() {
                        guard.notified_ids.insert(id);
                    }
                }
                guard.data = data;
            }
            Err(_) => {
                let mut fresh = StoreData::default();
                fresh.toast.russian = detect_default_russian_locale();
                guard.data = fresh;
                let _ = guard.data.save_atomic(&file_path);
            }
        }
    }

    /// Return a consistent snapshot of the current store document.
    pub fn snapshot(&self) -> StoreData {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.data.clone()
    }

    /// Return sanitized toast display settings.
    pub fn settings(&self) -> ToastSettings {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.data.toast.sanitized()
    }

    /// Update toast settings and persist atomically if backed by a data directory.
    pub fn update_settings(&self, settings: ToastSettings) {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.data.toast = settings.sanitized();
        if let Some(ref dir) = guard.data_dir {
            let _ = guard.data.save_atomic(&store_path(dir));
        }
    }

    /// Re-read toast settings from disk (e.g., if changed in the launcher while running)
    /// without discarding in-memory achievement progress.
    pub fn reload_settings(&self) -> ToastSettings {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref dir) = guard.data_dir {
            if let Ok(disk) = StoreData::load_from_file(&store_path(dir)) {
                guard.data.toast = disk.toast.sanitized();
            }
        }
        guard.data.toast.sanitized()
    }

    /// Record monotonic progress for binary achievement `id` (`1..=54`).
    ///
    /// Returns `true` **at most once** when the achievement transitions from locked to
    /// unlocked (100%), queueing a single [`ToastItem`] if toast notifications are enabled.
    /// Duplicate unlocks (e.g. both `QueueAchievement` and `rlXblAchievements::Write`)
    /// return `false` and never emit a second toast.
    pub fn record_progress(&self, id: u8, percent: u8, current: u32, target: u32) -> bool {
        let Some(def) = catalog::by_id(id) else {
            return false;
        };

        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let eff_target = if target > 0 { target } else { def.target.max(1) };

        let derived_pct = if current >= eff_target {
            100u8
        } else {
            ((u64::from(current) * 100) / u64::from(eff_target)).min(100) as u8
        };
        let incoming_pct = percent.min(100).max(derived_pct);

        let inferred_current = if current > 0 {
            current.min(eff_target)
        } else if incoming_pct >= 100 {
            eff_target
        } else {
            ((u64::from(eff_target) * u64::from(incoming_pct)) / 100) as u32
        };

        let was_unlocked = guard.notified_ids.contains(&id)
            || guard
                .data
                .achievements
                .get(&id)
                .is_some_and(AchievementProgress::is_unlocked);

        let entry = guard
            .data
            .achievements
            .entry(id)
            .or_insert_with(|| AchievementProgress {
                progress: 0,
                current: 0,
                target: eff_target,
                unlocked_at: None,
            });

        let old_progress = entry.progress;
        let old_current = entry.current;
        let old_target = entry.target;

        // Monotonic max: never regress progress or current count.
        entry.target = entry.target.max(eff_target).max(1);
        entry.progress = entry.progress.max(incoming_pct).min(100);
        entry.current = entry.current.max(inferred_current).min(entry.target);

        let newly_unlocked = !was_unlocked && entry.progress >= 100;
        if newly_unlocked {
            entry.progress = 100;
            entry.current = entry.target;
            entry.unlocked_at = Some(now_iso8601_utc());
        } else if was_unlocked && entry.progress >= 100 {
            entry.current = entry.target;
        }

        let changed = newly_unlocked
            || entry.progress != old_progress
            || entry.current != old_current
            || entry.target != old_target;

        if newly_unlocked {
            guard.notified_ids.insert(id);
            if guard.data.toast.enabled {
                if let Some(resolved) = guard.overrides.resolve(id) {
                    let item = ToastItem::from_resolved(&resolved);
                    if !burst_cap_enabled() || guard.toast_queue.len() < MAX_BURST_TOASTS {
                        guard.toast_queue.push_back(item);
                    } else if let Some((min_idx, min_item)) = guard
                        .toast_queue
                        .iter()
                        .enumerate()
                        .min_by_key(|(_, q)| (q.rare, q.gamerscore))
                    {
                        // Save-load sync burst: keep queue bounded while upgrading to rare / higher-G unlocks.
                        if (item.rare, item.gamerscore) > (min_item.rare, min_item.gamerscore) {
                            guard.toast_queue[min_idx] = item;
                        }
                    }
                }
            }
        }

        if changed {
            if let Some(ref dir) = guard.data_dir {
                let _ = guard.data.save_atomic(&store_path(dir));
            }
        }

        newly_unlocked
    }

    /// Convenience wrapper that resolves a binary JOAAT hash via [`catalog::by_hash`].
    pub fn record_progress_by_hash(&self, hash: u32, percent: u8, current: u32, target: u32) -> bool {
        let Some(def) = catalog::by_hash(hash) else {
            return false;
        };
        self.record_progress(def.id, percent, current, target)
    }

    /// Pop the next queued achievement toast (FIFO), if any.
    pub fn pop_next_toast(&self) -> Option<ToastItem> {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.toast_queue.pop_front()
    }

    /// Number of queued toasts awaiting display.
    pub fn pending_toast_count(&self) -> usize {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.toast_queue.len()
    }

    /// Enqueue an instant preview toast (standard or rare 50G+) for testing the overlay & chime.
    pub fn trigger_test_toast(&self, rare: bool) -> ToastItem {
        let item = ToastItem::test_toast(rare);
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.toast_queue.push_back(item.clone());
        item
    }

    /// Count of unlocked achievements currently stored.
    pub fn unlocked_count(&self) -> usize {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .data
            .achievements
            .values()
            .filter(|entry| entry.is_unlocked())
            .count()
    }

    /// Sum of Gamerscore earned across all unlocked achievements.
    pub fn earned_gamerscore(&self) -> u32 {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .data
            .achievements
            .iter()
            .filter(|(_, entry)| entry.is_unlocked())
            .filter_map(|(&id, _)| guard.overrides.resolve(id))
            .map(|resolved| u32::from(resolved.gamerscore))
            .sum()
    }
}

/// Format current UTC wall clock as `"YYYY-MM-DDTHH:MM:SSZ"` with zero external dependencies.
pub fn now_iso8601_utc() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format_unix_utc(secs)
}

fn format_unix_utc(secs: u64) -> String {
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let hour = rem / 3_600;
    let minute = (rem % 3_600) / 60;
    let second = rem % 60;
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}

// Howard Hinnant's exact civil-from-days algorithm (days since 1970-01-01).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(m <= 2);
    (year, m as u32, d as u32)
}

/// Minimal, zero-dependency RFC-8259 JSON parser and string escaper shared by
/// `store.rs` and `catalog.rs`.
pub(super) mod json {
    use std::collections::BTreeMap;
    use std::fmt::Write as _;

    const MAX_DEPTH: usize = 64;

    #[derive(Debug, Clone, PartialEq)]
    pub enum JsonValue {
        Null,
        Bool(bool),
        Int(i64),
        UInt(u64),
        Float(f64),
        String(String),
        Array(Vec<JsonValue>),
        Object(BTreeMap<String, JsonValue>),
    }

    impl JsonValue {
        pub fn as_bool(&self) -> Option<bool> {
            match *self {
                Self::Bool(b) => Some(b),
                _ => None,
            }
        }

        pub fn as_u64(&self) -> Option<u64> {
            match *self {
                Self::UInt(v) => Some(v),
                Self::Int(v) if v >= 0 => Some(v as u64),
                Self::Float(v) if v.is_finite() && v >= 0.0 && v <= u64::MAX as f64 => Some(v as u64),
                _ => None,
            }
        }

        pub fn as_str(&self) -> Option<&str> {
            match self {
                Self::String(s) => Some(s.as_str()),
                _ => None,
            }
        }

        pub fn as_object(&self) -> Option<&BTreeMap<String, JsonValue>> {
            match self {
                Self::Object(map) => Some(map),
                _ => None,
            }
        }
    }

    pub fn write_escaped_string(out: &mut String, s: &str) {
        out.push('"');
        for c in s.chars() {
            match c {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                '\u{08}' => out.push_str("\\b"),
                '\u{0C}' => out.push_str("\\f"),
                c if (c as u32) < 0x20 => {
                    let _ = write!(out, "\\u{:04x}", c as u32);
                }
                c => out.push(c),
            }
        }
        out.push('"');
    }

    pub fn parse(input: &str) -> Result<JsonValue, String> {
        let mut p = Parser {
            bytes: input.as_bytes(),
            pos: 0,
            depth: 0,
        };
        // Strip optional UTF-8 BOM.
        if p.bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
            p.pos = 3;
        }
        p.skip_ws();
        let value = p.parse_value()?;
        p.skip_ws();
        if p.pos != p.bytes.len() {
            return Err(format!("trailing bytes at offset {}", p.pos));
        }
        Ok(value)
    }

    struct Parser<'a> {
        bytes: &'a [u8],
        pos: usize,
        depth: usize,
    }

    impl<'a> Parser<'a> {
        fn peek(&self) -> Option<u8> {
            self.bytes.get(self.pos).copied()
        }

        fn skip_ws(&mut self) {
            while let Some(b) = self.peek() {
                if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                    self.pos += 1;
                } else {
                    break;
                }
            }
        }

        fn parse_value(&mut self) -> Result<JsonValue, String> {
            self.skip_ws();
            let b = self.peek().ok_or_else(|| "unexpected end of JSON".to_owned())?;
            match b {
                b'{' => self.parse_object(),
                b'[' => self.parse_array(),
                b'"' => self.parse_string().map(JsonValue::String),
                b't' => self.expect_literal(b"true", JsonValue::Bool(true)),
                b'f' => self.expect_literal(b"false", JsonValue::Bool(false)),
                b'n' => self.expect_literal(b"null", JsonValue::Null),
                b'-' | b'0'..=b'9' => self.parse_number(),
                _ => Err(format!("unexpected byte 0x{b:02X} at offset {}", self.pos)),
            }
        }

        fn expect_literal(&mut self, lit: &[u8], val: JsonValue) -> Result<JsonValue, String> {
            if self.bytes[self.pos..].starts_with(lit) {
                self.pos += lit.len();
                Ok(val)
            } else {
                Err(format!("invalid literal at offset {}", self.pos))
            }
        }

        fn parse_object(&mut self) -> Result<JsonValue, String> {
            if self.depth >= MAX_DEPTH {
                return Err("JSON nesting depth exceeded".to_owned());
            }
            self.depth += 1;
            self.pos += 1; // '{'
            let mut map = BTreeMap::new();
            self.skip_ws();
            if self.peek() == Some(b'}') {
                self.pos += 1;
                self.depth -= 1;
                return Ok(JsonValue::Object(map));
            }
            loop {
                self.skip_ws();
                if self.peek() != Some(b'"') {
                    return Err(format!("expected object key string at offset {}", self.pos));
                }
                let key = self.parse_string()?;
                self.skip_ws();
                if self.peek() != Some(b':') {
                    return Err(format!("expected ':' at offset {}", self.pos));
                }
                self.pos += 1;
                let value = self.parse_value()?;
                map.insert(key, value);
                self.skip_ws();
                match self.peek() {
                    Some(b',') => self.pos += 1,
                    Some(b'}') => {
                        self.pos += 1;
                        self.depth -= 1;
                        return Ok(JsonValue::Object(map));
                    }
                    _ => return Err(format!("expected ',' or '}}' at offset {}", self.pos)),
                }
            }
        }

        fn parse_array(&mut self) -> Result<JsonValue, String> {
            if self.depth >= MAX_DEPTH {
                return Err("JSON nesting depth exceeded".to_owned());
            }
            self.depth += 1;
            self.pos += 1; // '['
            let mut list = Vec::new();
            self.skip_ws();
            if self.peek() == Some(b']') {
                self.pos += 1;
                self.depth -= 1;
                return Ok(JsonValue::Array(list));
            }
            loop {
                let value = self.parse_value()?;
                list.push(value);
                self.skip_ws();
                match self.peek() {
                    Some(b',') => self.pos += 1,
                    Some(b']') => {
                        self.pos += 1;
                        self.depth -= 1;
                        return Ok(JsonValue::Array(list));
                    }
                    _ => return Err(format!("expected ',' or ']' at offset {}", self.pos)),
                }
            }
        }

        fn parse_string(&mut self) -> Result<String, String> {
            self.pos += 1; // opening '"'
            let mut out = String::new();
            let mut chunk_start = self.pos;
            while self.pos < self.bytes.len() {
                let b = self.bytes[self.pos];
                if b == b'"' {
                    let slice = std::str::from_utf8(&self.bytes[chunk_start..self.pos])
                        .map_err(|_| "invalid UTF-8 in JSON string".to_owned())?;
                    out.push_str(slice);
                    self.pos += 1;
                    return Ok(out);
                }
                if b == b'\\' {
                    let slice = std::str::from_utf8(&self.bytes[chunk_start..self.pos])
                        .map_err(|_| "invalid UTF-8 in JSON string".to_owned())?;
                    out.push_str(slice);
                    self.pos += 1;
                    let esc = self.peek().ok_or_else(|| "unterminated escape".to_owned())?;
                    self.pos += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{08}'),
                        b'f' => out.push('\u{0C}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let code = self.parse_hex4()?;
                            if (0xD800..=0xDBFF).contains(&code) {
                                // High surrogate: require trailing \uXXXX low surrogate.
                                if !self.bytes[self.pos..].starts_with(b"\\u") {
                                    return Err("unpaired UTF-16 high surrogate".to_owned());
                                }
                                self.pos += 2;
                                let low = self.parse_hex4()?;
                                if !(0xDC00..=0xDFFF).contains(&low) {
                                    return Err("invalid UTF-16 low surrogate".to_owned());
                                }
                                let cp = 0x10000
                                    + ((u32::from(code) - 0xD800) << 10)
                                    + (u32::from(low) - 0xDC00);
                                let ch = char::from_u32(cp)
                                    .ok_or_else(|| "invalid Unicode scalar".to_owned())?;
                                out.push(ch);
                            } else {
                                let ch = char::from_u32(u32::from(code))
                                    .ok_or_else(|| "invalid Unicode escape".to_owned())?;
                                out.push(ch);
                            }
                        }
                        _ => return Err(format!("invalid escape '\\{}' at offset {}", esc as char, self.pos)),
                    }
                    chunk_start = self.pos;
                } else if b < 0x20 {
                    return Err(format!("unescaped control character at offset {}", self.pos));
                } else {
                    self.pos += 1;
                }
            }
            Err("unterminated JSON string".to_owned())
        }

        fn parse_hex4(&mut self) -> Result<u16, String> {
            if self.pos + 4 > self.bytes.len() {
                return Err("truncated \\uXXXX escape".to_owned());
            }
            let s = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
                .map_err(|_| "invalid hex escape".to_owned())?;
            let value = u16::from_str_radix(s, 16).map_err(|_| "invalid hex escape".to_owned())?;
            self.pos += 4;
            Ok(value)
        }

        fn parse_number(&mut self) -> Result<JsonValue, String> {
            let start = self.pos;
            let negative = if self.peek() == Some(b'-') {
                self.pos += 1;
                true
            } else {
                false
            };
            match self.peek() {
                Some(b'0') => self.pos += 1,
                Some(b'1'..=b'9') => {
                    self.pos += 1;
                    while matches!(self.peek(), Some(b'0'..=b'9')) {
                        self.pos += 1;
                    }
                }
                _ => return Err(format!("invalid number at offset {start}")),
            }
            let mut is_float = false;
            if self.peek() == Some(b'.') {
                is_float = true;
                self.pos += 1;
                if !matches!(self.peek(), Some(b'0'..=b'9')) {
                    return Err(format!("invalid fractional number at offset {start}"));
                }
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            if matches!(self.peek(), Some(b'e' | b'E')) {
                is_float = true;
                self.pos += 1;
                if matches!(self.peek(), Some(b'+' | b'-')) {
                    self.pos += 1;
                }
                if !matches!(self.peek(), Some(b'0'..=b'9')) {
                    return Err(format!("invalid exponent at offset {start}"));
                }
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            let slice = std::str::from_utf8(&self.bytes[start..self.pos])
                .map_err(|_| "invalid number UTF-8".to_owned())?;
            if is_float {
                let v = slice.parse::<f64>().map_err(|_| "invalid float".to_owned())?;
                Ok(JsonValue::Float(v))
            } else if negative {
                let v = slice.parse::<i64>().map_err(|_| "integer out of range".to_owned())?;
                Ok(JsonValue::Int(v))
            } else {
                let v = slice.parse::<u64>().map_err(|_| "unsigned integer out of range".to_owned())?;
                Ok(JsonValue::UInt(v))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn unique_temp_dir(label: &str) -> PathBuf {
        static SEQ: AtomicU64 = AtomicU64::new(1);
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        std::env::temp_dir().join(format!("moonshine_ach_test_{label}_{pid}_{n}"))
    }

    #[test]
    fn json_round_trip_and_sanitization() {
        let mut store = StoreData {
            version: 1,
            title_id: TITLE_ID.to_owned(),
            toast: ToastSettings {
                enabled: true,
                corner: ToastCorner::TopRight,
                scale: 125,
                sound: true,
                volume: 65,
                russian: true,
            },
            achievements: BTreeMap::new(),
        };
        store.achievements.insert(
            1,
            AchievementProgress {
                progress: 100,
                current: 1,
                target: 1,
                unlocked_at: Some("2026-12-29T15:39:46Z".to_owned()),
            },
        );
        store.achievements.insert(
            51,
            AchievementProgress {
                progress: 40,
                current: 100_000,
                target: 250_000,
                unlocked_at: None,
            },
        );

        let serialized = store.to_json();
        assert!(serialized.contains("\"titleId\": \"7952987A\""));
        assert!(serialized.contains("\"corner\": \"top-right\""));
        assert!(serialized.contains("\"unlockedAt\": \"2026-12-29T15:39:46Z\""));
        assert!(serialized.contains("\"unlockedAt\": null"));

        let parsed = StoreData::from_json(&serialized).expect("round-trip parse");
        assert_eq!(parsed, store);

        // Out-of-range settings clamp to valid bounds.
        let clamped = StoreData::from_json(
            r#"{
                "version": 1,
                "titleId": "7952987A",
                "toast": { "enabled": false, "corner": "bottom-left", "scale": 999, "sound": false, "volume": 250, "russian": false },
                "achievements": {}
            }"#,
        )
        .expect("parse out-of-range");
        assert_eq!(clamped.toast.scale, 150);
        assert_eq!(clamped.toast.volume, 100);
        assert_eq!(clamped.toast.corner, ToastCorner::BottomLeft);

        let low = ToastSettings {
            scale: 10,
            volume: 0,
            ..ToastSettings::default()
        }
        .sanitized();
        assert_eq!(low.scale, 75);
        assert_eq!(low.volume, 0);
    }

    #[test]
    fn atomic_save_monotonic_progress_and_deduplicated_unlocks() {
        let dir = unique_temp_dir("atomic_dedup");
        let _ = fs::remove_dir_all(&dir);

        let hub = AchievementHub::with_data_dir(&dir);
        let path = store_path(&dir);
        assert!(path.exists(), "init should create achievements.json");
        assert!(!tmp_path_for(&path).exists(), "no stale .tmp file left behind");

        // Incremental achievement ID 13 (target 100): progress increases monotonically.
        assert!(!hub.record_progress(13, 30, 30, 100));
        assert_eq!(hub.pending_toast_count(), 0);
        // Attempt regression: must keep 30, never decrease.
        assert!(!hub.record_progress(13, 10, 10, 100));
        let snap = hub.snapshot();
        assert_eq!(snap.achievements[&13].progress, 30);
        assert_eq!(snap.achievements[&13].current, 30);
        assert_eq!(snap.achievements[&13].unlocked_at, None);

        // Unlock ID 13: returns true ONCE, queues ONE rare toast.
        assert!(hub.record_progress(13, 100, 100, 100));
        assert_eq!(hub.pending_toast_count(), 1);
        // Duplicate unlock (e.g. QueueAchievement + rlXblAchievements::Write): false, no second toast!
        assert!(!hub.record_progress(13, 100, 100, 100));
        assert!(!hub.record_progress_by_hash(0x8B8E2C87, 100, 100, 100));
        assert_eq!(hub.pending_toast_count(), 1);

        let toast = hub.pop_next_toast().expect("one queued toast");
        assert_eq!(toast.id, 13);
        assert_eq!(toast.gamerscore, 100);
        assert!(toast.rare);
        assert!(hub.pop_next_toast().is_none());

        // Single-shot ID 1 via hash lookup.
        assert!(hub.record_progress_by_hash(0xAF850E8D, 100, 1, 1));
        assert!(!hub.record_progress(1, 100, 1, 1));
        let t1 = hub.pop_next_toast().expect("toast for ID 1");
        assert_eq!(t1.id, 1);
        assert!(!t1.rare);
        assert_eq!(hub.unlocked_count(), 2);
        assert_eq!(hub.earned_gamerscore(), 110);

        // Reload in a brand-new hub instance from disk: persisted data survives,
        // and already-unlocked IDs remain deduplicated (no re-toast on game boot).
        let reloaded = AchievementHub::with_data_dir(&dir);
        assert_eq!(reloaded.unlocked_count(), 2);
        assert_eq!(reloaded.earned_gamerscore(), 110);
        assert!(!reloaded.record_progress(1, 100, 1, 1));
        assert!(!reloaded.record_progress(13, 100, 100, 100));
        assert!(reloaded.pop_next_toast().is_none());
        assert!(!tmp_path_for(&path).exists());

        // Triggering test toast works independently of dedup.
        let test_rare = reloaded.trigger_test_toast(true);
        assert!(test_rare.rare);
        assert_eq!(reloaded.pop_next_toast(), Some(test_rare));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn save_sync_burst_caps_toast_queue_and_preserves_rarest_unlocks() {
        let hub = AchievementHub::new();
        // Simulate loading an existing save that fires 8 historical unlocks back-to-back.
        for id in [1u8, 2, 3, 19, 32, 34, 13, 45] {
            assert!(hub.record_progress(id, 100, 1, 1));
        }
        // All 8 unlocks must be recorded faithfully in the store.
        assert_eq!(hub.unlocked_count(), 8);
        // Toast queue stays capped at MAX_BURST_TOASTS and keeps the 2 highest-G rare trophies (#13=100G, #34=50G).
        assert_eq!(hub.pending_toast_count(), MAX_BURST_TOASTS);
        let first = hub.pop_next_toast().expect("first burst toast");
        let second = hub.pop_next_toast().expect("second burst toast");
        assert!(hub.pop_next_toast().is_none());
        let mut gs = [first.gamerscore, second.gamerscore];
        gs.sort_unstable();
        assert_eq!(gs, [50, 100]);
        assert!(first.rare && second.rare);
    }

    #[test]
    fn utc_timestamp_formatting_matches_epoch_and_leap_years() {
        assert_eq!(format_unix_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_unix_utc(1_709_164_800), "2024-02-29T00:00:00Z");
        assert_eq!(format_unix_utc(1_798_558_786), "2026-12-29T15:39:46Z");
    }
}
