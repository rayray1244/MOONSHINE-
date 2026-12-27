//! Authoritative 20 Hz UDP server loop for MOONSHINE RP:
//! player lifecycle, world clock/weather/population sync, RP slash commands,
//! zone triggers, custom mod event routing, and admin console actions.

use std::collections::{BTreeMap, HashMap};
use std::net::{SocketAddr, UdpSocket};
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::mpsc::Receiver;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use moonshine_rp_proto::{
    ClientPacket, MAX_PACKET_BYTES, PROTO_VERSION, PlayerTelemetry, RETAIL_BUILD_HASH,
    RemotePlayer, ServerManifest, ServerPacket, decode_packet, encode_packet,
    sanitize_nick,
};

use crate::config::{ResourceRegistry, ServerConfig, load_resources};
use crate::http::{HttpShared, spawn_http_server};

const CLIENT_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Clone, Debug)]
struct ConnectedPlayer {
    id: u32,
    addr: SocketAddr,
    name: String,
    is_admin: bool,
    ping_ms: u16,
    last_seen: Instant,
    telemetry: PlayerTelemetry,
    last_zone: Option<String>,
}

/// Live server instance that can be stepped programmatically (tests) or run indefinitely.
pub struct RpServer {
    server_dir: PathBuf,
    config: ServerConfig,
    socket: UdpSocket,
    http_addr: SocketAddr,
    http_shared: Arc<HttpShared>,
    http_handle: Option<std::thread::JoinHandle<()>>,
    registry: ResourceRegistry,
    players: BTreeMap<u32, ConnectedPlayer>,
    addr_to_id: HashMap<SocketAddr, u32>,
    next_player_id: u32,
    tick: u64,
    clock_accum_sec: f64,
    last_tick_at: Instant,
}

impl RpServer {
    pub fn start(server_dir: PathBuf, config: ServerConfig) -> Result<Self> {
        let registry = load_resources(&server_dir, &config.enabled_resources)?;
        let socket = UdpSocket::bind((config.bind_addr.as_str(), config.port)).with_context(
            || {
                format!(
                    "failed to bind RP UDP server on {}:{}",
                    config.bind_addr, config.port
                )
            },
        )?;
        socket.set_nonblocking(true)?;

        let initial_manifest = build_manifest(&config, &registry, 0);
        let http_shared = Arc::new(HttpShared {
            manifest: RwLock::new(initial_manifest),
            registry: RwLock::new(registry.clone()),
            shutdown: std::sync::atomic::AtomicBool::new(false),
        });
        let (http_addr, http_handle) =
            spawn_http_server(&config.bind_addr, config.http_port, Arc::clone(&http_shared))?;

        let server = Self {
            server_dir,
            config,
            socket,
            http_addr,
            http_shared,
            http_handle: Some(http_handle),
            registry,
            players: BTreeMap::new(),
            addr_to_id: HashMap::new(),
            next_player_id: 1,
            tick: 0,
            clock_accum_sec: 0.0,
            last_tick_at: Instant::now(),
        };
        server.sync_http_manifest();
        Ok(server)
    }

    #[allow(dead_code)]
    pub fn udp_addr(&self) -> Result<SocketAddr> {
        Ok(self.socket.local_addr()?)
    }

    #[allow(dead_code)]
    pub fn http_addr(&self) -> SocketAddr {
        self.http_addr
    }

    #[allow(dead_code)]
    pub fn config(&self) -> &ServerConfig {
        &self.config
    }

    #[allow(dead_code)]
    pub fn registry(&self) -> &ResourceRegistry {
        &self.registry
    }

