//! Xbox 54 Achievements ("Trophies") store, catalog & Tauri commands.
//!
//! 100% schema-compatible with `crates/larp-overlay/src/achievements/{catalog.rs, store.rs}`:
//! - Static catalog of all 54 GTA VI achievements (`id: 1..=54`, exact binary hashes & targets, 1000G)
//! - Optional override file: `<data_dir>/7952987A/achievements_catalog.json`
//! - Atomic persistent store: `<data_dir>/7952987A/achievements.json`

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Xbox Live Title ID for GTA VI (`game_scarlett_master.exe`).
pub const TITLE_ID: &str = "7952987A";

/// Schema version written into `achievements.json`.
pub const STORE_VERSION: u32 = 1;

/// Static definition of a single GTA VI achievement.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AchievementDef {
    pub id: u8,
    pub hash: u32,
    pub target: u32,
    pub gamerscore: u16,
    pub rare: bool,
    pub hidden: bool,
    pub title_en: &'static str,
    pub title_ru: &'static str,
    pub desc_en: &'static str,
    pub desc_ru: &'static str,
}

const fn def(
    id: u8,
    hash: u32,
    target: u32,
    gamerscore: u16,
    hidden: bool,
    title_en: &'static str,
    title_ru: &'static str,
    desc_en: &'static str,
    desc_ru: &'static str,
) -> AchievementDef {
    AchievementDef {
        id,
        hash,
        target,
        gamerscore,
        rare: gamerscore >= 50,
        hidden,
        title_en,
        title_ru,
        desc_en,
        desc_ru,
    }
}

