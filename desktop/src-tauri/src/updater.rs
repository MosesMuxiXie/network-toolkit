//! network-toolkit in-app updater.
//!
//! The UI thread must stay responsive while GitHub is queried or an installer is
//! downloaded. Tauri commands are therefore async and move all blocking work to
//! `spawn_blocking`; progress is polled from the lock-protected snapshot below
//! (no GUI types are referenced here so these functions remain unit-testable).
//!
//! The installer command is deliberately narrow: production builds accept only
//! an HTTPS NSIS x64 setup asset from this repository's official GitHub release
//! path, whose tag/version is newer than this binary and whose bytes match the
//! expected SHA-256 digest supplied by the release metadata.

use serde::Serialize;
use std::cmp::Ordering;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;

#[cfg(windows)]
use std::os::windows::process::CommandExt;
#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

const GH_OWNER: &str = "MosesMuxiXie";
const GH_REPO: &str = "network-toolkit";
const GH_REPO_URL: &str = "https://github.com/MosesMuxiXie/network-toolkit";
const GH_API_LATEST: &str =
    "https://api.github.com/repos/MosesMuxiXie/network-toolkit/releases/latest";
const GH_RELEASES_LATEST: &str = "https://github.com/MosesMuxiXie/network-toolkit/releases/latest";
const OFFICIAL_DOWNLOAD_PREFIX: &str =
    "https://github.com/MosesMuxiXie/network-toolkit/releases/download/";

/// Release notes are shown in a compact panel; cap by characters, not bytes.
const UPDATE_NOTES_MAX: usize = 8000;
/// Checksums manifests are tiny. Bound what is fed to the line parser.
const CHECKSUM_MANIFEST_MAX_CHARS: usize = 256 * 1024;
/// Unauthenticated GitHub API allows 60 requests/hour. Automatic checks reuse
/// a fresh success; an explicit button press always bypasses this cache.
const UPDATE_CACHE_TTL: std::time::Duration = std::time::Duration::from_secs(600);
const UPDATE_PROGRESS_STEP: u64 = 128 * 1024;
pub const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateAsset {
    pub name: String,
    pub size: u64,
    pub url: String,
    pub digest: String,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateInfo {
    pub has_update: bool,
    pub current: String,
    pub latest: String,
    pub notes: String,
    pub published_at: String,
    pub html_url: String,
    pub assets: Vec<UpdateAsset>,
    /// `api` (full release metadata) or `redirect` (HEAD fallback).
    pub source: String,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateProgress {
    pub downloaded: u64,
    pub total: u64,
    pub percent: f64,
    /// idle | preparing | downloading | verifying | launching | done | cancelled | error
    pub stage: String,
    pub message: String,
}

impl Default for UpdateProgress {
    fn default() -> Self {
        Self {
            downloaded: 0,
            total: 0,
            percent: 0.0,
            stage: "idle".to_string(),
            message: String::new(),
        }
    }
}

// ---------------------------------------------------------------------------
// Semantic Versioning 2.0.0 (build metadata ignored for precedence)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
enum PreIdentifier {
    Numeric(u64),
    Alpha(String),
}

impl Ord for PreIdentifier {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Self::Numeric(a), Self::Numeric(b)) => a.cmp(b),
            (Self::Numeric(_), Self::Alpha(_)) => Ordering::Less,
            (Self::Alpha(_), Self::Numeric(_)) => Ordering::Greater,
            // Identifiers are ASCII; byte order is the SemVer lexical order.
            (Self::Alpha(a), Self::Alpha(b)) => a.as_bytes().cmp(b.as_bytes()),
        }
    }
}

impl PartialOrd for PreIdentifier {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// Parsed SemVer. A single leading `v`/`V` is accepted for Git tags. The three
/// numeric components are mandatory, as are the leading-zero rules of SemVer.
#[derive(Debug, Clone, PartialEq, Eq)]
struct SemVersion {
    major: u64,
    minor: u64,
    patch: u64,
    pre: Vec<PreIdentifier>,
}

impl SemVersion {
    fn parse(input: &str) -> Option<Self> {
        let text = input.trim();
        let text = text
            .strip_prefix('v')
            .or_else(|| text.strip_prefix('V'))
            .unwrap_or(text);
        if text.is_empty() {
            return None;
        }

        let (without_build, build) = match text.split_once('+') {
            Some((left, right)) => (left, Some(right)),
            None => (text, None),
        };
        if let Some(build) = build {
            if build.is_empty() || build.split('.').any(|part| !valid_identifier_chars(part)) {
                return None;
            }
        }

        let (core, prerelease) = match without_build.split_once('-') {
            Some((left, right)) => (left, Some(right)),
            None => (without_build, None),
        };
        let mut numbers = core.split('.');
        let major = parse_numeric_identifier(numbers.next()?)?;
        let minor = parse_numeric_identifier(numbers.next()?)?;
        let patch = parse_numeric_identifier(numbers.next()?)?;
        if numbers.next().is_some() {
            return None;
        }

        let mut pre = Vec::new();
        if let Some(raw) = prerelease {
            if raw.is_empty() {
                return None;
            }
            for part in raw.split('.') {
                if !valid_identifier_chars(part) {
                    return None;
                }
                if part.bytes().all(|b| b.is_ascii_digit()) {
                    pre.push(PreIdentifier::Numeric(parse_numeric_identifier(part)?));
                } else {
                    pre.push(PreIdentifier::Alpha(part.to_string()));
                }
            }
        }

        Some(Self {
            major,
            minor,
            patch,
            pre,
        })
    }

    fn core(&self) -> String {
        format!("{}.{}.{}", self.major, self.minor, self.patch)
    }

    fn is_prerelease(&self) -> bool {
        !self.pre.is_empty()
    }
}

fn valid_identifier_chars(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

fn parse_numeric_identifier(value: &str) -> Option<u64> {
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if value.len() > 1 && value.starts_with('0') {
        return None;
    }
    value.parse::<u64>().ok()
}

impl Ord for SemVersion {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self.major, self.minor, self.patch).cmp(&(other.major, other.minor, other.patch)) {
            Ordering::Equal => match (self.pre.is_empty(), other.pre.is_empty()) {
                (true, true) => Ordering::Equal,
                (true, false) => Ordering::Greater,
                (false, true) => Ordering::Less,
                (false, false) => {
                    for (a, b) in self.pre.iter().zip(other.pre.iter()) {
                        let ordering = a.cmp(b);
                        if ordering != Ordering::Equal {
                            return ordering;
                        }
                    }
                    self.pre.len().cmp(&other.pre.len())
                }
            },
            ordering => ordering,
        }
    }
}