    /// Runs the server loop until `stop` is received on `console_rx` or Ctrl-C / shutdown.
    pub fn run_loop(&mut self, console_rx: Option<Receiver<String>>) -> Result<()> {
        let tick_interval = Duration::from_millis((1000 / u64::from(self.config.tick_hz)).max(16));
        let mut next_tick = Instant::now() + tick_interval;

        println!(
            "[MOONSHINE RP] Server '{}' online | UDP {} | HTTP {} | Resources: {} | Max players: {}",
            self.config.name,
            self.socket.local_addr()?,
            self.http_addr,
            self.registry.resources.len(),
            self.config.max_players
        );

        let mut buf = [0u8; MAX_PACKET_BYTES];
        loop {
            // Drain incoming UDP packets.
            loop {
                match self.socket.recv_from(&mut buf) {
                    Ok((len, peer)) => self.handle_datagram(&buf[..len], peer),
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(e) => {
                        tracing::debug!(error = %e, "rp-server: udp recv error");
                        break;
                    }
                }
            }

            // Process interactive admin console commands if available.
            if let Some(rx) = &console_rx {
                while let Ok(line) = rx.try_recv() {
                    if self.exec_console_command(&line) {
                        println!("[MOONSHINE RP] Shutting down server...");
                        self.broadcast(&ServerPacket::Kick {
                            reason: "Server shutting down".to_owned(),
                        });
                        return Ok(());
                    }
                }
            }

            let now = Instant::now();
            if now >= next_tick {
                let dt = now.saturating_duration_since(self.last_tick_at).as_secs_f64();
                self.last_tick_at = now;
                self.step_tick(dt);
                next_tick = now + tick_interval;
            } else {
                let sleep_for = next_tick
                    .saturating_duration_since(now)
                    .min(Duration::from_millis(5));
                std::thread::sleep(sleep_for);
            }
        }
    }

    /// Processes a single incoming UDP datagram.
    #[allow(dead_code)]
    pub fn poll_once(&mut self) {
        let mut buf = [0u8; MAX_PACKET_BYTES];
        while let Ok((len, peer)) = self.socket.recv_from(&mut buf) {
            self.handle_datagram(&buf[..len], peer);
        }
    }

    /// Advances world clock, drops timed-out players, and broadcasts snapshots.
    pub fn step_tick(&mut self, dt_sec: f64) {
        self.tick = self.tick.wrapping_add(1);
        self.advance_world_clock(dt_sec);
        self.evict_timed_out();

        if !self.players.is_empty() {
            let players: Vec<RemotePlayer> = self
                .players
                .values()
                .map(|p| RemotePlayer {
                    id: p.id,
                    name: p.name.clone(),
                    ping_ms: p.ping_ms,
                    telemetry: p.telemetry,
                })
                .collect();
            self.broadcast(&ServerPacket::Snapshot {
                tick: self.tick,
                players,
            });

            // Re-sync authoritative world clock/weather every ~5 seconds so late drifts converge.
            let sync_every = u64::from(self.config.tick_hz) * 5;
            if sync_every > 0 && self.tick % sync_every == 0 {
                self.broadcast(&ServerPacket::WorldSync {
                    world: self.config.world.clone(),
                });
            }
        }
    }

    fn advance_world_clock(&mut self, dt_sec: f64) {
        let Some(clock) = self.config.world.clock.as_mut() else {
            return;
        };
        if clock.paused || clock.time_scale <= 0.0 {
            return;
        }
        // Standard GTA cadence: ~30x real time when time_scale == 1.0 (1 game minute = 2 real seconds).
        self.clock_accum_sec += dt_sec * 30.0 * f64::from(clock.time_scale);
        let whole_sec = self.clock_accum_sec.floor() as i64;
        if whole_sec <= 0 {
            return;
        }
        self.clock_accum_sec -= whole_sec as f64;
        let mut sec = i64::from(clock.second) + whole_sec;
        let mut min = i64::from(clock.minute) + sec / 60;
        sec %= 60;
        let mut hour = i64::from(clock.hour) + min / 60;
        min %= 60;
        let days = hour / 24;
        hour %= 24;
        clock.second = sec as i32;
        clock.minute = min as i32;
        clock.hour = hour as i32;
        if days > 0 {
            clock.day = ((clock.day - 1 + days as i32) % 28) + 1;
        }
    }

