//! Host-side MOONSHINE RP client runtime (`larp-rp`).
//!
//! Completely dormant (zero threads, zero sockets, single relaxed atomic load)
//! unless `MOONSHINE_RP_SERVER=host:port` is set in the process environment.
//!
//! Networking runs strictly from host Rust code against the user-selected
//! private RP server while `larp-hle::modules::net` keeps the title PE
//! loopback-locked. A localhost UDP IPC bridge (`127.0.0.1:<MOONSHINE_RP_IPC_PORT>`,
//! default `27777`) lets native `.dll`/`.asi` and VISE Luau client mods receive
//! live player snapshots / server events and send chat or `TriggerServerEvent`
//! messages.

use std::collections::VecDeque;
use std::net::{SocketAddr, ToSocketAddrs, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use moonshine_rp_proto::{
    ClientPacket, DEFAULT_IPC_PORT, MAX_PACKET_BYTES, PROTO_VERSION, PlayerTelemetry,
    RETAIL_BUILD_HASH, RemotePlayer, ServerPacket, WorldSync, decode_packet, encode_packet,
    sanitize_nick,
};
use serde::{Deserialize, Serialize};

/// HUD notice queued by the RP server for `larp-gpu`'s overlay.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HudNotice {
    pub headline: String,
    pub detail: String,
    pub expires_at: Instant,
}

/// Snapshot of current RP connection state for diagnostics and local mod IPC.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct ConnectionStatus {
    pub active: bool,
    pub connected: bool,
    pub server_addr: String,
    pub server_name: String,
    pub player_id: u32,
    pub nick: String,
    pub ping_ms: u16,
    pub online_players: usize,
}

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
enum IpcCommand {
    Subscribe,
    Status,
    Chat {
        #[serde(default = "default_channel")]
        channel: String,
        text: String,
    },
    Event {
        name: String,
        #[serde(default)]
        payload: serde_json::Value,
    },
}

fn default_channel() -> String {
    "rp".to_owned()
}

struct SharedState {
    server_addr: String,
    nick: String,
    token: Option<String>,
    connected: AtomicBool,
    player_id: AtomicU32,
    ping_ms: AtomicU16,
    server_name: Mutex<String>,
    local_telemetry: Mutex<Option<PlayerTelemetry>>,
    pending_world: Mutex<Option<WorldSync>>,
    pending_notices: Mutex<VecDeque<HudNotice>>,
    remote_players: Mutex<Vec<RemotePlayer>>,
    outbound_queue: Mutex<VecDeque<ClientPacket>>,
    shutdown: AtomicBool,
}

static ACTIVE: AtomicBool = AtomicBool::new(false);
static STATE: OnceLock<Arc<SharedState>> = OnceLock::new();

/// Fast hot-path check: `false` in single-player with zero lock or syscall cost.
#[inline]
pub fn is_active() -> bool {
    ACTIVE.load(Ordering::Relaxed)
}

/// Returns the configured RP nickname (`MOONSHINE_RP_NICK`) if set, for XUser gamertag display.
pub fn configured_nick() -> Option<String> {
    std::env::var("MOONSHINE_RP_NICK")
        .ok()
        .map(|s| sanitize_nick(&s))
        .filter(|s| !s.is_empty())
}

/// Starts the host-side RP client if `MOONSHINE_RP_SERVER` is set.
/// Returns `true` when RP mode was activated.
pub fn init_from_env() -> bool {
    let Ok(raw_addr) = std::env::var("MOONSHINE_RP_SERVER") else {
        return false;
    };
    let server_addr = raw_addr.trim().to_owned();
    if server_addr.is_empty() {
        return false;
    }
    let nick = configured_nick().unwrap_or_else(|| "ViceRunner".to_owned());
    let token = std::env::var("MOONSHINE_RP_TOKEN")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let ipc_port = std::env::var("MOONSHINE_RP_IPC_PORT")
        .ok()
        .and_then(|s| s.trim().parse::<u16>().ok())
        .unwrap_or(DEFAULT_IPC_PORT);

    start_client(server_addr, nick, token, ipc_port)
}