impl PartialOrd for SemVersion {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// Pure SemVer precedence comparison (used by unit tests and below).
fn is_newer_version(latest: &str, current: &str) -> bool {
    match (SemVersion::parse(latest), SemVersion::parse(current)) {
        (Some(latest), Some(current)) => latest > current,
        _ => false,
    }
}

/// The in-app stable channel only offers a final release, never a prerelease,
/// even if a tag with a prerelease suffix was accidentally published as latest.
fn is_offered_stable_update(latest: &str, current: &str) -> bool {
    match (SemVersion::parse(latest), SemVersion::parse(current)) {
        (Some(parsed_latest), Some(_)) => {
            !parsed_latest.is_prerelease() && is_newer_version(latest, current)
        }
        _ => false,
    }
}

fn truncate_notes(s: &str) -> String {
    if s.chars().count() <= UPDATE_NOTES_MAX {
        return s.to_string();
    }
    let mut out: String = s.chars().take(UPDATE_NOTES_MAX).collect();
    out.push_str("\n…（更新说明过长，已截断）");
    out
}

// ---------------------------------------------------------------------------
// Trusted release asset policy
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
struct OfficialReleaseAsset {
    version: SemVersion,
    file_name: String,
}

fn safe_release_file_name(name: &str) -> bool {
    if name.is_empty() || name.len() > 240 || name.ends_with('.') {
        return false;
    }
    let mut bytes = name.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    first.is_ascii_alphanumeric()
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
}

/// Recognize only canonical assets under this repository's official release
/// download path. No userinfo, port, query, fragment, percent-encoding, CDN
/// host, alternate repository, or non-canonical tag is accepted.
fn parse_official_release_asset(url: &str) -> Option<OfficialReleaseAsset> {
    if url.len() > 2048 || url.bytes().any(|b| b.is_ascii_control() || b == b' ') {
        return None;
    }
    if url.contains(['?', '#', '%', '\\']) {
        return None;
    }
    let rest = url.strip_prefix(OFFICIAL_DOWNLOAD_PREFIX)?;
    let mut parts = rest.split('/');
    let tag = parts.next()?;
    let file_name = parts.next()?;
    if parts.next().is_some() || !safe_release_file_name(file_name) {
        return None;
    }
    let version = SemVersion::parse(tag)?;
    // Official tags are exactly v<major>.<minor>.<patch>, final releases only.
    if version.is_prerelease() || tag != format!("v{}", version.core()) {
        return None;
    }
    Some(OfficialReleaseAsset {
        version,
        file_name: file_name.to_string(),
    })
}

/// Production installer policy: official repository + newer final SemVer +
/// Tauri's x64 NSIS setup filename whose version agrees with the release tag.
/// MSI, portable ZIP, checksums, arbitrary EXEs and downgrades are all rejected.
fn official_nsis_installer_asset(url: &str) -> Result<OfficialReleaseAsset, String> {
    let asset = parse_official_release_asset(url).ok_or_else(|| {
        "更新包地址不受信任：只允许官方 network-toolkit GitHub Release 的正式版资产".to_string()
    })?;
    let lower = asset.file_name.to_ascii_lowercase();
    let stem = lower.strip_suffix("_x64-setup.exe").ok_or_else(|| {
        "更新包类型不受支持：只允许官方 NSIS x64 安装器（*_x64-setup.exe）".to_string()
    })?;
    let version_suffix = format!("_{}", asset.version.core());
    let product = stem
        .strip_suffix(&version_suffix)
        .ok_or_else(|| "安装器文件名与发布版本不一致，已拒绝下载".to_string())?;
    if product.is_empty()
        || !product
            .as_bytes()
            .first()
            .is_some_and(|b| b.is_ascii_alphanumeric())
        || !product
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
    {
        return Err("安装器文件名前缀不合法，已拒绝下载".to_string());
    }

    let current = SemVersion::parse(APP_VERSION)
        .ok_or_else(|| "当前应用版本不是有效的 SemVer".to_string())?;
    if !(asset.version > current) {
        return Err(format!(
            "只允许安装高于当前版本 v{} 的正式版更新（资产版本 v{}）",
            current.core(),
            asset.version.core()
        ));
    }
    Ok(asset)
}

/// Parse the Location returned by `/releases/latest`; only a canonical final
/// release tag redirect of this repository is accepted for the fallback.
fn tag_from_official_release_redirect(location: &str) -> Option<String> {
    let location = location.trim().trim_end_matches('/');
    let rest = location
        .strip_prefix("https://github.com/")
        .or_else(|| location.strip_prefix('/'))?;
    if rest.contains(['?', '#', '%', '\\']) {
        return None;
    }
    let mut parts = rest.split('/');
    let owner = parts.next()?;
    let repo = parts.next()?;
    if !owner.eq_ignore_ascii_case(GH_OWNER)
        || !repo.eq_ignore_ascii_case(GH_REPO)
        || parts.next()? != "releases"
        || parts.next()? != "tag"
    {
        return None;
    }
    let tag = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let version = SemVersion::parse(tag)?;
    if version.is_prerelease() || tag != format!("v{}", version.core()) {
        return None;
    }
    Some(tag.to_string())
}

// Test-only transport validation. Production never calls this permissive URL
// parser; it is used solely to exercise streaming/hash logic against loopback.
#[cfg(test)]
fn split_url(url: &str) -> Option<(String, String, String)> {
    let (scheme, rest) = url.trim().split_once("://")?;
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    let hostport = authority.rsplit('@').next().unwrap_or(authority);
    let host = hostport.split(':').next().unwrap_or(hostport);
    if host.is_empty() {
        return None;
    }
    Some((
        scheme.to_ascii_lowercase(),
        host.to_ascii_lowercase(),
        path.to_string(),
    ))
}

#[cfg(test)]
fn sanitize_file_name(raw: &str) -> String {
    let base = raw.split('?').next().unwrap_or(raw);
    let cleaned: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    if cleaned.trim_matches('.').is_empty() {
        "download.bin".to_string()
    } else {
        cleaned
    }
}

#[cfg(test)]
fn validate_test_asset_url(url: &str) -> Result<String, String> {
    let (scheme, host, path) = split_url(url).ok_or_else(|| format!("下载地址不合法：{url}"))?;
    if scheme != "http" && scheme != "https" {
        return Err(format!("下载地址协议不支持：{scheme}"));
    }
    if host != "127.0.0.1" && host != "localhost" {
        return Err(format!("测试下载只允许回环地址：{host}"));
    }
    let name = path.rsplit('/').next().unwrap_or("");
    if name.is_empty() {
        return Err("下载地址缺少文件名".to_string());
    }
    Ok(sanitize_file_name(name))
}

fn normalize_sha256(raw: &str) -> Option<String> {
    let lower = raw.trim().to_ascii_lowercase();
    let hex = lower
        .strip_prefix("sha256:")
        .or_else(|| lower.strip_prefix("sha256="))
        .unwrap_or(&lower);
    if hex.len() == 64 && hex.chars().all(|c| c.is_ascii_hexdigit()) {
        Some(hex.to_string())
    } else {
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum InstallerKind {
    Nsis,
    Msi,
    Portable,
    DownloadOnly,
}

fn classify_artifact(name: &str) -> InstallerKind {
    let lower = name.to_ascii_lowercase();
    if lower.ends_with("_x64-setup.exe") {
        InstallerKind::Nsis
    } else if lower.ends_with(".msi") {
        InstallerKind::Msi
    } else if lower.ends_with(".zip") {
        InstallerKind::Portable
    } else {
        InstallerKind::DownloadOnly
    }
}

fn ps_run(script: &str, timeout: std::time::Duration) -> Result<String, String> {
    let mut cmd = Command::new("powershell.exe");
    cmd.args([
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-Command",
        script,
    ]);
    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);
    let out = crate::output_with_timeout_dur(cmd, timeout)?;
    let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if !out.status.success() && stdout.is_empty() {
        let err = String::from_utf8_lossy(&out.stderr);
        let last = err.lines().last().unwrap_or("").trim().to_string();
        return Err(if last.is_empty() {
            format!("powershell 退出码 {:?}", out.status.code())
        } else {
            last
        });
    }
    Ok(stdout)
}

fn gh_get_text(url: &str, accept: &str, timeout_secs: u64) -> Result<String, String> {
    let script = format!(
        "[Console]::OutputEncoding=[Text.Encoding]::UTF8;$ErrorActionPreference='Stop';\
Add-Type -AssemblyName System.Net.Http;\
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12;\
$c=New-Object Net.Http.HttpClient;$c.Timeout=[TimeSpan]::FromSeconds({timeout});\
try{{$c.DefaultRequestHeaders.Add('User-Agent','network-toolkit/{ver}');\
$c.DefaultRequestHeaders.Add('Accept','{accept}')}}catch{{}};\
[Console]::Out.Write($c.GetStringAsync('{url}').GetAwaiter().GetResult())",
        timeout = timeout_secs,
        ver = APP_VERSION,
        accept = accept.replace('\'', "''"),
        url = url.replace('\'', "''")
    );
    ps_run(&script, std::time::Duration::from_secs(timeout_secs + 5))
}

fn gh_api_body() -> Result<String, String> {
    gh_get_text(GH_API_LATEST, "application/vnd.github+json", 20)
}

/// Fallback when the API is rate limited: HEAD releases/latest and inspect the
/// redirect location.
fn gh_redirect_tag() -> Result<String, String> {
    let script = format!(
        "$ErrorActionPreference='Stop';Add-Type -AssemblyName System.Net.Http;\
$h=New-Object Net.Http.HttpClientHandler;$h.AllowAutoRedirect=$false;\
$c=New-Object Net.Http.HttpClient($h);$c.Timeout=[TimeSpan]::FromSeconds(20);\
try{{$c.DefaultRequestHeaders.Add('User-Agent','network-toolkit/{ver}')}}catch{{}};\
$req=New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Head,'{url}');\
$r=$c.SendAsync($req).GetAwaiter().GetResult();\
[Console]::Out.Write([string]$r.Headers.Location)",
        ver = APP_VERSION,
        url = GH_RELEASES_LATEST
    );
    let loc = ps_run(&script, std::time::Duration::from_secs(25))?;
    if loc.trim().is_empty() {
        return Err("HEAD 未返回 Location".to_string());
    }
    tag_from_official_release_redirect(&loc)
        .ok_or_else(|| format!("HEAD 的 Location 不是官方正式版发布页：{loc}"))
}

fn build_update_info(v: &serde_json::Value, source: &str) -> Option<UpdateInfo> {
    if v.get("draft").and_then(|x| x.as_bool()).unwrap_or(false)
        || v.get("prerelease")
            .and_then(|x| x.as_bool())
            .unwrap_or(false)
    {
        return None;
    }
    let tag = v.get("tag_name")?.as_str()?.trim().to_string();
    let latest = tag
        .strip_prefix('v')
        .or_else(|| tag.strip_prefix('V'))
        .unwrap_or(&tag)
        .to_string();
    if SemVersion::parse(&latest).is_none() {
        return None;
    }
    let notes = v
        .get("body")
        .and_then(|b| b.as_str())
        .map(truncate_notes)
        .unwrap_or_default();
    let published_at = v
        .get("published_at")
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_string();
    let html_url = format!("{GH_REPO_URL}/releases/tag/{tag}");
    let assets = v
        .get("assets")
        .and_then(|a| a.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|a| {
                    let name = a.get("name")?.as_str()?;
                    let url = a.get("browser_download_url")?.as_str()?;
                    // Do not even display/unwrap assets outside the official
                    // repository release path. API name must match URL name.
                    let parsed = parse_official_release_asset(url)?;
                    if parsed.file_name != name {
                        return None;
                    }
                    let digest = a
                        .get("digest")
                        .and_then(|d| d.as_str())
                        .and_then(normalize_sha256)
                        .map(|hex| format!("sha256:{hex}"))
                        .unwrap_or_default();
                    Some(UpdateAsset {
                        name: parsed.file_name,
                        size: a.get("size").and_then(|s| s.as_u64()).unwrap_or(0),
                        url: url.to_string(),
                        digest,
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    Some(UpdateInfo {
        has_update: is_offered_stable_update(&latest, APP_VERSION),
        current: APP_VERSION.to_string(),
        latest,
        notes,
        published_at,
        html_url,
        assets,
        source: source.to_string(),
    })
}

/// Assets produced by `.github/workflows/build.yml` have deterministic names.
/// When GitHub's unauthenticated API is rate-limited, the redirect fallback
/// still has to offer the Windows installer: otherwise the update button
/// would only open a browser on the shared runner/NAT IP. Digests are filled
/// from the official SHA256SUMS.txt by `enrich_digests_from_release`; a missing
/// or mismatched checksum leaves the installer ineligible for automatic setup.
fn fallback_release_assets(tag: &str) -> Vec<UpdateAsset> {
    let Some(version) = tag.strip_prefix('v') else {
        return Vec::new();
    };
    let Some(parsed) = SemVersion::parse(version) else {
        return Vec::new();
    };
    if parsed.is_prerelease() || tag != format!("v{}", parsed.core()) {
        return Vec::new();
    }
    let base = format!("{OFFICIAL_DOWNLOAD_PREFIX}{tag}/");
    [
        format!("network-toolkit_{version}_x64-setup.exe"),
        "SHA256SUMS.txt".to_string(),
    ]
    .into_iter()
    .map(|name| UpdateAsset {
        url: format!("{base}{name}"),
        name,
        size: 0,
        digest: String::new(),
    })
    .collect()
}

/// Parse the conventional `sha256sum` output used by the release workflow.
fn sha256_manifest(text: &str) -> Vec<(String, String)> {
    text.lines()
        .filter_map(|line| {
            let mut parts = line.split_whitespace();
            let digest = normalize_sha256(parts.next()?)?;
            let name = parts.next()?.trim_start_matches('*').trim().to_string();
            if name.is_empty() {
                None
            } else {
                Some((name, digest))
            }
        })
        .collect()
}

fn enrich_digests_from_manifest(assets: &mut [UpdateAsset], manifest: &str) {
    let sums = sha256_manifest(manifest);
    for asset in assets.iter_mut() {
        if normalize_sha256(&asset.digest).is_none() {
            if let Some((_, digest)) = sums.iter().find(|(name, _)| name == &asset.name) {
                asset.digest = format!("sha256:{digest}");
            }
        }
    }
}

fn enrich_digests_from_release(assets: &mut [UpdateAsset]) {
    let missing = assets.iter().any(|a| {
        classify_artifact(&a.name) != InstallerKind::DownloadOnly
            && normalize_sha256(&a.digest).is_none()
    });
    if !missing {
        return;
    }
    let sum_url = assets
        .iter()
        .find(|a| {
            a.name.eq_ignore_ascii_case("SHA256SUMS.txt")
                && parse_official_release_asset(&a.url)
                    .is_some_and(|parsed| parsed.file_name.eq_ignore_ascii_case("SHA256SUMS.txt"))
        })
        .map(|a| a.url.clone());
    let Some(sum_url) = sum_url else {
        return;
    };
    if let Ok(text) = gh_get_text(&sum_url, "application/octet-stream", 15) {
        let bounded: String = text.chars().take(CHECKSUM_MANIFEST_MAX_CHARS).collect();
        enrich_digests_from_manifest(assets, &bounded);
    }
}

fn save_cache(info: &UpdateInfo) {
    if let Ok(mut guard) = UPDATE_CACHE.lock() {
        *guard = Some((std::time::Instant::now(), info.clone()));
    }
}

fn check_update_blocking(force: bool) -> Result<UpdateInfo, String> {
    if !force {
        if let Ok(guard) = UPDATE_CACHE.lock() {
            if let Some((at, info)) = guard.as_ref() {
                if at.elapsed() < UPDATE_CACHE_TTL {
                    return Ok(info.clone());
                }
            }
        }
    }
    let mut problems: Vec<String> = Vec::new();
    match gh_api_body() {
        Ok(body) => match serde_json::from_str::<serde_json::Value>(&body) {
            Ok(v) => match build_update_info(&v, "api") {
                Some(mut info) => {
                    if info.has_update {
                        enrich_digests_from_release(&mut info.assets);
                    }
                    save_cache(&info);
                    return Ok(info);
                }
                None => problems.push("API 返回里没有可用的正式版本 tag_name".to_string()),
            },
            Err(e) => problems.push(format!("API 返回不是合法 JSON：{e}")),
        },
        Err(e) => problems.push(format!("API 请求失败：{e}")),
    }
    match gh_redirect_tag() {
        Ok(tag) => {
            let latest = tag.strip_prefix('v').unwrap_or(&tag).to_string();
            let has_update = is_offered_stable_update(&latest, APP_VERSION);
            let mut assets = if has_update {
                fallback_release_assets(&tag)
            } else {
                Vec::new()
            };
            if has_update {
                enrich_digests_from_release(&mut assets);
            }
            let info = UpdateInfo {
                has_update,
                current: APP_VERSION.to_string(),
                latest,
                notes: String::new(),
                published_at: String::new(),
                html_url: GH_RELEASES_LATEST.to_string(),
                assets,
                source: "redirect".to_string(),
            };
            save_cache(&info);
            Ok(info)
        }
        Err(e) => {
            problems.push(format!("备用版本查询失败：{e}"));
            Err(format!("检查更新失败：{}", problems.join("；")))
        }
    }
}

// ---------------------------------------------------------------------------
// Updater state: one lock serializes command state, cancellation and progress.
// ---------------------------------------------------------------------------

struct UpdaterState {
    running: bool,
    cancel_requested: bool,
    progress: Option<UpdateProgress>,
}

impl UpdaterState {
    const fn new() -> Self {
        Self {
            running: false,
            cancel_requested: false,
            progress: None,
        }
    }
}

static UPDATE_STATE: Mutex<UpdaterState> = Mutex::new(UpdaterState::new());
static UPDATE_CACHE: Mutex<Option<(std::time::Instant, UpdateInfo)>> = Mutex::new(None);

fn state_lock() -> std::sync::MutexGuard<'static, UpdaterState> {
    // A panic in a progress update must not permanently wedge cancellation or
    // future attempts; all critical sections only assign plain values.
    UPDATE_STATE
        .lock()
        .unwrap_or_else(|poison| poison.into_inner())
}

fn cancel_requested() -> bool {
    state_lock().cancel_requested
}

fn begin_install_attempt() -> Result<(), String> {
    let mut state = state_lock();
    if state.running {
        return Err("已有更新任务正在进行，请稍候".to_string());
    }
    state.running = true;
    state.cancel_requested = false;
    state.progress = Some(UpdateProgress {
        downloaded: 0,
        total: 0,
        percent: 0.0,
        stage: "preparing".to_string(),
        message: "正在准备更新…".to_string(),
    });
    Ok(())
}

fn set_state(stage: &str, message: &str) {
    let mut state = state_lock();
    // Cancellation is terminal for worker progress updates. Only the command's
    // structured finalizer may move a cancelled attempt to its final snapshot.
    if state.cancel_requested && stage != "cancelled" {
        return;
    }
    let progress = state.progress.get_or_insert_with(UpdateProgress::default);
    progress.stage = stage.to_string();
    progress.message = message.to_string();
}

fn set_progress(downloaded: u64, total: u64) {
    let percent = if total > 0 {
        ((downloaded as f64) * 100.0 / (total as f64)).clamp(0.0, 100.0)
    } else {
        0.0
    };
    let mut state = state_lock();
    let progress = state.progress.get_or_insert_with(UpdateProgress::default);
    progress.downloaded = downloaded;
    progress.total = total;
    progress.percent = percent;
}

fn reset_progress(stage: &str, message: &str) {
    let mut state = state_lock();
    if state.cancel_requested {
        return;
    }
    state.progress = Some(UpdateProgress {
        downloaded: 0,
        total: 0,
        percent: 0.0,
        stage: stage.to_string(),
        message: message.to_string(),
    });
}

fn snapshot_progress() -> UpdateProgress {
    state_lock().progress.clone().unwrap_or_default()
}

/// Atomically reserve the "launching" stage. Once this succeeds, cancellation
/// is too late; if a cancel request won the race, the caller cleans the file.
fn enter_launching() -> Result<(), InstallFailure> {
    let mut state = state_lock();
    if state.cancel_requested {
        return Err(InstallFailure::Cancelled(
            "已取消更新，尚未启动安装程序".to_string(),
        ));
    }
    let progress = state.progress.get_or_insert_with(UpdateProgress::default);
    progress.stage = "launching".to_string();
    progress.message = "校验通过，正在启动安装，程序即将自动重启…".to_string();
    Ok(())
}

/// Frontend polls this every ~150 ms while an update is being checked/installed.
#[tauri::command]
pub fn update_progress() -> UpdateProgress {
    snapshot_progress()
}

// ---------------------------------------------------------------------------
// Hashing, downloading and cleanup
// ---------------------------------------------------------------------------

fn sha256_file_with_cancel(
    path: &Path,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<String>, String> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    let mut file = std::fs::File::open(path).map_err(|e| format!("打开下载文件失败：{e}"))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    loop {
        if cancelled() {
            return Ok(None);
        }
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("读取下载文件失败：{e}"))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    if cancelled() {
        return Ok(None);
    }
    Ok(Some(
        hasher
            .finalize()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect(),
    ))
}

#[cfg(test)]
fn sha256_file(path: &Path) -> Result<String, String> {
    sha256_file_with_cancel(path, &|| false)?
        .ok_or_else(|| "读取下载文件失败：哈希计算意外中止".to_string())
}

fn remove_partial_file(path: &Path) -> Result<(), String> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.to_string()),
    }
}

fn cleanup_after_failure(primary: String, path: &Path) -> InstallFailure {
    match remove_partial_file(path) {
        Ok(()) => InstallFailure::Failed(format!("{primary}，已清理临时文件")),
        Err(e) => InstallFailure::Failed(format!("{primary}；清理临时文件失败：{e}")),
    }
}

fn cleanup_after_cancel(path: &Path, base: &str) -> InstallFailure {
    match remove_partial_file(path) {
        Ok(()) => InstallFailure::Cancelled(format!("{base}，已清理临时文件")),
        Err(e) => InstallFailure::Cancelled(format!("{base}，但清理临时文件失败：{e}")),
    }
}

/// Test-only override is `SU_UPDATE_DIR` (must be absolute). Production always
/// uses the per-user temporary directory.
fn update_dir() -> PathBuf {
    if let Some(p) = std::env::var_os("SU_UPDATE_DIR") {
        let p = PathBuf::from(p);
        if p.is_absolute() {
            return p;
        }
    }
    std::env::temp_dir().join("network-toolkit-update")
}

fn head_total_bytes(url: &str) -> u64 {
    let script = format!(
        "$ErrorActionPreference='Stop';Add-Type -AssemblyName System.Net.Http;\
$c=New-Object Net.Http.HttpClient;$c.Timeout=[TimeSpan]::FromSeconds(10);\
try{{$c.DefaultRequestHeaders.Add('User-Agent','network-toolkit/{ver}')}}catch{{}};\
$req=New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Head,'{url}');\
$r=$c.SendAsync($req).GetAwaiter().GetResult();\
[Console]::Out.Write([string]$r.Content.Headers.ContentLength)",
        ver = APP_VERSION,
        url = url.replace('\'', "''")
    );
    ps_run(&script, std::time::Duration::from_secs(15))
        .ok()
        .and_then(|s| s.trim().parse::<u64>().ok())
        .unwrap_or(0)
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum InstallOutcome {
    InstallerStarted {
        path: PathBuf,
        bytes: u64,
    },
    ManualDownload {
        portable: bool,
        path: PathBuf,
        bytes: u64,
    },
}

impl InstallOutcome {
    fn stage(&self) -> &'static str {
        match self {
            Self::InstallerStarted { .. } => "launching",
            Self::ManualDownload { .. } => "done",
        }
    }

    fn message(&self) -> String {
        match self {
            Self::InstallerStarted { path, bytes } => format!(
                "更新包校验通过，安装程序已启动（{}，{} 字节）",
                path.display(),
                bytes
            ),
            Self::ManualDownload {
                portable: true,
                path,
                ..
            } => format!("便携版已校验，请手动解压使用：{}", path.display()),
            Self::ManualDownload { path, bytes, .. } => {
                format!("已下载并校验：{}（{bytes} 字节）", path.display())
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum InstallFailure {
    Cancelled(String),
    Failed(String),
}

#[cfg(test)]
impl InstallFailure {
    fn message(&self) -> &str {
        match self {
            Self::Cancelled(message) | Self::Failed(message) => message,
        }
    }
}

fn download_to_file(url: &str, dest: &Path, total: u64) -> Result<u64, InstallFailure> {
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| InstallFailure::Failed(format!("创建下载目录失败：{e}")))?;
    }
    let script = format!(
        "$ErrorActionPreference='Stop';Add-Type -AssemblyName System.Net.Http;\
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12;\
$c=New-Object Net.Http.HttpClient;$c.Timeout=[TimeSpan]::FromHours(2);\
try{{$c.DefaultRequestHeaders.Add('User-Agent','network-toolkit/{ver}')}}catch{{}};\
$s=$c.GetStreamAsync('{url}').GetAwaiter().GetResult();\
$fs=[IO.File]::Open('{dest}','Create','Write','None');\
try{{$buf=New-Object byte[] 131072;\
while(($n=$s.Read($buf,0,$buf.Length)) -gt 0){{$fs.Write($buf,0,$n)}}}}finally{{$fs.Dispose();$s.Dispose()}}",
        ver = APP_VERSION,
        url = url.replace('\'', "''"),
        dest = dest.display().to_string().replace('\'', "''")
    );
    let mut cmd = Command::new("powershell.exe");
    cmd.args([
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-Command",
        &script,
    ])
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::piped());
    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);
    let mut child = cmd
        .spawn()
        .map_err(|e| InstallFailure::Failed(format!("启动下载进程失败：{e}")))?;

    let mut err_pipe = child.stderr.take();
    let err_thread = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(pipe) = err_pipe.as_mut() {
            use std::io::Read;
            let _ = pipe.read_to_end(&mut buf);
        }
        String::from_utf8_lossy(&buf).to_string()
    });