/// All 54 GTA VI Xbox achievements (`id: 1..=54`), ordered contiguously by ID.
///
/// Matches `crates/larp-overlay/src/achievements/catalog.rs` verbatim:
/// binary hashes and `target` (`max_val`) come from `game_scarlett_master.exe`
/// `0x5960AC0..0x59612BA`, gamerscore sums to `1000 G`, and `rare = gamerscore >= 50`.
pub const CATALOG: [AchievementDef; 54] = [
    // ── Single-shot story / progression milestones (1..=12) ──────────────────
    def(1,  0xAF850E8D, 1,   10, false, "Achievement #1",  "Достижение #1",  "Complete opening milestone #1.",          "Завершите начальный этап #1."),
    def(2,  0xBD49AA16, 1,   10, false, "Achievement #2",  "Достижение #2",  "Unlock in-game milestone #2.",            "Откройте игровое достижение #2."),
    def(3,  0x21257204, 1,   10, false, "Achievement #3",  "Достижение #3",  "Unlock in-game milestone #3.",            "Откройте игровое достижение #3."),
    def(4,  0x13A0D6FB, 1,   15, false, "Achievement #4",  "Достижение #4",  "Unlock in-game milestone #4.",            "Откройте игровое достижение #4."),
    def(5,  0x45CB3B4F, 1,   15, true,  "Achievement #5",  "Достижение #5",  "Continue playing to unlock milestone #5.","Продолжайте играть, чтобы открыть #5."),
    def(6,  0x36399C2C, 1,   15, true,  "Achievement #6",  "Достижение #6",  "Continue playing to unlock milestone #6.","Продолжайте играть, чтобы открыть #6."),
    def(7,  0xD88DE0DA, 1,   15, true,  "Achievement #7",  "Достижение #7",  "Continue playing to unlock milestone #7.","Продолжайте играть, чтобы открыть #7."),
    def(8,  0xCADB4575, 1,   15, true,  "Achievement #8",  "Достижение #8",  "Continue playing to unlock milestone #8.","Продолжайте играть, чтобы открыть #8."),
    def(9,  0xFD1BA9F1, 1,   15, true,  "Achievement #9",  "Достижение #9",  "Continue playing to unlock milestone #9.","Продолжайте играть, чтобы открыть #9."),
    def(10, 0x3C690B8E, 1,   10, true,  "Achievement #10", "Достижение #10", "Continue playing to unlock milestone #10.","Продолжайте играть, чтобы открыть #10."),
    def(11, 0x2241D73C, 1,   20, true,  "Achievement #11", "Достижение #11", "Continue playing to unlock milestone #11.","Продолжайте играть, чтобы открыть #11."),
    def(12, 0xCABD2838, 1,   50, true,  "Achievement #12", "Достижение #12", "Complete major finale milestone #12.",    "Завершите крупный финальный этап #12."),

    // ── Incremental completion & collection milestones (13..=18) ─────────────
    def(13, 0x8B8E2C87, 100, 100, false, "Achievement #13", "Достижение #13", "Complete 100% progress (100 / 100).",    "Достигните 100% прогресса (100 / 100)."),
    def(14, 0xBF719465, 250,  50, false, "Achievement #14", "Достижение #14", "Reach 250 / 250 milestone progress.",    "Достигните отметки 250 / 250."),
    def(15, 0x2778E472, 9,    15, false, "Achievement #15", "Достижение #15", "Reach 9 / 9 milestone progress.",        "Достигните отметки 9 / 9."),
    def(16, 0x15884091, 42,   20, false, "Achievement #16", "Достижение #16", "Reach 42 / 42 milestone progress.",      "Достигните отметки 42 / 42."),
    def(17, 0x62EBDB5B, 14,   15, false, "Achievement #17", "Достижение #17", "Reach 14 / 14 milestone progress.",      "Достигните отметки 14 / 14."),
    def(18, 0xF92507CB, 20,   15, false, "Achievement #18", "Достижение #18", "Reach 20 / 20 milestone progress.",      "Достигните отметки 20 / 20."),

    // ── World activities, challenges & progression (19..=34) ─────────────────
    def(19, 0x44AE9EE1, 1,    10, false, "Achievement #19", "Достижение #19", "Unlock in-game milestone #19.",          "Откройте игровое достижение #19."),
    def(20, 0x71DF7942, 1,    10, false, "Achievement #20", "Достижение #20", "Unlock in-game milestone #20.",          "Откройте игровое достижение #20."),
    def(21, 0xD6A01A0D, 1,    10, false, "Achievement #21", "Достижение #21", "Unlock in-game milestone #21.",          "Откройте игровое достижение #21."),
    def(22, 0x0918FEFE, 1,    10, false, "Achievement #22", "Достижение #22", "Unlock in-game milestone #22.",          "Откройте игровое достижение #22."),
    def(23, 0xEA51C170, 1,    15, false, "Achievement #23", "Достижение #23", "Unlock in-game milestone #23.",          "Откройте игровое достижение #23."),
    def(24, 0x69DC408B, 8,    15, false, "Achievement #24", "Достижение #24", "Reach 8 / 8 milestone progress.",        "Достигните отметки 8 / 8."),
    def(25, 0x9C9825FE, 1,    10, false, "Achievement #25", "Достижение #25", "Unlock in-game milestone #25.",          "Откройте игровое достижение #25."),
    def(26, 0x8DFF08CC, 1,    10, false, "Achievement #26", "Достижение #26", "Unlock in-game milestone #26.",          "Откройте игровое достижение #26."),
    def(27, 0x8450C383, 18,   15, false, "Achievement #27", "Достижение #27", "Reach 18 / 18 milestone progress.",      "Достигните отметки 18 / 18."),
    def(28, 0xCBE6D2AE, 1,    15, false, "Achievement #28", "Достижение #28", "Unlock in-game milestone #28.",          "Откройте игровое достижение #28."),
    def(29, 0x6A1D0F1C, 3,    15, false, "Achievement #29", "Достижение #29", "Reach 3 / 3 milestone progress.",        "Достигните отметки 3 / 3."),
    def(30, 0xAD7995D4, 100,  25, false, "Achievement #30", "Достижение #30", "Complete 100 / 100 progress count.",     "Достигните отметки 100 / 100."),
    def(31, 0xDDA87631, 50,   20, false, "Achievement #31", "Достижение #31", "Reach 50 / 50 milestone progress.",      "Достигните отметки 50 / 50."),
    def(32, 0xDCAA0171, 1,    10, false, "Achievement #32", "Достижение #32", "Unlock in-game milestone #32.",          "Откройте игровое достижение #32."),
    def(33, 0x4BE1DFE3, 1,    10, false, "Achievement #33", "Достижение #33", "Unlock in-game milestone #33.",          "Откройте игровое достижение #33."),
    def(34, 0x39C83BB0, 100,  50, false, "Achievement #34", "Достижение #34", "Complete 100% milestone progress.",      "Достигните 100% прогресса этапа #34."),

    // ── Feats, ranks & high-volume milestones (35..=54) ──────────────────────
    def(35, 0xB56D32F8, 1,    10, false, "Achievement #35", "Достижение #35", "Unlock in-game milestone #35.",          "Откройте игровое достижение #35."),
    def(36, 0xA3730F04, 1,    10, false, "Achievement #36", "Достижение #36", "Unlock in-game milestone #36.",          "Откройте игровое достижение #36."),
    def(37, 0x12EA6DF1, 1,    10, false, "Achievement #37", "Достижение #37", "Unlock in-game milestone #37.",          "Откройте игровое достижение #37."),
    def(38, 0x008AC932, 1,    10, false, "Achievement #38", "Достижение #38", "Unlock in-game milestone #38.",          "Откройте игровое достижение #38."),
    def(39, 0x5C818122, 5,    10, false, "Achievement #39", "Достижение #39", "Reach 5 / 5 milestone progress.",        "Достигните отметки 5 / 5."),
    def(40, 0xCA205C52, 1,    10, false, "Achievement #40", "Достижение #40", "Unlock in-game milestone #40.",          "Откройте игровое достижение #40."),
    def(41, 0x713A950B, 52,   25, false, "Achievement #41", "Достижение #41", "Reach 52 / 52 milestone progress.",      "Достигните отметки 52 / 52."),
    def(42, 0xAA5D8750, 9,    15, false, "Achievement #42", "Достижение #42", "Reach 9 / 9 milestone progress.",        "Достигните отметки 9 / 9."),
    def(43, 0xB8672363, 1,    10, false, "Achievement #43", "Достижение #43", "Unlock in-game milestone #43.",          "Откройте игровое достижение #43."),
    def(44, 0xD5005C95, 1,    10, false, "Achievement #44", "Достижение #44", "Unlock in-game milestone #44.",          "Откройте игровое достижение #44."),
    def(45, 0xE2C2F81A, 1,    10, false, "Achievement #45", "Достижение #45", "Unlock in-game milestone #45.",          "Откройте игровое достижение #45."),
    def(46, 0xD51B5CC7, 1,    10, false, "Achievement #46", "Достижение #46", "Unlock in-game milestone #46.",          "Откройте игровое достижение #46."),
    def(47, 0xE37DF98C, 500,  50, false, "Achievement #47", "Достижение #47", "Reach 500 / 500 milestone progress.",    "Достигните отметки 500 / 500."),
    def(48, 0xF13A1508, 1,    10, false, "Achievement #48", "Достижение #48", "Unlock in-game milestone #48.",          "Откройте игровое достижение #48."),
    def(49, 0x01F9B687, 1,    10, false, "Achievement #49", "Достижение #49", "Unlock in-game milestone #49.",          "Откройте игровое достижение #49."),
    def(50, 0x37BCA20C, 1,    15, false, "Achievement #50", "Достижение #50", "Unlock in-game milestone #50.",          "Откройте игровое достижение #50."),
    def(51, 0xBF0895B1, 250_000, 50, false, "Achievement #51", "Достижение #51", "Reach 250,000 milestone progress.",   "Наберите 250 000 единиц прогресса."),
    def(52, 0x04A5A0CE, 100_000, 25, false, "Achievement #52", "Достижение #52", "Reach 100,000 milestone progress.",   "Наберите 100 000 единиц прогресса."),
    def(53, 0x72CDFD39, 8,    15, false, "Achievement #53", "Достижение #53", "Reach 8 / 8 milestone progress.",        "Достигните отметки 8 / 8."),
    def(54, 0x25E86353, 10,   20, false, "Achievement #54", "Достижение #54", "Reach 10 / 10 milestone progress.",      "Достигните отметки 10 / 10."),
];

