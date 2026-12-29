//! Built-in auto-updater for MOONSHINE via GitHub Releases (`rayray1244/MOONSHINE-`).
//!
//! Queries only the MOONSHINE GitHub repository, downloads the portable ZIP
//! release, updates runtime/native/launcher binaries while preserving all user
//! saves, configs, caches, RP servers and mods, then restarts the launcher.

use std::collections::BTreeSet;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tauri::{AppHandle, Emitter};
use zip::ZipArchive;

use crate::updater::UpdateInfo;

/// Current MOONSHINE fork release version (compared against GitHub Release tags like `v0.13.0`).
pub const CURRENT_VERSION: &str = "0.13.0";

const GITHUB_OWNER: &str = "rayray1244";
const GITHUB_REPO: &str = "MOONSHINE-";
const USER_AGENT: &str = "MOONSHINE-Launcher/0.13.0";
const MAX_ZIP_BYTES: u64 = 512 * 1024 * 1024;
const MAX_MEMBER_BYTES: u64 = 256 * 1024 * 1024;

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct UpdateProgress {
    stage: &'static str,
    bytes: u64,
    total: Option<u64>,
    message: String,
}

#[derive(Debug, Deserialize)]
struct GhRelease {
    tag_name: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    html_url: String,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    assets: Vec<GhAsset>,
}

#[derive(Debug, Deserialize)]
struct GhAsset {
    name: String,
    browser_download_url: String,
    size: u64,
}

fn emit_progress(
    app: &AppHandle,
    stage: &'static str,
    bytes: u64,
    total: Option<u64>,
    message: impl Into<String>,
) {
    let _ = app.emit(
        "update-progress",
        UpdateProgress {
            stage,
            bytes,
            total,
            message: message.into(),
        },
    );
}

fn http_client(timeout: Duration) -> Result<reqwest::blocking::Client> {
    reqwest::blocking::Client::builder()
        .user_agent(USER_AGENT)
        .connect_timeout(Duration::from_secs(10))
        .timeout(timeout)
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 6 {
                return attempt.error("Too many redirects");
            }
            if is_allowed_github_url(attempt.url().as_str()) {
                attempt.follow()
            } else {
                attempt.error("Blocked redirect outside GitHub")
            }
        }))
        .build()
        .context("Building GitHub HTTP client")
}

fn is_allowed_github_url(raw: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(raw) else {
        return false;
    };
    if url.scheme() != "https" {
        return false;
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    matches!(
        host,
        "api.github.com"
            | "github.com"
            | "objects.githubusercontent.com"
            | "release-assets.githubusercontent.com"
            | "codeload.github.com"
    )
}

/// Parses `v0.7`, `v0.7.0`, `0.7.0-beta.1` into `(major, minor, patch)`.
pub(crate) fn parse_version(tag: &str) -> Option<(u64, u64, u64)> {
    let clean = tag.trim().trim_start_matches(['v', 'V']);
    let core = clean.split(['-', '+']).next()?;
    let mut parts = core.split('.');
    let major = parts.next()?.parse::<u64>().ok()?;
    let minor = parts.next().unwrap_or("0").parse::<u64>().ok()?;
    let patch = parts.next().unwrap_or("0").parse::<u64>().ok()?;
    Some((major, minor, patch))
}

pub(crate) fn is_newer(latest_tag: &str, current: &str) -> bool {
    match (parse_version(latest_tag), parse_version(current)) {
        (Some(l), Some(c)) => l > c,
        _ => false,
    }
}

fn pick_zip_asset(assets: &[GhAsset]) -> Option<&GhAsset> {
    assets
        .iter()
        .find(|a| {
            let lower = a.name.to_ascii_lowercase();
            lower.ends_with(".zip") && lower.contains("moonshine") && lower.contains("portable")
        })
        .or_else(|| {
            assets
                .iter()
                .find(|a| a.name.to_ascii_lowercase().ends_with(".zip"))
        })
}

fn pick_checksums_asset(assets: &[GhAsset]) -> Option<&GhAsset> {
    assets.iter().find(|a| {
        let lower = a.name.to_ascii_lowercase();
        lower == "sha256sums.txt"
            || lower == "checksums.txt"
            || lower.ends_with(".sha256")
            || lower.ends_with(".sha256.txt")
    })
}

pub(crate) fn find_expected_sha256(contents: &str, zip_filename: &str) -> Option<String> {
    let mut single_hash: Option<String> = None;
    let mut non_empty_lines = 0usize;
    for raw_line in contents.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        non_empty_lines += 1;
        let (hash, rest) = match line.find(char::is_whitespace) {
            Some(idx) => (&line[..idx], Some(line[idx..].trim())),
            None => (line, None),
        };
        if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
            continue;
        }
        let lower_hash = hash.to_ascii_lowercase();
        match rest.filter(|s| !s.is_empty()) {
            Some(raw_name) => {
                let name = raw_name.trim_start_matches('*');
                if name.eq_ignore_ascii_case(zip_filename)
                    || Path::new(name)
                        .file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n.eq_ignore_ascii_case(zip_filename))
                {
                    return Some(lower_hash);
                }
            }
            None => {
                single_hash = Some(lower_hash);
            }
        }
    }
    if non_empty_lines == 1 {
        return single_hash;
    }
    None
}