    fn handle_datagram(&mut self, bytes: &[u8], peer: SocketAddr) {
        let packet: ClientPacket = match decode_packet(bytes) {
            Ok(p) => p,
            Err(e) => {
                tracing::debug!(%peer, error = %e, "rp-server: ignored malformed datagram");
                return;
            }
        };

        match packet {
            ClientPacket::Query { nonce } => {
                let manifest = build_manifest(&self.config, &self.registry, self.players.len() as u16);
                self.send_to(peer, &ServerPacket::QueryResponse { nonce, manifest });
            }
            ClientPacket::Connect {
                proto_version,
                build_hash: _,
                nick,
                token,
            } => self.handle_connect(peer, proto_version, nick, token),
            ClientPacket::Heartbeat {
                player_id,
                client_time_ms,
            } => {
                if let Some(player) = self.players.get_mut(&player_id)
                    && player.addr == peer
                {
                    player.last_seen = Instant::now();
                    let server_time_ms = unix_ms();
                    self.send_to(
                        peer,
                        &ServerPacket::HeartbeatAck {
                            client_time_ms,
                            server_time_ms,
                        },
                    );
                }
            }
            ClientPacket::State {
                player_id,
                seq: _,
                telemetry,
            } => self.handle_state(peer, player_id, telemetry),
            ClientPacket::Chat {
                player_id,
                channel,
                text,
            } => self.handle_chat(peer, player_id, channel, text),
            ClientPacket::Event {
                player_id,
                name,
                payload,
            } => self.handle_event(peer, player_id, name, payload),
            ClientPacket::Disconnect { player_id } => {
                if self.players.get(&player_id).is_some_and(|p| p.addr == peer) {
                    self.remove_player(player_id, "disconnected");
                }
            }
        }
    }

    fn handle_connect(
        &mut self,
        peer: SocketAddr,
        proto_version: u16,
        nick: String,
        token: Option<String>,
    ) {
        if proto_version != PROTO_VERSION {
            self.send_to(
                peer,
                &ServerPacket::Reject {
                    reason: format!(
                        "Protocol mismatch: server expects v{PROTO_VERSION}, client sent v{proto_version}"
                    ),
                },
            );
            return;
        }
        if let Some(expected) = &self.config.password_token
            && !expected.is_empty()
            && token.as_deref() != Some(expected.as_str())
        {
            self.send_to(
                peer,
                &ServerPacket::Reject {
                    reason: "Invalid server password/token".to_owned(),
                },
            );
            return;
        }

        // Reconnect from same endpoint reuses the player's slot cleanly.
        if let Some(&existing_id) = self.addr_to_id.get(&peer) {
            if let Some(player) = self.players.get_mut(&existing_id) {
                player.last_seen = Instant::now();
                let welcome = ServerPacket::Welcome {
                    player_id: player.id,
                    tick_hz: self.config.tick_hz,
                    server_name: self.config.name.clone(),
                    world: self.config.world.clone(),
                    resources: self.registry.summaries(),
                };
                self.send_to(peer, &welcome);
                return;
            }
        }

        if self.players.len() >= usize::from(self.config.max_players) {
            self.send_to(
                peer,
                &ServerPacket::Reject {
                    reason: format!("Server full ({}/{})", self.players.len(), self.config.max_players),
                },
            );
            return;
        }

        let name = sanitize_nick(&nick);
        let id = self.next_player_id;
        self.next_player_id = self.next_player_id.wrapping_add(1).max(1);
        let is_admin = self
            .config
            .admin_nicks
            .iter()
            .any(|a| a.eq_ignore_ascii_case(&name));

        let player = ConnectedPlayer {
            id,
            addr: peer,
            name: name.clone(),
            is_admin,
            ping_ms: 0,
            last_seen: Instant::now(),
            telemetry: PlayerTelemetry::default(),
            last_zone: None,
        };
        self.players.insert(id, player);
        self.addr_to_id.insert(peer, id);
        self.sync_http_manifest();

        println!("[MOONSHINE RP] + Player #{id} '{name}' connected from {peer}");
        let welcome = ServerPacket::Welcome {
            player_id: id,
            tick_hz: self.config.tick_hz,
            server_name: self.config.name.clone(),
            world: self.config.world.clone(),
            resources: self.registry.summaries(),
        };
        self.send_to(peer, &welcome);

        if let Some(motd) = &self.config.world.motd {
            self.send_to(
                peer,
                &ServerPacket::Notice {
                    headline: self.config.name.clone(),
                    detail: motd.clone(),
                    duration_ms: 6000,
                },
            );
        }
        self.broadcast(&ServerPacket::Chat {
            channel: "system".to_owned(),
            sender_id: 0,
            sender_name: "SERVER".to_owned(),
            text: format!("{name} joined the RP session ({} online)", self.players.len()),
        });
    }

