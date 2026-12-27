//! Server configuration (`server.json`), FiveM/alt:V-style resource manifests
//! (`resources/<name>/resource.json`), and instant 1-click scaffolding.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail, ensure};
use moonshine_rp_proto::{
    DEFAULT_GAME_PORT, DEFAULT_HTTP_PORT, RETAIL_BUILD_HASH, ResourceFileKind, ResourceFileRef,
    ResourceSummary, WorldClock, WorldSync, sha256_hex, validate_rel_path, validate_resource_name,
};
use serde::{Deserialize, Serialize};
use walkdir::WalkDir;

/// Persistent server configuration stored at `<server_dir>/server.json`.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ServerConfig {
    pub name: String,
    pub description: String,
    pub gamemode: String,
    pub bind_addr: String,
    pub port: u16,
    pub http_port: u16,
    pub max_players: u16,
    pub tick_hz: u16,
    #[serde(default)]
    pub password_token: Option<String>,
    #[serde(default)]
    pub admin_nicks: Vec<String>,
    pub world: WorldSync,
    #[serde(default)]
    pub enabled_resources: Vec<String>,
}

impl ServerConfig {
    pub fn starter(
        name: String,
        description: String,
        gamemode: String,
        port: u16,
        http_port: u16,
        max_players: u16,
    ) -> Self {
        Self {
            name: name.clone(),
            description,
            gamemode,
            bind_addr: "0.0.0.0".to_owned(),
            port,
            http_port,
            max_players: max_players.clamp(1, 256),
            tick_hz: 20,
            password_token: None,
            admin_nicks: vec!["Admin".to_owned()],
            world: WorldSync {
                clock: Some(WorldClock::default()),
                weather_idx: None,
                freeze_weather: false,
                crowd_scale: Some(1.0),
                traffic_scale: Some(1.0),
                motd: Some(format!("Welcome to {name} — MOONSHINE RP")),
            },
            enabled_resources: vec!["base-rp".to_owned()],
        }
    }

    pub fn load(path: &Path) -> Result<Self> {
        let raw = fs::read_to_string(path)
            .with_context(|| format!("failed to read server config {}", path.display()))?;
        let mut cfg: Self = serde_json::from_str(&raw)
            .with_context(|| format!("failed to parse server config {}", path.display()))?;
        cfg.tick_hz = cfg.tick_hz.clamp(5, 60);
        cfg.max_players = cfg.max_players.clamp(1, 256);
        Ok(cfg)
    }

    pub fn save(&self, path: &Path) -> Result<()> {
        let json = serde_json::to_string_pretty(self)?;
        fs::write(path, json)
            .with_context(|| format!("failed to write server config {}", path.display()))
    }
}

/// Declarative RP chat command defined inside `resource.json`.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CommandRule {
    /// Command trigger without leading slash (e.g. `"me"`, `"do"`, `"ooc"`).
    pub name: String,
    pub description: String,
    /// Output channel (`"rp"`, `"ooc"`, `"system"`, `"radio"`).
    pub channel: String,
    /// Template supporting `{player}`, `{id}`, `{args}`, `{seat}`, `{x}`, `{y}`, `{z}`.
    pub format: String,
    /// Proximity radius in meters (`None` = server-wide broadcast).
    #[serde(default)]
    pub range_meters: Option<f32>,
    #[serde(default)]
    pub admin_only: bool,
}

/// Custom mod event routing rule (`TriggerServerEvent` -> `TriggerClientEvent` style).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct EventRoute {
    pub name: String,
    /// `"broadcast"`, `"proximity"`, or `"echo"`.
    pub delivery: String,
    #[serde(default)]
    pub range_meters: Option<f32>,
}

/// Named RP zone triggering automatic client HUD notifications on entry.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ZoneDef {
    pub id: String,
    pub name: String,
    pub center: [f32; 3],
    pub radius: f32,
    pub enter_notice: String,
}

/// Resource manifest stored at `resources/<name>/resource.json`.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ResourceManifest {
    pub name: String,
    pub version: String,
    pub author: String,
    pub description: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub commands: Vec<CommandRule>,
    #[serde(default)]
    pub events: Vec<EventRoute>,
    #[serde(default)]
    pub zones: Vec<ZoneDef>,
}