fn release_to_info(rel: &GhRelease) -> UpdateInfo {
    let latest_clean = rel.tag_name.trim().trim_start_matches(['v', 'V']).to_owned();
    let asset = pick_zip_asset(&rel.assets);
    let checksums = pick_checksums_asset(&rel.assets);
    let update_available = asset.is_some() && is_newer(&rel.tag_name, CURRENT_VERSION);
    let release_name = if rel.name.trim().is_empty() {
        format!("MOONSHINE v{latest_clean}")
    } else {
        rel.name.clone()
    };
    UpdateInfo {
        current_version: CURRENT_VERSION.to_owned(),
        latest_version: latest_clean,
        update_available,
        release_name,
        release_url: rel.html_url.clone(),
        notes: rel.body.clone().unwrap_or_default(),
        asset_url: asset.map(|a| a.browser_download_url.clone()),
        asset_size: asset.map(|a| a.size),
        checksums_url: checksums.map(|c| c.browser_download_url.clone()),
        source: format!("github.com/{GITHUB_OWNER}/{GITHUB_REPO}"),
    }
}

fn up_to_date_info() -> UpdateInfo {
    UpdateInfo {
        current_version: CURRENT_VERSION.to_owned(),
        latest_version: CURRENT_VERSION.to_owned(),
        update_available: false,
        release_name: format!("MOONSHINE v{CURRENT_VERSION}"),
        release_url: format!("https://github.com/{GITHUB_OWNER}/{GITHUB_REPO}/releases"),
        notes: String::new(),
        asset_url: None,
        asset_size: None,
        checksums_url: None,
        source: format!("github.com/{GITHUB_OWNER}/{GITHUB_REPO}"),
    }
}

/// Checks GitHub Releases for `rayray1244/MOONSHINE-`.
/// Returns an up-to-date status cleanly if no GitHub release has been published yet (HTTP 404).
pub fn check() -> Result<UpdateInfo> {
    let url = format!("https://api.github.com/repos/{GITHUB_OWNER}/{GITHUB_REPO}/releases/latest");
    let client = http_client(Duration::from_secs(15))?;
    let resp = client
        .get(&url)
        .header("Accept", "application/vnd.github+json")
        .send()
        .context("Connecting to GitHub Releases")?;
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(up_to_date_info());
    }
    ensure!(
        resp.status().is_success(),
        "GitHub Releases returned HTTP {}",
        resp.status()
    );
    let body = resp.text().context("Reading GitHub Release response")?;
    let rel: GhRelease =
        serde_json::from_str(&body).context("Parsing GitHub Release metadata")?;
    if rel.draft {
        return Ok(up_to_date_info());
    }
    Ok(release_to_info(&rel))
}

/// Lists recent published MOONSHINE releases from GitHub.
pub fn previous_releases() -> Result<Vec<UpdateInfo>> {
    let url = format!(
        "https://api.github.com/repos/{GITHUB_OWNER}/{GITHUB_REPO}/releases?per_page=10"
    );
    let client = http_client(Duration::from_secs(15))?;
    let resp = client
        .get(&url)
        .header("Accept", "application/vnd.github+json")
        .send()
        .context("Fetching MOONSHINE release history from GitHub")?;
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(Vec::new());
    }
    ensure!(
        resp.status().is_success(),
        "GitHub Releases returned HTTP {}",
        resp.status()
    );
    let body = resp.text().context("Reading GitHub Releases list")?;
    let list: Vec<GhRelease> =
        serde_json::from_str(&body).context("Parsing GitHub Releases list")?;
    Ok(list
        .iter()
        .filter(|r| !r.draft && pick_zip_asset(&r.assets).is_some())
        .map(release_to_info)
        .collect())
}