    fn handle_state(&mut self, peer: SocketAddr, player_id: u32, telemetry: PlayerTelemetry) {
        let mut entered_notice: Option<(String, String)> = None;
        if let Some(player) = self.players.get_mut(&player_id)
            && player.addr == peer
        {
            player.last_seen = Instant::now();
            player.telemetry = telemetry;

            if telemetry.in_world {
                let active_zone = self.registry.zones.iter().find(|z| {
                    distance_3d(telemetry.pos, z.center) <= z.radius
                });
                let active_id = active_zone.map(|z| z.id.clone());
                if active_id != player.last_zone {
                    if let Some(zone) = active_zone {
                        entered_notice = Some((zone.name.clone(), zone.enter_notice.clone()));
                    }
                    player.last_zone = active_id;
                }
            }
        }
        if let Some((headline, detail)) = entered_notice {
            self.send_to(
                peer,
                &ServerPacket::Notice {
                    headline,
                    detail,
                    duration_ms: 4000,
                },
            );
        }
    }

    fn handle_chat(&mut self, peer: SocketAddr, player_id: u32, channel: String, text: String) {
        let Some(sender) = self.players.get(&player_id).cloned() else {
            return;
        };
        if sender.addr != peer {
            return;
        }
        if let Some(p) = self.players.get_mut(&player_id) {
            p.last_seen = Instant::now();
        }

        let trimmed = text.trim();
        if trimmed.is_empty() {
            return;
        }
        if let Some(cmd_line) = trimmed.strip_prefix('/') {
            self.handle_player_command(&sender, cmd_line);
            return;
        }

        println!("[CHAT:{channel}] {}: {trimmed}", sender.name);
        self.broadcast(&ServerPacket::Chat {
            channel,
            sender_id: sender.id,
            sender_name: sender.name,
            text: trimmed.to_owned(),
        });
    }

    fn handle_player_command(&mut self, sender: &ConnectedPlayer, cmd_line: &str) {
        let mut parts = cmd_line.splitn(2, char::is_whitespace);
        let cmd = parts.next().unwrap_or("").to_ascii_lowercase();
        let args = parts.next().unwrap_or("").trim();

        match cmd.as_str() {
            "help" => {
                let mut names: Vec<String> = vec![
                    "/pos".into(),
                    "/players".into(),
                    "/try <action>".into(),
                ];
                for key in self.registry.commands.keys() {
                    names.push(format!("/{key}"));
                }
                self.send_system(sender.addr, format!("Commands: {}", names.join(", ")));
            }
            "pos" => {
                let [x, y, z] = sender.telemetry.pos;
                self.send_system(
                    sender.addr,
                    format!("Position: X={x:.1} Y={y:.1} Z={z:.1} | Seat={:?}", sender.telemetry.seat),
                );
            }
            "players" => {
                let list: Vec<String> = self
                    .players
                    .values()
                    .map(|p| format!("#{} {}", p.id, p.name))
                    .collect();
                self.send_system(
                    sender.addr,
                    format!("Online ({}/{}): {}", self.players.len(), self.config.max_players, list.join(", ")),
                );
            }
            "try" => {
                let success = (unix_ms() ^ u64::from(sender.id)) & 1 == 0;
                let verdict = if success { "Success" } else { "Failed" };
                let text = format!("* {} tries to {} -> [{verdict}]", sender.name, args);
                self.broadcast_in_range(
                    sender.telemetry.pos,
                    Some(35.0),
                    &ServerPacket::Chat {
                        channel: "rp".to_owned(),
                        sender_id: sender.id,
                        sender_name: sender.name.clone(),
                        text,
                    },
                );
            }
            "weather" | "time" | "traffic" | "crowd" | "announce" if sender.is_admin => {
                let _ = self.exec_console_command(&format!("{cmd} {args}"));
            }
            _ => {
                if let Some(rule) = self.registry.commands.get(&cmd).cloned() {
                    if rule.admin_only && !sender.is_admin {
                        self.send_system(sender.addr, "Admin permission required for this command.".into());
                        return;
                    }
                    let [x, y, z] = sender.telemetry.pos;
                    let rendered = rule
                        .format
                        .replace("{player}", &sender.name)
                        .replace("{id}", &sender.id.to_string())
                        .replace("{args}", args)
                        .replace("{seat}", &format!("{:?}", sender.telemetry.seat))
                        .replace("{x}", &format!("{x:.1}"))
                        .replace("{y}", &format!("{y:.1}"))
                        .replace("{z}", &format!("{z:.1}"));
                    println!("[RP:/{cmd}] {rendered}");
                    self.broadcast_in_range(
                        sender.telemetry.pos,
                        rule.range_meters,
                        &ServerPacket::Chat {
                            channel: rule.channel,
                            sender_id: sender.id,
                            sender_name: sender.name.clone(),
                            text: rendered,
                        },
                    );
                } else {
                    self.send_system(sender.addr, format!("Unknown command '/{cmd}'. Type /help."));
                }
            }
        }
    }