    let mut last_emit: u64 = 0;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {}
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = err_thread.join();
                return Err(cleanup_after_failure(
                    format!("等待下载进程失败：{e}"),
                    dest,
                ));
            }
        }
        if cancel_requested() {
            let _ = child.kill();
            let _ = child.wait();
            let _ = err_thread.join();
            return Err(cleanup_after_cancel(dest, "已取消下载"));
        }
        let got = std::fs::metadata(dest).map(|m| m.len()).unwrap_or(0);
        if got >= last_emit + UPDATE_PROGRESS_STEP {
            last_emit = got;
            set_progress(got, total);
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    };

    let got = std::fs::metadata(dest).map(|m| m.len()).unwrap_or(0);
    set_progress(got, if total > 0 { total } else { got });
    let stderr_text = err_thread.join().unwrap_or_default();
    if !status.success() {
        let msg = stderr_text.trim();
        let primary = if msg.is_empty() {
            format!("下载失败（powershell 退出码 {:?}）", status.code())
        } else {
            format!("下载失败：{}", msg.lines().last().unwrap_or(msg))
        };
        return Err(cleanup_after_failure(primary, dest));
    }
    Ok(got)
}

fn launch_installer(path: &Path, kind: InstallerKind) -> Result<(), String> {
    match kind {
        InstallerKind::Nsis => {
            // The installer is per-user (installMode=currentUser), so no UAC is
            // needed. /S is silent, /NS avoids creating extra shortcuts, and /R
            // asks the NSIS bootstrap to start the freshly installed app again.
            Command::new(path)
                .args(["/S", "/UPDATE", "/NS", "/R"])
                .spawn()
                .map(|_| ())
                .map_err(|e| format!("启动安装程序失败：{e}"))
        }
        InstallerKind::Msi => {
            let system_root = std::env::var_os("SystemRoot");
            let msiexec = system_root
                .map(PathBuf::from)
                .map(|p| p.join("System32").join("msiexec.exe"))
                .unwrap_or_else(|| PathBuf::from("msiexec.exe"));
            Command::new(msiexec)
                .arg("/i")
                .arg(path)
                .args(["/passive", "/norestart"])
                .spawn()
                .map(|_| ())
                .map_err(|e| format!("启动 MSI 安装程序失败：{e}"))
        }
        _ => Err("该文件不是可自动安装的更新包".to_string()),
    }
}