/// Removes a leftover `moonshine-launcher.exe.old` from a previous self-update.
pub fn cleanup_stale_launcher_backup() {
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let backup = exe.with_extension("exe.old");
    if backup.is_file() {
        let _ = fs::remove_file(backup);
    }
}

/// Returns true if a relative archive path belongs to player data that updates must NEVER touch.
pub(crate) fn is_protected_user_path(rel: &Path) -> bool {
    let mut comps = rel.components();
    let Some(Component::Normal(first)) = comps.next() else {
        return true;
    };
    let first_lower = first.to_string_lossy().to_ascii_lowercase();
    if matches!(
        first_lower.as_str(),
        "data" | "cache" | "mods" | "logs" | "benchmarks" | "virage" | "rp-servers"
    ) {
        return true;
    }
    if comps.next().is_none()
        && matches!(
            first_lower.as_str(),
            "launcher-config.json"
                | "rp-servers.json"
                | "moonshine-portable.txt"
                | "vodka-portable.txt"
                | "bindings.ini"
                | "settings.ini"
        )
    {
        return true;
    }
    false
}

/// Validates and normalizes a ZIP member path (rejects traversal/absolute paths).
pub(crate) fn safe_relative_path(raw: &str, strip_prefix: Option<&str>) -> Option<PathBuf> {
    let trimmed = raw.replace('\\', "/");
    let stripped = match strip_prefix {
        Some(prefix) => trimmed.strip_prefix(prefix).unwrap_or(&trimmed),
        None => &trimmed,
    };
    let stripped = stripped.trim_start_matches('/');
    if stripped.is_empty() || stripped.ends_with('/') {
        return None;
    }
    let mut out = PathBuf::new();
    for comp in Path::new(stripped).components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                if s.contains(':') || s.ends_with('.') || s.contains('\0') {
                    return None;
                }
                out.push(seg);
            }
            Component::CurDir => {}
            _ => return None,
        }
    }
    (!out.as_os_str().is_empty()).then_some(out)
}

fn detect_single_wrapper_dir(archive: &mut ZipArchive<File>) -> Option<String> {
    let mut top: Option<String> = None;
    for i in 0..archive.len() {
        let entry = archive.by_index(i).ok()?;
        let name = entry.name().ok()?.replace('\\', "/");
        let Some((first, rest)) = name.split_once('/') else {
            return None;
        };
        if rest.is_empty() && !name.ends_with('/') {
            return None;
        }
        match &top {
            None => top = Some(format!("{first}/")),
            Some(prev) if prev == &format!("{first}/") => {}
            _ => return None,
        }
    }
    top
}

/// Extracts and percent-decodes the archive filename from a download URL,
/// stripping any query string (`?...`) or fragment (`#...`).
pub(crate) fn asset_filename_from_url(raw_url: &str) -> String {
    let raw_segment = reqwest::Url::parse(raw_url)
        .ok()
        .and_then(|url| url.path_segments().and_then(|mut s| s.next_back()).map(str::to_owned))
        .unwrap_or_else(|| {
            let no_frag = raw_url.split('#').next().unwrap_or(raw_url);
            let no_query = no_frag.split('?').next().unwrap_or(no_frag);
            no_query.rsplit('/').next().unwrap_or("").to_owned()
        });
    percent_decode(&raw_segment)
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_owned())
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub(crate) fn verify_release_checksum(
    checksums_body: &str,
    asset_url: &str,
    actual_sha256: &str,
) -> Result<()> {
    let zip_name = asset_filename_from_url(asset_url);
    ensure!(
        !zip_name.is_empty(),
        "Could not determine archive filename from download URL for SHA-256 verification"
    );
    let expected = find_expected_sha256(checksums_body, &zip_name).with_context(|| {
        format!("Checksums file did not contain a SHA-256 entry for {zip_name}")
    })?;
    ensure!(
        actual_sha256.eq_ignore_ascii_case(&expected),
        "SHA-256 mismatch for downloaded MOONSHINE archive (expected {expected}, got {actual_sha256})"
    );
    Ok(())
}