    fn handle_event(
        &mut self,
        peer: SocketAddr,
        player_id: u32,
        name: String,
        payload: serde_json::Value,
    ) {
        let Some(sender) = self.players.get(&player_id).cloned() else {
            return;
        };
        if sender.addr != peer {
            return;
        }
        let pkt = ServerPacket::Event {
            sender_id: sender.id,
            name: name.clone(),
            payload,
        };
        if let Some(route) = self.registry.events.get(&name).cloned() {
            match route.delivery.as_str() {
                "echo" => self.send_to(peer, &pkt),
                "proximity" => self.broadcast_in_range(sender.telemetry.pos, route.range_meters, &pkt),
                _ => self.broadcast(&pkt),
            }
        } else {
            // Unregistered custom mod events default to broadcast so resource creators iterate quickly.
            self.broadcast(&pkt);
        }
    }

    /// Executes an interactive admin console command. Returns `true` to stop the server.
    pub fn exec_console_command(&mut self, raw: &str) -> bool {
        let line = raw.trim();
        if line.is_empty() {
            return false;
        }
        let mut parts = line.splitn(2, char::is_whitespace);
        let cmd = parts.next().unwrap_or("").to_ascii_lowercase();
        let rest = parts.next().unwrap_or("").trim();

        match cmd.as_str() {
            "stop" | "exit" | "quit" => return true,
            "status" => {
                let clock = self
                    .config
                    .world
                    .clock
                    .map(|c| format!("{:02}:{:02} (x{:.1})", c.hour, c.minute, c.time_scale))
                    .unwrap_or_else(|| "dynamic".to_owned());
                println!(
                    "[STATUS] '{}' | Players: {}/{} | Resources: {} | Time: {} | Weather: {:?} | Traffic: {:?} | Crowd: {:?}",
                    self.config.name,
                    self.players.len(),
                    self.config.max_players,
                    self.registry.resources.len(),
                    clock,
                    self.config.world.weather_idx,
                    self.config.world.traffic_scale,
                    self.config.world.crowd_scale
                );
            }
            "players" => {
                if self.players.is_empty() {
                    println!("[PLAYERS] No players connected.");
                } else {
                    for p in self.players.values() {
                        println!(
                            "  #{} '{}' ({}) pos=({:.1}, {:.1}, {:.1}) seat={:?}",
                            p.id,
                            p.name,
                            p.addr,
                            p.telemetry.pos[0],
                            p.telemetry.pos[1],
                            p.telemetry.pos[2],
                            p.telemetry.seat
                        );
                    }
                }
            }
            "resources" => {
                for r in &self.registry.resources {
                    println!(
                        "  - {} v{} by {} ({} client files, {} commands)",
                        r.manifest.name,
                        r.manifest.version,
                        r.manifest.author,
                        r.summary.client_files.len(),
                        r.summary.commands.len()
                    );
                }
            }
            "reload" => match load_resources(&self.server_dir, &self.config.enabled_resources) {
                Ok(new_reg) => {
                    let count = new_reg.resources.len();
                    let files: usize = new_reg
                        .resources
                        .iter()
                        .map(|r| r.summary.client_files.len())
                        .sum();
                    self.registry = new_reg;
                    self.sync_http_manifest();
                    println!("[RELOAD] Loaded {count} resource(s), {files} client file(s) re-hashed.");
                    self.broadcast(&ServerPacket::Notice {
                        headline: "Resources Reloaded".to_owned(),
                        detail: format!("{count} server resource(s) refreshed"),
                        duration_ms: 4000,
                    });
                }
                Err(e) => println!("[RELOAD ERROR] {e:#}"),
            },
            "weather" => {
                if rest.eq_ignore_ascii_case("clear") || rest.eq_ignore_ascii_case("auto") {
                    self.config.world.weather_idx = None;
                    self.config.world.freeze_weather = false;
                } else if let Ok(idx) = rest.parse::<i32>() {
                    self.config.world.weather_idx = Some(idx.clamp(0, 255));
                    self.config.world.freeze_weather = true;
                } else {
                    println!("Usage: weather <0..255 | auto>");
                    return false;
                }
                println!("[WORLD] Weather -> {:?}", self.config.world.weather_idx);
                self.broadcast(&ServerPacket::WorldSync {
                    world: self.config.world.clone(),
                });
            }
            "time" => {
                let mut nums = rest.split_whitespace();
                let hour = nums.next().and_then(|s| s.parse::<i32>().ok());
                let min = nums.next().and_then(|s| s.parse::<i32>().ok()).unwrap_or(0);
                if let Some(h) = hour {
                    let clk = self.config.world.clock.get_or_insert_with(Default::default);
                    clk.hour = h.clamp(0, 23);
                    clk.minute = min.clamp(0, 59);
                    clk.second = 0;
                    println!("[WORLD] Time -> {:02}:{:02}", clk.hour, clk.minute);
                    self.broadcast(&ServerPacket::WorldSync {
                        world: self.config.world.clone(),
                    });
                } else {
                    println!("Usage: time <0..23> [0..59]");
                }
            }
            "timescale" => {
                if let Ok(scale) = rest.parse::<f32>() {
                    let clk = self.config.world.clock.get_or_insert_with(Default::default);
                    clk.time_scale = scale.clamp(0.0, 20.0);
                    clk.paused = clk.time_scale == 0.0;
                    println!("[WORLD] Time scale -> {:.2}", clk.time_scale);
                    self.broadcast(&ServerPacket::WorldSync {
                        world: self.config.world.clone(),
                    });
                } else {
                    println!("Usage: timescale <0.0..20.0>");
                }
            }
            "traffic" => {
                if let Ok(scale) = rest.parse::<f32>() {
                    self.config.world.traffic_scale = Some(scale.clamp(0.0, 1.5));
                    println!("[WORLD] Traffic scale -> {:.2}", scale.clamp(0.0, 1.5));
                    self.broadcast(&ServerPacket::WorldSync {
                        world: self.config.world.clone(),
                    });
                } else {
                    println!("Usage: traffic <0.0..1.5>");
                }
            }
            "crowd" => {
                if let Ok(scale) = rest.parse::<f32>() {
                    self.config.world.crowd_scale = Some(scale.clamp(0.0, 1.5));
                    println!("[WORLD] Crowd scale -> {:.2}", scale.clamp(0.0, 1.5));
                    self.broadcast(&ServerPacket::WorldSync {
                        world: self.config.world.clone(),
                    });
                } else {
                    println!("Usage: crowd <0.0..1.5>");
                }
            }
            "say" if !rest.is_empty() => {
                println!("[ADMIN] {rest}");
                self.broadcast(&ServerPacket::Chat {
                    channel: "system".to_owned(),
                    sender_id: 0,
                    sender_name: "ADMIN".to_owned(),
                    text: rest.to_owned(),
                });
            }
            "announce" if !rest.is_empty() => {
                let (headline, detail) = rest
                    .split_once('|')
                    .map(|(h, d)| (h.trim().to_owned(), d.trim().to_owned()))
                    .unwrap_or_else(|| (self.config.name.clone(), rest.to_owned()));
                self.broadcast(&ServerPacket::Notice {
                    headline,
                    detail,
                    duration_ms: 6000,
                });
            }
            "kick" => {
                let mut toks = rest.splitn(2, char::is_whitespace);
                if let Some(id) = toks.next().and_then(|s| s.parse::<u32>().ok()) {
                    let reason = toks.next().unwrap_or("Kicked by admin").trim();
                    if let Some(player) = self.players.get(&id) {
                        self.send_to(
                            player.addr,
                            &ServerPacket::Kick {
                                reason: reason.to_owned(),
                            },
                        );
                    }
                    self.remove_player(id, reason);
                } else {
                    println!("Usage: kick <player_id> [reason]");
                }
            }
            "help" => {
                println!(
                    "Console commands: status | players | resources | reload | weather <idx|auto> | time <h> [m] | timescale <f> | traffic <0..1.5> | crowd <0..1.5> | say <msg> | announce <title | detail> | kick <id> | stop"
                );
            }
            _ => println!("Unknown console command '{cmd}'. Type `help`."),
        }
        false
    }

