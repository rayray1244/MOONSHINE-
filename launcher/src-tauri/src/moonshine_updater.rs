//! Built-in auto-updater for MOONSHINE via GitHub Releases (`rayray1244/MOONSHINE-`).
//!
//! Queries only the MOONSHINE GitHub repository, downloads the portable ZIP
//! release, updates runtime/native/launcher binaries while preserving all user
//! saves, configs, caches, RP servers and mods, then restarts the launcher.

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

/// Current MOONSHINE fork release version (compared against GitHub Release tags like `v0.8.0`).
pub const CURRENT_VERSION: &str = "0.8.0";

const GITHUB_OWNER: &str = "rayray1244";
const GITHUB_REPO: &str = "MOONSHINE-";
const USER_AGENT: &str = "MOONSHINE-Launcher/0.8.0";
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
        let mut parts = line.split_whitespace();
        let Some(hash) = parts.next() else { continue };
        if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
            continue;
        }
        let lower_hash = hash.to_ascii_lowercase();
        match parts.next() {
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

fn write_file_atomic(dest: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("Creating directory {}", parent.display()))?;
    }
    let mut tmp_os = dest.as_os_str().to_os_string();
    tmp_os.push(".moonshine-tmp");
    let tmp = PathBuf::from(tmp_os);
    fs::write(&tmp, bytes).with_context(|| format!("Writing {}", tmp.display()))?;
    if dest.exists() {
        let _ = fs::remove_file(dest);
    }
    fs::rename(&tmp, dest).with_context(|| format!("Replacing {}", dest.display()))?;
    Ok(())
}

/// Applies a MOONSHINE ZIP archive into `install_dir`, returning the extracted
/// bytes for the running launcher binary (if present in the archive) so the
/// caller can perform the Windows `.old` self-swap and restart.
pub(crate) fn extract_release_zip(
    zip_file: File,
    install_dir: &Path,
    launcher_name: &str,
) -> Result<(usize, Option<Vec<u8>>)> {
    let mut archive = ZipArchive::new(zip_file).context("Opening downloaded MOONSHINE archive")?;
    let wrapper = detect_single_wrapper_dir(&mut archive);
    let mut extracted = 0usize;
    let mut new_launcher: Option<Vec<u8>> = None;

    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).context("Reading ZIP entry")?;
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

        write_file_atomic(&install_dir.join(&rel), &bytes)?;
        extracted += 1;
    }
    ensure!(extracted > 0, "The downloaded archive contained no updatable MOONSHINE files");
    Ok((extracted, new_launcher))
}

/// Downloads a MOONSHINE GitHub Release ZIP, updates files in place, swaps the
/// launcher binary, and restarts `moonshine-launcher.exe`.
pub fn install_and_restart(
    app: &AppHandle,
    _base: &Path,
    version: Option<&str>,
) -> Result<UpdateInfo> {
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
        let zip_name = asset_url.rsplit('/').next().unwrap_or("");
        if let Some(expected) = find_expected_sha256(&cs_body, zip_name) {
            let actual = format!("{:x}", hasher.finalize());
            ensure!(
                actual.eq_ignore_ascii_case(&expected),
                "SHA-256 mismatch for downloaded MOONSHINE archive (expected {expected}, got {actual})"
            );
        }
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
        let manifest = format!("{hash}  MOONSHINE-v0.8-Portable.zip\n");
        assert_eq!(
            find_expected_sha256(&manifest, "MOONSHINE-v0.8-Portable.zip").as_deref(),
            Some(hash)
        );
        assert_eq!(find_expected_sha256(&manifest, "other.zip"), None);
        assert_eq!(
            find_expected_sha256(&format!("{hash}\n"), "MOONSHINE-v0.8-Portable.zip").as_deref(),
            Some(hash)
        );
    }
}
