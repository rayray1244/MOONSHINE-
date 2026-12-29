//! Static catalog of all 54 GTA VI Xbox achievements extracted from
//! `game_scarlett_master.exe` (`0x5960AC0..0x59612BA`), plus optional
//! user/mod localization overrides from `<data_dir>/7952987A/achievements_catalog.json`.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use super::store::json::{self, JsonValue};

/// Xbox Live Title ID for GTA VI (`game_scarlett_master.exe`).
pub const TITLE_ID: &str = "7952987A";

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
/// Binary hashes and `target` (`max_val`) match `game_scarlett_master.exe`
/// `0x5960AC0..0x59612BA`. Gamerscore sums to exactly `1000 G`, and `rare`
/// is set iff `gamerscore >= 50`.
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

/// Lookup a static achievement definition by 1-based binary ID (`1..=54`).
pub fn by_id(id: u8) -> Option<&'static AchievementDef> {
    if (1..=54).contains(&id) {
        Some(&CATALOG[usize::from(id - 1)])
    } else {
        None
    }
}

/// Lookup a static achievement definition by exact JOAAT hash from the binary.
pub fn by_hash(hash: u32) -> Option<&'static AchievementDef> {
    CATALOG.iter().find(|entry| entry.hash == hash)
}

/// Total Gamerscore across all 54 achievements (`1000`).
pub fn total_gamerscore() -> u32 {
    CATALOG.iter().map(|entry| u32::from(entry.gamerscore)).sum()
}

/// Optional user/mod text & metadata overrides for a single achievement ID.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AchievementOverride {
    pub title_en: Option<String>,
    pub title_ru: Option<String>,
    pub desc_en: Option<String>,
    pub desc_ru: Option<String>,
    pub gamerscore: Option<u16>,
    pub rare: Option<bool>,
    pub hidden: Option<bool>,
}

/// Resolved achievement metadata after merging any external override file on top of [`CATALOG`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedAchievement {
    pub id: u8,
    pub hash: u32,
    pub target: u32,
    pub gamerscore: u16,
    pub rare: bool,
    pub hidden: bool,
    pub title_en: String,
    pub title_ru: String,
    pub desc_en: String,
    pub desc_ru: String,
}

impl From<&AchievementDef> for ResolvedAchievement {
    fn from(def: &AchievementDef) -> Self {
        Self {
            id: def.id,
            hash: def.hash,
            target: def.target,
            gamerscore: def.gamerscore,
            rare: def.rare,
            hidden: def.hidden,
            title_en: def.title_en.to_owned(),
            title_ru: def.title_ru.to_owned(),
            desc_en: def.desc_en.to_owned(),
            desc_ru: def.desc_ru.to_owned(),
        }
    }
}

/// Collection of per-ID overrides loaded from `<data_dir>/7952987A/achievements_catalog.json`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CatalogOverrides {
    entries: BTreeMap<u8, AchievementOverride>,
}

impl CatalogOverrides {
    /// Load overrides from an optional JSON file. Returns empty overrides if the
    /// file is absent or malformed.
    pub fn load_file(path: &Path) -> Self {
        let Ok(raw) = fs::read_to_string(path) else {
            return Self::default();
        };
        Self::parse_json(&raw).unwrap_or_default()
    }

