//! Built-in zero-dependency HTTP/1.1 resource server for MOONSHINE RP.
//!
//! Serves:
//! - `GET /health` -> JSON liveness & player count
//! - `GET /manifest.json` -> live `ServerManifest` with SHA-256 hashes of all client mod files
//! - `GET /files/<resource>/<rel_path>` -> raw bytes of a validated client resource file

use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
use std::time::Duration;

use anyhow::{Context, Result};
use moonshine_rp_proto::{ServerManifest, validate_rel_path, validate_resource_name};

use crate::config::ResourceRegistry;

/// Shared snapshot read by HTTP worker threads.
pub struct HttpShared {
    pub manifest: RwLock<ServerManifest>,
    pub registry: RwLock<ResourceRegistry>,
    pub shutdown: AtomicBool,
}

/// Spawns the built-in HTTP resource server on `bind_addr:http_port`.
pub fn spawn_http_server(
    bind_addr: &str,
    http_port: u16,
    shared: Arc<HttpShared>,
) -> Result<(std::net::SocketAddr, std::thread::JoinHandle<()>)> {
    let listener = TcpListener::bind((bind_addr, http_port))
        .with_context(|| format!("failed to bind RP HTTP resource server on {bind_addr}:{http_port}"))?;
    let local_addr = listener.local_addr()?;
    listener.set_nonblocking(true)?;

    let handle = std::thread::Builder::new()
        .name("moonshine-rp-http".into())
        .spawn(move || {
            while !shared.shutdown.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _peer)) => {
                        let shared = Arc::clone(&shared);
                        let _ = std::thread::Builder::new()
                            .name("moonshine-rp-http-req".into())
                            .spawn(move || handle_client(stream, &shared));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(25));
                    }
                    Err(e) => {
                        tracing::warn!(error = %e, "rp-http: accept error");
                        std::thread::sleep(Duration::from_millis(50));
                    }
                }
            }
        })?;

    Ok((local_addr, handle))
}

fn handle_client(mut stream: TcpStream, shared: &HttpShared) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(15)));

    let mut request_line = String::new();
    {
        let mut reader = BufReader::new(&stream);
        if reader.read_line(&mut request_line).is_err() {
            return;
        }
    }
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let raw_target = parts.next().unwrap_or("");
    if method != "GET" && method != "HEAD" {
        let _ = write_response(
            &mut stream,
            "405 Method Not Allowed",
            "application/json",
            br#"{"error":"method_not_allowed"}"#,
            false,
        );
        return;
    }

    let path = raw_target.split('?').next().unwrap_or("");
    let head_only = method == "HEAD";

    if path == "/health" {
        let online = shared
            .manifest
            .read()
            .map(|m| m.online_players)
            .unwrap_or(0);
        let body = format!(r#"{{"ok":true,"online_players":{online}}}"#);
        let _ = write_response(&mut stream, "200 OK", "application/json", body.as_bytes(), head_only);
        return;
    }

    if path == "/manifest.json" {
        let body = match shared.manifest.read() {
            Ok(m) => serde_json::to_vec_pretty(&*m).unwrap_or_else(|_| b"{}".to_vec()),
            Err(_) => b"{}".to_vec(),
        };
        let _ = write_response(&mut stream, "200 OK", "application/json", &body, head_only);
        return;
    }

    if let Some(rest) = path.strip_prefix("/files/") {
        if let Some((resource, raw_rel)) = rest.split_once('/') {
            let rel = percent_decode(raw_rel);
            if validate_resource_name(resource) && validate_rel_path(&rel) {
                let file_path = shared
                    .registry
                    .read()
                    .ok()
                    .and_then(|reg| reg.resolve_client_file(resource, &rel).cloned());
                if let Some(file_path) = file_path {
                    match fs::read(&file_path) {
                        Ok(bytes) => {
                            let content_type = content_type_for(&rel);
                            let _ = write_response(&mut stream, "200 OK", content_type, &bytes, head_only);
                            return;
                        }
                        Err(_) => {
                            let _ = write_response(
                                &mut stream,
                                "500 Internal Server Error",
                                "application/json",
                                br#"{"error":"read_failed"}"#,
                                head_only,
                            );
                            return;
                        }
                    }
                }
            }
        }
        let _ = write_response(
            &mut stream,
            "404 Not Found",
            "application/json",
            br#"{"error":"file_not_found"}"#,
            head_only,
        );
        return;
    }

    let _ = write_response(
        &mut stream,
        "404 Not Found",
        "application/json",
        br#"{"error":"not_found"}"#,
        head_only,
    );
}

fn write_response(
    stream: &mut TcpStream,
    status: &str,
    content_type: &str,
    body: &[u8],
    head_only: bool,
) -> std::io::Result<()> {
    let header = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    if !head_only {
        stream.write_all(body)?;
    }
    stream.flush()
}

fn content_type_for(rel: &str) -> &'static str {
    match rel.rsplit('.').next().unwrap_or("").to_ascii_lowercase().as_str() {
        "json" => "application/json",
        "txt" | "ini" | "cfg" | "toml" | "luau" | "lua" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}