    fn evict_timed_out(&mut self) {
        let now = Instant::now();
        let stale: Vec<u32> = self
            .players
            .values()
            .filter(|p| now.saturating_duration_since(p.last_seen) > CLIENT_TIMEOUT)
            .map(|p| p.id)
            .collect();
        for id in stale {
            self.remove_player(id, "timed out");
        }
    }

    fn remove_player(&mut self, id: u32, reason: &str) {
        if let Some(player) = self.players.remove(&id) {
            self.addr_to_id.remove(&player.addr);
            self.sync_http_manifest();
            println!("[MOONSHINE RP] - Player #{} '{}' left ({reason})", player.id, player.name);
            self.broadcast(&ServerPacket::Chat {
                channel: "system".to_owned(),
                sender_id: 0,
                sender_name: "SERVER".to_owned(),
                text: format!("{} left ({reason})", player.name),
            });
        }
    }

    fn sync_http_manifest(&self) {
        let manifest = build_manifest(&self.config, &self.registry, self.players.len() as u16);
        if let Ok(mut guard) = self.http_shared.manifest.write() {
            *guard = manifest;
        }
        if let Ok(mut guard) = self.http_shared.registry.write() {
            *guard = self.registry.clone();
        }
    }

    fn send_system(&self, peer: SocketAddr, text: String) {
        self.send_to(
            peer,
            &ServerPacket::Chat {
                channel: "system".to_owned(),
                sender_id: 0,
                sender_name: "SERVER".to_owned(),
                text,
            },
        );
    }