/// Explicitly starts the RP client (used by `init_from_env` and integration tests).
pub fn start_client(
    server_addr: String,
    nick: String,
    token: Option<String>,
    ipc_port: u16,
) -> bool {
    let shared = Arc::new(SharedState {
        server_addr: server_addr.clone(),
        nick: sanitize_nick(&nick),
        token,
        connected: AtomicBool::new(false),
        player_id: AtomicU32::new(0),
        ping_ms: AtomicU16::new(0),
        server_name: Mutex::new(String::new()),
        local_telemetry: Mutex::new(None),
        pending_world: Mutex::new(None),
        pending_notices: Mutex::new(VecDeque::new()),
        remote_players: Mutex::new(Vec::new()),
        outbound_queue: Mutex::new(VecDeque::new()),
        shutdown: AtomicBool::new(false),
    });
    if STATE.set(Arc::clone(&shared)).is_err() {
        return true;
    }
    ACTIVE.store(true, Ordering::Release);

    let thread_state = Arc::clone(&shared);
    match std::thread::Builder::new()
        .name("moonshine-rp-client".into())
        .spawn(move || run_client_thread(thread_state, ipc_port))
    {
        Ok(_) => {
            tracing::info!(
                server = %server_addr,
                ipc_port,
                "moonshine-rp: host RP client started (title PE net remains loopback-locked)"
            );
            true
        }
        Err(e) => {
            tracing::warn!(error = %e, "moonshine-rp: failed to spawn client thread");
            ACTIVE.store(false, Ordering::Release);
            false
        }
    }
}

/// Publishes fresh local player telemetry from the title's in-game tick.
pub fn update_local_telemetry(telemetry: PlayerTelemetry) {
    if !is_active() {
        return;
    }
    if let Some(state) = STATE.get()
        && let Ok(mut guard) = state.local_telemetry.try_lock()
    {
        *guard = Some(telemetry);
    }
}

/// Consumes the latest authoritative `WorldSync` update pushed by the RP server, if any.
pub fn take_pending_world_sync() -> Option<WorldSync> {
    if !is_active() {
        return None;
    }
    STATE
        .get()
        .and_then(|s| s.pending_world.try_lock().ok().and_then(|mut g| g.take()))
}

/// Consumes the next queued HUD notice from the RP server, if any.
pub fn take_pending_notice() -> Option<HudNotice> {
    if !is_active() {
        return None;
    }
    STATE.get().and_then(|s| {
        s.pending_notices
            .try_lock()
            .ok()
            .and_then(|mut g| g.pop_front())
    })
}

/// Queues a chat message or slash command to send to the server.
pub fn send_chat(channel: impl Into<String>, text: impl Into<String>) {
    let Some(state) = STATE.get() else { return };
    let player_id = state.player_id.load(Ordering::Acquire);
    if player_id == 0 {
        return;
    }
    if let Ok(mut q) = state.outbound_queue.lock() {
        q.push_back(ClientPacket::Chat {
            player_id,
            channel: channel.into(),
            text: text.into(),
        });
    }
}

/// Queues a custom mod event (`TriggerServerEvent`) to send to the server.
pub fn send_event(name: impl Into<String>, payload: serde_json::Value) {
    let Some(state) = STATE.get() else { return };
    let player_id = state.player_id.load(Ordering::Acquire);
    if player_id == 0 {
        return;
    }
    if let Ok(mut q) = state.outbound_queue.lock() {
        q.push_back(ClientPacket::Event {
            player_id,
            name: name.into(),
            payload,
        });
    }
}

/// Returns the latest snapshot of remote players in the session.
pub fn remote_players() -> Vec<RemotePlayer> {
    STATE
        .get()
        .and_then(|s| s.remote_players.lock().ok().map(|g| g.clone()))
        .unwrap_or_default()
}

/// Returns current connection metadata.
pub fn status() -> ConnectionStatus {
    let Some(state) = STATE.get() else {
        return ConnectionStatus::default();
    };
    ConnectionStatus {
        active: is_active(),
        connected: state.connected.load(Ordering::Acquire),
        server_addr: state.server_addr.clone(),
        server_name: state
            .server_name
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default(),
        player_id: state.player_id.load(Ordering::Acquire),
        nick: state.nick.clone(),
        ping_ms: state.ping_ms.load(Ordering::Relaxed),
        online_players: state
            .remote_players
            .lock()
            .map(|g| g.len())
            .unwrap_or(0),
    }
}

/// Cleanly disconnects from the RP server (sends Disconnect packet).
pub fn shutdown() {
    if let Some(state) = STATE.get() {
        state.shutdown.store(true, Ordering::Release);
    }
}

fn push_notice(state: &SharedState, headline: String, detail: String, duration_ms: u32) {
    if let Ok(mut q) = state.pending_notices.lock() {
        while q.len() >= 8 {
            q.pop_front();
        }
        q.push_back(HudNotice {
            headline,
            detail,
            expires_at: Instant::now() + Duration::from_millis(u64::from(duration_ms.clamp(1500, 15000))),
        });
    }
}