#[cfg(not(test))]
fn handoff_to_installer() {
    // An installer may need to replace the running executable. Let the
    // bootstrap get scheduled first, then exit. Cancellation is already closed
    // out by the "launching" transition before this helper is called.
    std::thread::sleep(std::time::Duration::from_millis(700));
    std::process::exit(0);
}

#[cfg(test)]
fn handoff_to_installer() {}

/// Shared verified download pipeline. Production obtains `file_name` only from
/// `official_nsis_installer_asset`; unit tests use a loopback-only helper.
fn install_artifact(
    asset_url: &str,
    file_name: &str,
    expected_sha256: &str,
) -> Result<InstallOutcome, InstallFailure> {
    let want = normalize_sha256(expected_sha256).ok_or_else(|| {
        InstallFailure::Failed(
            "缺少有效的 SHA256 摘要，已取消下载（更新包必须通过完整性校验）".to_string(),
        )
    })?;
    let kind = classify_artifact(file_name);
    let dir = update_dir();
    std::fs::create_dir_all(&dir)
        .map_err(|e| InstallFailure::Failed(format!("创建下载目录失败：{e}")))?;
    let dest = dir.join(file_name);
    if dest.exists() {
        std::fs::remove_file(&dest)
            .map_err(|e| InstallFailure::Failed(format!("清理旧下载文件失败：{e}")))?;
    }

    reset_progress("preparing", "正在准备更新…");
    if cancel_requested() {
        return Err(InstallFailure::Cancelled(
            "已取消更新，未开始下载".to_string(),
        ));
    }
    let total = head_total_bytes(asset_url);
    if cancel_requested() {
        return Err(InstallFailure::Cancelled(
            "已取消更新，未开始下载".to_string(),
        ));
    }
    set_state("downloading", "正在后台下载更新包…");
    set_progress(0, total);
    let got = download_to_file(asset_url, &dest, total)?;
    if cancel_requested() {
        return Err(cleanup_after_cancel(&dest, "已取消更新"));
    }

    let total = if total > 0 { total } else { got };
    set_state("verifying", "下载完成，正在校验 SHA-256…");
    set_progress(got, total);
    let actual = match sha256_file_with_cancel(&dest, &cancel_requested) {
        Ok(Some(actual)) => actual,
        Ok(None) => return Err(cleanup_after_cancel(&dest, "已取消更新")),
        Err(e) => return Err(cleanup_after_failure(e, &dest)),
    };
    if actual != want {
        return Err(cleanup_after_failure(
            format!("下载校验失败：SHA-256 不匹配（期望 {want}，实际 {actual}）"),
            &dest,
        ));
    }
    if cancel_requested() {
        return Err(cleanup_after_cancel(&dest, "已取消更新"));
    }
    set_progress(total, total);

    match kind {
        InstallerKind::Portable => {
            let outcome = InstallOutcome::ManualDownload {
                portable: true,
                path: dest,
                bytes: got,
            };
            set_state(outcome.stage(), &outcome.message());
            Ok(outcome)
        }
        InstallerKind::DownloadOnly => {
            let outcome = InstallOutcome::ManualDownload {
                portable: false,
                path: dest,
                bytes: got,
            };
            set_state(outcome.stage(), &outcome.message());
            Ok(outcome)
        }
        InstallerKind::Nsis | InstallerKind::Msi => {
            if let Err(failure) = enter_launching() {
                return Err(match failure {
                    InstallFailure::Cancelled(base) => cleanup_after_cancel(&dest, &base),
                    other => other,
                });
            }
            match launch_installer(&dest, kind) {
                Ok(()) => {
                    handoff_to_installer();
                    Ok(InstallOutcome::InstallerStarted {
                        path: dest,
                        bytes: got,
                    })
                }
                Err(e) => Err(cleanup_after_failure(e, &dest)),
            }
        }
    }
}