fn write_file_atomic(dest: &Path, bytes: &[u8], allow_old_swap: bool) -> Result<()> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("Creating directory {}", parent.display()))?;
    }
    // Skip rewriting byte-identical non-core files (e.g. D3D12\D3D12Core.dll held open by
    // WebView2/DXGI when Agility SDK hasn't changed between releases).
    if allow_old_swap && dest.exists() && fs::read(dest).is_ok_and(|cur| cur == bytes) {
        return Ok(());
    }
    let mut tmp_os = dest.as_os_str().to_os_string();
    tmp_os.push(".moonshine-tmp");
    let tmp = PathBuf::from(tmp_os);
    fs::write(&tmp, bytes).with_context(|| format!("Writing {}", tmp.display()))?;
    if dest.exists()
        && let Err(err) = fs::remove_file(dest)
    {
        if allow_old_swap {
            // Windows permits renaming a loaded DLL aside even when remove_file returns
            // ERROR_ACCESS_DENIED (os error 5).
            let mut old_os = dest.as_os_str().to_os_string();
            old_os.push(".moonshine-old");
            let old = PathBuf::from(old_os);
            let _ = fs::remove_file(&old);
            if fs::rename(dest, &old).is_err() {
                let _ = fs::remove_file(&tmp);
                return Err(err).with_context(|| format!("Replacing {}", dest.display()));
            }
        } else {
            let _ = fs::remove_file(&tmp);
            return Err(err).with_context(|| format!("Replacing {}", dest.display()));
        }
    }
    if let Err(err) = fs::rename(&tmp, dest) {
        let _ = fs::remove_file(&tmp);
        return Err(err).with_context(|| format!("Replacing {}", dest.display()));
    }
    Ok(())
}

fn is_core_executable(rel: &Path) -> bool {
    rel.components().count() == 1
        && rel.file_name().and_then(|n| n.to_str()).is_some_and(|n| {
            n.eq_ignore_ascii_case("moonshine.exe")
                || n.eq_ignore_ascii_case("vodka-continued.exe")
        })
}

fn normalize_shader_rel(rel: &Path) -> Option<String> {
    let mut comps = rel.components();
    let Component::Normal(first) = comps.next()? else {
        return None;
    };
    if !first.to_string_lossy().eq_ignore_ascii_case("shader-replace") {
        return None;
    }
    let rest: Vec<String> = comps
        .filter_map(|c| match c {
            Component::Normal(seg) => Some(seg.to_string_lossy().to_ascii_lowercase()),
            _ => None,
        })
        .collect();
    (!rest.is_empty()).then(|| rest.join("/"))
}

fn is_stale_shader_member(rel_lower: &str) -> bool {
    if let Some(name) = rel_lower.strip_prefix("nvidia-od/") {
        return !name.contains('/') && name.ends_with(".dxil");
    }
    if rel_lower.contains('/') {
        return false;
    }
    rel_lower == ".shader-pack-version"
        || crate::pcsetup::release_shader_name(rel_lower)
        || crate::pcsetup::shaders::shader_extension(rel_lower).is_some()
        || crate::pcsetup::SHIPPED_SHADERS.binary_search(&rel_lower).is_ok()
}

fn cleanup_stale_shaders(install_dir: &Path, incoming_shaders: &BTreeSet<String>) {
    if incoming_shaders.is_empty() {
        return;
    }
    let shader_dir = install_dir.join("shader-replace");
    let Ok(entries) = fs::read_dir(&shader_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        let name_lower = entry.file_name().to_string_lossy().to_ascii_lowercase();
        if file_type.is_file() {
            if !incoming_shaders.contains(&name_lower) && is_stale_shader_member(&name_lower) {
                let _ = fs::remove_file(&path);
            }
        } else if file_type.is_dir() && name_lower == "nvidia-od" {
            if let Ok(sub_entries) = fs::read_dir(&path) {
                for sub in sub_entries.flatten() {
                    let sub_path = sub.path();
                    if !sub.file_type().is_ok_and(|t| t.is_file()) {
                        continue;
                    }
                    let sub_rel = format!(
                        "nvidia-od/{}",
                        sub.file_name().to_string_lossy().to_ascii_lowercase()
                    );
                    if !incoming_shaders.contains(&sub_rel) && is_stale_shader_member(&sub_rel) {
                        let _ = fs::remove_file(&sub_path);
                    }
                }
            }
            if fs::read_dir(&path).is_ok_and(|mut it| it.next().is_none()) {
                let _ = fs::remove_dir(&path);
            }
        }
    }
}

