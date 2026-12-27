//! Shared protocol, resource manifest schema, and FIPS 180-4 SHA-256 helper
//! for MOONSHINE RP private servers, clients, and the launcher.

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};

/// Wire protocol version. Incremented on breaking wire changes.
pub const PROTO_VERSION: u16 = 1;
/// 4-byte framing magic prefix for UDP datagrams (`"MSRP"`).
pub const MAGIC: &[u8; 4] = b"MSRP";
/// Hard cap on UDP packet payload size (bytes).
pub const MAX_PACKET_BYTES: usize = 16 * 1024;
/// Default UDP gameplay/sync port.
pub const DEFAULT_GAME_PORT: u16 = 7777;
/// Default HTTP resource/mod manifest & download port.
pub const DEFAULT_HTTP_PORT: u16 = 7778;
/// Default local loopback IPC port exposed by `larp-rp` for native/Luau client mods.
pub const DEFAULT_IPC_PORT: u16 = 27777;
/// Verified Series X retail 1.0.2.1 executable BLAKE3 digest.
pub const RETAIL_BUILD_HASH: &str =
    "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";

/// Player seating/locomotion classification sampled from the title's ECS state.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SeatKind {
    #[default]
    OnFoot,
    Driver,
    BoatDriver,
    AircraftPilot,
    Passenger,
    DronePilot,
}

/// Authoritative server world clock state.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct WorldClock {
    pub year: i32,
    pub month: i32,
    pub day: i32,
    pub hour: i32,
    pub minute: i32,
    pub second: i32,
    pub paused: bool,
    pub time_scale: f32,
}

impl Default for WorldClock {
    fn default() -> Self {
        Self {
            year: 2026,
            month: 5,
            day: 15,
            hour: 14,
            minute: 0,
            second: 0,
            paused: false,
            time_scale: 1.0,
        }
    }
}

/// Authoritative world atmosphere, clock, and population multipliers pushed to clients.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct WorldSync {
    pub clock: Option<WorldClock>,
    /// Optional forced weather index (`0..=255`); `None` lets dynamic weather run.
    pub weather_idx: Option<i32>,
    pub freeze_weather: bool,
    /// Optional ambient pedestrian density multiplier (`0.0..=1.5`).
    pub crowd_scale: Option<f32>,
    /// Optional ambient traffic density multiplier (`0.0..=1.5`).
    pub traffic_scale: Option<f32>,
    /// Optional server MOTD / status banner.
    pub motd: Option<String>,
}

/// Local player telemetry sampled on the in-game simulation tick.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct PlayerTelemetry {
    /// World/camera position `[x, y, z]`.
    pub pos: [f32; 3],
    /// Normalized forward look vector `[x, y, z]`.
    pub forward: [f32; 3],
    pub seat: SeatKind,
    pub in_world: bool,
    pub paused: bool,
    pub cinematic_cam: bool,
}

/// Authoritative player entry broadcast in world snapshots.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RemotePlayer {
    pub id: u32,
    pub name: String,
    pub ping_ms: u16,
    pub telemetry: PlayerTelemetry,
}

/// Classification of a downloadable client mod/resource file.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResourceFileKind {
    /// Native plugin (`.dll` or `.asi`) staged into the server's isolated mods folder.
    NativeMod,
    /// Scripting asset (`.luau`, `.lua`) for VISE or custom runtimes.
    Script,
    /// Configuration or data (`.json`, `.ini`, `.toml`, `.cfg`).
    Config,
    /// Any other client asset.
    Asset,
}

impl ResourceFileKind {
    pub fn from_path(path: &str) -> Self {
        let ext = path
            .rsplit('.')
            .next()
            .unwrap_or("")
            .to_ascii_lowercase();
        match ext.as_str() {
            "dll" | "asi" => Self::NativeMod,
            "luau" | "lua" => Self::Script,
            "json" | "ini" | "toml" | "cfg" | "txt" => Self::Config,
            _ => Self::Asset,
        }
    }
}

/// One integrity-checked file published by an RP server resource.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResourceFileRef {
    pub resource: String,
    /// Forward-slash relative path inside `resources/<resource>/client/`.
    pub rel_path: String,
    /// Lowercase hex SHA-256 digest of the file bytes.
    pub sha256: String,
    pub size: u64,
    pub kind: ResourceFileKind,
}

/// Public summary of one active RP resource/mod package on a server.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResourceSummary {
    pub name: String,
    pub version: String,
    pub author: String,
    pub description: String,
    pub client_files: Vec<ResourceFileRef>,
    pub commands: Vec<String>,
}

/// Public server information returned on UDP `QueryResponse` and HTTP `GET /manifest.json`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerManifest {
    pub server_name: String,
    pub description: String,
    pub gamemode: String,
    pub proto_version: u16,
    pub build_hash: String,
    pub max_players: u16,
    pub online_players: u16,
    pub http_port: u16,
    pub password_required: bool,
    pub resources: Vec<ResourceSummary>,
}

/// Packets sent from a MOONSHINE client or launcher to an RP server.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientPacket {
    Query {
        nonce: u64,
    },
    Connect {
        proto_version: u16,
        build_hash: String,
        nick: String,
        token: Option<String>,
    },
    Heartbeat {
        player_id: u32,
        client_time_ms: u64,
    },
    State {
        player_id: u32,
        seq: u32,
        telemetry: PlayerTelemetry,
    },
    Chat {
        player_id: u32,
        channel: String,
        text: String,
    },
    Event {
        player_id: u32,
        name: String,
        payload: serde_json::Value,
    },
    Disconnect {
        player_id: u32,
    },
}