fn default_true() -> bool {
    true
}

/// Loaded resource with resolved on-disk client files and SHA-256 digests.
#[derive(Clone, Debug)]
pub struct LoadedResource {
    pub manifest: ResourceManifest,
    pub summary: ResourceSummary,
    /// Map of `rel_path` -> absolute canonical file path on disk.
    pub file_paths: BTreeMap<String, PathBuf>,
}

/// All loaded resources for a running RP server.
#[derive(Clone, Debug, Default)]
pub struct ResourceRegistry {
    pub resources: Vec<LoadedResource>,
    pub commands: BTreeMap<String, CommandRule>,
    pub events: BTreeMap<String, EventRoute>,
    pub zones: Vec<ZoneDef>,
}

impl ResourceRegistry {
    pub fn summaries(&self) -> Vec<ResourceSummary> {
        self.resources.iter().map(|r| r.summary.clone()).collect()
    }

    pub fn resolve_client_file(&self, resource: &str, rel_path: &str) -> Option<&PathBuf> {
        if !validate_resource_name(resource) || !validate_rel_path(rel_path) {
            return None;
        }
        self.resources
            .iter()
            .find(|r| r.manifest.name == resource)
            .and_then(|r| r.file_paths.get(rel_path))
    }
}

/// Loads all enabled resources from `<server_dir>/resources/`.
pub fn load_resources(server_dir: &Path, enabled_filter: &[String]) -> Result<ResourceRegistry> {
    let resources_dir = server_dir.join("resources");
    let mut registry = ResourceRegistry::default();
    if !resources_dir.is_dir() {
        return Ok(registry);
    }

    let mut dirs: Vec<PathBuf> = Vec::new();
    for entry in fs::read_dir(&resources_dir)
        .with_context(|| format!("failed to list {}", resources_dir.display()))?
    {
        let entry = entry?;
        if entry.path().is_dir() {
            dirs.push(entry.path());
        }
    }
    dirs.sort();

    for dir in dirs {
        let manifest_path = dir.join("resource.json");
        if !manifest_path.is_file() {
            continue;
        }
        let raw = fs::read_to_string(&manifest_path)
            .with_context(|| format!("failed to read {}", manifest_path.display()))?;
        let manifest: ResourceManifest = serde_json::from_str(&raw)
            .with_context(|| format!("invalid JSON in {}", manifest_path.display()))?;
        if !validate_resource_name(&manifest.name) {
            tracing::warn!(name = %manifest.name, "rp-server: skipping resource with invalid name");
            continue;
        }
        if !manifest.enabled {
            continue;
        }
        if !enabled_filter.is_empty() && !enabled_filter.iter().any(|n| n == &manifest.name) {
            continue;
        }

        let client_root = dir.join("client");
        let mut client_files = Vec::new();
        let mut file_paths = BTreeMap::new();
        if client_root.is_dir() {
            let mut found: Vec<PathBuf> = WalkDir::new(&client_root)
                .into_iter()
                .filter_map(Result::ok)
                .filter(|e| e.file_type().is_file())
                .map(|e| e.into_path())
                .collect();
            found.sort();

            for path in found {
                let rel = path
                    .strip_prefix(&client_root)
                    .unwrap_or(&path)
                    .to_string_lossy()
                    .replace('\\', "/");
                if !validate_rel_path(&rel) {
                    tracing::warn!(resource = %manifest.name, rel = %rel, "rp-server: skipping unsafe client path");
                    continue;
                }
                let bytes = fs::read(&path)
                    .with_context(|| format!("failed to hash client file {}", path.display()))?;
                let sha256 = sha256_hex(&bytes);
                let size = bytes.len() as u64;
                client_files.push(ResourceFileRef {
                    resource: manifest.name.clone(),
                    rel_path: rel.clone(),
                    sha256,
                    size,
                    kind: ResourceFileKind::from_path(&rel),
                });
                file_paths.insert(rel, path);
            }
        }

        let cmd_names: Vec<String> = manifest
            .commands
            .iter()
            .map(|c| format!("/{}", c.name))
            .collect();
        for cmd in &manifest.commands {
            registry
                .commands
                .insert(cmd.name.to_ascii_lowercase(), cmd.clone());
        }
        for ev in &manifest.events {
            registry.events.insert(ev.name.clone(), ev.clone());
        }
        registry.zones.extend(manifest.zones.clone());

        let summary = ResourceSummary {
            name: manifest.name.clone(),
            version: manifest.version.clone(),
            author: manifest.author.clone(),
            description: manifest.description.clone(),
            client_files,
            commands: cmd_names,
        };
        registry.resources.push(LoadedResource {
            manifest,
            summary,
            file_paths,
        });
    }

    Ok(registry)
}