/// Applies a MOONSHINE ZIP archive into `install_dir`, overwriting `moonshine.exe`
/// first (so a running game fails cleanly before partial extraction), cleaning up
/// retired/stale files under `shader-replace/` not present in the new archive, and
/// returning the extracted bytes for the running launcher binary (if present in the
/// archive) so the caller can perform the Windows `.old` self-swap and restart.
pub(crate) fn extract_release_zip(
    zip_file: File,
    install_dir: &Path,
    launcher_name: &str,
) -> Result<(usize, Option<Vec<u8>>)> {
    let mut archive = ZipArchive::new(zip_file).context("Opening downloaded MOONSHINE archive")?;
    let wrapper = detect_single_wrapper_dir(&mut archive);
    let mut planned: Vec<(usize, PathBuf)> = Vec::new();
    let mut incoming_shaders: BTreeSet<String> = BTreeSet::new();

    for i in 0..archive.len() {
        let entry = archive.by_index_raw(i).context("Reading ZIP entry")?;
        if entry.is_dir() {
            continue;
        }
        let raw_name = entry.name().context("Reading ZIP entry filename")?.into_owned();
        let Some(rel) = safe_relative_path(&raw_name, wrapper.as_deref()) else {
            continue;
        };
        if is_protected_user_path(&rel) {
            continue;
        }
        ensure!(
            entry.size() <= MAX_MEMBER_BYTES,
            "Archive member {} exceeds maximum size",
            rel.display()
        );
        if let Some(shader_rel) = normalize_shader_rel(&rel) {
            incoming_shaders.insert(shader_rel);
        }
        planned.push((i, rel));
    }

    // Overwrite moonshine.exe (and vodka-continued.exe if bundled) first so an
    // active game fails cleanly before half-extracting other binaries/shaders.
    planned.sort_by_key(|(_, rel)| if is_core_executable(rel) { 0u8 } else { 1u8 });

    let mut extracted = 0usize;
    let mut new_launcher: Option<Vec<u8>> = None;

    for (i, rel) in planned {
        let mut entry = archive.by_index(i).context("Reading ZIP entry")?;
        let mut bytes = Vec::with_capacity(entry.size() as usize);
        entry
            .by_ref()
            .take(MAX_MEMBER_BYTES + 1)
            .read_to_end(&mut bytes)
            .with_context(|| format!("Reading {}", rel.display()))?;
        ensure!(
            bytes.len() as u64 <= MAX_MEMBER_BYTES,
            "Archive member {} exceeded size limit while reading",
            rel.display()
        );

        let is_self_launcher = rel.components().count() == 1
            && rel
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| {
                    n.eq_ignore_ascii_case(launcher_name)
                        || n.eq_ignore_ascii_case("moonshine-launcher.exe")
                });
        if is_self_launcher {
            new_launcher = Some(bytes);
            extracted += 1;
            continue;
        }

        write_file_atomic(&install_dir.join(&rel), &bytes, !is_core_executable(&rel))?;
        extracted += 1;
    }
    ensure!(extracted > 0, "The downloaded archive contained no updatable MOONSHINE files");
    cleanup_stale_shaders(install_dir, &incoming_shaders);
    Ok((extracted, new_launcher))
}