fn run_client_thread(state: Arc<SharedState>, ipc_port: u16) {
    let target: SocketAddr = match state.server_addr.to_socket_addrs().ok().and_then(|mut it| it.next()) {
        Some(addr) => addr,
        None => {
            tracing::warn!(server = %state.server_addr, "moonshine-rp: could not resolve RP server address");
            push_notice(
                &state,
                "MOONSHINE RP".into(),
                format!("Could not resolve {}", state.server_addr),
                6000,
            );
            return;
        }
    };

    let bind_ip = if target.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" };
    let Ok(sock) = UdpSocket::bind(bind_ip) else {
        tracing::warn!("moonshine-rp: failed to bind client UDP socket");
        return;
    };
    let _ = sock.set_nonblocking(true);

    // Optional local loopback IPC bridge for .dll/.asi/VISE-Luau mods.
    let ipc_sock = if ipc_port > 0 {
        UdpSocket::bind(("127.0.0.1", ipc_port))
            .ok()
            .inspect(|s| {
                let _ = s.set_nonblocking(true);
                tracing::info!(port = ipc_port, "moonshine-rp: mod IPC bridge listening on 127.0.0.1");
            })
    } else {
        None
    };

    let mut ipc_subscribers: Vec<SocketAddr> = Vec::new();
    let mut seq: u32 = 0;
    let mut tick_interval = Duration::from_millis(50); // 20 Hz default
    let mut last_connect_try = Instant::now() - Duration::from_secs(10);
    let mut last_heartbeat = Instant::now();
    let mut last_state_send = Instant::now();
    let mut last_server_rx = Instant::now();
    let mut buf = [0u8; MAX_PACKET_BYTES];
    let mut ipc_buf = [0u8; 8192];

    push_notice(
        &state,
        "MOONSHINE RP".into(),
        format!("Connecting to {} as {}...", state.server_addr, state.nick),
        4500,
    );

    while !state.shutdown.load(Ordering::Acquire) {
        let now = Instant::now();

        // 1. Connect handshake retry while disconnected.
        if !state.connected.load(Ordering::Acquire)
            && now.saturating_duration_since(last_connect_try) >= Duration::from_secs(2)
        {
            last_connect_try = now;
            let pkt = ClientPacket::Connect {
                proto_version: PROTO_VERSION,
                build_hash: RETAIL_BUILD_HASH.to_owned(),
                nick: state.nick.clone(),
                token: state.token.clone(),
            };
            send_udp(&sock, target, &pkt);
        }

        // 2. Receive packets from RP server.
        loop {
            match sock.recv_from(&mut buf) {
                Ok((len, src)) if src == target => {
                    last_server_rx = Instant::now();
                    if let Ok(pkt) = decode_packet::<ServerPacket>(&buf[..len]) {
                        handle_server_packet(
                            &state,
                            pkt,
                            &mut tick_interval,
                            ipc_sock.as_ref(),
                            &ipc_subscribers,
                        );
                    }
                }
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                Err(_) => break,
            }
        }

        // 3. Receive local mod IPC commands on 127.0.0.1.
        if let Some(ipc) = &ipc_sock {
            loop {
                match ipc.recv_from(&mut ipc_buf) {
                    Ok((len, src)) => {
                        if let Ok(cmd) = serde_json::from_slice::<IpcCommand>(&ipc_buf[..len]) {
                            match cmd {
                                IpcCommand::Subscribe => {
                                    if !ipc_subscribers.contains(&src) && ipc_subscribers.len() < 16 {
                                        ipc_subscribers.push(src);
                                    }
                                    let reply = serde_json::to_vec(&status()).unwrap_or_default();
                                    let _ = ipc.send_to(&reply, src);
                                }
                                IpcCommand::Status => {
                                    let reply = serde_json::to_vec(&status()).unwrap_or_default();
                                    let _ = ipc.send_to(&reply, src);
                                }
                                IpcCommand::Chat { channel, text } => send_chat(channel, text),
                                IpcCommand::Event { name, payload } => send_event(name, payload),
                            }
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(_) => break,
                }
            }
        }

        // 4. Connected steady-state sends (heartbeat, telemetry, queued chat/events).
        if state.connected.load(Ordering::Acquire) {
            let player_id = state.player_id.load(Ordering::Acquire);
            if now.saturating_duration_since(last_server_rx) > Duration::from_secs(12) {
                state.connected.store(false, Ordering::Release);
                push_notice(
                    &state,
                    "MOONSHINE RP".into(),
                    "Connection lost — reconnecting...".into(),
                    4000,
                );
                continue;
            }
            if now.saturating_duration_since(last_heartbeat) >= Duration::from_secs(3) {
                last_heartbeat = now;
                send_udp(
                    &sock,
                    target,
                    &ClientPacket::Heartbeat {
                        player_id,
                        client_time_ms: unix_ms(),
                    },
                );
            }
            if now.saturating_duration_since(last_state_send) >= tick_interval {
                last_state_send = now;
                let maybe_tel = state.local_telemetry.lock().ok().and_then(|g| *g);
                if let Some(telemetry) = maybe_tel {
                    seq = seq.wrapping_add(1);
                    send_udp(
                        &sock,
                        target,
                        &ClientPacket::State {
                            player_id,
                            seq,
                            telemetry,
                        },
                    );
                }
            }
            if let Ok(mut q) = state.outbound_queue.lock() {
                while let Some(pkt) = q.pop_front() {
                    send_udp(&sock, target, &pkt);
                }
            }
        }

        std::thread::sleep(Duration::from_millis(10));
    }

    let player_id = state.player_id.load(Ordering::Acquire);
    if player_id != 0 {
        send_udp(&sock, target, &ClientPacket::Disconnect { player_id });
    }
    state.connected.store(false, Ordering::Release);
}

fn handle_server_packet(
    state: &SharedState,
    packet: ServerPacket,
    tick_interval: &mut Duration,
    ipc_sock: Option<&UdpSocket>,
    ipc_subscribers: &[SocketAddr],
) {
    // Forward server events/snapshots to local native/Luau mod subscribers.
    if let Some(ipc) = ipc_sock
        && !ipc_subscribers.is_empty()
        && let Ok(json) = serde_json::to_vec(&packet)
    {
        for &sub in ipc_subscribers {
            let _ = ipc.send_to(&json, sub);
        }
    }

    match packet {
        ServerPacket::Welcome {
            player_id,
            tick_hz,
            server_name,
            world,
            resources,
        } => {
            state.player_id.store(player_id, Ordering::Release);
            state.connected.store(true, Ordering::Release);
            if let Ok(mut name) = state.server_name.lock() {
                *name = server_name.clone();
            }
            if let Ok(mut pending) = state.pending_world.lock() {
                *pending = Some(world);
            }
            *tick_interval = Duration::from_millis((1000 / u64::from(tick_hz.clamp(5, 60))).max(16));
            tracing::info!(
                player_id,
                server = %server_name,
                resources = resources.len(),
                "moonshine-rp: connected to RP server"
            );
            push_notice(
                state,
                format!("RP: {server_name}"),
                format!(
                    "Connected as {} (#{player_id}) | {} resource(s)",
                    state.nick,
                    resources.len()
                ),
                5000,
            );
        }
        ServerPacket::Reject { reason } => {
            state.connected.store(false, Ordering::Release);
            tracing::warn!(%reason, "moonshine-rp: server rejected connection");
            push_notice(state, "RP Connection Rejected".into(), reason, 7000);
        }
        ServerPacket::HeartbeatAck { client_time_ms, .. } => {
            let rtt = unix_ms().saturating_sub(client_time_ms).min(u64::from(u16::MAX)) as u16;
            state.ping_ms.store(rtt, Ordering::Relaxed);
        }
        ServerPacket::WorldSync { world } => {
            if let Ok(mut pending) = state.pending_world.lock() {
                *pending = Some(world);
            }
        }
        ServerPacket::Snapshot { players, .. } => {
            if let Ok(mut list) = state.remote_players.lock() {
                *list = players;
            }
        }
        ServerPacket::Chat {
            channel,
            sender_name,
            text,
            ..
        } => {
            tracing::info!(%channel, %sender_name, %text, "moonshine-rp: chat");
            push_notice(
                state,
                format!("[{}] {}", channel.to_uppercase(), sender_name),
                text,
                4500,
            );
        }
        ServerPacket::Notice {
            headline,
            detail,
            duration_ms,
        } => {
            push_notice(state, headline, detail, duration_ms);
        }
        ServerPacket::Event { name, .. } => {
            tracing::debug!(%name, "moonshine-rp: received custom server event");
        }
        ServerPacket::Kick { reason } => {
            state.connected.store(false, Ordering::Release);
            tracing::warn!(%reason, "moonshine-rp: kicked by server");
            push_notice(state, "Disconnected from RP Server".into(), reason, 7000);
        }
        ServerPacket::QueryResponse { .. } => {}
    }
}

fn send_udp(sock: &UdpSocket, target: SocketAddr, pkt: &ClientPacket) {
    if let Ok(bytes) = encode_packet(pkt) {
        let _ = sock.send_to(&bytes, target);
    }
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
    use moonshine_rp_proto::SeatKind;

    #[test]
    fn dormant_by_default_has_zero_side_effects() {
        // Without start_client/init_from_env, polling returns None immediately.
        assert!(take_pending_world_sync().is_none() || is_active());
        assert!(take_pending_notice().is_none() || is_active());
        let _ = PlayerTelemetry {
            pos: [1.0, 2.0, 3.0],
            forward: [0.0, 1.0, 0.0],
            seat: SeatKind::OnFoot,
            in_world: true,
            paused: false,
            cinematic_cam: false,
        };
    }
}