    fn send_to(&self, peer: SocketAddr, packet: &ServerPacket) {
        if let Ok(bytes) = encode_packet(packet) {
            let _ = self.socket.send_to(&bytes, peer);
        }
    }

    fn broadcast(&self, packet: &ServerPacket) {
        if let Ok(bytes) = encode_packet(packet) {
            for player in self.players.values() {
                let _ = self.socket.send_to(&bytes, player.addr);
            }
        }
    }

    fn broadcast_in_range(&self, origin: [f32; 3], range: Option<f32>, packet: &ServerPacket) {
        let Ok(bytes) = encode_packet(packet) else {
            return;
        };
        for player in self.players.values() {
            let in_range = match range {
                None => true,
                Some(r) => distance_3d(origin, player.telemetry.pos) <= r,
            };
            if in_range {
                let _ = self.socket.send_to(&bytes, player.addr);
            }
        }
    }
}

impl Drop for RpServer {
    fn drop(&mut self) {
        self.http_shared.shutdown.store(true, Ordering::Relaxed);
        if let Some(handle) = self.http_handle.take() {
            let _ = handle.join();
        }
    }
}

fn build_manifest(
    config: &ServerConfig,
    registry: &ResourceRegistry,
    online_players: u16,
) -> ServerManifest {
    ServerManifest {
        server_name: config.name.clone(),
        description: config.description.clone(),
        gamemode: config.gamemode.clone(),
        proto_version: PROTO_VERSION,
        build_hash: RETAIL_BUILD_HASH.to_owned(),
        max_players: config.max_players,
        online_players,
        http_port: config.http_port,
        password_required: config
            .password_token
            .as_deref()
            .is_some_and(|t| !t.is_empty()),
        resources: registry.summaries(),
    }
}