/// Download, integrity-check and start the one supported production installer.
fn install_update_blocking(
    asset_url: &str,
    expected_sha256: &str,
) -> Result<InstallOutcome, InstallFailure> {
    let asset = official_nsis_installer_asset(asset_url).map_err(InstallFailure::Failed)?;
    install_artifact(asset_url, &asset.file_name, expected_sha256)
}

#[cfg(test)]
fn install_test_artifact(
    asset_url: &str,
    expected_sha256: &str,
) -> Result<InstallOutcome, InstallFailure> {
    let name = validate_test_asset_url(asset_url).map_err(InstallFailure::Failed)?;
    install_artifact(asset_url, &name, expected_sha256)
}

/// Commit the structured outcome to both the command return value (unchanged
/// public string contract) and the progress snapshot, then release the lock.
fn finish_install_attempt(
    result: Result<InstallOutcome, InstallFailure>,
) -> Result<String, String> {
    let (stage, message, public): (&str, String, Result<String, String>) = match result {
        Ok(outcome) => {
            let message = outcome.message();
            (outcome.stage(), message.clone(), Ok(message))
        }
        Err(InstallFailure::Cancelled(message)) => ("cancelled", message.clone(), Err(message)),
        Err(InstallFailure::Failed(message)) => ("error", message.clone(), Err(message)),
    };
    let mut state = state_lock();
    let progress = state.progress.get_or_insert_with(UpdateProgress::default);
    progress.stage = stage.to_string();
    progress.message = message;
    state.cancel_requested = false;
    state.running = false;
    public
}

#[cfg(windows)]
fn ensure_update_supported() -> Result<(), String> {
    Ok(())
}

#[cfg(not(windows))]
fn ensure_update_supported() -> Result<(), String> {
    Err("程序内更新目前仅支持 Windows".to_string())
}

/// Async so Windows message pumping (and the Cancel button) keeps working
/// while network, hashing and installer startup are in progress.
#[tauri::command]
pub async fn check_update(force: Option<bool>) -> Result<UpdateInfo, String> {
    ensure_update_supported()?;
    tauri::async_runtime::spawn_blocking(move || check_update_blocking(force.unwrap_or(false)))
        .await
        .map_err(|e| format!("更新检查任务异常终止：{e}"))?
}

#[tauri::command]
pub async fn install_update(asset_url: String, expected_sha256: String) -> Result<String, String> {
    ensure_update_supported()?;
    begin_install_attempt()?;
    let result = tauri::async_runtime::spawn_blocking(move || {
        install_update_blocking(&asset_url, &expected_sha256)
    })
    .await
    .unwrap_or_else(|e| Err(InstallFailure::Failed(format!("更新任务异常终止：{e}"))));
    finish_install_attempt(result)
}

#[tauri::command]
pub fn cancel_update() -> Result<(), String> {
    ensure_update_supported()?;
    let mut state = state_lock();
    if !state.running {
        return Ok(());
    }
    if let Some(progress) = state.progress.as_ref() {
        if progress.stage == "launching" || progress.stage == "done" {
            return Err("安装程序已启动或更新包已就绪，当前无法取消".to_string());
        }
    }
    state.cancel_requested = true;
    let progress = state.progress.get_or_insert_with(UpdateProgress::default);
    progress.stage = "cancelled".to_string();
    progress.message = "正在取消更新并清理临时文件…".to_string();
    Ok(())
}