    /// Parse override JSON supporting either:
    /// - `{ "1": { "titleEn": "...", "titleRu": "...", "descEn": "...", "descRu": "..." } }`
    /// - `{ "achievements": { "1": { ... } } }`
    /// - `[ { "id": 1, "titleEn": "...", ... } ]`
    pub fn parse_json(raw: &str) -> Option<Self> {
        let value = json::parse(raw).ok()?;
        let mut entries = BTreeMap::new();
        match value {
            JsonValue::Object(mut root) => {
                if let Some(JsonValue::Object(inner)) = root.remove("achievements") {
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
            JsonValue::Array(list) => {
                for item in list {
                    let Some(map) = item.as_object() else { continue };
                    let Some(id_val) = map.get("id").and_then(JsonValue::as_u64) else { continue };
                    let Ok(id) = u8::try_from(id_val) else { continue };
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

    /// Resolve an achievement by ID with any loaded override applied.
    pub fn resolve(&self, id: u8) -> Option<ResolvedAchievement> {
        let base = by_id(id)?;
        let mut resolved = ResolvedAchievement::from(base);
        if let Some(ov) = self.entries.get(&id) {
            if let Some(ref s) = ov.title_en {
                if !s.trim().is_empty() {
                    resolved.title_en = s.clone();
                }
            }
            if let Some(ref s) = ov.title_ru {
                if !s.trim().is_empty() {
                    resolved.title_ru = s.clone();
                }
            }
            if let Some(ref s) = ov.desc_en {
                if !s.trim().is_empty() {
                    resolved.desc_en = s.clone();
                }
            }
            if let Some(ref s) = ov.desc_ru {
                if !s.trim().is_empty() {
                    resolved.desc_ru = s.clone();
                }
            }
            if let Some(g) = ov.gamerscore {
                resolved.gamerscore = g;
                resolved.rare = ov.rare.unwrap_or(g >= 50);
            } else if let Some(rare) = ov.rare {
                resolved.rare = rare;
            }
            if let Some(hidden) = ov.hidden {
                resolved.hidden = hidden;
            }
        }
        Some(resolved)
    }

    /// Number of overridden entries.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

fn parse_override_object(value: &JsonValue) -> Option<AchievementOverride> {
    let obj = value.as_object()?;
    let str_field = |camel: &str, snake: &str| {
        obj.get(camel)
            .or_else(|| obj.get(snake))
            .and_then(JsonValue::as_str)
            .map(ToOwned::to_owned)
    };
    Some(AchievementOverride {
        title_en: str_field("titleEn", "title_en"),
        title_ru: str_field("titleRu", "title_ru"),
        desc_en: str_field("descEn", "desc_en"),
        desc_ru: str_field("descRu", "desc_ru"),
        gamerscore: obj
            .get("gamerscore")
            .and_then(JsonValue::as_u64)
            .and_then(|v| u16::try_from(v).ok()),
        rare: obj.get("rare").and_then(JsonValue::as_bool),
        hidden: obj.get("hidden").and_then(JsonValue::as_bool),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn catalog_invariants_exact_54_ids_hashes_and_1000g() {
        assert_eq!(CATALOG.len(), 54);
        assert_eq!(total_gamerscore(), 1000);

        let mut seen_ids = HashSet::new();
        let mut seen_hashes = HashSet::new();
        for (idx, entry) in CATALOG.iter().enumerate() {
            let expected_id = (idx + 1) as u8;
            assert_eq!(entry.id, expected_id, "non-contiguous ID at index {idx}");
            assert!(seen_ids.insert(entry.id), "duplicate ID {}", entry.id);
            assert!(seen_hashes.insert(entry.hash), "duplicate hash {:#010X}", entry.hash);
            assert!(entry.target >= 1, "target must be >= 1 for ID {}", entry.id);
            assert_eq!(
                entry.rare,
                entry.gamerscore >= 50,
                "rare flag mismatch for ID {} ({}G)",
                entry.id,
                entry.gamerscore
            );
            assert!(!entry.title_en.is_empty());
            assert!(!entry.title_ru.is_empty());
            assert!(!entry.desc_en.is_empty());
            assert!(!entry.desc_ru.is_empty());
            assert_eq!(by_id(entry.id), Some(entry));
            assert_eq!(by_hash(entry.hash), Some(entry));
        }

        assert_eq!(by_id(0), None);
        assert_eq!(by_id(55), None);
    }

    #[test]
    fn catalog_exact_binary_hashes_and_targets() {
        let single_shot: &[(u8, u32)] = &[
            (1, 0xAF850E8D), (2, 0xBD49AA16), (3, 0x21257204), (4, 0x13A0D6FB),
            (5, 0x45CB3B4F), (6, 0x36399C2C), (7, 0xD88DE0DA), (8, 0xCADB4575),
            (9, 0xFD1BA9F1), (10, 0x3C690B8E), (11, 0x2241D73C), (12, 0xCABD2838),
            (19, 0x44AE9EE1), (20, 0x71DF7942), (21, 0xD6A01A0D), (22, 0x0918FEFE),
            (23, 0xEA51C170), (25, 0x9C9825FE), (26, 0x8DFF08CC), (28, 0xCBE6D2AE),
            (32, 0xDCAA0171), (33, 0x4BE1DFE3), (35, 0xB56D32F8), (36, 0xA3730F04),
            (37, 0x12EA6DF1), (38, 0x008AC932), (40, 0xCA205C52), (43, 0xB8672363),
            (44, 0xD5005C95), (45, 0xE2C2F81A), (46, 0xD51B5CC7), (48, 0xF13A1508),
            (49, 0x01F9B687), (50, 0x37BCA20C),
        ];
        for &(id, hash) in single_shot {
            let def = by_id(id).expect("missing single-shot id");
            assert_eq!(def.hash, hash, "hash mismatch for ID {id}");
            assert_eq!(def.target, 1, "target mismatch for single-shot ID {id}");
        }

        let incremental: &[(u8, u32, u32)] = &[
            (13, 0x8B8E2C87, 100), (14, 0xBF719465, 250), (15, 0x2778E472, 9),
            (16, 0x15884091, 42), (17, 0x62EBDB5B, 14), (18, 0xF92507CB, 20),
            (24, 0x69DC408B, 8), (27, 0x8450C383, 18), (29, 0x6A1D0F1C, 3),
            (30, 0xAD7995D4, 100), (31, 0xDDA87631, 50), (34, 0x39C83BB0, 100),
            (39, 0x5C818122, 5), (41, 0x713A950B, 52), (42, 0xAA5D8750, 9),
            (47, 0xE37DF98C, 500), (51, 0xBF0895B1, 250_000), (52, 0x04A5A0CE, 100_000),
            (53, 0x72CDFD39, 8), (54, 0x25E86353, 10),
        ];
        for &(id, hash, target) in incremental {
            let def = by_id(id).expect("missing incremental id");
            assert_eq!(def.hash, hash, "hash mismatch for ID {id}");
            assert_eq!(def.target, target, "target mismatch for incremental ID {id}");
        }

        assert_eq!(single_shot.len() + incremental.len(), 54);
    }

    #[test]
    fn catalog_override_merges_custom_titles() {
        let json = r#"{
            "1": {
                "titleEn": "Welcome to Leonida",
                "titleRu": "Добро пожаловать в Леониду",
                "descEn": "Begin the journey.",
                "descRu": "Начните путь."
            },
            "13": {
                "titleEn": "Vice Legend",
                "gamerscore": 100
            }
        }"#;
        let overrides = CatalogOverrides::parse_json(json).expect("valid override json");
        assert_eq!(overrides.len(), 2);

        let r1 = overrides.resolve(1).unwrap();
        assert_eq!(r1.title_en, "Welcome to Leonida");
        assert_eq!(r1.title_ru, "Добро пожаловать в Леониду");
        assert_eq!(r1.gamerscore, 10);
        assert!(!r1.rare);

        let r13 = overrides.resolve(13).unwrap();
        assert_eq!(r13.title_en, "Vice Legend");
        assert_eq!(r13.title_ru, "Достижение #13");
        assert!(r13.rare);
    }
}