fn distance_3d(a: [f32; 3], b: [f32; 3]) -> f32 {
    let dx = a[0] - b[0];
    let dy = a[1] - b[1];
    let dz = a[2] - b[2];
    (dx * dx + dy * dy + dz * dz).sqrt()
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
    use std::io::{Read, Write};
    use std::net::TcpStream;

    use crate::config::{create_resource_dir, init_server_dir};
    use moonshine_rp_proto::SeatKind;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "moonshine-rp-test-{label}-{}-{}",
            std::process::id(),
            unix_ms()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn full_rp_server_scaffold_udp_handshake_and_http_mod_sync() {
        let dir = temp_dir("e2e");
        let cfg_path = init_server_dir(
            &dir,
            "Leonida Nights RP".into(),
            "Test RP server".into(),
            "Roleplay".into(),
            0,
            0,
            32,
            true,
        )
        .expect("init scaffold");
        create_resource_dir(&dir, "vice-police", "MOONSHINE").expect("create resource");

        let mut cfg = ServerConfig::load(&cfg_path).expect("load config");
        cfg.bind_addr = "127.0.0.1".into();
        let mut server = RpServer::start(dir.clone(), cfg).expect("start server");
        let udp_addr = server.udp_addr().unwrap();
        let http_addr = server.http_addr();

        // 1. UDP Query
        let client = UdpSocket::bind("127.0.0.1:0").unwrap();
        client.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let query = encode_packet(&ClientPacket::Query { nonce: 42 }).unwrap();
        client.send_to(&query, udp_addr).unwrap();
        server.poll_once();
        let mut buf = [0u8; MAX_PACKET_BYTES];
        let (n, _) = client.recv_from(&mut buf).unwrap();
        let resp: ServerPacket = decode_packet(&buf[..n]).unwrap();
        match resp {
            ServerPacket::QueryResponse { nonce, manifest } => {
                assert_eq!(nonce, 42);
                assert_eq!(manifest.server_name, "Leonida Nights RP");
                assert_eq!(manifest.resources.len(), 2);
                assert_eq!(manifest.online_players, 0);
            }
            other => panic!("unexpected query response: {other:?}"),
        }

        // 2. UDP Connect + State + Snapshot
        let connect = encode_packet(&ClientPacket::Connect {
            proto_version: PROTO_VERSION,
            build_hash: RETAIL_BUILD_HASH.into(),
            nick: "Jason".into(),
            token: None,
        })
        .unwrap();
        client.send_to(&connect, udp_addr).unwrap();
        server.poll_once();

        let (n, _) = client.recv_from(&mut buf).unwrap();
        let welcome: ServerPacket = decode_packet(&buf[..n]).unwrap();
        let player_id = match welcome {
            ServerPacket::Welcome { player_id, resources, .. } => {
                assert_eq!(resources.len(), 2);
                player_id
            }
            other => panic!("expected Welcome, got {other:?}"),
        };
        // Drain MOTD Notice + Join Chat
        let _ = client.recv_from(&mut buf).unwrap();
        let _ = client.recv_from(&mut buf).unwrap();

        let state = encode_packet(&ClientPacket::State {
            player_id,
            seq: 1,
            telemetry: PlayerTelemetry {
                pos: [10.0, 20.0, 5.0],
                forward: [0.0, 1.0, 0.0],
                seat: SeatKind::Driver,
                in_world: true,
                paused: false,
                cinematic_cam: false,
            },
        })
        .unwrap();
        client.send_to(&state, udp_addr).unwrap();
        server.poll_once();
        // Inside Vice City Central zone -> should emit Notice
        let (n, _) = client.recv_from(&mut buf).unwrap();
        let zone_notice: ServerPacket = decode_packet(&buf[..n]).unwrap();
        assert!(matches!(zone_notice, ServerPacket::Notice { .. }));

        server.step_tick(0.05);
        let (n, _) = client.recv_from(&mut buf).unwrap();
        let snap: ServerPacket = decode_packet(&buf[..n]).unwrap();
        match snap {
            ServerPacket::Snapshot { players, .. } => {
                assert_eq!(players.len(), 1);
                assert_eq!(players[0].name, "Jason");
                assert_eq!(players[0].telemetry.seat, SeatKind::Driver);
            }
            other => panic!("expected Snapshot, got {other:?}"),
        }

        // 3. HTTP manifest + file download + path traversal protection
        let mut tcp = TcpStream::connect(http_addr).unwrap();
        tcp.write_all(b"GET /manifest.json HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let mut resp_str = String::new();
        tcp.read_to_string(&mut resp_str).unwrap();
        assert!(resp_str.starts_with("HTTP/1.1 200 OK"));
        let body = resp_str.split("\r\n\r\n").nth(1).unwrap();
        let manifest: ServerManifest = serde_json::from_str(body).unwrap();
        assert_eq!(manifest.online_players, 1);

        let mut tcp2 = TcpStream::connect(http_addr).unwrap();
        tcp2.write_all(b"GET /files/base-rp/rp_bridge_config.json HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let mut file_resp = String::new();
        tcp2.read_to_string(&mut file_resp).unwrap();
        assert!(file_resp.starts_with("HTTP/1.1 200 OK"));
        assert!(file_resp.contains("127.0.0.1:27777"));

        let mut tcp_evil = TcpStream::connect(http_addr).unwrap();
        tcp_evil
            .write_all(b"GET /files/base-rp/../resource.json HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let mut evil_resp = String::new();
        tcp_evil.read_to_string(&mut evil_resp).unwrap();
        assert!(evil_resp.starts_with("HTTP/1.1 404 Not Found"));

        drop(server);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