/// Open the official release page when this release has no installer that the
/// in-app updater can use (for example a metadata-only or redirect response).
/// Only a final numeric SemVer becomes a URL; no arbitrary link is accepted.
#[tauri::command]
pub fn open_release_page(version: String) -> Result<(), String> {
    let url = official_release_page_url(&version)
        .ok_or_else(|| "发布版本号不是有效的正式版 SemVer".to_string())?;

    #[cfg(windows)]
    let spawned = {
        let mut cmd = Command::new("cmd");
        cmd.args(["/C", "start", "", &url])
            .creation_flags(CREATE_NO_WINDOW);
        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
    };
    #[cfg(all(not(windows), target_os = "macos"))]
    let spawned = Command::new("open")
        .arg(&url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    #[cfg(all(not(windows), not(target_os = "macos")))]
    let spawned = Command::new("xdg-open")
        .arg(&url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();

    spawned
        .map(|_| ())
        .map_err(|e| format!("无法打开系统浏览器：{e}"))
}

fn official_release_page_url(version: &str) -> Option<String> {
    let raw = version.trim();
    let core = raw
        .strip_prefix('v')
        .or_else(|| raw.strip_prefix('V'))
        .unwrap_or(raw);
    let tag = format!("v{core}");
    let parsed = SemVersion::parse(&tag)?;
    if parsed.is_prerelease() || tag != format!("v{}", parsed.core()) {
        return None;
    }
    Some(format!("{GH_REPO_URL}/releases/tag/v{}", parsed.core()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manual_release_page_only_accepts_final_numeric_versions() {
        assert_eq!(
            official_release_page_url("1.3.0").as_deref(),
            Some("https://github.com/MosesMuxiXie/network-toolkit/releases/tag/v1.3.0")
        );
        assert!(official_release_page_url("v1.3.0").is_some());
        for bad in [
            "",
            "1.3",
            "1.3.0-beta.1",
            "1.3.0/../../evil",
            "1.3.0?x=1",
            "latest",
        ] {
            assert!(
                official_release_page_url(bad).is_none(),
                "unexpectedly accepted {bad}"
            );
        }
    }

    /// Tests that touch process-global state or `SU_UPDATE_DIR` hold this lock.
    static TEST_IO_LOCK: Mutex<()> = Mutex::new(());

    fn io_lock() -> std::sync::MutexGuard<'static, ()> {
        TEST_IO_LOCK
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    fn reset_test_state() {
        let mut state = state_lock();
        state.running = false;
        state.cancel_requested = false;
        state.progress = None;
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("network-toolkit-test-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn next_version_string() -> String {
        let current = SemVersion::parse(APP_VERSION).unwrap();
        SemVersion {
            major: current.major,
            minor: current.minor,
            patch: current.patch + 1,
            pre: Vec::new(),
        }
        .core()
    }

    fn official_url(tag: &str, file: &str) -> String {
        format!("https://github.com/MosesMuxiXie/network-toolkit/releases/download/{tag}/{file}")
    }

    #[test]
    fn semver_parses_final_and_prerelease_versions_strictly() {
        let final_v = SemVersion::parse("v1.2.0").unwrap();
        assert_eq!(final_v.core(), "1.2.0");
        assert!(!final_v.is_prerelease());
        let pre = SemVersion::parse("1.3.0-beta.1").unwrap();
        assert_eq!(pre.core(), "1.3.0");
        assert!(pre.is_prerelease());
        let with_build = SemVersion::parse("v1.2.0+001.sha.abc").unwrap();
        assert_eq!(with_build, final_v, "build metadata has no precedence");

        assert!(
            SemVersion::parse("1.2").is_none(),
            "major.minor.patch required"
        );
        assert!(SemVersion::parse("1.2.3.4").is_none());
        assert!(SemVersion::parse("01.2.0").is_none());
        assert!(SemVersion::parse("1.2.0-01").is_none());
        assert!(SemVersion::parse("1.2.0-").is_none());
        assert!(SemVersion::parse("1.2.0+").is_none());
        assert!(SemVersion::parse("1.2.0-alpha..1").is_none());
        assert!(SemVersion::parse("vv1.2.0").is_none());
        assert!(SemVersion::parse("1.2.0_bad").is_none());
        assert!(SemVersion::parse("999999999999999999999999.0.0").is_none());
        assert_eq!(
            SemVersion::parse("1.2.0-0").unwrap().pre,
            [PreIdentifier::Numeric(0)]
        );
        assert_eq!(
            SemVersion::parse("1.2.0-01a").unwrap().pre,
            [PreIdentifier::Alpha("01a".to_string())],
            "leading zero is permitted in an alphanumeric identifier"
        );
    }

    #[test]
    fn semver_precedence_follows_spec_and_stable_channel_rules() {
        let ordered = [
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-beta",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0",
        ];
        for pair in ordered.windows(2) {
            assert!(
                is_newer_version(pair[1], pair[0]),
                "{} must outrank {}",
                pair[1],
                pair[0]
            );
            assert!(!is_newer_version(pair[0], pair[1]));
        }
        assert!(!is_newer_version("1.2.0+build.1", "1.2.0+build.2"));
        assert!(is_newer_version("2.0.0", "1.9.9"));
        assert!(is_newer_version("1.3.0-beta.1", "1.2.0"));
        assert!(!is_newer_version("1.3.0-beta.1", "1.3.0"));
        assert!(!is_newer_version("not-a-version", "1.2.0"));

        assert!(is_offered_stable_update("1.2.1", "1.2.0"));
        assert!(!is_offered_stable_update("1.3.0-beta.1", "1.2.0"));
        assert!(!is_offered_stable_update("1.2.0", "1.2.0"));
        assert!(!is_offered_stable_update("1.1.9", "1.2.0"));
    }

    #[test]
    fn app_version_is_semver() {
        let version = SemVersion::parse(APP_VERSION).expect("CARGO_PKG_VERSION must be SemVer");
        assert_eq!(
            format!("{}.{}.{}", version.major, version.minor, version.patch),
            APP_VERSION
        );
    }

    #[test]
    fn notes_are_truncated() {
        let long = "中".repeat(UPDATE_NOTES_MAX + 50);
        let out = truncate_notes(&long);
        assert!(out.starts_with("中"));
        assert!(out.contains("已截断"));
        assert_eq!(out.chars().filter(|c| *c == '中').count(), UPDATE_NOTES_MAX);
        assert_eq!(truncate_notes("短说明"), "短说明");
    }

    #[test]
    fn official_installer_policy_accepts_old_and_new_product_names_only_from_repo() {
        let next = next_version_string();
        let old_name = format!("ParallelNetworkToolkit_{next}_x64-setup.exe");
        let new_name = format!("network-toolkit_{next}_x64-setup.exe");
        for name in [&old_name, &new_name] {
            let url = official_url(&format!("v{next}"), name);
            let parsed = official_nsis_installer_asset(&url).unwrap();
            assert_eq!(parsed.file_name, *name);
            assert_eq!(parsed.version.core(), next);
        }

        let good = official_url(&format!("v{next}"), &new_name);
        let bad_urls = vec![
            good.replacen("https://", "http://", 1),
            good.replace("github.com", "objects.githubusercontent.com"),
            good.replace("github.com", "release-assets.githubusercontent.com"),
            good.replace("github.com", "GitHub.com"),
            good.replace("MosesMuxiXie/network-toolkit", "attacker/network-toolkit"),
            good.replace("MosesMuxiXie/network-toolkit", "MosesMuxiXie/other"),
            good.replace("github.com/", "evil@github.com/"),
            format!("{good}?download=1"),
            format!("{good}#fragment"),
            format!("{good}/extra"),
            good.replace("_x64-setup.exe", "_x64-setup%2eexe"),
            good.replace("network-toolkit_", "network-toolkit%5F"),
            good.replace("releases/download/", "releases/download/../download/"),
            good.replace("https://github.com/", "https://github.com:443/"),
            good.replace('/', "\\"),
        ];
        for bad in bad_urls {
            assert!(
                official_nsis_installer_asset(&bad).is_err(),
                "must reject untrusted URL: {bad}"
            );
        }
    }

    #[test]
    fn official_installer_policy_rejects_wrong_kind_version_and_downgrades() {
        let next = next_version_string();
        let tag = format!("v{next}");
        let current_core = SemVersion::parse(APP_VERSION).unwrap().core();
        let bad_names = vec![
            format!("network-toolkit_{next}_x64_en-US.msi"),
            format!("network-toolkit_{next}_windows-x64_portable.zip"),
            format!("network-toolkit_{next}_arm64-setup.exe"),
            format!("network-toolkit_{next}_x64-setup.exe.exe"),
            format!("network-toolkit_{next}_setup.exe"),
            format!("network-toolkit_{current_core}_x64-setup.exe"),
            format!("network-toolkit_wrong_x64-setup.exe"),
            format!("_{next}_x64-setup.exe"),
            format!(".bad_{next}_x64-setup.exe"),
        ];
        for name in bad_names {
            let url = official_url(&tag, &name);
            assert!(
                official_nsis_installer_asset(&url).is_err(),
                "must reject non-expected installer: {url}"
            );
        }

        let same = official_url(
            &format!("v{current_core}"),
            &format!("network-toolkit_{current_core}_x64-setup.exe"),
        );
        let err = official_nsis_installer_asset(&same).unwrap_err();
        assert!(err.contains("高于当前版本"), "actual: {err}");

        let pre = official_url(
            &format!("v{next}-beta.1"),
            &format!("network-toolkit_{next}_x64-setup.exe"),
        );
        assert!(official_nsis_installer_asset(&pre).is_err());
        let sums = official_url(&tag, "SHA256SUMS.txt");
        assert!(official_nsis_installer_asset(&sums).is_err());
        assert_eq!(
            parse_official_release_asset(&sums).unwrap().file_name,
            "SHA256SUMS.txt"
        );
    }

    #[test]
    fn release_redirect_only_accepts_canonical_final_tags() {
        let official = "https://github.com/MosesMuxiXie/network-toolkit/releases/tag/v1.2.3";
        assert_eq!(
            tag_from_official_release_redirect(official).as_deref(),
            Some("v1.2.3")
        );
        assert_eq!(
            tag_from_official_release_redirect(
                "/MosesMuxiXie/network-toolkit/releases/tag/v1.2.3/"
            )
            .as_deref(),
            Some("v1.2.3")
        );
        for bad in [
            "https://github.com/other/network-toolkit/releases/tag/v1.2.3",
            "https://evil.example/MosesMuxiXie/network-toolkit/releases/tag/v1.2.3",
            "https://github.com/MosesMuxiXie/network-toolkit/releases/tag/v1.2.3-beta.1",
            "https://github.com/MosesMuxiXie/network-toolkit/releases/tag/1.2.3",
            "https://github.com/MosesMuxiXie/network-toolkit/releases/tag/v1.2.3?x=1",
            "https://github.com/MosesMuxiXie/network-toolkit/releases/latest",
        ] {
            assert!(
                tag_from_official_release_redirect(bad).is_none(),
                "accepted {bad}"
            );
        }
    }

    #[test]
    fn redirect_fallback_offers_deterministic_release_assets() {
        let mut assets = fallback_release_assets("v9.8.7");
        assert_eq!(assets.len(), 2);
        assert_eq!(assets[0].name, "network-toolkit_9.8.7_x64-setup.exe");
        assert_eq!(
            assets[0].url,
            "https://github.com/MosesMuxiXie/network-toolkit/releases/download/v9.8.7/network-toolkit_9.8.7_x64-setup.exe"
        );
        assert!(assets.iter().all(|a| a.digest.is_empty()));
        let manifest = format!(
            "{}  network-toolkit_9.8.7_x64-setup.exe\n{}  SHA256SUMS.txt\n",
            "a".repeat(64),
            "b".repeat(64)
        );
        enrich_digests_from_manifest(&mut assets, &manifest);
        assert_eq!(assets[0].digest, format!("sha256:{}", "a".repeat(64)));
        assert_eq!(assets[1].digest, format!("sha256:{}", "b".repeat(64)));
        // Without a matching installer digest, frontend `pickAsset` will not
        // offer automatic installation.
        assert!(fallback_release_assets("1.2.3").is_empty());
        assert!(fallback_release_assets("v1.2.3-beta.1").is_empty());
        assert!(fallback_release_assets("latest").is_empty());
    }

    #[test]
    fn installer_classification_only_executes_expected_setup_naming() {
        assert_eq!(
            classify_artifact("network-toolkit_1.3.0_x64-setup.exe"),
            InstallerKind::Nsis
        );
        assert_eq!(
            classify_artifact("ParallelNetworkToolkit_1.2.0_x64-setup.exe"),
            InstallerKind::Nsis
        );
        assert_eq!(
            classify_artifact("evil-setup.exe"),
            InstallerKind::DownloadOnly,
            "a bare 'setup' substring must not be treated as an installer"
        );
        assert_eq!(
            classify_artifact("network-toolkit_1.3.0_x64_en-US.msi"),
            InstallerKind::Msi
        );
        assert_eq!(
            classify_artifact("network-toolkit_1.3.0_windows-x64_portable.zip"),
            InstallerKind::Portable
        );
        assert_eq!(
            classify_artifact("SHA256SUMS.txt"),
            InstallerKind::DownloadOnly
        );
        assert_eq!(classify_artifact("notes.exe"), InstallerKind::DownloadOnly);
    }

    #[test]
    fn sha256_manifest_fills_missing_digest_and_normalizes_prefix() {
        let digest = "AB".repeat(32);
        let mut assets = vec![
            UpdateAsset {
                name: "network-toolkit_1.3.0_x64-setup.exe".into(),
                size: 1,
                url: "https://github.com/x".into(),
                digest: String::new(),
            },
            UpdateAsset {
                name: "network-toolkit_1.3.0_x64_en-US.msi".into(),
                size: 1,
                url: "https://github.com/y".into(),
                digest: format!("sha256:{digest}"),
            },
        ];
        let manifest = format!(
            "{digest}  network-toolkit_1.3.0_x64-setup.exe\r\n{0} *network-toolkit_1.3.0_x64_en-US.msi\r\n{0}  SHA256SUMS.txt\r\nbad line\n",
            "00".repeat(32)
        );
        enrich_digests_from_manifest(&mut assets, &manifest);
        assert_eq!(
            normalize_sha256(&assets[0].digest).unwrap(),
            digest.to_ascii_lowercase()
        );
        assert_eq!(
            normalize_sha256(&assets[1].digest).unwrap(),
            digest.to_ascii_lowercase(),
            "existing release digest must not be overwritten"
        );
        assert!(normalize_sha256("sha256:xyz").is_none());
        assert_eq!(sha256_manifest(&manifest).len(), 3);
    }

    #[test]
    fn sha256_matches_known_vector() {
        let dir = temp_dir("sha-vector");
        let p = dir.join("abc.txt");
        std::fs::write(&p, b"abc").unwrap();
        assert_eq!(
            sha256_file(&p).unwrap(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn release_json_compares_against_compiled_version_and_filters_assets() {
        let version = SemVersion::parse(APP_VERSION).unwrap();
        let next_raw = format!("{}.{}.{}", version.major, version.minor, version.patch + 1);
        let next = next_raw.clone();
        let same = format!("v{APP_VERSION}");
        let setup_name = format!("network-toolkit_{next_raw}_x64-setup.exe");
        let setup_url = official_url(&format!("v{next_raw}"), &setup_name);
        let newer = format!(
            r#"{{"tag_name":"v{next_raw}","body":"修复若干问题","assets":[{{"name":"{setup_name}","size":42,"browser_download_url":"{setup_url}","digest":"sha256:{}"}},{{"name":"network-toolkit_{next_raw}_x64-setup.exe","size":42,"browser_download_url":"https://evil.example/network-toolkit_{next_raw}_x64-setup.exe","digest":"sha256:{}"}},{{"name":"note.txt","size":1,"browser_download_url":"{setup_url}"}}]}}"#,
            "ab".repeat(32),
            "cd".repeat(32)
        );
        let info = build_update_info(&serde_json::from_str(&newer).unwrap(), "api").unwrap();
        assert_eq!(info.latest, next);
        assert_eq!(info.current, APP_VERSION);
        assert!(info.has_update);
        assert_eq!(
            info.assets.len(),
            1,
            "untrusted and mismatched assets are filtered"
        );
        assert_eq!(info.assets[0].name, setup_name);
        assert!(info.assets[0].digest.starts_with("sha256:"));
        assert!(info
            .html_url
            .starts_with("https://github.com/MosesMuxiXie/network-toolkit/releases/tag/v"));
        assert_eq!(info.notes, "修复若干问题");

        let current: serde_json::Value =
            serde_json::from_str(&format!(r#"{{"tag_name":"{same}"}}"#)).unwrap();
        assert!(!build_update_info(&current, "api").unwrap().has_update);

        let prerelease_flag: serde_json::Value = serde_json::from_str(&format!(
            r#"{{"tag_name":"v{next_raw}","prerelease":true}}"#
        ))
        .unwrap();
        assert!(build_update_info(&prerelease_flag, "api").is_none());

        let prerelease_tag: serde_json::Value =
            serde_json::from_str(&format!(r#"{{"tag_name":"v{next_raw}-beta.1"}}"#)).unwrap();
        let pre = build_update_info(&prerelease_tag, "api").unwrap();
        assert!(
            !pre.has_update,
            "stable channel must ignore semver prereleases"
        );

        let draft: serde_json::Value =
            serde_json::from_str(&format!(r#"{{"tag_name":"v{next_raw}","draft":true}}"#)).unwrap();
        assert!(build_update_info(&draft, "api").is_none());
    }

    #[test]
    fn test_url_sanitizer_stays_loopback_only() {
        assert_eq!(
            split_url("https://User:pw@GitHub.com:443/x/y.zip")
                .unwrap()
                .1,
            "github.com"
        );
        assert_eq!(sanitize_file_name("c%20d.zip?x=1"), "c_20d.zip");
        assert_eq!(sanitize_file_name(".."), "download.bin");
        assert!(validate_test_asset_url("https://github.com/a/setup.exe").is_err());
    }

    fn serve_http(
        body: Vec<u8>,
        conns: usize,
    ) -> (
        u16,
        std::sync::Arc<std::sync::atomic::AtomicUsize>,
        std::sync::Arc<std::sync::atomic::AtomicBool>,
        std::thread::JoinHandle<()>,
    ) {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind failed");
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).expect("nonblocking failed");
        let accepted = std::sync::Arc::new(AtomicUsize::new(0));
        let stop = std::sync::Arc::new(AtomicBool::new(false));
        let accepted_thread = accepted.clone();
        let stop_thread = stop.clone();
        let handle = std::thread::spawn(move || {
            use std::io::{Read, Write};
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
            while accepted_thread.load(Ordering::SeqCst) < conns
                && !stop_thread.load(Ordering::SeqCst)
                && std::time::Instant::now() < deadline
            {
                let (mut s, _) = match listener.accept() {
                    Ok(v) => {
                        accepted_thread.fetch_add(1, Ordering::SeqCst);
                        v
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(std::time::Duration::from_millis(5));
                        continue;
                    }
                    Err(_) => break,
                };
                let _ = s.set_nonblocking(false);
                let mut buf = [0u8; 4096];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                let head_only = req.starts_with("HEAD");
                let mut resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                )
                .into_bytes();
                if !head_only {
                    resp.extend_from_slice(&body);
                }
                let _ = s.write_all(&resp);
                let _ = s.flush();
            }
        });
        (port, accepted, stop, handle)
    }

    #[test]
    fn update_download_streams_1mb_and_deletes_on_bad_sha() {
        let _serial = io_lock();
        let body = vec![0x5Au8; 1024 * 1024];
        let digest = {
            use sha2::{Digest, Sha256};
            let mut h = Sha256::new();
            h.update(&body);
            h.finalize()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        };
        let dir = temp_dir("update-dl");
        std::env::set_var("SU_UPDATE_DIR", &dir);
        reset_test_state();

        let (port, accepted, stop, server) = serve_http(body.clone(), 4);
        let url = format!("http://127.0.0.1:{port}/test-1mb.bin");
        let landed = dir.join("test-1mb.bin");

        let ok = install_test_artifact(&url, &digest).unwrap();
        assert_eq!(
            ok,
            InstallOutcome::ManualDownload {
                portable: false,
                path: landed.clone(),
                bytes: 1024 * 1024,
            }
        );
        assert!(ok.message().contains("已下载"), "actual: {}", ok.message());
        assert_eq!(snapshot_progress().stage, "done");
        assert_eq!(std::fs::metadata(&landed).unwrap().len(), 1024 * 1024);
        assert_eq!(std::fs::read(&landed).unwrap(), body);

        let bad = install_test_artifact(&url, &"0".repeat(64)).unwrap_err();
        assert!(
            bad.message().contains("SHA-256 不匹配"),
            "actual: {}",
            bad.message()
        );
        assert!(!landed.exists(), "a corrupt download must be removed");

        let empty = install_test_artifact(&url, "").unwrap_err();
        assert!(empty.message().contains("SHA256") || empty.message().contains("SHA-256"));

        stop.store(true, std::sync::atomic::Ordering::SeqCst);
        server.join().ok();
        assert_eq!(accepted.load(std::sync::atomic::Ordering::SeqCst), 4);
        std::env::remove_var("SU_UPDATE_DIR");
        reset_test_state();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cancelled_preflight_never_starts_http_or_leaves_a_file() {
        let _serial = io_lock();
        let dir = temp_dir("cancel-preflight");
        std::env::set_var("SU_UPDATE_DIR", &dir);
        reset_test_state();
        {
            let mut state = state_lock();
            state.running = true;
            state.cancel_requested = true;
        }
        // Port 9 is not a working HTTP server; reaching the network would fail
        // with download errors/timeouts instead of a fast structured cancel.
        let url = "http://127.0.0.1:9/should-not-exist.bin";
        let failure = install_test_artifact(url, &"0".repeat(64)).unwrap_err();
        assert!(
            matches!(failure, InstallFailure::Cancelled(_)),
            "actual: {failure:?}"
        );
        assert!(!dir.join("should-not-exist.bin").exists());

        let public = finish_install_attempt(Err(failure)).unwrap_err();
        assert!(public.contains("已取消"));
        assert_eq!(snapshot_progress().stage, "cancelled");
        assert!(!state_lock().running);
        assert!(!state_lock().cancel_requested);

        std::env::remove_var("SU_UPDATE_DIR");
        reset_test_state();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[cfg(windows)]
    fn install_is_mutually_exclusive_and_cancel_cannot_undo_launch() {
        let _serial = io_lock();
        reset_test_state();

        begin_install_attempt().unwrap();
        assert!(
            begin_install_attempt().is_err(),
            "a second install must be rejected"
        );
        cancel_update().unwrap();
        assert!(cancel_requested());
        assert_eq!(snapshot_progress().stage, "cancelled");
        assert!(matches!(
            enter_launching(),
            Err(InstallFailure::Cancelled(_))
        ));
        let cancelled = finish_install_attempt(Err(InstallFailure::Cancelled(
            "已取消更新，已清理临时文件".to_string(),
        )))
        .unwrap_err();
        assert!(cancelled.contains("已取消"));
        assert_eq!(snapshot_progress().stage, "cancelled");
        assert!(!state_lock().running);
        assert!(!state_lock().cancel_requested);

        begin_install_attempt().unwrap();
        assert!(cancel_update().is_ok());
        // A fresh attempt clears the previous request.
        finish_install_attempt(Err(InstallFailure::Cancelled("reset".to_string()))).unwrap_err();
        begin_install_attempt().unwrap();
        assert!(!cancel_requested());
        enter_launching().unwrap();
        assert!(cancel_update().is_err(), "launch stage is irreversible");
        assert_eq!(snapshot_progress().stage, "launching");
        let done = finish_install_attempt(Ok(InstallOutcome::InstallerStarted {
            path: PathBuf::from("setup.exe"),
            bytes: 42,
        }))
        .unwrap();
        assert!(done.contains("安装程序已启动"));
        assert_eq!(snapshot_progress().stage, "launching");
        assert!(!state_lock().running);
        assert!(!state_lock().cancel_requested);
        reset_test_state();
    }

    /// Run explicitly against real GitHub: `cargo test --lib live_check -- --ignored --nocapture`.
    #[test]
    #[ignore]
    fn live_check_update_returns_current_version() {
        let info = check_update_blocking(true).expect("live update check failed");
        println!(
            "LIVE source={} current={} latest={} has_update={} assets={} notes_len={}",
            info.source,
            info.current,
            info.latest,
            info.has_update,
            info.assets.len(),
            info.notes.chars().count()
        );
        assert_eq!(info.current, APP_VERSION);
        // Unauthenticated API calls share the runner's address and can be rate
        // limited. The redirect fallback carries no notes; when a newer release
        // exists it derives the deterministic installer/checksum asset URLs.
        assert!(info.source == "api" || info.source == "redirect");
        assert!(info
            .html_url
            .starts_with("https://github.com/MosesMuxiXie/network-toolkit/releases/"));
        if info.source == "api" {
            assert!(info
                .assets
                .iter()
                .any(|a| a.name.ends_with("_x64-setup.exe")));
        } else if !info.has_update {
            assert!(info.assets.is_empty());
        } else {
            assert!(info
                .assets
                .iter()
                .any(|a| a.name.ends_with("_x64-setup.exe")));
        }
    }
}