pub fn by_id(id: u8) -> Option<&'static AchievementDef> {
    if (1..=54).contains(&id) {
        Some(&CATALOG[usize::from(id - 1)])
    } else {
        None
    }
}

pub fn store_path(data_dir: &Path) -> PathBuf {
    data_dir.join(TITLE_ID).join("achievements.json")
}

pub fn catalog_override_path(data_dir: &Path) -> PathBuf {
    data_dir.join(TITLE_ID).join("achievements_catalog.json")
}

pub fn normalize_corner(raw: &str) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "bottom-center" | "bottomcenter" | "bottom_center" => "bottom-center",
        "bottom-right" | "bottomright" | "bottom_right" => "bottom-right",
        "bottom-left" | "bottomleft" | "bottom_left" => "bottom-left",
        "top-right" | "topright" | "top_right" => "top-right",
        "top-left" | "topleft" | "top_left" => "top-left",
        "top-center" | "topcenter" | "top_center" => "top-center",
        _ => "bottom-center",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ToastSettings {
    pub enabled: bool,
    pub corner: String,
    pub scale: u16,
    pub sound: bool,
    pub volume: u8,
    pub russian: bool,
}

impl Default for ToastSettings {
    fn default() -> Self {
        Self {
            enabled: true,
            corner: "bottom-center".to_owned(),
            scale: 100,
            sound: true,
            volume: 80,
            russian: false,
        }
    }
}

