//! MOONSHINE RP backend for the Launcher:
//! - Persistent RP server list & local server definitions in `<base>/rp-servers.json`
//!   (kept strictly separate from `launcher-config.json`).
//! - Fast 1-click RP server + mod resource scaffolding (`server.json`, `resources/<name>/`).
//! - Live child-process runner for `moonshine-server.exe` with console log ring buffer
//!   and interactive stdin admin command forwarding.
//! - Live UDP `MSRP` server ping/query.
//! - HTTP client mod/resource downloader with strict SHA-256 verification.

use std::collections::VecDeque;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::{ToSocketAddrs, UdpSocket};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

const MSRP_MAGIC: &[u8; 4] = b"MSRP";
const MAX_CONSOLE_LINES: usize = 200;
const DEFAULT_GAME_PORT: u16 = 7777;
const DEFAULT_HTTP_PORT: u16 = 7778;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedServer {
    pub id: String,
    pub name: String,
    pub address: String,
    #[serde(default = "default_http_port")]
    pub http_port: u16,
    #[serde(default)]
    pub token: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalServerEntry {
    pub id: String,
    pub name: String,
    pub dir: PathBuf,
    pub port: u16,
    pub http_port: u16,
    pub max_players: u16,
    pub gamemode: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RpStore {
    #[serde(default = "default_nick")]
    pub nickname: String,
    #[serde(default)]
    pub last_address: String,
    #[serde(default)]
    pub last_token: String,
    #[serde(default)]
    pub favorites: Vec<SavedServer>,
    #[serde(default)]
    pub local_servers: Vec<LocalServerEntry>,
}

impl Default for RpStore {
    fn default() -> Self {
        Self {
            nickname: default_nick(),
            last_address: format!("127.0.0.1:{DEFAULT_GAME_PORT}"),
            last_token: String::new(),
            favorites: Vec::new(),
            local_servers: Vec::new(),
        }
    }
}

fn default_nick() -> String {
    "ViceRunner".to_owned()
}

fn default_http_port() -> u16 {
    DEFAULT_HTTP_PORT
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalServerStatus {
    pub running: bool,
    pub server_id: Option<String>,
    pub server_name: Option<String>,
    pub pid: Option<u32>,
    pub logs: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RemoteResourceFile {
    pub resource: String,
    pub rel_path: String,
    pub sha256: String,
    pub size: u64,
    pub kind: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RemoteResourceSummary {
    pub name: String,
    pub version: String,
    pub author: String,
    pub description: String,
    #[serde(default)]
    pub client_files: Vec<RemoteResourceFile>,
    #[serde(default)]
    pub commands: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RemoteServerManifest {
    pub server_name: String,
    pub description: String,
    pub gamemode: String,
    pub proto_version: u16,
    pub build_hash: String,
    pub max_players: u16,
    pub online_players: u16,
    pub http_port: u16,
    #[serde(default)]
    pub password_required: bool,
    #[serde(default)]
    pub resources: Vec<RemoteResourceSummary>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PingResult {
    pub online: bool,
    pub ping_ms: Option<u64>,
    pub manifest: Option<RemoteServerManifest>,
    pub error: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncResult {
    pub server_name: String,
    pub mods_dir: PathBuf,
    pub files_checked: usize,
    pub files_downloaded: usize,
    pub native_mods_count: usize,
}

struct RunningServer {
    server_id: String,
    server_name: String,
    child: Child,
    stdin: Option<ChildStdin>,
}

/// Manages the single active local `moonshine-server.exe` child process and its live console output.
#[derive(Clone, Default)]
pub struct HostManager {
    inner: Arc<Mutex<HostInner>>,
}

#[derive(Default)]
struct HostInner {
    running: Option<RunningServer>,
    logs: VecDeque<String>,
}

impl HostManager {
    pub fn status(&self) -> LocalServerStatus {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(running) = inner.running.as_mut()
            && let Ok(Some(exit)) = running.child.try_wait()
        {
            let name = running.server_name.clone();
            inner.running = None;
            push_log(&mut inner.logs, format!("[LAUNCHER] Server '{name}' exited ({exit})"));
        }
        let (running, server_id, server_name, pid) = match &inner.running {
            Some(r) => (
                true,
                Some(r.server_id.clone()),
                Some(r.server_name.clone()),
                Some(r.child.id()),
            ),
            None => (false, None, None, None),
        };
        LocalServerStatus {
            running,
            server_id,
            server_name,
            pid,
            logs: inner.logs.iter().cloned().collect(),
        }
    }

    pub fn start(&self, server_bin: &Path, entry: &LocalServerEntry) -> Result<LocalServerStatus> {
        let config_path = entry.dir.join("server.json");
        ensure!(
            config_path.is_file(),
            "Server config not found at {}",
            config_path.display()
        );
        ensure!(
            server_bin.is_file(),
            "moonshine-server.exe not found at {}. Build or extract the full MOONSHINE package.",
            server_bin.display()
        );

        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(running) = inner.running.as_mut() {
            if running.child.try_wait().ok().flatten().is_none() {
                bail!(
                    "Local RP server '{}' is already running. Stop it before starting another.",
                    running.server_name
                );
            }
            inner.running = None;
        }
        inner.logs.clear();
        push_log(
            &mut inner.logs,
            format!(
                "[LAUNCHER] Starting '{}' (UDP :{}, Mod HTTP :{})...",
                entry.name, entry.port, entry.http_port
            ),
        );

        let mut cmd = Command::new(server_bin);
        cmd.arg("run")
            .arg(&config_path)
            .current_dir(&entry.dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to launch {}", server_bin.display()))?;
        let stdin = child.stdin.take();
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        let pid = child.id();

        inner.running = Some(RunningServer {
            server_id: entry.id.clone(),
            server_name: entry.name.clone(),
            child,
            stdin,
        });
        let logs_ref = Arc::clone(&self.inner);
        if let Some(out) = stdout {
            let logs = Arc::clone(&logs_ref);
            let _ = std::thread::Builder::new()
                .name("rp-server-stdout".into())
                .spawn(move || {
                    for line in BufReader::new(out).lines().map_while(Result::ok) {
                        let mut guard = logs.lock().unwrap_or_else(|e| e.into_inner());
                        push_log(&mut guard.logs, line);
                    }
                });
        }
        if let Some(err) = stderr {
            let logs = Arc::clone(&logs_ref);
            let _ = std::thread::Builder::new()
                .name("rp-server-stderr".into())
                .spawn(move || {
                    for line in BufReader::new(err).lines().map_while(Result::ok) {
                        let mut guard = logs.lock().unwrap_or_else(|e| e.into_inner());
                        push_log(&mut guard.logs, format!("[ERR] {line}"));
                    }
                });
        }

        let status = LocalServerStatus {
            running: true,
            server_id: Some(entry.id.clone()),
            server_name: Some(entry.name.clone()),
            pid: Some(pid),
            logs: inner.logs.iter().cloned().collect(),
        };
        Ok(status)
    }

    pub fn send_command(&self, command: &str) -> Result<()> {
        let trimmed = command.trim();
        ensure!(!trimmed.is_empty(), "Command cannot be empty");
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(running) = inner.running.as_mut() else {
            bail!("No local RP server is currently running");
        };
        let Some(stdin) = running.stdin.as_mut() else {
            bail!("Server console input is unavailable");
        };
        writeln!(stdin, "{trimmed}").context("failed to send command to server console")?;
        stdin.flush()?;
        push_log(&mut inner.logs, format!("> {trimmed}"));
        Ok(())
    }

    pub fn stop(&self) -> LocalServerStatus {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(mut running) = inner.running.take() {
            if let Some(mut stdin) = running.stdin.take() {
                let _ = writeln!(stdin, "stop");
                let _ = stdin.flush();
            }
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                if running.child.try_wait().ok().flatten().is_some() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            if running.child.try_wait().ok().flatten().is_none() {
                let _ = running.child.kill();
                let _ = running.child.wait();
            }
            push_log(
                &mut inner.logs,
                format!("[LAUNCHER] Stopped server '{}'", running.server_name),
            );
        }
        LocalServerStatus {
            running: false,
            server_id: None,
            server_name: None,
            pid: None,
            logs: inner.logs.iter().cloned().collect(),
        }
    }
}

fn push_log(logs: &mut VecDeque<String>, line: String) {
    while logs.len() >= MAX_CONSOLE_LINES {
        logs.pop_front();
    }
    logs.push_back(line);
}

pub fn store_path(base: &Path) -> PathBuf {
    base.join("rp-servers.json")
}

pub fn load_store(base: &Path) -> RpStore {
    let path = store_path(base);
    let Ok(raw) = fs::read_to_string(&path) else {
        return RpStore::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

pub fn save_store(base: &Path, store: &RpStore) -> Result<()> {
    let path = store_path(base);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let json = serde_json::to_string_pretty(store)?;
    crate::settings::atomic_write(&path, json.as_bytes())
}

/// Locates `moonshine-server.exe` next to `larp_exe` or next to the launcher binary.
pub fn locate_server_binary(larp_exe: &Path) -> Option<PathBuf> {
    let mut candidates = Vec::new();
    if let Some(parent) = larp_exe.parent() {
        candidates.push(parent.join("moonshine-server.exe"));
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(parent) = exe.parent()
    {
        candidates.push(parent.join("moonshine-server.exe"));
    }
    candidates.into_iter().find(|p| p.is_file())
}

/// Fast 1-click RP server scaffold directly inside `<base>/rp-servers/<slug>/`.
pub fn create_local_server(
    base: &Path,
    name: String,
    gamemode: String,
    port: u16,
    http_port: u16,
    max_players: u16,
) -> Result<(LocalServerEntry, RpStore)> {
    let clean_name = name.trim();
    ensure!(!clean_name.is_empty(), "Server name cannot be empty");
    let slug = slugify(clean_name);
    let id = format!("{slug}-{}", unix_ms() % 100_000);
    let dir = base.join("rp-servers").join(&id);
    let base_rp_client = dir.join("resources").join("base-rp").join("client");
    fs::create_dir_all(&base_rp_client)
        .with_context(|| format!("failed to create server folder {}", dir.display()))?;

    let gm = if gamemode.trim().is_empty() {
        "Freeroam RP".to_owned()
    } else {
        gamemode.trim().to_owned()
    };
    let max_p = max_players.clamp(2, 256);

    let server_json = serde_json::json!({
        "name": clean_name,
        "description": format!("Private GTA VI RP server hosted via MOONSHINE Launcher ({gm})"),
        "gamemode": gm,
        "bind_addr": "0.0.0.0",
        "port": port,
        "http_port": http_port,
        "max_players": max_p,
        "tick_hz": 20,
        "password_token": null,
        "admin_nicks": ["Admin"],
        "world": {
            "clock": {
                "year": 2026,
                "month": 5,
                "day": 15,
                "hour": 14,
                "minute": 0,
                "second": 0,
                "paused": false,
                "time_scale": 1.0
            },
            "weather_idx": null,
            "freeze_weather": false,
            "crowd_scale": 1.0,
            "traffic_scale": 1.0,
            "motd": format!("Welcome to {clean_name} — MOONSHINE RP")
        },
        "enabled_resources": ["base-rp"]
    });
    fs::write(
        dir.join("server.json"),
        serde_json::to_string_pretty(&server_json)?,
    )?;

    let base_rp_json = serde_json::json!({
        "name": "base-rp",
        "version": "0.1.0",
        "author": "MOONSHINE",
        "description": "Core RP commands (/me, /do, /ooc, /radio), custom mod events, and starter zones.",
        "enabled": true,
        "commands": [
            { "name": "me", "description": "Third-person RP action nearby", "channel": "rp", "format": "* {player} {args}", "range_meters": 35.0, "admin_only": false },
            { "name": "do", "description": "Scene description nearby", "channel": "rp", "format": "** {args} (({player}))", "range_meters": 35.0, "admin_only": false },
            { "name": "ooc", "description": "Global out-of-character chat", "channel": "ooc", "format": "[OOC] {player}: {args}", "range_meters": null, "admin_only": false },
            { "name": "radio", "description": "Crew/department radio", "channel": "radio", "format": "[RADIO] {player}: {args}", "range_meters": null, "admin_only": false }
        ],
        "events": [
            { "name": "rp:emote", "delivery": "proximity", "range_meters": 40.0 },
            { "name": "rp:dispatch", "delivery": "broadcast", "range_meters": null },
            { "name": "rp:vehicle_sync", "delivery": "proximity", "range_meters": 150.0 }
        ],
        "zones": [
            { "id": "vice-downtown", "name": "Vice City Central", "center": [0.0, 0.0, 0.0], "radius": 250.0, "enter_notice": "Entered Vice City Central RP zone" }
        ]
    });
    fs::write(
        dir.join("resources").join("base-rp").join("resource.json"),
        serde_json::to_string_pretty(&base_rp_json)?,
    )?;
    fs::write(
        base_rp_client.join("rp_bridge_config.json"),
        serde_json::to_string_pretty(&serde_json::json!({
            "resource": "base-rp",
            "ipc_endpoint": "127.0.0.1:27777",
            "notes": "Drop .dll, .asi, .luau, or .json client mods in this folder and run `reload`."
        }))?,
    )?;

    let entry = LocalServerEntry {
        id: id.clone(),
        name: clean_name.to_owned(),
        dir,
        port,
        http_port,
        max_players: max_p,
        gamemode: gm,
    };

    let mut store = load_store(base);
    store.local_servers.push(entry.clone());
    let local_addr = format!("127.0.0.1:{port}");
    if !store.favorites.iter().any(|f| f.address == local_addr) {
        store.favorites.push(SavedServer {
            id,
            name: clean_name.to_owned(),
            address: local_addr,
            http_port,
            token: String::new(),
        });
    }
    save_store(base, &store)?;
    Ok((entry, store))
}

/// Scaffolds a new mod resource inside `<server_dir>/resources/<name>/` and enables it in `server.json`.
pub fn create_resource(server_dir: &Path, name: &str, author: &str) -> Result<PathBuf> {
    let clean = name.trim();
    ensure!(
        validate_resource_name(clean),
        "Resource name must be 1..=48 characters of [a-zA-Z0-9_-]"
    );
    let res_dir = server_dir.join("resources").join(clean);
    ensure!(!res_dir.exists(), "Resource '{clean}' already exists");
    fs::create_dir_all(res_dir.join("client"))?;

    let who = if author.trim().is_empty() {
        "Community"
    } else {
        author.trim()
    };
    let manifest = serde_json::json!({
        "name": clean,
        "version": "0.1.0",
        "author": who,
        "description": format!("Custom MOONSHINE RP resource '{clean}'"),
        "enabled": true,
        "commands": [
            {
                "name": clean.replace('-', "_"),
                "description": format!("Custom command from '{clean}'"),
                "channel": "rp",
                "format": format!("[{clean}] {{player}}: {{args}}"),
                "range_meters": null,
                "admin_only": false
            }
        ],
        "events": [
            { "name": format!("{clean}:action"), "delivery": "broadcast", "range_meters": null }
        ],
        "zones": []
    });
    fs::write(
        res_dir.join("resource.json"),
        serde_json::to_string_pretty(&manifest)?,
    )?;
    fs::write(
        res_dir.join("client").join("mod.json"),
        serde_json::to_string_pretty(&serde_json::json!({
            "resource": clean,
            "version": "0.1.0",
            "entry": "Drop client .dll, .asi, or .luau files here."
        }))?,
    )?;

    let cfg_path = server_dir.join("server.json");
    if cfg_path.is_file() {
        let mut cfg: serde_json::Value = serde_json::from_str(&fs::read_to_string(&cfg_path)?)?;
        if let Some(arr) = cfg
            .get_mut("enabled_resources")
            .and_then(|v| v.as_array_mut())
            && !arr.iter().any(|v| v.as_str() == Some(clean))
        {
            arr.push(serde_json::Value::String(clean.to_owned()));
            fs::write(&cfg_path, serde_json::to_string_pretty(&cfg)?)?;
        }
    }

    Ok(res_dir)
}

/// Pings a live MOONSHINE RP UDP server and returns its manifest + round-trip latency.
pub fn ping_server(address: &str) -> PingResult {
    let addr_str = normalize_address(address);
    let target = match addr_str.to_socket_addrs().ok().and_then(|mut it| it.next()) {
        Some(a) => a,
        None => {
            return PingResult {
                online: false,
                ping_ms: None,
                manifest: None,
                error: Some(format!("Could not resolve '{addr_str}'")),
            };
        }
    };
    let bind = if target.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" };
    let sock = match UdpSocket::bind(bind) {
        Ok(s) => s,
        Err(e) => {
            return PingResult {
                online: false,
                ping_ms: None,
                manifest: None,
                error: Some(e.to_string()),
            };
        }
    };
    let _ = sock.set_read_timeout(Some(Duration::from_millis(1500)));

    let nonce = unix_ms();
    let payload = serde_json::json!({ "type": "query", "nonce": nonce });
    let mut pkt = Vec::with_capacity(64);
    pkt.extend_from_slice(MSRP_MAGIC);
    pkt.extend_from_slice(payload.to_string().as_bytes());

    let started = Instant::now();
    if let Err(e) = sock.send_to(&pkt, target) {
        return PingResult {
            online: false,
            ping_ms: None,
            manifest: None,
            error: Some(e.to_string()),
        };
    }

    let mut buf = [0u8; 16 * 1024];
    match sock.recv_from(&mut buf) {
        Ok((n, _)) if n > 4 && &buf[..4] == MSRP_MAGIC => {
            let elapsed = started.elapsed().as_millis() as u64;
            #[derive(Deserialize)]
            struct QueryResp {
                manifest: RemoteServerManifest,
            }
            match serde_json::from_slice::<QueryResp>(&buf[4..n]) {
                Ok(resp) => PingResult {
                    online: true,
                    ping_ms: Some(elapsed),
                    manifest: Some(resp.manifest),
                    error: None,
                },
                Err(e) => PingResult {
                    online: false,
                    ping_ms: Some(elapsed),
                    manifest: None,
                    error: Some(format!("Invalid server response: {e}")),
                },
            }
        }
        Ok(_) => PingResult {
            online: false,
            ping_ms: None,
            manifest: None,
            error: Some("Unexpected UDP response (not a MOONSHINE RP server)".into()),
        },
        Err(_) => PingResult {
            online: false,
            ping_ms: None,
            manifest: None,
            error: Some("Server did not respond within 1.5s".into()),
        },
    }
}

/// Downloads and SHA-256-verifies client resources/mods from an RP server's HTTP endpoint.
pub fn sync_server_resources(
    address: &str,
    http_port_override: Option<u16>,
    data_dir: &Path,
) -> Result<SyncResult> {
    let addr_str = normalize_address(address);
    let host = extract_host(&addr_str);
    let http_port = http_port_override.unwrap_or_else(|| {
        ping_server(&addr_str)
            .manifest
            .map(|m| m.http_port)
            .unwrap_or(DEFAULT_HTTP_PORT)
    });

    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()?;
    let manifest_url = format!("http://{host}:{http_port}/manifest.json");
    let manifest_bytes = client
        .get(&manifest_url)
        .send()
        .with_context(|| format!("failed to contact RP resource server at {manifest_url}"))?
        .error_for_status()?
        .bytes()?;
    let manifest: RemoteServerManifest = serde_json::from_slice(&manifest_bytes)?;

    let server_slug = slugify(&format!("{host}-{http_port}-{}", manifest.server_name));
    let root_dir = data_dir.join("rp-resources").join(server_slug);
    let mods_dir = root_dir.join("mods");
    fs::create_dir_all(&mods_dir)?;

    let mut files_checked = 0usize;
    let mut files_downloaded = 0usize;
    let mut native_mods_count = 0usize;

    for res in &manifest.resources {
        if !validate_resource_name(&res.name) {
            continue;
        }
        for file in &res.client_files {
            if !validate_rel_path(&file.rel_path) {
                continue;
            }
            files_checked += 1;
            let is_native = file.kind == "native_mod";
            if is_native {
                native_mods_count += 1;
            }
            // Native .dll/.asi mods go flat into `mods/` so `LARP_MODS_DIR` loads them directly.
            let dest = if is_native {
                let file_name = file.rel_path.rsplit('/').next().unwrap_or(&file.rel_path);
                mods_dir.join(file_name)
            } else {
                root_dir.join("resources").join(&res.name).join(&file.rel_path)
            };

            if dest.is_file()
                && let Ok(existing) = fs::read(&dest)
                && sha256_hex(&existing).eq_ignore_ascii_case(&file.sha256)
            {
                continue;
            }

            if let Some(parent) = dest.parent() {
                fs::create_dir_all(parent)?;
            }
            let url = format!(
                "http://{host}:{http_port}/files/{}/{}",
                res.name, file.rel_path
            );
            let bytes = client
                .get(&url)
                .send()
                .with_context(|| format!("failed to download resource file {url}"))?
                .error_for_status()?
                .bytes()?;
            let actual = sha256_hex(&bytes);
            ensure!(
                actual.eq_ignore_ascii_case(&file.sha256),
                "SHA-256 mismatch for {}/{}: expected {}, got {}",
                res.name,
                file.rel_path,
                file.sha256,
                actual
            );
            crate::settings::atomic_write(&dest, &bytes)?;
            files_downloaded += 1;
        }
    }

    Ok(SyncResult {
        server_name: manifest.server_name,
        mods_dir,
        files_checked,
        files_downloaded,
        native_mods_count,
    })
}

pub fn normalize_address(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return format!("127.0.0.1:{DEFAULT_GAME_PORT}");
    }
    if trimmed.contains(':') {
        trimmed.to_owned()
    } else {
        format!("{trimmed}:{DEFAULT_GAME_PORT}")
    }
}

fn extract_host(addr: &str) -> String {
    if let Some(rest) = addr.strip_prefix('[')
        && let Some((host, _)) = rest.split_once(']')
    {
        return format!("[{host}]");
    }
    addr.rsplit_once(':')
        .map(|(h, _)| h)
        .unwrap_or(addr)
        .to_owned()
}

fn validate_resource_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 48
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn validate_rel_path(path: &str) -> bool {
    if path.is_empty()
        || path.len() > 256
        || path.starts_with('/')
        || path.ends_with('/')
        || path.contains('\\')
        || path.contains(':')
        || path.chars().any(|c| c.is_control())
    {
        return false;
    }
    path.split('/').all(|seg| !seg.is_empty() && seg != "." && seg != "..")
}

fn slugify(raw: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
        if out.len() >= 32 {
            break;
        }
    }
    let trimmed = out.trim_end_matches('-').to_owned();
    if trimmed.is_empty() {
        "rp-server".to_owned()
    } else {
        trimmed
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn create_local_server_and_resource_scaffolds_cleanly_without_touching_launcher_config() {
        let tmp = tempfile::tempdir().unwrap();
        let (entry, store) = create_local_server(
            tmp.path(),
            "Vice Nights RP".into(),
            "Hardcore RP".into(),
            7777,
            7778,
            64,
        )
        .unwrap();

        assert!(entry.dir.join("server.json").is_file());
        assert!(entry.dir.join("resources").join("base-rp").join("resource.json").is_file());
        assert!(tmp.path().join("rp-servers.json").is_file());
        assert!(!tmp.path().join("launcher-config.json").exists());
        assert_eq!(store.local_servers.len(), 1);
        assert_eq!(store.favorites.len(), 1);

        let res_dir = create_resource(&entry.dir, "vice-ems", "MOONSHINE").unwrap();
        assert!(res_dir.join("resource.json").is_file());
        assert!(res_dir.join("client").join("mod.json").is_file());

        let cfg: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(entry.dir.join("server.json")).unwrap())
                .unwrap();
        let enabled = cfg["enabled_resources"].as_array().unwrap();
        assert!(enabled.iter().any(|v| v.as_str() == Some("vice-ems")));
    }

    #[test]
    fn normalize_address_and_path_validation() {
        assert_eq!(normalize_address("192.168.1.5"), "192.168.1.5:7777");
        assert_eq!(normalize_address("10.0.0.2:7780"), "10.0.0.2:7780");
        assert_eq!(extract_host("10.0.0.2:7780"), "10.0.0.2");
        assert!(validate_rel_path("scripts/init.luau"));
        assert!(!validate_rel_path("../escape.dll"));
        assert!(!validate_resource_name("../bad"));
    }
}