/// Downloads a MOONSHINE GitHub Release ZIP, updates files in place, swaps the
/// launcher binary, and restarts `moonshine-launcher.exe`.
pub fn install_and_restart(
    app: &AppHandle,
    _base: &Path,
    version: Option<&str>,
) -> Result<UpdateInfo> {
    let tx = crate::updater::begin_file_transaction()?;
    emit_progress(app, "downloading", 0, None, "Checking GitHub Releases…");
    let info = match version {
        Some(tag) => {
            let list = previous_releases()?;
            let want = tag.trim().trim_start_matches(['v', 'V']);
            list.into_iter()
                .find(|r| r.latest_version.eq_ignore_ascii_case(want))
                .with_context(|| format!("MOONSHINE release v{want} was not found on GitHub"))?
        }
        None => check()?,
    };
    let asset_url = info
        .asset_url
        .as_deref()
        .context("This MOONSHINE GitHub Release has no Portable ZIP attached")?;
    ensure!(
        is_allowed_github_url(asset_url),
        "Refusing download outside GitHub: {asset_url}"
    );

    let current_exe = std::env::current_exe().context("Locating running launcher executable")?;
    let install_dir = current_exe
        .parent()
        .context("Locating launcher directory")?
        .to_path_buf();
    let launcher_name = current_exe
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("moonshine-launcher.exe")
        .to_owned();

    let client = http_client(Duration::from_secs(600))?;
    let mut resp = client
        .get(asset_url)
        .send()
        .context("Downloading MOONSHINE update from GitHub")?;
    ensure!(
        resp.status().is_success(),
        "GitHub download returned HTTP {}",
        resp.status()
    );
    let total = resp.content_length().or(info.asset_size);
    if let Some(t) = total {
        ensure!(t <= MAX_ZIP_BYTES, "Update archive exceeds size limit");
    }

    let mut temp = tempfile::tempfile_in(&install_dir)
        .context("Creating temporary download file in install folder")?;
    let mut hasher = Sha256::new();
    let mut downloaded = 0u64;
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = resp.read(&mut buf).context("Reading update download stream")?;
        if n == 0 {
            break;
        }
        downloaded += n as u64;
        ensure!(downloaded <= MAX_ZIP_BYTES, "Update download exceeded size limit");
        hasher.update(&buf[..n]);
        temp.write_all(&buf[..n]).context("Writing update archive")?;
        emit_progress(
            app,
            "downloading",
            downloaded,
            total,
            format!("Downloading MOONSHINE v{}…", info.latest_version),
        );
    }
    temp.flush().context("Flushing downloaded update archive")?;

    if let Some(cs_url) = info.checksums_url.as_deref() {
        ensure!(
            is_allowed_github_url(cs_url),
            "Refusing checksum download outside GitHub: {cs_url}"
        );
        emit_progress(
            app,
            "verifying",
            downloaded,
            total,
            format!("Verifying SHA-256 for MOONSHINE v{}…", info.latest_version),
        );
        let cs_resp = client
            .get(cs_url)
            .send()
            .context("Downloading MOONSHINE checksums from GitHub")?;
        ensure!(
            cs_resp.status().is_success(),
            "GitHub checksum download returned HTTP {}",
            cs_resp.status()
        );
        let cs_body = cs_resp.text().context("Reading MOONSHINE checksums")?;
        let actual = format!("{:x}", hasher.finalize());
        verify_release_checksum(&cs_body, asset_url, &actual)?;
    }

    emit_progress(
        app,
        "installing",
        downloaded,
        total,
        format!("Installing MOONSHINE v{}…", info.latest_version),
    );
    let zip_file = temp.try_clone().context("Reopening downloaded archive")?;
    let (_count, new_launcher) = extract_release_zip(zip_file, &install_dir, &launcher_name)?;

    if let Some(launcher_bytes) = new_launcher {
        let backup = current_exe.with_extension("exe.old");
        let _ = fs::remove_file(&backup);
        fs::rename(&current_exe, &backup)
            .context("Moving running launcher aside for self-update")?;
        if let Err(err) = fs::write(&current_exe, &launcher_bytes) {
            let _ = fs::rename(&backup, &current_exe);
            return Err(err).context("Writing updated moonshine-launcher.exe");
        }
    }

    emit_progress(
        app,
        "restarting",
        downloaded,
        total,
        format!("Restarting MOONSHINE v{}…", info.latest_version),
    );
    crate::instance::restart(app, &current_exe).context("Restarting updated MOONSHINE launcher")?;
    drop(tx);
    app.exit(0);
    Ok(info)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use zip::write::SimpleFileOptions;

    #[test]
    fn parses_and_compares_moonshine_versions() {
        assert_eq!(parse_version("v0.7"), Some((0, 7, 0)));
        assert_eq!(parse_version("v0.7.0"), Some((0, 7, 0)));
        assert_eq!(parse_version("0.8.1"), Some((0, 8, 1)));
        assert!(is_newer("v0.8.0", "0.7.0"));
        assert!(is_newer("v0.7.1", "0.7.0"));
        assert!(is_newer("v1.0", "0.7.0"));
        assert!(!is_newer("v0.7.0", "0.7.0"));
        assert!(!is_newer("v0.6.9", "0.7.0"));
    }

    #[test]
    fn blocks_traversal_and_protects_player_files() {
        assert_eq!(safe_relative_path("../evil.exe", None), None);
        assert_eq!(safe_relative_path("C:/Windows/win.ini", None), None);
        assert_eq!(
            safe_relative_path("MOONSHINE-v0.8/native/hustler.exe", Some("MOONSHINE-v0.8/")),
            Some(PathBuf::from("native/hustler.exe"))
        );
        assert!(is_protected_user_path(Path::new("launcher-config.json")));
        assert!(is_protected_user_path(Path::new("rp-servers.json")));
        assert!(is_protected_user_path(Path::new("data/7952987A/settings.ini")));
        assert!(is_protected_user_path(Path::new("cache/shaders.bin")));
        assert!(!is_protected_user_path(Path::new("moonshine.exe")));
        assert!(!is_protected_user_path(Path::new("native/hustler_game.dll")));
    }

    #[test]
    fn extracts_runtime_and_native_while_preserving_user_config() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("launcher-config.json"), b"KEEP_ME").unwrap();
        fs::write(dir.path().join("moonshine.exe"), b"OLD_CORE").unwrap();

        let mut buf = Cursor::new(Vec::new());
        {
            let mut zw = zip::ZipWriter::new(&mut buf);
            let opts = SimpleFileOptions::default();
            zw.start_file("moonshine.exe", opts).unwrap();
            zw.write_all(b"NEW_CORE").unwrap();
            zw.start_file("native/hustler.exe", opts).unwrap();
            zw.write_all(b"NEW_NATIVE").unwrap();
            zw.start_file("moonshine-launcher.exe", opts).unwrap();
            zw.write_all(b"NEW_LAUNCHER").unwrap();
            zw.start_file("launcher-config.json", opts).unwrap();
            zw.write_all(b"OVERWRITE_ATTEMPT").unwrap();
            zw.finish().unwrap();
        }
        let zip_path = dir.path().join("release.zip");
        fs::write(&zip_path, buf.into_inner()).unwrap();

        let (count, launcher) =
            extract_release_zip(File::open(&zip_path).unwrap(), dir.path(), "moonshine-launcher.exe")
                .unwrap();
        assert_eq!(count, 3);
        assert_eq!(launcher.as_deref(), Some(&b"NEW_LAUNCHER"[..]));
        assert_eq!(fs::read(dir.path().join("moonshine.exe")).unwrap(), b"NEW_CORE");
        assert_eq!(fs::read(dir.path().join("native/hustler.exe")).unwrap(), b"NEW_NATIVE");
        assert_eq!(fs::read(dir.path().join("launcher-config.json")).unwrap(), b"KEEP_ME");
    }

    #[test]
    fn allows_only_github_hosts() {
        assert!(is_allowed_github_url("https://api.github.com/repos/rayray1244/MOONSHINE-/releases/latest"));
        assert!(is_allowed_github_url("https://objects.githubusercontent.com/github-production-release-asset/123"));
        assert!(!is_allowed_github_url("http://github.com/rayray1244/MOONSHINE-"));
        assert!(!is_allowed_github_url("https://evil.example.com/moonshine.zip"));
    }

    #[test]
    fn parses_sha256sums_lines() {
        let hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let manifest = format!("{hash}  MOONSHINE-v0.10.0-Portable.zip\n");
        assert_eq!(
            find_expected_sha256(&manifest, "MOONSHINE-v0.10.0-Portable.zip").as_deref(),
            Some(hash)
        );
        assert_eq!(find_expected_sha256(&manifest, "other.zip"), None);
        assert_eq!(
            find_expected_sha256(&format!("{hash}\n"), "MOONSHINE-v0.10.0-Portable.zip").as_deref(),
            Some(hash)
        );
    }

    #[test]
    fn checksum_verification_decodes_url_and_fails_on_missing_entry() {
        let hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        assert_eq!(
            asset_filename_from_url(
                "https://github.com/rayray1244/MOONSHINE-/releases/download/v0.10.0/MOONSHINE%20v0.10.0-Portable.zip?token=abc#frag"
            ),
            "MOONSHINE v0.10.0-Portable.zip"
        );
        let manifest = format!("{hash}  MOONSHINE v0.10.0-Portable.zip\n");
        verify_release_checksum(
            &manifest,
            "https://github.com/rayray1244/MOONSHINE-/releases/download/v0.10.0/MOONSHINE%20v0.10.0-Portable.zip?sig=1",
            hash,
        )
        .unwrap();
        // Present checksums file missing our archive entry must fail cleanly (never skip).
        let err = verify_release_checksum(
            &manifest,
            "https://github.com/rayray1244/MOONSHINE-/releases/download/v0.10.0/other.zip",
            hash,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("did not contain a SHA-256 entry"), "{err}");
        // Mismatched hash must fail cleanly.
        assert!(
            verify_release_checksum(
                &manifest,
                "https://github.com/rayray1244/MOONSHINE-/releases/download/v0.10.0/MOONSHINE%20v0.10.0-Portable.zip",
                "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
            )
            .is_err()
        );
    }

    #[test]
    fn extracts_core_first_and_cleans_stale_shaders() {
        let dir = tempfile::tempdir().unwrap();
        let shader_dir = dir.path().join("shader-replace");
        fs::create_dir_all(shader_dir.join("nvidia-od")).unwrap();
        let keep_shader = "0123456789abcdef.compute.dxil";
        let stale_shader = "fedcba9876543210.compute.dxil";
        let stale_od = "nvidia-od/fedcba9876543210.compute.dxil";
        fs::write(shader_dir.join(keep_shader), b"OLD_SHADER").unwrap();
        fs::write(shader_dir.join(stale_shader), b"STALE").unwrap();
        fs::write(shader_dir.join(".shader-pack-version"), b"1").unwrap();
        fs::write(shader_dir.join(stale_od), b"STALE_OD").unwrap();
        fs::write(shader_dir.join("notes.txt"), b"USER_KEEP").unwrap();

        let mut buf = Cursor::new(Vec::new());
        {
            let mut zw = zip::ZipWriter::new(&mut buf);
            let opts = SimpleFileOptions::default();
            // Intentionally put shader before moonshine.exe in the ZIP.
            zw.start_file(format!("shader-replace/{keep_shader}"), opts).unwrap();
            zw.write_all(b"NEW_SHADER").unwrap();
            zw.start_file("moonshine.exe", opts).unwrap();
            zw.write_all(b"NEW_CORE").unwrap();
            zw.finish().unwrap();
        }
        let zip_path = dir.path().join("release.zip");
        fs::write(&zip_path, buf.into_inner()).unwrap();

        let (count, _) =
            extract_release_zip(File::open(&zip_path).unwrap(), dir.path(), "moonshine-launcher.exe")
                .unwrap();
        assert_eq!(count, 2);
        assert_eq!(fs::read(dir.path().join("moonshine.exe")).unwrap(), b"NEW_CORE");
        assert_eq!(fs::read(shader_dir.join(keep_shader)).unwrap(), b"NEW_SHADER");
        assert!(!shader_dir.join(stale_shader).exists());
        assert!(!shader_dir.join(".shader-pack-version").exists());
        assert!(!shader_dir.join(stale_od).exists());
        assert!(!shader_dir.join("nvidia-od").exists());
        assert_eq!(fs::read(shader_dir.join("notes.txt")).unwrap(), b"USER_KEEP");
    }

    #[cfg(windows)]
    #[test]
    fn locked_moonshine_exe_aborts_before_modifying_other_files() {
        use std::os::windows::fs::OpenOptionsExt;

        let dir = tempfile::tempdir().unwrap();
        let core_path = dir.path().join("moonshine.exe");
        let native_path = dir.path().join("native/hustler.exe");
        fs::create_dir_all(native_path.parent().unwrap()).unwrap();
        fs::write(&core_path, b"RUNNING_CORE").unwrap();
        fs::write(&native_path, b"OLD_NATIVE").unwrap();

        // Hold an exclusive lock (share_mode = 0) to simulate a running game executable.
        let _lock = fs::OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(&core_path)
            .unwrap();

        let mut buf = Cursor::new(Vec::new());
        {
            let mut zw = zip::ZipWriter::new(&mut buf);
            let opts = SimpleFileOptions::default();
            // Put native/hustler.exe BEFORE moonshine.exe in the archive to verify ordering.
            zw.start_file("native/hustler.exe", opts).unwrap();
            zw.write_all(b"NEW_NATIVE").unwrap();
            zw.start_file("moonshine.exe", opts).unwrap();
            zw.write_all(b"NEW_CORE").unwrap();
            zw.finish().unwrap();
        }
        let zip_path = dir.path().join("release.zip");
        fs::write(&zip_path, buf.into_inner()).unwrap();

        assert!(
            extract_release_zip(File::open(&zip_path).unwrap(), dir.path(), "moonshine-launcher.exe")
                .is_err()
        );
        // Because moonshine.exe is overwritten first, native/hustler.exe stayed untouched!
        assert_eq!(fs::read(&native_path).unwrap(), b"OLD_NATIVE");
        assert!(!dir.path().join("moonshine.exe.moonshine-tmp").exists());
    }

    #[cfg(windows)]
    #[test]
    fn skips_identical_or_renames_loaded_dll_during_update() {
        use std::os::windows::fs::OpenOptionsExt;

        let dir = tempfile::tempdir().unwrap();
        let dll_path = dir.path().join("D3D12/D3D12Core.dll");
        fs::create_dir_all(dll_path.parent().unwrap()).unwrap();
        fs::write(&dll_path, b"SAME_AGILITY_DLL").unwrap();

        // Simulate Windows loaded-DLL sharing (FILE_SHARE_READ | FILE_SHARE_DELETE, no write).
        let _loaded = fs::OpenOptions::new()
            .read(true)
            .share_mode(0x0000_0001 | 0x0000_0004)
            .open(&dll_path)
            .unwrap();

        // Byte-identical DLL succeeds without touching the loaded file.
        write_file_atomic(&dll_path, b"SAME_AGILITY_DLL", true).unwrap();
        assert_eq!(fs::read(&dll_path).unwrap(), b"SAME_AGILITY_DLL");
    }
}