impl ToastSettings {
    pub fn sanitized(&self) -> Self {
        Self {
            enabled: self.enabled,
            corner: normalize_corner(&self.corner).to_owned(),
            scale: self.scale.clamp(75, 150),
            sound: self.sound,
            volume: self.volume.clamp(0, 100),
            russian: self.russian,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredProgress {
    progress: u8,
    current: u32,
    target: u32,
    unlocked_at: Option<String>,
}

impl StoredProgress {
    fn is_unlocked(&self) -> bool {
        self.progress >= 100 || self.unlocked_at.is_some()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
struct StoreDocument {
    version: u32,
    title_id: String,
    toast: ToastSettings,
    achievements: BTreeMap<u8, StoredProgress>,
}

impl Default for StoreDocument {
    fn default() -> Self {
        Self {
            version: STORE_VERSION,
            title_id: TITLE_ID.to_owned(),
            toast: ToastSettings::default(),
            achievements: BTreeMap::new(),
        }
    }
}

impl StoreDocument {
    fn from_json(raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim_start_matches('\u{feff}');
        let root: Value =
            serde_json::from_str(trimmed).map_err(|e| format!("Invalid achievements.json: {e}"))?;
        let obj = root
            .as_object()
            .ok_or_else(|| "achievements.json root must be a JSON object".to_owned())?;

        let version = obj
            .get("version")
            .and_then(Value::as_u64)
            .and_then(|v| u32::try_from(v).ok())
            .unwrap_or(STORE_VERSION);

        let title_id = obj
            .get("titleId")
            .or_else(|| obj.get("title_id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(TITLE_ID)
            .to_owned();

        let mut toast = ToastSettings::default();
        if let Some(t) = obj.get("toast").and_then(Value::as_object) {
            if let Some(v) = t.get("enabled").and_then(Value::as_bool) {
                toast.enabled = v;
            }
            if let Some(c) = t.get("corner").and_then(Value::as_str) {
                toast.corner = normalize_corner(c).to_owned();
            }
            if let Some(v) = t.get("scale").and_then(Value::as_u64) {
                toast.scale = v.min(u64::from(u16::MAX)) as u16;
            }
            if let Some(v) = t.get("sound").and_then(Value::as_bool) {
                toast.sound = v;
            }
            if let Some(v) = t.get("volume").and_then(Value::as_u64) {
                toast.volume = v.min(u64::from(u8::MAX)) as u8;
            }
            if let Some(v) = t.get("russian").and_then(Value::as_bool) {
                toast.russian = v;
            }
        }
        let toast = toast.sanitized();

        let mut achievements = BTreeMap::new();
        if let Some(map) = obj.get("achievements").and_then(Value::as_object) {
            for (key, value) in map {
                let Ok(id) = key.parse::<u8>() else {
                    continue;
                };
                let Some(def) = by_id(id) else {
                    continue;
                };
                let Some(item) = value.as_object() else {
                    continue;
                };

                let target = item
                    .get("target")
                    .and_then(Value::as_u64)
                    .and_then(|v| u32::try_from(v).ok())
                    .filter(|&v| v > 0)
                    .unwrap_or(def.target.max(1));

                let current = item
                    .get("current")
                    .and_then(Value::as_u64)
                    .and_then(|v| u32::try_from(v).ok())
                    .unwrap_or(0)
                    .min(target);

                let mut progress = item
                    .get("progress")
                    .and_then(Value::as_u64)
                    .map(|v| v.min(100) as u8)
                    .unwrap_or(0);

                let unlocked_at = item
                    .get("unlockedAt")
                    .or_else(|| item.get("unlocked_at"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);

                if unlocked_at.is_some() {
                    progress = 100;
                }

                achievements.insert(
                    id,
                    StoredProgress {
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

    fn load_optional(path: &Path) -> Result<Self, String> {
        match fs::read_to_string(path) {
            Ok(raw) if raw.trim().is_empty() => Ok(Self::default()),
            Ok(raw) => Self::from_json(&raw),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(err) => Err(format!("Could not read {}: {err}", path.display())),
        }
    }

    fn save_atomic(&self, path: &Path) -> Result<(), String> {
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Could not create {}: {e}", parent.display()))?;
        }

        let clean = Self {
            version: if self.version == 0 {
                STORE_VERSION
            } else {
                self.version
            },
            title_id: if self.title_id.is_empty() {
                TITLE_ID.to_owned()
            } else {
                self.title_id.clone()
            },
            toast: self.toast.sanitized(),
            achievements: self.achievements.clone(),
        };

        let mut payload = serde_json::to_string_pretty(&clean)
            .map_err(|e| format!("Could not serialize achievements.json: {e}"))?;
        payload.push('\n');

        let tmp = tmp_path_for(path);
        fs::write(&tmp, payload.as_bytes())
            .map_err(|e| format!("Could not write {}: {e}", tmp.display()))?;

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
        Err(format!(
            "Could not replace {}: {}",
            path.display(),
            last_err
                .map(|e| e.to_string())
                .unwrap_or_else(|| "atomic rename failed".to_owned())
        ))
    }
}

fn tmp_path_for(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(".tmp");
    PathBuf::from(name)
}

#[derive(Debug, Clone, Default)]
struct AchievementOverride {
    title_en: Option<String>,
    title_ru: Option<String>,
    desc_en: Option<String>,
    desc_ru: Option<String>,
    gamerscore: Option<u16>,
    rare: Option<bool>,
    hidden: Option<bool>,
}

#[derive(Debug, Clone, Default)]
struct CatalogOverrides {
    entries: BTreeMap<u8, AchievementOverride>,
}

impl CatalogOverrides {
    fn load_file(path: &Path) -> Self {
        let Ok(raw) = fs::read_to_string(path) else {
            return Self::default();
        };
        Self::parse_json(&raw).unwrap_or_default()
    }

    fn parse_json(raw: &str) -> Option<Self> {
        let trimmed = raw.trim_start_matches('\u{feff}');
        let value: Value = serde_json::from_str(trimmed).ok()?;
        let mut entries = BTreeMap::new();
        match value {
            Value::Object(mut root) => {
                if let Some(Value::Object(inner)) = root.remove("achievements") {
                    for (key, item) in inner {
                        if let Ok(id) = key.parse::<u8>()
                            && by_id(id).is_some()
                            && let Some(ov) = parse_override_object(&item)
                        {
                            entries.insert(id, ov);
                        }
                    }
                } else {
                    for (key, item) in root {
                        if let Ok(id) = key.parse::<u8>()
                            && by_id(id).is_some()
                            && let Some(ov) = parse_override_object(&item)
                        {
                            entries.insert(id, ov);
                        }
                    }
                }
            }
            Value::Array(list) => {
                for item in list {
                    let Some(map) = item.as_object() else {
                        continue;
                    };
                    let Some(id_val) = map.get("id").and_then(Value::as_u64) else {
                        continue;
                    };
                    let Ok(id) = u8::try_from(id_val) else {
                        continue;
                    };
                    if by_id(id).is_some()
                        && let Some(ov) = parse_override_object(&item)
                    {
                        entries.insert(id, ov);
                    }
                }
            }
            _ => return None,
        }
        Some(Self { entries })
    }
}

fn parse_override_object(value: &Value) -> Option<AchievementOverride> {
    let obj = value.as_object()?;
    let str_field = |camel: &str, snake: &str| {
        obj.get(camel)
            .or_else(|| obj.get(snake))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
    };
    Some(AchievementOverride {
        title_en: str_field("titleEn", "title_en"),
        title_ru: str_field("titleRu", "title_ru"),
        desc_en: str_field("descEn", "desc_en"),
        desc_ru: str_field("descRu", "desc_ru"),
        gamerscore: obj
            .get("gamerscore")
            .and_then(Value::as_u64)
            .and_then(|v| u16::try_from(v).ok()),
        rare: obj.get("rare").and_then(Value::as_bool),
        hidden: obj.get("hidden").and_then(Value::as_bool),
    })
}

/// Merged trophy view returned to the launcher frontend.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrophyItem {
    pub id: u8,
    pub hash: u32,
    pub title_en: String,
    pub title_ru: String,
    pub desc_en: String,
    pub desc_ru: String,
    pub gamerscore: u16,
    pub rare: bool,
    pub hidden: bool,
    pub target: u32,
    pub current: u32,
    pub progress: u8,
    pub unlocked: bool,
    pub unlocked_at: Option<String>,
}

/// Aggregate counters for the Trophies hero card.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrophiesSummary {
    pub unlocked_count: u32,
    pub total_count: u32,
    pub gamerscore: u32,
    pub max_gamerscore: u32,
    pub rare_unlocked: u32,
    pub rare_total: u32,
}

/// Complete snapshot loaded by `load_trophies`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrophiesSnapshot {
    pub store_path: String,
    pub toast: ToastSettings,
    pub summary: TrophiesSummary,
    pub items: Vec<TrophyItem>,
}

fn build_snapshot(
    store_path_display: String,
    store: &StoreDocument,
    overrides: &CatalogOverrides,
) -> TrophiesSnapshot {
    let mut items = Vec::with_capacity(CATALOG.len());
    let mut unlocked_count = 0u32;
    let mut gamerscore = 0u32;
    let mut max_gamerscore = 0u32;
    let mut rare_unlocked = 0u32;
    let mut rare_total = 0u32;

    for def in &CATALOG {
        let mut title_en = def.title_en.to_owned();
        let mut title_ru = def.title_ru.to_owned();
        let mut desc_en = def.desc_en.to_owned();
        let mut desc_ru = def.desc_ru.to_owned();
        let mut score = def.gamerscore;
        let mut rare = def.rare;
        let mut hidden = def.hidden;

        if let Some(ov) = overrides.entries.get(&def.id) {
            if let Some(ref s) = ov.title_en
                && !s.trim().is_empty()
            {
                title_en = s.clone();
            }
            if let Some(ref s) = ov.title_ru
                && !s.trim().is_empty()
            {
                title_ru = s.clone();
            }
            if let Some(ref s) = ov.desc_en
                && !s.trim().is_empty()
            {
                desc_en = s.clone();
            }
            if let Some(ref s) = ov.desc_ru
                && !s.trim().is_empty()
            {
                desc_ru = s.clone();
            }
            if let Some(g) = ov.gamerscore {
                score = g;
                rare = ov.rare.unwrap_or(g >= 50);
            } else if let Some(r) = ov.rare {
                rare = r;
            }
            if let Some(h) = ov.hidden {
                hidden = h;
            }
        }

        let (target, current, progress, unlocked, unlocked_at) =
            if let Some(entry) = store.achievements.get(&def.id) {
                let target = if entry.target > 0 {
                    entry.target
                } else {
                    def.target.max(1)
                };
                let unlocked = entry.is_unlocked();
                let progress = if unlocked { 100 } else { entry.progress.min(100) };
                let current = if unlocked {
                    target
                } else {
                    entry.current.min(target)
                };
                (target, current, progress, unlocked, entry.unlocked_at.clone())
            } else {
                (def.target.max(1), 0, 0, false, None)
            };

        max_gamerscore += u32::from(score);
        if rare {
            rare_total += 1;
        }
        if unlocked {
            unlocked_count += 1;
            gamerscore += u32::from(score);
            if rare {
                rare_unlocked += 1;
            }
        }

        items.push(TrophyItem {
            id: def.id,
            hash: def.hash,
            title_en,
            title_ru,
            desc_en,
            desc_ru,
            gamerscore: score,
            rare,
            hidden,
            target,
            current,
            progress,
            unlocked,
            unlocked_at,
        });
    }

    TrophiesSnapshot {
        store_path: store_path_display,
        toast: store.toast.sanitized(),
        summary: TrophiesSummary {
            unlocked_count,
            total_count: CATALOG.len() as u32,
            gamerscore,
            max_gamerscore,
            rare_unlocked,
            rare_total,
        },
        items,
    }
}

fn require_absolute_data_dir(data_dir: &str) -> Result<PathBuf, String> {
    let trimmed = data_dir.trim();
    if trimmed.is_empty() {
        return Err("Data directory is not configured yet.".to_owned());
    }
    let path = PathBuf::from(trimmed);
    if !path.is_absolute() {
        return Err("Data directory must be an absolute path.".to_owned());
    }
    Ok(path)
}

pub fn load_trophies_from_dir(data_dir: &Path) -> Result<TrophiesSnapshot, String> {
    let file = store_path(data_dir);
    let overrides = CatalogOverrides::load_file(&catalog_override_path(data_dir));
    let store = StoreDocument::load_optional(&file)?;
    Ok(build_snapshot(
        file.to_string_lossy().into_owned(),
        &store,
        &overrides,
    ))
}

pub fn save_trophy_settings_in_dir(data_dir: &Path, toast: ToastSettings) -> Result<(), String> {
    let file = store_path(data_dir);
    let mut store = StoreDocument::load_optional(&file)?;
    store.toast = toast.sanitized();
    store.save_atomic(&file)
}

pub fn reset_trophies_in_dir(data_dir: &Path) -> Result<(), String> {
    let file = store_path(data_dir);
    let mut store = StoreDocument::load_optional(&file)?;
    store.achievements.clear();
    store.save_atomic(&file)
}

#[tauri::command]
pub fn load_trophies(data_dir: String) -> Result<TrophiesSnapshot, String> {
    let trimmed = data_dir.trim();
    if trimmed.is_empty() || !Path::new(trimmed).is_absolute() {
        let store = StoreDocument::default();
        let overrides = CatalogOverrides::default();
        return Ok(build_snapshot(String::new(), &store, &overrides));
    }
    load_trophies_from_dir(Path::new(trimmed))
}

#[tauri::command]
pub fn save_trophy_settings(data_dir: String, toast: ToastSettings) -> Result<(), String> {
    let dir = require_absolute_data_dir(&data_dir)?;
    save_trophy_settings_in_dir(&dir, toast)
}

#[tauri::command]
pub fn reset_trophies(data_dir: String) -> Result<(), String> {
    let dir = require_absolute_data_dir(&data_dir)?;
    reset_trophies_in_dir(&dir)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn trophies_catalog_parity_54_items_and_1000g() {
        assert_eq!(CATALOG.len(), 54);
        let total_g: u32 = CATALOG.iter().map(|e| u32::from(e.gamerscore)).sum();
        assert_eq!(total_g, 1000);

        let mut ids = HashSet::new();
        let mut hashes = HashSet::new();
        for (idx, entry) in CATALOG.iter().enumerate() {
            assert_eq!(entry.id, (idx + 1) as u8);
            assert!(ids.insert(entry.id));
            assert!(hashes.insert(entry.hash));
            assert!(entry.target >= 1);
            assert_eq!(entry.rare, entry.gamerscore >= 50);
            assert!(!entry.title_en.is_empty());
            assert!(!entry.title_ru.is_empty());
            assert!(!entry.desc_en.is_empty());
            assert!(!entry.desc_ru.is_empty());
        }

        // Verify exact binary hash/target spot checks across single-shot and incremental milestones.
        assert_eq!(by_id(1).unwrap().hash, 0xAF850E8D);
        assert_eq!(by_id(12).unwrap().gamerscore, 50);
        assert!(by_id(12).unwrap().hidden);
        assert!(by_id(12).unwrap().rare);
        assert_eq!(by_id(13).unwrap().hash, 0x8B8E2C87);
        assert_eq!(by_id(13).unwrap().target, 100);
        assert_eq!(by_id(13).unwrap().gamerscore, 100);
        assert_eq!(by_id(51).unwrap().target, 250_000);
        assert_eq!(by_id(52).unwrap().target, 100_000);
        assert_eq!(by_id(54).unwrap().hash, 0x25E86353);
        assert_eq!(by_id(54).unwrap().target, 10);
    }

    #[test]
    fn trophies_load_defaults_when_store_absent() {
        let dir = tempfile::tempdir().unwrap();
        let snap = load_trophies_from_dir(dir.path()).unwrap();
        assert_eq!(snap.items.len(), 54);
        assert_eq!(snap.summary.total_count, 54);
        assert_eq!(snap.summary.unlocked_count, 0);
        assert_eq!(snap.summary.gamerscore, 0);
        assert_eq!(snap.summary.max_gamerscore, 1000);
        assert_eq!(snap.summary.rare_unlocked, 0);
        assert_eq!(snap.summary.rare_total, 6);
        assert_eq!(snap.toast, ToastSettings::default());
        assert!(snap.items.iter().all(|item| !item.unlocked && item.progress == 0));

        // Empty data_dir degrades cleanly without failing.
        let empty = load_trophies(String::new()).unwrap();
        assert_eq!(empty.items.len(), 54);
        assert_eq!(empty.summary.max_gamerscore, 1000);
    }

    #[test]
    fn trophies_json_round_trip_and_catalog_overrides() {
        let dir = tempfile::tempdir().unwrap();
        let file = store_path(dir.path());
        fs::create_dir_all(file.parent().unwrap()).unwrap();

        let seed = r#"{
  "version": 1,
  "titleId": "7952987A",
  "toast": {
    "enabled": true,
    "corner": "top-right",
    "scale": 125,
    "sound": false,
    "volume": 65,
    "russian": true
  },
  "achievements": {
    "1": { "progress": 100, "current": 1, "target": 1, "unlockedAt": "2026-12-29T15:30:00Z" },
    "13": { "progress": 100, "current": 100, "target": 100, "unlockedAt": "2026-12-29T16:00:00Z" },
    "51": { "progress": 40, "current": 100000, "target": 250000, "unlockedAt": null }
  }
}"#;
        fs::write(&file, seed).unwrap();

        let catalog_json = r#"{
  "achievements": {
    "1": {
      "titleEn": "Welcome to Leonida",
      "titleRu": "Добро пожаловать в Леониду",
      "descEn": "Complete the opening mission.",
      "descRu": "Пройдите вступительную миссию."
    },
    "13": {
      "titleEn": "Vice City Legend"
    }
  }
}"#;
        fs::write(catalog_override_path(dir.path()), catalog_json).unwrap();

        let snap = load_trophies_from_dir(dir.path()).unwrap();
        assert_eq!(snap.summary.unlocked_count, 2);
        assert_eq!(snap.summary.gamerscore, 110);
        assert_eq!(snap.summary.max_gamerscore, 1000);
        assert_eq!(snap.summary.rare_unlocked, 1);
        assert_eq!(snap.toast.corner, "top-right");
        assert_eq!(snap.toast.scale, 125);
        assert!(!snap.toast.sound);
        assert_eq!(snap.toast.volume, 65);
        assert!(snap.toast.russian);

        let a1 = &snap.items[0];
        assert!(a1.unlocked);
        assert_eq!(a1.title_en, "Welcome to Leonida");
        assert_eq!(a1.title_ru, "Добро пожаловать в Леониду");
        assert_eq!(a1.unlocked_at.as_deref(), Some("2026-12-29T15:30:00Z"));

        let a13 = &snap.items[12];
        assert!(a13.unlocked);
        assert!(a13.rare);
        assert_eq!(a13.title_en, "Vice City Legend");
        assert_eq!(a13.title_ru, "Достижение #13");

        let a51 = &snap.items[50];
        assert!(!a51.unlocked);
        assert_eq!(a51.progress, 40);
        assert_eq!(a51.current, 100_000);
        assert_eq!(a51.target, 250_000);
        assert_eq!(a51.unlocked_at, None);
    }

    #[test]
    fn trophies_save_settings_clamps_and_preserves_unlocked() {
        let dir = tempfile::tempdir().unwrap();
        let file = store_path(dir.path());
        fs::create_dir_all(file.parent().unwrap()).unwrap();

        let seed = r#"{
  "version": 1,
  "titleId": "7952987A",
  "toast": {
    "enabled": true,
    "corner": "bottom-center",
    "scale": 100,
    "sound": true,
    "volume": 80,
    "russian": false
  },
  "achievements": {
    "1": { "progress": 100, "current": 1, "target": 1, "unlockedAt": "2026-12-29T15:30:00Z" },
    "14": { "progress": 50, "current": 125, "target": 250, "unlockedAt": null }
  }
}"#;
        fs::write(&file, seed).unwrap();

        save_trophy_settings_in_dir(
            dir.path(),
            ToastSettings {
                enabled: false,
                corner: "TOP_LEFT".to_owned(),
                scale: 999,
                sound: true,
                volume: 250,
                russian: true,
            },
        )
        .unwrap();

        // No temporary file left behind.
        assert!(!tmp_path_for(&file).exists());

        // Written file matches exact overlay JSON schema.
        let raw = fs::read_to_string(&file).unwrap();
        let parsed: Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(parsed["version"], 1);
        assert_eq!(parsed["titleId"], "7952987A");
        assert_eq!(parsed["toast"]["enabled"], false);
        assert_eq!(parsed["toast"]["corner"], "top-left");
        assert_eq!(parsed["toast"]["scale"], 150);
        assert_eq!(parsed["toast"]["sound"], true);
        assert_eq!(parsed["toast"]["volume"], 100);
        assert_eq!(parsed["toast"]["russian"], true);
        assert_eq!(parsed["achievements"]["1"]["progress"], 100);
        assert_eq!(
            parsed["achievements"]["1"]["unlockedAt"],
            "2026-12-29T15:30:00Z"
        );
        assert_eq!(parsed["achievements"]["14"]["current"], 125);

        // Reload snapshot confirms unlocked & incremental entries stayed intact.
        let snap = load_trophies_from_dir(dir.path()).unwrap();
        assert_eq!(snap.summary.unlocked_count, 1);
        assert_eq!(snap.summary.gamerscore, 10);
        assert_eq!(snap.items[13].current, 125);
        assert_eq!(snap.toast.scale, 150);
        assert_eq!(snap.toast.volume, 100);
        assert_eq!(snap.toast.corner, "top-left");
    }

    #[test]
    fn trophies_reset_clears_achievements_and_preserves_toast() {
        let dir = tempfile::tempdir().unwrap();
        let file = store_path(dir.path());
        fs::create_dir_all(file.parent().unwrap()).unwrap();

        let seed = r#"{
  "version": 1,
  "titleId": "7952987A",
  "toast": {
    "enabled": true,
    "corner": "bottom-left",
    "scale": 115,
    "sound": false,
    "volume": 35,
    "russian": true
  },
  "achievements": {
    "1": { "progress": 100, "current": 1, "target": 1, "unlockedAt": "2026-12-29T15:30:00Z" },
    "12": { "progress": 100, "current": 1, "target": 1, "unlockedAt": "2026-12-29T16:10:00Z" }
  }
}"#;
        fs::write(&file, seed).unwrap();

        reset_trophies_in_dir(dir.path()).unwrap();

        let snap = load_trophies_from_dir(dir.path()).unwrap();
        assert_eq!(snap.summary.unlocked_count, 0);
        assert_eq!(snap.summary.gamerscore, 0);
        assert_eq!(snap.summary.rare_unlocked, 0);
        assert_eq!(snap.toast.corner, "bottom-left");
        assert_eq!(snap.toast.scale, 115);
        assert!(!snap.toast.sound);
        assert_eq!(snap.toast.volume, 35);
        assert!(snap.toast.russian);
    }
}