/// Packets sent from an RP server to a MOONSHINE client or launcher.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerPacket {
    QueryResponse {
        nonce: u64,
        manifest: ServerManifest,
    },
    Welcome {
        player_id: u32,
        tick_hz: u16,
        server_name: String,
        world: WorldSync,
        resources: Vec<ResourceSummary>,
    },
    Reject {
        reason: String,
    },
    HeartbeatAck {
        client_time_ms: u64,
        server_time_ms: u64,
    },
    WorldSync {
        world: WorldSync,
    },
    Snapshot {
        tick: u64,
        players: Vec<RemotePlayer>,
    },
    Chat {
        channel: String,
        sender_id: u32,
        sender_name: String,
        text: String,
    },
    Notice {
        headline: String,
        detail: String,
        duration_ms: u32,
    },
    Event {
        sender_id: u32,
        name: String,
        payload: serde_json::Value,
    },
    Kick {
        reason: String,
    },
}

/// Wire framing error for MOONSHINE RP datagrams.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WireError {
    TooShort,
    TooLarge(usize),
    BadMagic,
    Json(String),
}

impl std::fmt::Display for WireError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TooShort => write!(f, "datagram shorter than MSRP header"),
            Self::TooLarge(n) => write!(f, "datagram size {n} exceeds {MAX_PACKET_BYTES} bytes"),
            Self::BadMagic => write!(f, "datagram missing MSRP magic prefix"),
            Self::Json(msg) => write!(f, "invalid packet payload: {msg}"),
        }
    }
}

impl std::error::Error for WireError {}

/// Encodes a packet into a framed `MSRP` byte vector.
pub fn encode_packet<T: Serialize>(packet: &T) -> Result<Vec<u8>, WireError> {
    let json = serde_json::to_vec(packet).map_err(|e| WireError::Json(e.to_string()))?;
    let total = MAGIC.len() + json.len();
    if total > MAX_PACKET_BYTES {
        return Err(WireError::TooLarge(total));
    }
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&json);
    Ok(out)
}

/// Decodes a framed `MSRP` datagram back into a typed packet.
pub fn decode_packet<T: DeserializeOwned>(bytes: &[u8]) -> Result<T, WireError> {
    if bytes.len() < MAGIC.len() {
        return Err(WireError::TooShort);
    }
    if bytes.len() > MAX_PACKET_BYTES {
        return Err(WireError::TooLarge(bytes.len()));
    }
    if &bytes[..MAGIC.len()] != MAGIC {
        return Err(WireError::BadMagic);
    }
    serde_json::from_slice(&bytes[MAGIC.len()..]).map_err(|e| WireError::Json(e.to_string()))
}

/// Normalizes a player display name for RP servers (printable ASCII/UTF-8, 2..=24 chars).
pub fn sanitize_nick(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(24)
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.chars().count() < 2 {
        "ViceRunner".to_owned()
    } else {
        trimmed.to_owned()
    }
}

/// Validates a resource name (`[a-zA-Z0-9_-]`, 1..=48 chars).
pub fn validate_resource_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 48
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Validates a relative file path inside a resource's `client/` folder.
/// Rejects empty paths, leading slashes, backslashes, drive letters, `..`, and control chars.
pub fn validate_rel_path(path: &str) -> bool {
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

/// Computes the lowercase hex FIPS 180-4 SHA-256 digest of `data`.
pub fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(((data.len() + 9 + 63) / 64) * 64);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut hex = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{word:08x}");
    }
    hex
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_nist_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
    }

    #[test]
    fn packet_round_trip_and_magic_validation() {
        let pkt = ClientPacket::Connect {
            proto_version: PROTO_VERSION,
            build_hash: RETAIL_BUILD_HASH.to_owned(),
            nick: "Lucia".to_owned(),
            token: Some("secret".to_owned()),
        };
        let bytes = encode_packet(&pkt).expect("encode");
        assert_eq!(&bytes[..4], MAGIC);
        let decoded: ClientPacket = decode_packet(&bytes).expect("decode");
        assert_eq!(decoded, pkt);
        assert_eq!(decode_packet::<ClientPacket>(b"BAD!{}"), Err(WireError::BadMagic));
        assert_eq!(decode_packet::<ClientPacket>(b"MS"), Err(WireError::TooShort));
    }

    #[test]
    fn path_and_resource_validation_rejects_traversal() {
        assert!(validate_resource_name("base-rp"));
        assert!(validate_resource_name("police_job_v2"));
        assert!(!validate_resource_name("../evil"));
        assert!(!validate_resource_name("has space"));

        assert!(validate_rel_path("scripts/init.luau"));
        assert!(validate_rel_path("mod.asi"));
        assert!(!validate_rel_path("../secret.txt"));
        assert!(!validate_rel_path("a/../b"));
        assert!(!validate_rel_path("/etc/passwd"));
        assert!(!validate_rel_path("C:/Windows/win.ini"));
        assert!(!validate_rel_path("sub\\file.dll"));
    }

    #[test]
    fn nick_sanitization_handles_edge_cases() {
        assert_eq!(sanitize_nick("  Jason\n\t "), "Jason");
        assert_eq!(sanitize_nick("x"), "ViceRunner");
        assert_eq!(sanitize_nick(""), "ViceRunner");
    }
}