/// Scaffolds a complete, ready-to-launch RP server directory in milliseconds.
pub fn init_server_dir(
    dir: &Path,
    name: String,
    description: String,
    gamemode: String,
    port: u16,
    http_port: u16,
    max_players: u16,
    force: bool,
) -> Result<PathBuf> {
    let config_path = dir.join("server.json");
    if config_path.exists() && !force {
        bail!(
            "server.json already exists in {} (pass --force to overwrite)",
            dir.display()
        );
    }
    fs::create_dir_all(dir.join("resources").join("base-rp").join("client"))
        .with_context(|| format!("failed to create server directory {}", dir.display()))?;

    let cfg = ServerConfig::starter(name, description, gamemode, port, http_port, max_players);
    cfg.save(&config_path)?;

    let base_rp = ResourceManifest {
        name: "base-rp".to_owned(),
        version: "0.1.0".to_owned(),
        author: "MOONSHINE".to_owned(),
        description: "Core RP commands (/me, /do, /ooc, /try), custom mod events, and sample zones."
            .to_owned(),
        enabled: true,
        commands: vec![
            CommandRule {
                name: "me".to_owned(),
                description: "Roleplay third-person action nearby".to_owned(),
                channel: "rp".to_owned(),
                format: "* {player} {args}".to_owned(),
                range_meters: Some(35.0),
                admin_only: false,
            },
            CommandRule {
                name: "do".to_owned(),
                description: "Describe the environment or scene nearby".to_owned(),
                channel: "rp".to_owned(),
                format: "** {args} (({player}))".to_owned(),
                range_meters: Some(35.0),
                admin_only: false,
            },
            CommandRule {
                name: "ooc".to_owned(),
                description: "Out-of-character global chat".to_owned(),
                channel: "ooc".to_owned(),
                format: "[OOC] {player}: {args}".to_owned(),
                range_meters: None,
                admin_only: false,
            },
            CommandRule {
                name: "radio".to_owned(),
                description: "Department/crew radio broadcast".to_owned(),
                channel: "radio".to_owned(),
                format: "[RADIO] {player}: {args}".to_owned(),
                range_meters: None,
                admin_only: false,
            },
        ],
        events: vec![
            EventRoute {
                name: "rp:emote".to_owned(),
                delivery: "proximity".to_owned(),
                range_meters: Some(40.0),
            },
            EventRoute {
                name: "rp:dispatch".to_owned(),
                delivery: "broadcast".to_owned(),
                range_meters: None,
            },
            EventRoute {
                name: "rp:vehicle_sync".to_owned(),
                delivery: "proximity".to_owned(),
                range_meters: Some(150.0),
            },
        ],
        zones: vec![ZoneDef {
            id: "vice-downtown".to_owned(),
            name: "Vice City Central".to_owned(),
            center: [0.0, 0.0, 0.0],
            radius: 250.0,
            enter_notice: "Entered Vice City Central RP zone".to_owned(),
        }],
    };
    let manifest_path = dir.join("resources").join("base-rp").join("resource.json");
    fs::write(&manifest_path, serde_json::to_string_pretty(&base_rp)?)?;

    let client_readme = concat!(
        "MOONSHINE RP Client Mods Folder (resources/base-rp/client/)\n",
        "============================================================\n\n",
        "Drop any client mods for this resource here:\n",
        "  - Native plugins (.dll / .asi) — auto-staged into the player's isolated server mods dir\n",
        "  - VISE Luau scripts (.luau / .lua)\n",
        "  - Configs & data (.json / .ini / .cfg)\n\n",
        "Every file in client/ is automatically SHA-256 hashed and served over HTTP\n",
        "when players connect through MOONSHINE Launcher -> RP Servers.\n",
        "Run `reload` in the server console after adding or editing mods.\n"
    );
    fs::write(
        dir.join("resources")
            .join("base-rp")
            .join("client")
            .join("README-CLIENT-MODS.txt"),
        client_readme,
    )?;

    let bridge_sample = serde_json::json!({
        "resource": "base-rp",
        "ipc_endpoint": "127.0.0.1:27777",
        "target_build": RETAIL_BUILD_HASH,
        "events": ["rp:emote", "rp:dispatch", "rp:vehicle_sync"],
        "notes": "Client .dll/.asi/VISE-Luau mods can read live snapshots and emit TriggerServerEvent JSON packets via local UDP 127.0.0.1:27777."
    });
    fs::write(
        dir.join("resources")
            .join("base-rp")
            .join("client")
            .join("rp_bridge_config.json"),
        serde_json::to_string_pretty(&bridge_sample)?,
    )?;

    let server_readme = format!(
        concat!(
            "MOONSHINE RP Server — Quick Start\n",
            "=================================\n\n",
            "1. Start server:\n",
            "   moonshine-server.exe run server.json\n",
            "   (Or click Start in MOONSHINE Launcher -> RP Servers -> Server Studio)\n\n",
            "2. Connect locally or with friends:\n",
            "   - Game UDP port : {port}\n",
            "   - Mod Sync HTTP : {http_port}\n",
            "   - For friends without port forwarding, use Radmin VPN / Tailscale / ZeroTier\n",
            "     and give them <your-vpn-ip>:{port}.\n\n",
            "3. Add custom mods/resources (FiveM / alt:V style):\n",
            "   moonshine-server.exe create-resource . my-police-mod --author YourName\n",
            "   Edit resources/my-police-mod/resource.json and put client .dll/.asi/.luau files\n",
            "   in resources/my-police-mod/client/, then add \"my-police-mod\" to\n",
            "   server.json -> enabled_resources and type `reload` in the console.\n"
        ),
        port = cfg.port,
        http_port = cfg.http_port
    );
    fs::write(dir.join("README-SERVER.txt"), server_readme)?;

    Ok(config_path)
}

/// Scaffolds a new mod resource inside `<server_dir>/resources/<name>/` and enables it in `server.json`.
pub fn create_resource_dir(server_dir: &Path, name: &str, author: &str) -> Result<PathBuf> {
    ensure!(
        validate_resource_name(name),
        "resource name '{name}' must be 1..=48 characters of [a-zA-Z0-9_-]"
    );
    let res_dir = server_dir.join("resources").join(name);
    ensure!(
        !res_dir.exists(),
        "resource '{}' already exists at {}",
        name,
        res_dir.display()
    );
    fs::create_dir_all(res_dir.join("client"))?;

    let manifest = ResourceManifest {
        name: name.to_owned(),
        version: "0.1.0".to_owned(),
        author: author.to_owned(),
        description: format!("Custom MOONSHINE RP resource '{name}'"),
        enabled: true,
        commands: vec![CommandRule {
            name: name.replace('-', "_"),
            description: format!("Sample command from resource '{name}'"),
            channel: "rp".to_owned(),
            format: format!("[{name}] {{player}}: {{args}}"),
            range_meters: None,
            admin_only: false,
        }],
        events: vec![EventRoute {
            name: format!("{name}:action"),
            delivery: "broadcast".to_owned(),
            range_meters: None,
        }],
        zones: Vec::new(),
    };
    let manifest_path = res_dir.join("resource.json");
    fs::write(&manifest_path, serde_json::to_string_pretty(&manifest)?)?;
    fs::write(
        res_dir.join("client").join("mod.json"),
        serde_json::to_string_pretty(&serde_json::json!({
            "resource": name,
            "version": "0.1.0",
            "entry": "Place .dll, .asi, or .luau files in this folder."
        }))?,
    )?;

    let cfg_path = server_dir.join("server.json");
    if cfg_path.is_file() {
        let mut cfg = ServerConfig::load(&cfg_path)?;
        if !cfg.enabled_resources.iter().any(|r| r == name) {
            cfg.enabled_resources.push(name.to_owned());
            cfg.save(&cfg_path)?;
        }
    }

    Ok(res_dir)
}

pub fn default_ports() -> (u16, u16) {
    (DEFAULT_GAME_PORT, DEFAULT_HTTP_PORT)
}
