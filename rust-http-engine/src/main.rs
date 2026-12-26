use reqwest::blocking::Client;
use reqwest::header::{
    HeaderMap, HeaderValue, CONTENT_LENGTH, CONTENT_RANGE, ETAG, IF_RANGE, LAST_MODIFIED, RANGE,
    REFERER,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::error::Error;
use std::fs::{self, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tiny_http::{Header, Request, Response, Server};

mod bt;
mod preview;
mod portable;
mod integrity;
mod verification;
mod resume;
mod scheduler;
mod quick_transfer;
mod cloud_share;
mod quark;
mod quark_account;
mod quark_replacement;
#[cfg(test)]
mod quark_replacement_tests;
#[cfg(target_os = "linux")]
mod linux_credentials;
#[cfg(target_os = "macos")]
mod macos_credentials;

const MAX_HTTP_CONNECTIONS: usize = if cfg!(windows) { 2048 } else { 32 };

fn valid_hash(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|c| c.is_ascii_hexdigit())
}

fn hash_file(path: &str) -> Result<String, String> {
    let mut file = fs::File::open(path).map_err(|e| e.to_string())?;
    let mut hash = Sha256::new();
    let mut buffer = vec![0; 1024 * 1024];
    loop {
        let n = file.read(&mut buffer).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
    }
    Ok(format!("{:x}", hash.finalize()))
}

#[derive(Clone, Serialize, Deserialize)]
struct Segment {
    start: u64,
    end: u64,
    done: u64,
}

#[derive(Clone, Serialize)]
struct ConnectionDiagnostic {
    segment: usize,
    attempt: usize,
    phase: String,
    http_status: Option<u16>,
    header_wait_ms: Option<u64>,
    bytes: u64,
    speed: u64,
    final_url: Option<String>,
    remote_address: Option<String>,
    protocol: Option<String>,
    peak_speed: u64,
    written_bytes: u64,
    read_us: u64,
    write_lock_wait_us: u64,
    write_us: u64,
    read_calls: u64,
    #[serde(skip)]
    phase_started: Instant,
    #[serde(skip)]
    previous_bytes: u64,
    #[serde(skip)]
    started: Instant,
    #[serde(skip)]
    last_data: Instant,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct AddressStats {
    final_url: String,
    transport_peer: String,
    protocol: String,
    requests: u64,
    received_bytes: u64,
    request_duration_ms: u64,
    peak_sampled_connection_bps: u64,
}

fn add_address_sample(stats: &mut HashMap<String, AddressStats>, d: &ConnectionDiagnostic) {
    let Some(url) = &d.final_url else {
        return;
    };
    let peer = d.remote_address.clone().unwrap_or_else(|| "unknown".into());
    let key = format!("{}|{}", url, peer);
    let entry = stats.entry(key).or_default();
    entry.final_url = url.clone();
    entry.transport_peer = peer;
    entry.protocol = d.protocol.clone().unwrap_or_default();
    entry.requests += 1;
    entry.received_bytes += d.bytes;
    entry.request_duration_ms += d.started.elapsed().as_millis() as u64;
    entry.peak_sampled_connection_bps = entry.peak_sampled_connection_bps.max(d.peak_speed);
}

fn address_report(task: &Task) -> Vec<Value> {
    let mut stats = task.address_stats.clone();
    for d in task.diagnostics.values() {
        add_address_sample(&mut stats, d);
    }
    let mut result: Vec<_> = stats
        .values()
        .map(|a| {
            let mut value = serde_json::to_value(a).unwrap_or_default();
            value["average_connection_bps"] =
                json!(a.received_bytes.saturating_mul(1000) / a.request_duration_ms.max(1));
            value
        })
        .collect();
    result.sort_by(|a, b| {
        b["peak_sampled_connection_bps"]
            .as_u64()
            .cmp(&a["peak_sampled_connection_bps"].as_u64())
    });
    result
}

fn archive_request(task: &mut Task, d: ConnectionDiagnostic, reason: String) {
    add_address_sample(&mut task.address_stats, &d);
    task.recent_requests.push_back(json!({
        "segment":d.segment, "attempt":d.attempt, "finalUrl":d.final_url,
        "transportPeer":d.remote_address, "protocol":d.protocol,
        "httpStatus":d.http_status, "headerWaitMs":d.header_wait_ms,
        "bytes":d.bytes, "writtenBytes":d.written_bytes,
        "averageConnectionBps":(d.bytes as f64 / d.started.elapsed().as_secs_f64().max(0.001)) as u64,
        "peakSampledConnectionBps":d.peak_speed,
        "readUs":d.read_us,"writeLockWaitUs":d.write_lock_wait_us,
        "writeUs":d.write_us,"readCalls":d.read_calls,
        "durationMs":d.started.elapsed().as_millis() as u64,"result":reason
    }));
    while task.recent_requests.len() > 64 {
        task.recent_requests.pop_front();
    }
}

fn archive_interrupted(task: &mut Task) {
    task.scheduler = scheduler::Control::default();
    if task.remote_check.skipped() && task.integrity_status == "本次已跳过远程核对" {
        task.integrity_status.clear();
    }
    task.remote_check = resume::RemoteCheck::Required;
    task.verification.finish_phase();
    if task.integrity_status.starts_with("正在校验") || task.integrity_status.starts_with("后台校验") {
        task.integrity_status.clear();
    }
    let requests = std::mem::take(&mut task.diagnostics);
    for (_, d) in requests {
        archive_request(task, d, "请求被暂停、移除或调整连接数".into());
    }
}

#[derive(Clone, Serialize, Deserialize)]
struct Task {
    gid: String,
    source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    quark_file: Option<quark::File>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pending_quark: Option<quark_replacement::Candidate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    quark_direct: Option<quark::DirectLink>,
    // A user may accept unverified old ranges for one run only. A later
    // restart must compare them even if the same share returns a strong ETag.
    #[serde(default)]
    quark_recheck: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cloud_file: Option<cloud_share::File>,
    #[serde(default)]
    douyin_video: bool,
    #[serde(default)]
    bilibili_video: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    bilibili_audio: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    bilibili_audio_backups: Vec<String>,
    #[serde(default)]
    expected_sha256: Option<String>,
    #[serde(default)]
    integrity_status: String,
    dir: String,
    connections: usize,
    status: String,
    filename: String,
    output_path: String,
    part_path: String,
    total: u64,
    completed: u64,
    speed: u64,
    #[serde(skip)]
    speed_sample: Option<(u64, u64, Instant)>,
    range_supported: bool,
    validator: Option<String>,
    segments: Vec<Segment>,
    #[serde(default, skip_serializing_if = "integrity::Checksums::is_empty")]
    checksums: integrity::Checksums,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    local_stamp: Option<verification::Stamp>,
    #[serde(skip)]
    verification: verification::State,
    #[serde(skip)]
    local_verification_passes: u64,
    #[serde(default)]
    damaged_bytes: u64,
    error: String,
    #[serde(default)]
    generation: u64,
    #[serde(default)]
    queue_order: u64,
    #[serde(skip)]
    active_connections: usize,
    #[serde(skip)]
    scheduler: scheduler::Control,
    #[serde(default)]
    retry_count: u64,
    #[serde(skip)]
    run_retries: u64,
    #[serde(default)]
    single_response: bool,
    #[serde(default)]
    source_conflict: bool,
    #[serde(skip)]
    remote_check: resume::RemoteCheck,
    #[serde(default)]
    address_stats: HashMap<String, AddressStats>,
    #[serde(skip)]
    diagnostics: HashMap<usize, ConnectionDiagnostic>,
    #[serde(skip)]
    recent_requests: VecDeque<Value>,
    #[serde(skip, default = "new_io_lock")]
    io_lock: Arc<RwLock<()>>,
    #[serde(skip)]
    preview_request: Option<preview::RangeRequest>,
    #[serde(skip)]
    preview_cues: Option<Arc<preview::matroska::Index>>,
    #[serde(skip)]
    http_limit: Arc<Mutex<HttpLimit>>,
}

#[derive(Default)]
struct HttpLimit {
    bytes_per_second: u64,
    credit: f64,
    updated: Option<Instant>,
}

impl HttpLimit {
    fn set_rate(&mut self, rate: u64, now: Instant) {
        if self.bytes_per_second != rate {
            self.bytes_per_second = rate;
            self.credit = 0.0;
            self.updated = Some(now);
        }
    }

    fn take(&mut self, max: usize, now: Instant) -> Option<(usize, u64)> {
        let rate = self.bytes_per_second;
        if rate == 0 {
            return Some((max, 0));
        }
        let elapsed = self
            .updated
            .replace(now)
            .map_or(0.0, |at| now.duration_since(at).as_secs_f64());
        // Keep 100 ms of shared credit, independently of the per-read cap.
        // After a delayed wake-up, several reads can use the elapsed time.
        let capacity = (rate / 10).max(1);
        self.credit = (self.credit + elapsed * rate as f64).min(capacity as f64);
        let block = max.min((rate / 50).clamp(1, 64 * 1024) as usize);
        if self.credit < block as f64 {
            return None;
        }
        self.credit -= block as f64;
        Some((block, rate))
    }

    fn refund(&mut self, rate: u64, unused: usize) {
        // A setting change can happen while the network read is in flight.
        if self.bytes_per_second == rate {
            self.credit += unused as f64;
        }
    }
}

type Shared = Arc<Mutex<Task>>;

fn new_io_lock() -> Arc<RwLock<()>> {
    Arc::new(RwLock::new(()))
}

fn filename(url: &str) -> String {
    let path = url.split('?').next().unwrap_or(url);
    let raw = path.rsplit('/').next().unwrap_or("download");
    let github_zip = reqwest::Url::parse(url).ok().and_then(|url| {
        if url.host_str() != Some("github.com") {
            return None;
        }
        let parts = url.path_segments()?.collect::<Vec<_>>();
        match parts.as_slice() {
            [_, repo, "archive", "HEAD.zip"] => Some(format!("{repo}.zip")),
            _ => None,
        }
    });
    sanitize_filename(&percent_decode(github_zip.as_deref().unwrap_or(raw)))
}

fn sanitize_filename(raw: &str) -> String {
    let safe: String = raw
        .chars()
        .map(|c| {
            if c.is_control() || "<>:\"/\\|?*".contains(c) {
                '_'
            } else {
                c
            }
        })
        .collect();
    let safe = safe.trim().trim_matches('.');
    if safe.is_empty() {
        "download".to_string()
    } else {
        safe.to_string()
    }
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(a), Some(b)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push((a * 16 + b) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn save(task: &Task, state_dir: &Path) -> Result<(), String> {
    // Workers from an invalidated generation may still be winding down.
    if task.status == "removed" {
        return Ok(());
    }
    let file = state_dir.join(format!("{}.json", task.gid));
    let temp = state_dir.join(format!("{}.tmp", task.gid));
    fs::write(&temp, serde_json::to_vec(task).map_err(|e| e.to_string())?)
        .map_err(|e| e.to_string())?;
    // Replace the checkpoint without a gap where the task file is missing.
    fs::rename(temp, file).map_err(|e| e.to_string())
}

fn failed_quark_share(task: &Task) -> Option<&quark::File> {
    let file = task.quark_file.as_ref()?;
    (task.status == "error" && !file.personal && quark::share_id(&task.source).is_some())
        .then_some(file)
}

fn summary(task: &Task) -> Value {
    let mut result = json!({
        "gid": task.gid, "status": task.status, "dir": task.dir,
        "submissionId": task.gid.strip_prefix("http-r-"),
        "totalLength": task.total.to_string(),
        "completedLength": task.completed.to_string(),
        "downloadSpeed": task.speed.to_string(),
        "errorMessage": task.error,
        "activeConnections": task.active_connections,
        "configuredConnections": task.connections,
        "targetConnections": if task.status == "active" { task.scheduler.target } else { 0 },
        "connectionAdjustment": task.scheduler.reason,
        "slowReassignments": task.scheduler.reassignments(),
        "retryCount": task.retry_count,
        "rangeSupported": task.range_supported,
        "sourceUrl": task.source,
        "provider": if task.source.starts_with("baidu-cloud:") { Some("baidu") } else if task.douyin_video { Some("douyin") } else if task.bilibili_video { Some("bilibili") } else if task.cloud_file.is_some() { cloud_share::provider(&task.source).map(cloud_share::Provider::key) } else { task.quark_file.as_ref().map(|_| "quark") },
        "expectedSha256": task.expected_sha256,
        "integrityStatus": task.integrity_status,
        "verifyingContent": task.status == "active" && task.integrity_status.starts_with("正在校验"),
        "verificationMode": task.verification.mode,
        "verificationPhase": task.verification.phase,
        "verificationGeneration": task.generation,
        "canSkipRemoteVerification": resume::can_skip(task),
        "remoteVerificationSkipped": task.remote_check.skipped(),
        "verificationCheckedBytes": task.verification.checked,
        "verificationTotalBytes": task.verification.total,
        "verificationBytesPerSecond": task.verification.speed,
        "verificationEtaSeconds": task.verification.eta,
        "verificationReusedBytes": task.verification.reused,
        "localVerificationPasses": task.local_verification_passes,
        "verificationBackgroundBytes": task.verification.background,
        "damagedBytes": task.damaged_bytes,
        "files": [{"path": task.output_path, "uris": [{"uri": task.source}]}]
    });
    if let Some(file) = failed_quark_share(task) {
        // The picker only needs the original identity, never the stored authorization.
        let size = if file.size > 0 { file.size } else { task.total };
        result["quarkShareFile"] = json!({
            "id": file.id, "name": file.name, "size": size, "parentId": file.parent_id,
        });
        if quark_replacement::can_retry_original(task) {
            result["quarkRetryOriginal"] = json!(true);
        }
    }
    if task.pending_quark.is_some() {
        result["quarkReplacementPending"] = json!(true);
    }
    if let Some(file) = task.quark_file.as_ref().filter(|f| !f.personal && task.total == 0) {
        result["quarkShareSize"] = json!(file.size);
    }
    result
}

fn status(task: &Task) -> Value {
    let mut report = summary(task);
    report["addressStats"] = Value::Array(address_report(task));
    report["recentRequests"] = json!(task.recent_requests);
    report["connectionDiagnostics"] = Value::Array(task.diagnostics.values().map(|d| {
            let mut value = serde_json::to_value(d).unwrap_or_default();
            value["requestAgeMs"] = json!(d.started.elapsed().as_millis() as u64);
            value["averageConnectionBps"] = json!((d.bytes as f64 / d.started.elapsed().as_secs_f64().max(0.001)) as u64);
            value["idleMs"] = json!(d.last_data.elapsed().as_millis() as u64);
            value["phaseAgeMs"] = json!(d.phase_started.elapsed().as_millis() as u64);
            value
        }).collect());
    report
}

#[derive(Clone, Copy)]
enum VideoSite {
    Douyin,
    Bilibili,
}

fn is_video_media_url(source: &str, site: VideoSite) -> bool {
    let Ok(url) = reqwest::Url::parse(source) else {
        return false;
    };
    url.scheme() == "https"
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.host_str().is_some_and(|host| {
            let domains: &[&str] = match site {
                VideoSite::Douyin => &[
                    "douyinvod.com",
                    "douyin.com",
                    "bytecdn.cn",
                    "bytecdn.com",
                    "byteimg.com",
                    "byteimg.cn",
                    "ibytedtos.com",
                    "snssdk.com",
                    "amemv.com",
                ],
                VideoSite::Bilibili => &[
                    "bilivideo.com",
                    "bilivideo.cn",
                    "bilibili.com",
                    "biliapi.net",
                ],
            };
            domains.iter().any(|domain| {
                host == *domain
                    || host
                        .strip_suffix(*domain)
                        .is_some_and(|prefix| prefix.ends_with('.'))
            })
        })
}

fn client(https_only: bool, video: Option<VideoSite>) -> Result<Client, String> {
    let mut builder = Client::builder()
        .https_only(https_only)
        .referer(!https_only)
        .connect_timeout(Duration::from_secs(15))
        .tcp_nodelay(true)
        .pool_max_idle_per_host(32)
        .pool_idle_timeout(Duration::from_secs(90))
        .user_agent("ClearDownload/0.1");
    if let Some(site) = video {
        let (referer, user_agent) = match site {
            VideoSite::Douyin => ("https://www.douyin.com/", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile Safari/604.1"),
            VideoSite::Bilibili => ("https://www.bilibili.com/", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"),
        };
        let mut headers = HeaderMap::new();
        headers.insert(REFERER, HeaderValue::from_static(referer));
        builder = builder.default_headers(headers).user_agent(user_agent);
    }
    if https_only {
        builder = builder.redirect(reqwest::redirect::Policy::custom(move |attempt| {
            if video.is_some_and(|site| !is_video_media_url(attempt.url().as_str(), site)) {
                return attempt.error("视频重定向到了不支持的媒体域名");
            }
            if attempt.previous().len() >= 10
                || attempt.previous().first().is_some_and(|url| {
                    url.host_str() == Some("drive-pc.quark.cn")
                        && url.path() == "/1/clouddrive/file/download"
                })
            {
                attempt.stop()
            } else {
                attempt.follow()
            }
        }));
    }
    builder.build().map_err(|e| e.to_string())
}

fn request_error(error: reqwest::Error) -> String {
    // Keep the OS error without including the URLs or request details in the chain.
    let mut source = error.source();
    while let Some(cause) = source {
        if let Some(io) = cause
            .downcast_ref::<std::io::Error>()
            .filter(|io| io.raw_os_error().is_some())
        {
            return format!("网络请求失败：{io}");
        }
        source = cause.source();
    }
    if error.is_timeout() {
        return "网络请求超时".into();
    }
    if error.is_connect() {
        return "无法连接下载源".into();
    }
    error.without_url().to_string()
}

fn parse_content_range(value: &str) -> Option<(u64, u64, u64)> {
    let value = value.strip_prefix("bytes ")?;
    let (range, total) = value.split_once('/')?;
    let (start, end) = range.split_once('-')?;
    Some((start.parse().ok()?, end.parse().ok()?, total.parse().ok()?))
}

fn request_source(
    http: &Client,
    source: &str,
    quark_download: Option<&quark::Download>,
) -> reqwest::blocking::RequestBuilder {
    match quark_download {
        Some(download) => download.request(http),
        None => http.get(source),
    }
}

fn probe(
    shared: &Shared,
    task: &mut Task,
    http: &Client,
    quark_download: Option<&quark::Download>,
) -> Result<Option<reqwest::Url>, String> {
    if let Some(candidate) = task.pending_quark.take() {
        let download = quark_download.ok_or("未能获取新的夸克下载地址")?;
        quark_replacement::probe(shared, task, http, download, candidate)?;
        return Ok(None);
    }
    if !task.segments.is_empty() {
        if task.range_supported {
            let response = request_source(http, &task.source, quark_download)
                .header(RANGE, "bytes=0-0")
                .send()
                .map_err(request_error)?;
            let direct = resume::direct(task);
            if direct || task.quark_file.is_some() {
                resume::check_probe(&response, task.total)?;
            } else if response.status().as_u16() != 206 || response.headers()
                .get(CONTENT_RANGE).and_then(|v| v.to_str().ok()).and_then(parse_content_range)
                != Some((0, 0, task.total))
            {
                return Err("下载源的文件长度或分段支持已变化，无法安全续传".to_string());
            }
            let current = resume::validator(response.headers()).map(str::to_owned);
            let redirect = task.douyin_video.then(|| response.url().clone());
            drop(response);
            if direct {
                resume::confirm_source(task, shared, http, current)?;
            } else if task.completed > 0 && (task.quark_recheck || (task.quark_direct.is_some()
                && (resume::requested(task) || task.validator != current
                    || !current.as_deref().is_some_and(resume::strong)))) {
                let download = quark_download.ok_or("缺少夸克续传地址")?;
                quark_replacement::compare_or_skip(shared, task, http, download, current)?;
            } else if task.validator.is_some() && task.validator != current {
                return Err("下载源的文件版本已变化，无法安全续传".to_string());
            }
            return Ok(redirect);
        }
        return Ok(None);
    }
    let response = request_source(http, &task.source, quark_download)
        .header(RANGE, "bytes=0-0")
        .send()
        .map_err(request_error)?;
    if resume::direct(task) || task.quark_file.is_some() {
        resume::check_status(response.status().as_u16())?;
    }
    if !response.status().is_success() {
        return Err(format!("HTTP {}", response.status()));
    }
    let range = if response.status().as_u16() == 206 {
        response
            .headers()
            .get(CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_content_range)
    } else {
        None
    };
    if response.status().as_u16() == 206 && range.is_none() {
        return Err("服务器返回了无效的 Content-Range".to_string());
    }
    task.range_supported = matches!(range, Some((0, 0, _)));
    task.total = if let Some((0, 0, total)) = range {
        total
    } else {
        response
            .headers()
            .get(CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.parse().ok())
            .unwrap_or(0)
    };
    if let Some(file) = &task.quark_file {
        if file.size > 0 && task.total > 0 && task.total != file.size {
            return Err("夸克下载响应的文件大小与分享列表不一致".into());
        }
    }
    if let Some(file) = &task.cloud_file {
        if cloud_share::provider(&task.source) == Some(cloud_share::Provider::Uc)
            && file.size > 0 && task.total > 0 && task.total != file.size
        {
            return Err("UC 网盘下载响应的文件大小与分享列表不一致".into());
        }
    }
    task.validator = resume::validator(response.headers()).map(str::to_owned);
    task.segments.push(Segment {
        start: 0,
        end: task.total.saturating_sub(1),
        done: 0,
    });
    Ok(task.douyin_video.then(|| response.url().clone()))
}

enum SegmentOutcome {
    Finished,
    Yielded,
    Reassigned,
    Retired,
}

fn download_read_buffer_size(connections: usize) -> usize {
    const MAX_BUFFER_PER_CONNECTION: usize = 512 * 1024;
    const BUFFER_BUDGET_PER_TASK: usize = 128 * 1024 * 1024;
    (BUFFER_BUDGET_PER_TASK / connections.clamp(1, MAX_HTTP_CONNECTIONS))
        .min(MAX_BUFFER_PER_CONNECTION)
}

fn download_segment_once(
    task: Shared,
    index: usize,
    generation: u64,
    lane: usize,
    http: Client,
    quark_download: Option<&quark::Download>,
    douyin_cdn: Option<&reqwest::Url>,
) -> Result<SegmentOutcome, String> {
    let (source, part_path, segment, ranged, total, validator, io_lock, http_limit, buffer_size, direct, checked_share) = {
        let t = task.lock().map_err(|e| e.to_string())?;
        if t.generation != generation || t.status != "active" {
            return Ok(SegmentOutcome::Finished);
        }
        (
            t.source.clone(),
            t.part_path.clone(),
            t.segments[index].clone(),
            t.range_supported,
            t.total,
            t.remote_check.pin().or(t.validator.as_deref()).map(str::to_owned),
            t.io_lock.clone(),
            t.http_limit.clone(),
            download_read_buffer_size(if t.range_supported { t.connections } else { 1 }),
            resume::direct(&t),
            t.quark_file.as_ref().is_some_and(|file| !file.personal)
                && (t.remote_check.skipped() || t.validator.as_deref().is_some_and(resume::strong)),
        )
    };
    if total > 0 && segment.done >= segment.end - segment.start + 1 {
        return Ok(SegmentOutcome::Finished);
    }
    let source = douyin_cdn.map_or(source.as_str(), reqwest::Url::as_str);
    let mut request = request_source(&http, source, quark_download);
    if ranged {
        if checked_share {
            request = request.header(reqwest::header::ACCEPT_ENCODING, "identity");
        }
        request = request.header(
            RANGE,
            format!("bytes={}-{}", segment.start + segment.done, segment.end),
        );
        if let Some(value) = validator.as_deref() {
            request = request.header(IF_RANGE, value);
        }
    }
    let started = Instant::now();
    let mut response = request.send().map_err(request_error)?;
    {
        let mut t = task.lock().map_err(|e| e.to_string())?;
        if t.generation != generation {
            return Ok(SegmentOutcome::Finished);
        }
        if let Some(d) = t.diagnostics.get_mut(&index) {
            d.http_status = Some(response.status().as_u16());
            d.final_url = Some(if quark_download.is_some() || douyin_cdn.is_some() {
                response.url().origin().ascii_serialization()
            } else {
                response.url().to_string()
            });
            d.remote_address = response.remote_addr().map(|a| a.to_string());
            d.protocol = Some(format!("{:?}", response.version()));
            d.header_wait_ms = Some(started.elapsed().as_millis() as u64);
            d.phase = "准备写入文件".to_string();
            d.phase_started = Instant::now();
        }
    }
    if direct || checked_share || response.status().as_u16() == 412 {
        resume::check_status(response.status().as_u16())?;
    }
    if direct {
        if ranged && (response.status().as_u16() == 200
            || (response.status().as_u16() == 206 && validator.is_some()
                && resume::validator(response.headers()) != validator.as_deref())) {
            return Err(resume::CHANGED.into());
        }
    }
    if ranged {
        if checked_share && validator.is_some() && response.status().as_u16() == 206
            && resume::validator(response.headers()) != validator.as_deref()
        {
            return Err("夸克分享的文件版本已变化，已保留进度".into());
        }
        if response.status().as_u16() != 206 {
            return Err(format!(
                "服务器未返回分段内容（HTTP {}），无法安全续传",
                response.status().as_u16()
            ));
        }
        let actual = response
            .headers()
            .get(CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_content_range);
        if actual != Some((segment.start + segment.done, segment.end, total))
            || ((direct || checked_share) && !resume::identity_range(&response, segment.end - segment.start + 1 - segment.done))
        {
            return Err(resume::WRONG_RANGE.into());
        }
    } else if !response.status().is_success() {
        return Err(format!("HTTP {}", response.status()));
    }
    let mut file = {
        let _guard = io_lock.read().map_err(|e| e.to_string())?;
        let current = task.lock().map_err(|e| e.to_string())?;
        if current.status != "active" || current.generation != generation {
            return Ok(SegmentOutcome::Finished);
        }
        OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(&part_path)
            .map_err(|e| e.to_string())?
    };
    file.seek(SeekFrom::Start(segment.start + segment.done))
        .map_err(|e| e.to_string())?;
    let mut digest = (direct && ranged)
        .then(|| integrity::Writer::new(segment.start + segment.done));
    let mut buffer = vec![0_u8; buffer_size];
    loop {
        {
            let t = task.lock().map_err(|e| e.to_string())?;
            if t.status != "active" || t.generation != generation {
                return Ok(SegmentOutcome::Finished);
            }
            if preview::should_yield(&t, index) {
                return Ok(SegmentOutcome::Yielded);
            }
            // A newly lowered global rate can strand many lanes behind
            // the limiter. Otherwise finish already-issued requests.
            if t.scheduler.retire_on_read && lane >= t.scheduler.target
                && segment.end - segment.start + 1 - t.segments[index].done >= MIN_TAIL_BLOCK
            {
                return Ok(SegmentOutcome::Retired);
            }
            if t.scheduler.should_reassign(&t, index) {
                return Ok(SegmentOutcome::Reassigned);
            }
        }
        let allowance = http_limit
            .lock()
            .map_err(|e| e.to_string())?
            .take(buffer.len(), Instant::now());
        let Some((allowed, rate)) = allowance else {
            thread::sleep(Duration::from_millis(10));
            continue;
        };
        {
            let mut t = task.lock().map_err(|e| e.to_string())?;
            if t.generation != generation || t.status != "active" {
                return Ok(SegmentOutcome::Finished);
            }
            if let Some(d) = t.diagnostics.get_mut(&index) {
                d.phase = "网络读取".to_string();
                d.phase_started = Instant::now();
            }
        }
        let read_started = Instant::now();
        let read_result = response.read(&mut buffer[..allowed]);
        let read_us = read_started.elapsed().as_micros() as u64;
        let used = read_result.as_ref().copied().unwrap_or_default();
        if rate != 0 && used < allowed {
            http_limit
                .lock()
                .map_err(|e| e.to_string())?
                .refund(rate, allowed - used);
        }
        {
            let mut t = task.lock().map_err(|e| e.to_string())?;
            if t.generation != generation || t.status != "active" {
                return Ok(SegmentOutcome::Finished);
            }
            if let Some(d) = t.diagnostics.get_mut(&index) {
                d.read_us += read_us;
                d.read_calls += 1;
                if let Ok(n) = read_result.as_ref() {
                    d.bytes += *n as u64;
                    if *n > 0 {
                        d.last_data = Instant::now();
                    }
                }
                d.phase = "等待写入锁".to_string();
                d.phase_started = Instant::now();
            }
        }
        let n = read_result.map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        let wait_started = Instant::now();
        // Disjoint file ranges can write concurrently. Restart/truncation takes
        // the exclusive guard and waits for old-generation writes to finish.
        let _write_guard = io_lock.read().map_err(|e| e.to_string())?;
        let wait_us = wait_started.elapsed().as_micros() as u64;
        {
            let mut t = task.lock().map_err(|e| e.to_string())?;
            if t.status != "active" || t.generation != generation {
                return Ok(SegmentOutcome::Finished);
            }
            if total > 0 && t.segments[index].done + n as u64 > segment.end - segment.start + 1 {
                return Err("服务器返回的数据超出预期范围".to_string());
            }
            if let Some(d) = t.diagnostics.get_mut(&index) {
                d.write_lock_wait_us += wait_us;
                d.phase = "磁盘写入".to_string();
                d.phase_started = Instant::now();
            }
        }
        let write_started = Instant::now();
        let written = file.write_all(&buffer[..n]);
        let write_us = write_started.elapsed().as_micros() as u64;
        let hashes = digest.as_mut().map(|w| w.push(&buffer[..n]));
        let mut t = task.lock().map_err(|e| e.to_string())?;
        if t.status != "active" || t.generation != generation {
            return Ok(SegmentOutcome::Finished);
        }
        if let Some(d) = t.diagnostics.get_mut(&index) {
            d.write_us += write_us;
            if written.is_ok() {
                d.written_bytes += n as u64;
            }
        }
        written.map_err(|e| e.to_string())?;
        if let Some(records) = hashes {
            t.checksums.extend(records);
        }
        t.segments[index].done += n as u64;
        t.completed += n as u64;
    }
    file.flush().map_err(|e| e.to_string())?;
    let t = task.lock().map_err(|e| e.to_string())?;
    if t.generation == generation
        && t.status == "active"
        && total > 0
        && t.segments[index].done != t.segments[index].end - segment.start + 1
    {
        return Err("连接提前断开，分段尚未下载完整".to_string());
    }
    Ok(SegmentOutcome::Finished)
}

fn download_segment(
    task: Shared,
    index: usize,
    generation: u64,
    lane: usize,
    http: Client,
    quark_download: Option<&quark::Download>,
    douyin_cdn: Option<&reqwest::Url>,
) -> Result<SegmentOutcome, String> {
    let mut attempt = 0;
    let mut failures = 0;
    loop {
        {
            let mut t = task.lock().map_err(|e| e.to_string())?;
            if t.status != "active" || t.generation != generation {
                return Ok(SegmentOutcome::Finished);
            }
            if lane >= t.scheduler.target {
                return Ok(SegmentOutcome::Retired);
            }
            t.active_connections += 1;
            t.diagnostics.insert(
                index,
                ConnectionDiagnostic {
                    segment: index,
                    attempt: attempt + 1,
                    phase: "等待响应头".to_string(),
                    http_status: None,
                    header_wait_ms: None,
                    bytes: 0,
                    speed: 0,
                    final_url: None,
                    remote_address: None,
                    protocol: None,
                    peak_speed: 0,
                    written_bytes: 0,
                    read_us: 0,
                    write_lock_wait_us: 0,
                    write_us: 0,
                    read_calls: 0,
                    phase_started: Instant::now(),
                    previous_bytes: 0,
                    started: Instant::now(),
                    last_data: Instant::now(),
                },
            );
        }
        let result = download_segment_once(
            task.clone(),
            index,
            generation,
            lane,
            http.clone(),
            quark_download,
            douyin_cdn,
        );
        {
            let mut t = task.lock().map_err(|e| e.to_string())?;
            if t.generation == generation {
                t.active_connections = t.active_connections.saturating_sub(1);
                if let Some(d) = t.diagnostics.remove(&index) {
                    t.scheduler.record(&d, &result);
                    let reason = match &result {
                        Ok(SegmentOutcome::Finished) => "分片完成".to_string(),
                        Ok(SegmentOutcome::Yielded) => "让出连接供视频跳转".to_string(),
                        Ok(SegmentOutcome::Reassigned) => "慢速分段，重新分配未下载部分".into(),
                        Ok(SegmentOutcome::Retired) => "调整并发数".into(),
                        Err(error) => error.clone(),
                    };
                    archive_request(&mut t, d, reason);
                }
            }
        }
        attempt += 1;
        let last_error = match result {
            Ok(outcome) => return Ok(outcome),
            Err(error) => {
                failures += 1;
                error
            }
        };
        let active = {
            let t = task.lock().map_err(|e| e.to_string())?;
            t.status == "active" && t.generation == generation
        };
        if !active {
            return Ok(SegmentOutcome::Finished);
        }
        if failures >= 5 || resume::terminal(&last_error) {
            return Err(last_error);
        }
        {
            let mut t = task.lock().map_err(|e| e.to_string())?;
            if t.generation == generation {
                if resume::direct(&t) && t.run_retries >= (t.connections as u64 * 2).clamp(8, 64) {
                    return Err(format!("本轮重试已达上限，已保留进度：{last_error}"));
                }
                t.run_retries += 1;
                t.retry_count += 1;
            }
        }
        thread::sleep(Duration::from_millis(500 * (1 << (failures - 1))));
    }
}

fn run(task: Shared, generation: u64, state_dir: PathBuf, worker_limit: usize) {
    let result = run_inner(task.clone(), generation, &state_dir, worker_limit, true);
    finish_run(task, generation, &state_dir, result);
}

fn finish_run(task: Shared, generation: u64, state_dir: &Path, result: Result<(), String>) {
    if result.is_err() || task.lock().is_ok_and(|t| t.status == "error" && t.generation == generation) {
        let Ok(io) = task.lock().map(|t| t.io_lock.clone()) else {return;};
        let Ok(_guard) = io.write() else {return;};
        if let Ok(mut t) = task.lock() {
            if t.status == "active" && t.generation == generation {
                t.status = "error".to_string();
                let Err(error) = result else {return;};
                if let Some(candidate) = t.pending_quark.take() {
                    t.verification.finish_phase();
                    // Errors for the candidate must not trigger the old
                    // share's automatic token renewal action in the UI.
                    let detail = error.to_ascii_lowercase();
                    let reason = if detail.contains("stoken") || detail.contains("fid_token") {
                        "新分享凭证无效，请重新选择分享文件"
                    } else if error == resume::CONFLICT {
                        "所选文件与已下载的内容不一致"
                    } else {
                        &error
                    };
                    let prefix = match candidate {
                        quark_replacement::Candidate::Direct { .. } => quark_replacement::DIRECT_FAILED,
                        quark_replacement::Candidate::Share { .. } => "未更换夸克分享，原链接和进度已保留。",
                    };
                    t.error = format!("{prefix}{reason}");
                } else {
                    if error == resume::CHANGED { t.single_response = true; }
                    if error == resume::CONFLICT { t.source_conflict = true; }
                    t.error = error;
                }
                if t.integrity_status.starts_with("正在校验") || t.integrity_status.starts_with("后台校验") { t.integrity_status.clear(); }
                t.speed = 0;
            }
            if t.generation == generation && t.status == "error" && portable::eligible(&t) {
                let _ = portable::attach(&t);
                t.verification.finish_phase();
                if t.integrity_status.starts_with("后台校验") { t.integrity_status.clear(); }
                verification::checkpoint(&mut t);
            }
            let _ = save(&t, state_dir);
        }
    }
}

// Port of the elastic block sizing rules in YunX Desktop's ElasticAllocator.
const MIN_ELASTIC_BLOCK: u64 = 256 * 1024;
const MAX_ELASTIC_BLOCK: u64 = 4 * 1024 * 1024;
const MIN_TAIL_BLOCK: u64 = 64 * 1024;
const TARGET_SECONDS: u64 = 5;

fn elastic_block_size(
    remaining: u64,
    workers: u64,
    startup: u64,
    speed: u64,
    limit: u64,
) -> u64 {
    let per_worker = speed / workers;
    let adaptive = if per_worker == 0 {
        startup
    } else {
        per_worker.saturating_mul(TARGET_SECONDS)
    }
    .clamp(MIN_ELASTIC_BLOCK, MAX_ELASTIC_BLOCK);
    // Give any waiting playback range a chance to run before a throttled
    // worker spends several seconds finishing its current allocation.
    let base = if limit == 0 {
        adaptive
    } else {
        adaptive.min((limit.saturating_mul(2) / workers).max(MIN_TAIL_BLOCK))
    };
    if remaining <= workers * base {
        (remaining / workers)
            .clamp(MIN_TAIL_BLOCK, base)
            .min(remaining)
    } else {
        base
    }
}

// If a file was removed or truncated between checkpoints (including an
// interrupted delete), no saved byte range can be assumed to still exist.
fn check_partial_ranges(segments: &mut [Segment], file_len: u64) -> u64 {
    if segments.iter().any(|s| s.done > 0 && s.start.saturating_add(s.done) > file_len) {
        for segment in segments {
            segment.done = 0;
        }
        return 0;
    }
    segments.iter().map(|segment| segment.done).sum()
}

// Renewing a share must never fall through to the generic "start over"
// behavior for an unusable checkpoint. Segments may be out of order.
fn validate_partial(task: &Task) -> Result<(), String> {
    if !task.single_response && task.completed == 0 && task.segments.iter().all(|s| s.done == 0) {
        return Ok(());
    }
    if !task.range_supported || task.total == 0 {
        return Err("此任务不支持安全续传，已保留原下载进度".into());
    }
    checked_partial_segments(task).map(|_| ())
}

// Both resuming and read-only playback require a consistent on-disk layout.
// A single sequential download can be played even if it cannot be resumed.
fn checked_partial_segments(task: &Task) -> Result<Vec<&Segment>, String> {
    let part = Path::new(&task.dir).join(format!("{}.clear-part", task.gid));
    if Path::new(&task.part_path) != part {
        return Err("任务分片路径与下载目录不匹配".into());
    }
    let metadata = match fs::symlink_metadata(part) {
        Ok(meta) => Some(meta),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && task.completed == 0 => None,
        Err(_) => return Err("无法读取原下载分片，已保留任务".into()),
    };
    let file_len = if resume::direct(task) {
        portable::data_len(task)?.unwrap_or_else(|| metadata.as_ref().map_or(0, fs::Metadata::len))
    } else {metadata.as_ref().map_or(0, fs::Metadata::len)};
    let invalid = "原下载分片不完整或与进度不符，已保留任务";
    if metadata.is_some_and(|meta| !meta.is_file()) {
        return Err(invalid.into());
    }
    // Without Content-Length the single writer has no final segment end.
    // Its confirmed byte count still bounds a read-only local preview.
    if task.total == 0 && !task.range_supported {
        if let [s] = task.segments.as_slice() {
            if s.start == 0 && s.done == task.completed && s.done <= file_len {
                return Ok(vec![s]);
            }
        }
        return Err(invalid.into());
    }
    if file_len > task.total {
        return Err(invalid.into());
    }
    let mut segments = task.segments.iter().collect::<Vec<_>>();
    segments.sort_unstable_by_key(|s| s.start);
    let (mut offset, mut completed) = (0, 0);
    for s in &segments {
        if s.start != offset || s.start > s.end || s.end >= task.total
            || s.done > s.end - s.start + 1
            || (s.done > 0 && s.start + s.done > file_len)
        {
            return Err(invalid.into());
        }
        offset = s.end + 1;
        completed += s.done;
    }
    if offset != task.total || completed != task.completed {
        return Err(invalid.into());
    }
    Ok(segments)
}

// A persisted segment's completed prefix stays on disk. Adjacent missing
// ranges become a single gap that the scheduler can subdivide again.
fn rebuild_range_gaps(segments: &mut Vec<Segment>) {
    segments.sort_unstable_by_key(|segment| segment.start);
    let mut ranges: Vec<Segment> = Vec::new();
    for segment in std::mem::take(segments) {
        let next = segment.start + segment.done;
        if segment.done > 0 {
            ranges.push(Segment {
                start: segment.start,
                end: next - 1,
                done: segment.done,
            });
        }
        if next <= segment.end {
            if let Some(previous) = ranges.last_mut() {
                if previous.done == 0 && previous.end + 1 == next {
                    previous.end = segment.end;
                    continue;
                }
            }
            ranges.push(Segment {
                start: next,
                end: segment.end,
                done: 0,
            });
        }
    }
    *segments = ranges;
}

fn resolve_quark_download(
    http: &Client,
    share_id: Option<&str>,
    file: &quark::File,
    state_dir: &Path,
) -> Result<quark::Download, String> {
    let account = quark_account::load(state_dir)?;
    let cookie = account.as_ref().map(|account| account.cookie.as_str());
    let download = quark::resolve(http, share_id, file, cookie)?;
    if let (Some(previous), Some(updated)) = (cookie, download.cookie.as_deref()) {
        // Keep this response's cookie for this URL without overwriting a newer login.
        let _ = quark_account::refresh(state_dir, previous, updated);
    }
    Ok(download)
}

fn resolve_quark_share_url(params: &[Value], state_dir: &Path) -> Result<Value, String> {
    let source = params
        .first()
        .and_then(Value::as_str)
        .ok_or("缺少夸克分享链接")?;
    let id = quark::share_id(source).ok_or("无效的夸克分享链接")?;
    let file: quark::File =
        serde_json::from_value(params.get(1).ok_or("缺少夸克分享文件信息")?.clone())
            .map_err(|_| "无效的夸克分享文件信息")?;
    if file.id.is_empty() || file.token.is_empty() || file.session.is_empty() {
        return Err("夸克分享文件信息不完整".into());
    }
    let download = resolve_quark_download(&client(true, None)?, Some(&id), &file, state_dir)?;
    Ok(json!(download.url()))
}

struct DashFiles {
    audio: PathBuf,
    output: PathBuf,
}

impl Drop for DashFiles {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.audio);
        let _ = fs::remove_file(&self.output);
    }
}

fn download_bilibili_audio(
    http: &Client,
    primary: &str,
    backups: &[String],
    path: &Path,
    can_continue: impl Fn() -> Result<bool, String>,
) -> Result<bool, String> {
    let download = |url: &str| -> Result<bool, String> {
        if !can_continue()? {
            return Ok(false);
        }
        let mut response = http
            .get(url)
            .timeout(Duration::from_secs(300))
            .send()
            .map_err(|error| {
                if error.is_redirect() {
                    "B 站音轨的重定向地址不受支持".into()
                } else {
                    format!("B 站音轨下载失败：{}", request_error(error))
                }
            })?;
        if !response.status().is_success() {
            return Err(format!(
                "B 站音轨下载失败（HTTP {}）",
                response.status().as_u16()
            ));
        }
        let expected = response.content_length();
        let mut audio = fs::File::create(path).map_err(|e| e.to_string())?;
        let mut buffer = [0; 64 * 1024];
        let mut written = 0u64;
        loop {
            if !can_continue()? {
                return Ok(false);
            }
            let count = response.read(&mut buffer).map_err(|e| e.to_string())?;
            if count == 0 {
                break;
            }
            audio.write_all(&buffer[..count]).map_err(|e| e.to_string())?;
            written += count as u64;
        }
        if written == 0 || expected.is_some_and(|size| size != written) {
            return Err("B 站音轨下载不完整".into());
        }
        Ok(true)
    };
    let mut result = download(primary);
    for backup in backups {
        if result.is_ok() {
            break;
        }
        result = download(backup);
    }
    result
}

fn mux_bilibili(
    task: &Shared,
    generation: u64,
    http: &Client,
    video_path: &str,
    audio_url: &str,
    audio_backups: &[String],
    files: &DashFiles,
) -> Result<bool, String> {
    let set_phase = |phase: &str| -> Result<bool, String> {
        let mut task = task.lock().map_err(|e| e.to_string())?;
        if task.generation != generation || task.status != "active" {
            return Ok(false);
        }
        if !phase.is_empty() {
            task.integrity_status = phase.to_owned();
        }
        Ok(true)
    };
    if !set_phase("正在下载 B 站音轨")? {
        return Ok(false);
    }
    if !download_bilibili_audio(http, audio_url, audio_backups, &files.audio, || {
        set_phase("")
    })? || !set_phase("正在合并 B 站音视频")? {
        return Ok(false);
    }
    let program = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join(if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" })))
        .filter(|path| path.is_file())
        .or_else(|| {
            let path = PathBuf::from("/usr/local/bin/ffmpeg");
            (cfg!(target_os = "macos") && path.is_file()).then_some(path)
        })
        .unwrap_or_else(|| PathBuf::from("ffmpeg"));
    let mut command = Command::new(program);
    command
        .args(["-nostdin", "-v", "error", "-y", "-i", video_path, "-i"])
        .arg(&files.audio)
        .args(["-map", "0:v:0", "-map", "1:a:0", "-c", "copy", "-f", "mp4"])
        .arg(&files.output)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000);
    }
    let mut child = command
        .spawn()
        .map_err(|_| "缺少 FFmpeg，无法合并 B 站高清音视频")?;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                return if status.success() {
                    Ok(true)
                } else {
                    Err("FFmpeg 无法合并 B 站音视频".into())
                }
            }
            Ok(None) if set_phase("").unwrap_or(false) => {
                thread::sleep(Duration::from_millis(100));
            }
            result => {
                let _ = child.kill();
                let _ = child.wait();
                return result.map(|_| false).map_err(|e| e.to_string());
            }
        }
    }
}

fn run_inner(
    task: Shared,
    generation: u64,
    state_dir: &Path,
    worker_limit: usize,
    allow_repair: bool,
) -> Result<(), String> {
    let mut prepared = {
        let t = task.lock().map_err(|e| e.to_string())?;
        if t.status != "active" || t.generation != generation {
            return Ok(());
        }
        t.clone()
    };
    if prepared.source.starts_with("baidu-cloud:") {
        return Err("此版本已移除百度网盘下载".into());
    }
    if resume::direct(&prepared) && prepared.completed > 0 {
        let io = prepared.io_lock.clone();
        let _guard = io.write().map_err(|e| e.to_string())?;
        let live = task.lock().map_err(|e| e.to_string())?;
        if live.generation != generation || live.status != "active" {return Ok(());}
        verification::detach(&mut prepared)?;
    }
    let video = if prepared.douyin_video {
        Some(VideoSite::Douyin)
    } else if prepared.bilibili_video {
        Some(VideoSite::Bilibili)
    } else {
        None
    };
    let http = client(prepared.quark_file.is_some() || prepared.cloud_file.is_some() || video.is_some(), video)?;
    fs::create_dir_all(&prepared.dir).map_err(|e| e.to_string())?;
    // Network probing can take time. Keep the shared task unlocked so status,
    // pause, and shutdown requests remain responsive while the source connects.
    let quark_download = quark_replacement::resolve(&prepared, &http, state_dir)?;
    let quark_download = match &prepared.cloud_file {
        Some(file) => Some(Arc::new(cloud_share::resolve(&prepared.source, file, state_dir)?)),
        None => quark_download,
    };
    run_resolved(task, prepared, state_dir, worker_limit, allow_repair, http, quark_download)
}

fn run_resolved(
    task: Shared,
    mut prepared: Task,
    state_dir: &Path,
    worker_limit: usize,
    allow_repair: bool,
    http: Client,
    quark_download: Option<Arc<quark::Download>>,
) -> Result<(), String> {
    let generation = prepared.generation;
    // Keep the playback URL for future resumes, but avoid redirecting through
    // the playback endpoint for every range in the current download.
    let douyin_cdn = probe(&task, &mut prepared, &http, quark_download.as_deref())?;
    // Only the missing ranges may be written during an explicit skip.
    // A failed whole-file hash can safely fall back to this checkpoint.
    let original_ranges = (prepared.remote_check.skipped() && prepared.expected_sha256.is_some())
        .then(|| (prepared.completed, prepared.segments.clone(), prepared.checksums.clone()));
    let verification_work;
    {
        let _io_guard = prepared.io_lock.write().map_err(|e| e.to_string())?;
        let mut live = task.lock().map_err(|e| e.to_string())?;
        if live.status != "active" || live.generation != generation {
            return Ok(());
        }
        // Expose a verified replacement only after the new checkpoint is durable.
        let mut replacement = live.pending_quark.as_ref().map(|_| {
            let mut next = live.clone();
            next.source = prepared.source;
            next.quark_file = prepared.quark_file;
            next.quark_direct = prepared.quark_direct;
            next.pending_quark = None;
            next
        });
        let live_has_replacement = replacement.is_some();
        let t = replacement.as_mut().unwrap_or(&mut live);
        t.single_response = false;
        t.run_retries = 0;
        t.integrity_status.clear();
        t.total = prepared.total;
        t.range_supported = prepared.range_supported;
        t.validator = prepared.validator;
        t.quark_recheck = prepared.quark_recheck;
        t.remote_check = prepared.remote_check;
        t.source_conflict = prepared.source_conflict;
        if t.remote_check.skipped() {
            t.integrity_status = "本次已跳过远程核对".into();
        }
        t.completed = prepared.completed;
        t.segments = prepared.segments;
        t.checksums = prepared.checksums;
        t.damaged_bytes = prepared.damaged_bytes;
        if t.damaged_bytes > 0 {
            t.integrity_status = "正在补下载缺失或损坏的分段".into();
        }
        t.preview_request = None;
        t.preview_cues = None;
        if t.range_supported {
            if t.completed > 0 && t.quark_file.as_ref().is_some_and(|file| !file.personal)
                && (t.validator.is_some() || live_has_replacement || t.quark_recheck)
            {
                // A partial may have moved or been truncated while waiting in the queue.
                validate_partial(t)?;
            } else {
                let len = match fs::metadata(&t.part_path) {
                    Ok(meta) => meta.len(),
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => 0,
                    Err(err) => return Err(err.to_string()),
                };
                t.completed = check_partial_ranges(&mut t.segments, len);
                if t.completed == 0 { t.checksums.clear(); }
            }
            rebuild_range_gaps(&mut t.segments);
        }
        // Without ranges, resuming requires a clean restart.
        if !t.range_supported {
            t.completed = 0;
            t.segments[0].done = 0;
            OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .open(&t.part_path)
                .map_err(|e| e.to_string())?;
        }
        // Include time spent waiting for the limiter in the first speed sample.
        verification_work = verification::start(t, prepared.verification);
        t.speed_sample = Some((generation, t.completed, Instant::now()));
        save(t, state_dir)?;
        if let Some(next) = replacement {
            *live = next;
        }
    }
    verification::download(&task, generation, verification_work, state_dir, || {
        scheduler::run(&task, generation, worker_limit, |lane, index| {
            download_segment(
                task.clone(),
                index,
                generation,
                lane,
                http.clone(),
                quark_download.as_deref(),
                douyin_cdn.as_ref(),
            )
        })
    })?;
    let mut t = task.lock().map_err(|e| e.to_string())?;
    if t.status != "active" || t.generation != generation {
        save(&t, state_dir)?;
        return Ok(());
    }
    t.scheduler.target = 0;
    if t.total == 0 {
        t.total = t.completed;
    }
    if t.completed != t.total {
        return Err("下载文件长度不匹配".to_string());
    }
    if resume::direct(&t) && t.range_supported && fs::metadata(&t.part_path).map_err(|e|e.to_string())?.len() > t.total {
        return Err("临时文件长度异常，已停止发布，请检查续传文件".into());
    }
    let expected = t.expected_sha256.clone();
    if t.quark_recheck && fs::metadata(&t.part_path).map_err(|e| e.to_string())?.len() != t.total {
        return Err("夸克续传文件长度异常，未生成成品，请重新校验".into());
    }
    let audit = (resume::direct(&t) && t.range_supported).then(|| t.clone());
    let part_path = t.part_path.clone();
    let audio_url = t.bilibili_audio.clone();
    let audio_backups = t.bilibili_audio_backups.clone();
    if expected.is_some() {
        t.integrity_status = "正在校验最终 SHA256".into();
    }
    drop(t);
    let actual = if let Some(mut verified) = audit {
        let hash = integrity::check(&mut verified, &task, true)?;
        if verified.completed != verified.total {
            let mut live = task.lock().map_err(|e| e.to_string())?;
            if live.generation != generation || live.status != "active" { return Ok(()); }
            live.damaged_bytes = live.damaged_bytes.saturating_add(verified.total - verified.completed);
            live.completed = verified.completed;
            live.checksums = verified.checksums;
            live.segments = verified.segments;
            live.integrity_status = "正在补下载损坏的分段".into();
            live.verification.finish_phase();
            live.verification.repairing = true;
            save(&live, state_dir)?;
            drop(live);
            if !allow_repair {
                return Err("分段修复后仍有损坏，已保留正常分段，请检查磁盘后重试".into());
            }
            return run_inner(task.clone(), generation, state_dir, worker_limit, false);
        }
        hash
    } else if expected.is_some() {
        Some(hash_file(&part_path)?)
    } else {
        None
    };
    let dash = if let Some(audio_url) = audio_url {
        let files = DashFiles {
            audio: PathBuf::from(format!("{part_path}.{generation}.audio")),
            output: PathBuf::from(format!("{part_path}.{generation}.mux")),
        };
        if !mux_bilibili(
            &task,
            generation,
            &http,
            &part_path,
            &audio_url,
            &audio_backups,
            &files,
        )? {
            return Ok(());
        }
        Some(files)
    } else {
        None
    };
    let mut t = task.lock().map_err(|e| e.to_string())?;
    if t.generation != generation || t.status != "active" {
        return Ok(());
    }
    if let Some(expected) = expected {
        if actual.as_deref() != Some(expected.as_str()) {
            if let Some((completed, segments, checksums)) = original_ranges {
                t.completed = completed;
                t.segments = segments;
                t.checksums = checksums;
                t.source_conflict = true;
                t.validator = None;
                t.integrity_status = "SHA256 不一致，未生成成品，已保留直接续传前的进度，请核对下载链接".into();
                return Err(t.integrity_status.clone());
            }
            t.integrity_status = "SHA256 不一致，文件未发布；重试将从原始地址重新下载".into();
            t.completed = 0;
            t.checksums.clear();
            for segment in &mut t.segments {
                segment.done = 0;
            }
            return Err(t.integrity_status.clone());
        }
        t.integrity_status = "SHA256 已通过".into();
    } else if resume::direct(&t) && t.range_supported {
        t.integrity_status = if t.remote_check.skipped() {
            "本地分段校验通过，本次已跳过远程核对"
        } else if t.damaged_bytes > 0 {
            "已修复损坏分段，校验通过"
        } else {
            "分段校验通过"
        }.into();
    }
    if let Some(files) = &dash {
        publish_download(&files.output, Path::new(&t.output_path))?;
        let _ = fs::remove_file(&t.part_path);
        if let Ok(metadata) = fs::metadata(&t.output_path) {
            t.total = metadata.len();
            t.completed = t.total;
        }
        t.integrity_status.clear();
    } else {
        publish_download(Path::new(&t.part_path), Path::new(&t.output_path))?;
    }
    t.status = "complete".to_string();
    t.quark_direct = None;
    t.quark_recheck = false;
    t.verification.finish_phase();
    t.local_stamp = None;
    t.checksums.clear();
    t.speed = 0;
    save(&t, state_dir)
}

// The name chosen when the task was created may have been taken since then.
// Publish in one non-replacing operation, including for muxed videos.
fn publish_download(source: &Path, target: &Path) -> Result<(), String> {
    publish_new(source, target).map_err(|error| {
        if error.kind() == std::io::ErrorKind::AlreadyExists {
            format!("已有同名文件，请移走后重试：{}", target.display())
        } else {
            format!("无法保存下载文件 {}：{error}", target.display())
        }
    })
}

#[cfg(windows)]
fn publish_new(source: &Path, target: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    extern "system" {
        fn MoveFileW(existing: *const u16, destination: *const u16) -> i32;
    }
    let wide = |path: &Path| path.as_os_str().encode_wide().chain(Some(0)).collect::<Vec<_>>();
    let absolute = |path: &Path| -> std::io::Result<PathBuf> {
        let parent = path.parent().ok_or(std::io::ErrorKind::InvalidInput)?;
        let name = path.file_name().ok_or(std::io::ErrorKind::InvalidInput)?;
        Ok(fs::canonicalize(parent)?.join(name))
    };
    let from = wide(&absolute(source)?);
    let to = wide(&absolute(target)?);
    // SAFETY: Both terminated UTF-16 buffers live through this synchronous call.
    // MoveFileW has no replace flag, and supports FAT/exFAT as well as NTFS.
    if unsafe { MoveFileW(from.as_ptr(), to.as_ptr()) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(not(windows))]
fn publish_new(source: &Path, target: &Path) -> std::io::Result<()> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let from = CString::new(source.as_os_str().as_bytes())?;
        let to = CString::new(target.as_os_str().as_bytes())?;
        // SAFETY: Both file names are valid C strings throughout the call.
        #[cfg(target_os = "linux")]
        let rc = unsafe {
            libc::renameat2(
                libc::AT_FDCWD, from.as_ptr(),
                libc::AT_FDCWD, to.as_ptr(),
                libc::RENAME_NOREPLACE,
            )
        };
        #[cfg(target_os = "macos")]
        let rc = unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) };
        if rc == 0 {
            return Ok(());
        }
        let error = std::io::Error::last_os_error();
        if !matches!(error.raw_os_error(), Some(libc::ENOSYS | libc::EINVAL | libc::EOPNOTSUPP)) {
            return Err(error);
        }
    }
    // Older systems can still publish atomically using a same-volume link.
    fs::hard_link(source, target)?;
    let _ = fs::remove_file(source);
    Ok(())
}

const MAX_DOWNLOAD_TASKS: usize = 50;

// Additional lanes are returned on normal exit, errors, thread creation failure or panic.
static EXTRA_WORKERS: AtomicUsize = AtomicUsize::new(0);
struct WorkerPermit;

impl WorkerPermit {
    fn try_claim() -> Option<Self> {
        let limit = if cfg!(windows) { MAX_HTTP_CONNECTIONS - 1 } else { 255 };
        if EXTRA_WORKERS.fetch_add(1, Ordering::Relaxed) < limit {
            Some(Self)
        } else {
            EXTRA_WORKERS.fetch_sub(1, Ordering::Relaxed);
            None
        }
    }
}

impl Drop for WorkerPermit {
    fn drop(&mut self) {
        EXTRA_WORKERS.fetch_sub(1, Ordering::Relaxed);
    }
}

fn remove_if_present(path: &Path) -> Result<(), String> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!("无法删除 {}：{error}", path.display())),
    }
}

fn remove_http_task(
    tasks: &mut HashMap<String, Shared>,
    state_dir: &Path,
    gid: &str,
    delete_files: bool,
) -> Result<(), String> {
    let shared = tasks.get(gid).ok_or("任务不存在")?.clone();
    let lock = shared.lock().map_err(|e| e.to_string())?.io_lock.clone();
    // Use the same lock order as the writer. A worker waiting for an HTTP
    // response must recheck its generation before creating the part file.
    let _guard = lock.write().map_err(|e| e.to_string())?;
    let mut task = shared.lock().map_err(|e| e.to_string())?;
    let part = Path::new(&task.dir).join(format!("{gid}.clear-part"));
    if !gid.starts_with("http-") || !gid.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        || task.gid != gid || (delete_files && Path::new(&task.part_path) != part)
    {
        return Err("任务分片路径与下载目录不匹配".into());
    }
    if task.status == "active" || task.status == "waiting" {
        task.status = "paused".into();
        task.speed = 0;
        task.generation += 1;
        task.active_connections = 0;
        archive_interrupted(&mut task);
        save(&task, state_dir)?;
    }
    if delete_files {
        // Only the owned partial belongs to this RPC. The UI may still show
        // "active" after publication. Final files require a verified identity.
        remove_if_present(&part)?;
    }
    remove_if_present(&state_dir.join(format!("{gid}.json")))?;
    task.status = "removed".into();
    tasks.remove(gid);
    Ok(())
}

struct DownloadQueue {
    limit: usize,
    verification: verification::Mode,
    last_order: u64,
    http_worker_limit: usize,
}

impl DownloadQueue {
    fn next_order(&mut self) -> u64 {
        self.last_order += 1;
        self.last_order
    }

    fn launch_http(&self, task: Shared, generation: u64, state_dir: &Path) {
        let state_dir = state_dir.to_path_buf();
        let worker_limit = self.http_worker_limit;
        thread::spawn(move || run(task, generation, state_dir, worker_limit));
    }

    fn dispatch(&self, tasks: &HashMap<String, Shared>, bt: &bt::BtEngine, state_dir: &Path) {
        let mut waiting = Vec::new();
        let mut active = bt.queue_state(&mut waiting);
        for shared in tasks.values() {
            if let Ok(task) = shared.lock() {
                match task.status.as_str() {
                    "active" => active += 1,
                    "waiting" => waiting.push((task.queue_order, task.gid.clone())),
                    _ => {}
                }
            }
        }
        let mut slots = self.limit.saturating_sub(active);
        if slots == 0 {
            return;
        }
        waiting.sort_unstable_by_key(|(order, _)| *order);
        for (_, gid) in waiting {
            if gid.starts_with("bt-") {
                if bt.activate(&gid) {
                    slots -= 1;
                    if slots == 0 {
                        break;
                    }
                }
                continue;
            }
            let shared = &tasks[&gid];
            let Ok(mut task) = shared.lock() else {
                continue;
            };
            task.status = "active".into();
            task.verification = verification::State::begin(self.verification, task.verification.interrupted);
            if let Err(error) = save(&task, state_dir) {
                task.status = "error".into();
                task.error = error;
                continue;
            }
            self.launch_http(shared.clone(), task.generation, state_dir);
            slots -= 1;
            if slots == 0 {
                break;
            }
        }
    }
}

fn requeue_http(task: &mut Task, queue: &mut DownloadQueue) {
    task.status = "waiting".to_string();
    task.queue_order = queue.next_order();
    task.error.clear();
    task.integrity_status.clear();
    task.generation += 1;
    task.active_connections = 0;
    archive_interrupted(task);
}

fn resume_quark_share(
    params: &[Value],
    tasks: &HashMap<String, Shared>,
    state_dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<Value, String> {
    let [Value::String(gid), Value::String(source), file] = params else {
        return Err("缺少原任务或夸克分享文件信息".into());
    };
    let share = quark::share_id(source).ok_or("无效的夸克分享链接")?;
    if source != &format!("https://pan.quark.cn/s/{share}") {
        return Err("请使用原始夸克分享链接".into());
    }
    let fresh: quark::File = serde_json::from_value(file.clone())
        .map_err(|_| "无效的夸克文件信息")?;
    if fresh.personal || fresh.id.trim().is_empty() || fresh.name.trim().is_empty()
        || fresh.token.trim().is_empty() || fresh.session.trim().is_empty()
        || fresh.parent_id.trim().is_empty()
    {
        return Err("夸克分享文件信息不完整".into());
    }
    let shared = tasks.get(gid).ok_or("任务不存在")?;
    // Allow any outstanding writer from the failed generation to finish first.
    let lock = shared.lock().map_err(|e| e.to_string())?.io_lock.clone();
    let _guard = lock.write().map_err(|e| e.to_string())?;
    let mut task = shared.lock().map_err(|e| e.to_string())?;
    let original = failed_quark_share(&task).ok_or("仅可更新下载失败的夸克分享任务")?;
    let known_size = if original.size > 0 { original.size } else { task.total };
    if task.gid != *gid || !gid.starts_with("http-")
        || !gid.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        || task.source != *source || original.id != fresh.id || original.name != fresh.name
        || fresh.size == 0 || known_size != fresh.size
        || (task.total > 0 && task.total != fresh.size)
    {
        return Err("所选文件与原夸克分享文件不一致，已保留原下载进度".into());
    }
    if task.completed > 0 && !task.quark_recheck && task.validator.as_deref().is_none_or(|v| v.trim().is_empty()) {
        return Err("缺少原文件版本标识，无法安全续传，已保留原下载进度".into());
    }
    validate_partial(&task)?;

    // Publish the new authorization and queue position only after the checkpoint
    // is durable. A failed save must leave the original task retryable.
    let mut next = task.clone();
    next.pending_quark = None;
    next.quark_direct = None;
    let updated = next.quark_file.as_mut().ok_or("缺少原夸克文件信息")?;
    updated.session = fresh.session;
    updated.token = fresh.token;
    updated.parent_id = fresh.parent_id;
    let previous_order = queue.last_order;
    requeue_http(&mut next, queue);
    if let Err(error) = save(&next, state_dir) {
        queue.last_order = previous_order;
        return Err(error);
    }
    *task = next;
    Ok(json!(gid))
}

fn rpc(
    method: &str,
    params: &[Value],
    tasks: &mut HashMap<String, Shared>,
    bt: &mut bt::BtEngine,
    state_dir: &Path,
    http_limit: &Arc<Mutex<HttpLimit>>,
    queue: &mut DownloadQueue,
) -> Result<Value, String> {
    if matches!(method, "addTorrent" | "inspectTorrent")
        || (method == "addUri"
            && params
                .first()
                .and_then(Value::as_array)
                .and_then(|a| a.first())
                .and_then(Value::as_str)
                .is_some_and(|s| s.starts_with("magnet:")))
        || ((method == "tellStatus"
            || method == "pause"
            || method == "unpause"
            || method == "remove")
            && params
                .first()
                .and_then(Value::as_str)
                .is_some_and(|s| s.starts_with("bt-")))
    {
        let order = if matches!(method, "addTorrent" | "addUri" | "unpause") {
            queue.next_order()
        } else {
            0
        };
        return bt.rpc(method, params, order);
    }
    match method {
        "getBilibiliSession" => {
            let account = quark_account::load(&state_dir.join("bilibili"))
                .map_err(|_| "无法读取 B 站登录会话")?;
            Ok(json!(account))
        }
        "setBilibiliSession" => {
            let nickname = params
                .first()
                .and_then(Value::as_str)
                .filter(|value| !value.trim().is_empty() && value.len() <= 512)
                .ok_or("缺少有效的 B 站昵称")?;
            let cookie = params
                .get(1)
                .and_then(Value::as_str)
                .filter(|value| {
                    value.len() <= 16_384
                        && value
                            .split(';')
                            .any(|field| field.trim().starts_with("SESSDATA="))
                        && HeaderValue::from_str(value).is_ok()
                })
                .ok_or("B 站登录会话无效")?;
            let directory = state_dir.join("bilibili");
            fs::create_dir_all(&directory).map_err(|_| "无法创建 B 站会话目录")?;
            quark_account::store(
                &directory,
                &quark_account::Account {
                    nickname: nickname.to_owned(),
                    cookie: cookie.to_owned(),
                },
            )
            .map_err(|_| "无法保存 B 站登录会话")?;
            Ok(json!(nickname))
        }
        "clearBilibiliSession" => {
            quark_account::clear(&state_dir.join("bilibili"))
                .map_err(|_| "无法清除 B 站登录会话")?;
            Ok(json!("OK"))
        }
        "getQuarkAccount" => Ok(json!(
            quark_account::load(state_dir)?.map(|account| account.nickname)
        )),
        "getQuarkPreviewCookie" => Ok(json!(
            quark_account::load(state_dir)?.map(|account| account.cookie)
        )),
        "setQuarkAccount" => {
            let nickname = params
                .first()
                .and_then(Value::as_str)
                .filter(|value| !value.trim().is_empty() && value.len() <= 512)
                .ok_or("缺少有效的夸克账号名称")?;
            let cookie = params
                .get(1)
                .and_then(Value::as_str)
                .filter(|value| {
                    !value.is_empty()
                        && value.len() <= 16_384
                        && reqwest::header::HeaderValue::from_str(value).is_ok()
                })
                .ok_or("夸克会话格式无效")?;
            quark_account::store(
                state_dir,
                &quark_account::Account {
                    nickname: nickname.to_owned(),
                    cookie: cookie.to_owned(),
                },
            )?;
            Ok(json!(nickname))
        }
        "clearQuarkAccount" => {
            quark_account::clear(state_dir)?;
            Ok(Value::Null)
        }
        "getUcAccount" => Ok(json!(
            quark_account::load(&cloud_share::uc_account_dir(state_dir))?.map(|account| account.nickname)
        )),
        "setUcAccount" => {
            let nickname = params.first().and_then(Value::as_str)
                .filter(|name| !name.trim().is_empty() && name.len() <= 512)
                .ok_or("UC 网盘账号名称无效")?;
            let cookie = params.get(1).and_then(Value::as_str)
                .filter(|cookie| !cookie.trim().is_empty() && cookie.len() <= 16384)
                .filter(|cookie| HeaderValue::from_str(cookie).is_ok())
                .ok_or("UC 网盘会话无效")?;
            quark_account::store(&cloud_share::uc_account_dir(state_dir), &quark_account::Account {
                nickname: nickname.to_owned(), cookie: cookie.to_owned(),
            })?;
            Ok(Value::Null)
        }
        "clearUcAccount" => {
            quark_account::clear(&cloud_share::uc_account_dir(state_dir))?;
            Ok(Value::Null)
        }
        "setDownloadTaskLimit" | "setHttpTaskLimit" => {
            queue.limit = params
                .first()
                .and_then(Value::as_u64)
                .filter(|limit| (1..=MAX_DOWNLOAD_TASKS as u64).contains(limit))
                .ok_or_else(|| format!("同时下载任务数必须为 1 到 {MAX_DOWNLOAD_TASKS}"))?
                as usize;
            Ok(json!(queue.limit))
        }
        "setHttpVerification" => queue.verification.set(params, state_dir),
        "setHttpDownloadLimit" => {
            let rate = params
                .first()
                .and_then(Value::as_u64)
                .filter(|rate| *rate <= 1024 * 1024 * 1024)
                .ok_or("HTTP 限速必须为 0 到 1 GiB/s")?;
            http_limit
                .lock()
                .map_err(|e| e.to_string())?
                .set_rate(rate, Instant::now());
            Ok(json!(rate))
        }
        "getVersion" => {
            Ok(json!({"version": "clear-rust-0.2", "features": ["http", "bt", "magnet"]}))
        }
        "inspectPartial" => {
            let path = params.first().and_then(Value::as_str).ok_or("缺少文件路径")?;
            portable::inspect(Path::new(path))
        }
        "findPartialSource" => {
            let path = params.first().and_then(Value::as_str).ok_or("缺少文件路径")?;
            portable::source::find(Path::new(path), tasks)
        }
        "partialLinkPolicy" => {
            let gid = params.first().and_then(Value::as_str).ok_or("缺少任务 ID")?;
            let t = tasks.get(gid).ok_or("任务不存在")?.lock().map_err(|e| e.to_string())?;
            portable::source::policy(&t)
        }
        "preparePartial" => {
            let gid = params.first().and_then(Value::as_str).ok_or("缺少任务 ID")?;
            let task = tasks.get(gid).ok_or("任务不存在")?;
            let io = task.lock().map_err(|e| e.to_string())?.io_lock.clone();
            let _guard = io.write().map_err(|e| e.to_string())?;
            let mut t = task.lock().map_err(|e| e.to_string())?;
            verification::prepare_partial(&mut t, params.get(1))?;
            save(&t, state_dir)?;
            Ok(json!(t.part_path))
        }
        "addPortable" | "addUri" | "addQuarkShareFile" | "addQuarkCloudFile" | "addCloudShareFile" => {
            let source = params
                .first()
                .and_then(Value::as_array)
                .and_then(|a| a.first())
                .and_then(Value::as_str)
                .ok_or("缺少下载链接")?;
            let personal = method == "addQuarkCloudFile";
            if !personal && !(source.starts_with("http://") || source.starts_with("https://")) {
                return Err("仅支持 HTTP/HTTPS 直链".to_string());
            }
            let options = params.get(1).ok_or("缺少下载选项")?;
            let douyin_title = options.get("douyinTitle").and_then(Value::as_str);
            let bilibili_title = options.get("bilibiliTitle").and_then(Value::as_str);
            let bilibili_audio = options.get("bilibiliAudio").and_then(Value::as_str);
            if douyin_title.is_some()
                && (method != "addUri" || !is_video_media_url(source, VideoSite::Douyin))
            {
                return Err("无效的抖音媒体链接".into());
            }
            if bilibili_title.is_some()
                && (method != "addUri"
                    || douyin_title.is_some()
                    || !is_video_media_url(source, VideoSite::Bilibili))
            {
                return Err("无效的 B 站媒体链接".into());
            }
            if bilibili_audio.is_some_and(|url| {
                bilibili_title.is_none() || !is_video_media_url(url, VideoSite::Bilibili)
            }) {
                return Err("无效的 B 站音轨链接".into());
            }
            let mut bilibili_audio_backups = Vec::new();
            if let Some(value) = options.get("bilibiliAudioBackups") {
                let urls = value.as_array().ok_or("无效的 B 站备用音轨列表")?;
                if bilibili_audio.is_none() || urls.len() > 8 {
                    return Err("无效的 B 站备用音轨列表".into());
                }
                for url in urls {
                    let url = url
                        .as_str()
                        .filter(|url| is_video_media_url(url, VideoSite::Bilibili))
                        .ok_or("无效的 B 站备用音轨链接")?;
                    if Some(url) != bilibili_audio
                        && !bilibili_audio_backups.iter().any(|existing| existing == url)
                    {
                        bilibili_audio_backups.push(url.to_owned());
                    }
                }
            }
            let cloud_file = if method == "addCloudShareFile" {
                let provider = cloud_share::provider(source).ok_or("无效的网盘分享链接")?;
                let file: cloud_share::File = serde_json::from_value(
                    params.get(2).ok_or("缺少分享文件信息")?.clone(),
                ).map_err(|_| "无效的分享文件信息")?;
                if !cloud_share::file_valid(provider, &file) {
                    return Err("分享文件信息不完整".into());
                }
                Some(file)
            } else {
                None
            };
            let quark_file = if matches!(method, "addQuarkShareFile" | "addQuarkCloudFile") {
                let mut file: quark::File =
                    serde_json::from_value(params.get(2).ok_or("缺少夸克文件信息")?.clone())
                        .map_err(|_| "无效的夸克文件信息")?;
                file.personal = personal;
                if file.id.is_empty() || file.name.is_empty() {
                    return Err("夸克文件信息不完整".into());
                }
                if personal {
                    if source != format!("quark-cloud:{}", file.id) {
                        return Err("无效的夸克网盘文件 ID".into());
                    }
                    file.token.clear();
                    file.session.clear();
                } else {
                    quark::share_id(source).ok_or("无效的夸克分享链接")?;
                    if file.token.is_empty() || file.session.is_empty() {
                        return Err("夸克分享文件信息不完整".into());
                    }
                }
                Some(file)
            } else {
                None
            };
            let dir = options
                .get("dir")
                .and_then(Value::as_str)
                .ok_or("缺少下载目录")?;
            let connections = options
                .get("split")
                .and_then(Value::as_str)
                .and_then(|s| s.parse::<usize>().ok())
                .unwrap_or(8)
                .clamp(1, MAX_HTTP_CONNECTIONS);
            let expected_sha256 = options
                .get("sha256")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.trim().to_ascii_lowercase());
            if expected_sha256.as_ref().is_some_and(|s| !valid_hash(s)) {
                return Err("SHA256 必须为 64 位十六进制字符串".into());
            }
            fs::create_dir_all(dir).map_err(|e| e.to_string())?;
            let gid = if let Some(id) = options.get("submissionId").and_then(Value::as_str) {
                if id.len() != 32 || !id.bytes().all(|c| c.is_ascii_hexdigit()) {
                    return Err("无效的提交编号".into());
                }
                let gid = format!("http-r-{id}");
                if let Some(existing) = tasks.get(&gid) {
                    let existing = existing.lock().map_err(|e| e.to_string())?;
                    if existing.source != source || existing.dir != dir {
                        return Err("此提交编号已用于其他下载".into());
                    }
                    return Ok(json!(gid));
                }
                gid
            } else {
                format!(
                "http-{:x}-{:x}",
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map_err(|e| e.to_string())?
                    .as_nanos(),
                std::process::id()
                )
            };
            let name = if let Some(title) = douyin_title {
                let title: String = title.chars().take(70).collect();
                format!("抖音-{}.mp4", sanitize_filename(&title))
            } else if let Some(title) = bilibili_title {
                let title: String = title.chars().take(70).collect();
                format!("B站-{}.mp4", sanitize_filename(&title))
            } else if let Some(file) = &cloud_file {
                sanitize_filename(&file.name)
            } else {
                quark_file.as_ref().map_or_else(
                    || {
                        let suggested = options
                            .get("out")
                            .and_then(Value::as_str)
                            .filter(|name| !name.is_empty() && name.len() <= 200);
                        suggested.map_or_else(|| filename(source), sanitize_filename)
                    },
                    |file| {
                        let name = sanitize_filename(&file.name);
                        let stem = name
                            .split('.')
                            .next()
                            .unwrap_or_default()
                            .trim_end()
                            .to_ascii_uppercase();
                        let device = stem
                            .strip_prefix("COM")
                            .or_else(|| stem.strip_prefix("LPT"));
                        if matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
                            || matches!(
                                device,
                                Some(
                                    "0" | "1"
                                        | "2"
                                        | "3"
                                        | "4"
                                        | "5"
                                        | "6"
                                        | "7"
                                        | "8"
                                        | "9"
                                        | "¹"
                                        | "²"
                                        | "³"
                                )
                            )
                        {
                            format!("_{name}")
                        } else {
                            name
                        }
                    },
                )
            };
            let mut output = Path::new(dir).join(&name);
            if output.exists()
                || tasks.values().any(|t| {
                    t.lock()
                        .map(|t| t.output_path == output.to_string_lossy())
                        .unwrap_or(false)
                })
            {
                output = Path::new(dir).join(format!("{}-{}", gid, name));
            }
            let part = Path::new(dir).join(format!("{}.clear-part", gid));
            let mut task = Task {
                gid: gid.clone(),
                source: source.to_string(),
                quark_file,
                pending_quark: None,
                quark_direct: None,
                quark_recheck: false,
                cloud_file,
                douyin_video: douyin_title.is_some(),
                bilibili_video: bilibili_title.is_some(),
                bilibili_audio: bilibili_audio.map(str::to_owned),
                bilibili_audio_backups,
                expected_sha256,
                integrity_status: String::new(),
                dir: dir.to_string(),
                connections,
                status: "waiting".to_string(),
                filename: name,
                output_path: output.to_string_lossy().into_owned(),
                part_path: part.to_string_lossy().into_owned(),
                total: 0,
                completed: 0,
                speed: 0,
                speed_sample: None,
                range_supported: false,
                validator: None,
                segments: Vec::new(),
                checksums: integrity::Checksums::new(),
                local_stamp: None,
                verification: verification::State::begin(queue.verification, false),
                local_verification_passes: 0,
                damaged_bytes: 0,
                error: String::new(),
                generation: 0,
                queue_order: queue.next_order(),
                active_connections: 0,
                scheduler: scheduler::Control::default(),
                retry_count: 0,
                run_retries: 0,
                single_response: false,
                source_conflict: false,
                remote_check: resume::RemoteCheck::Required,
                address_stats: HashMap::new(),
                diagnostics: HashMap::new(),
                recent_requests: VecDeque::new(),
                io_lock: new_io_lock(),
                preview_request: None,
                preview_cues: None,
                http_limit: http_limit.clone(),
            };
            if method == "addPortable" {
                let path = Path::new(options["partialPath"].as_str().ok_or("缺少临时文件")?);
                let actual = path.canonicalize().map_err(|e|e.to_string())?;
                if tasks.values().any(|item| item.lock().map_or(true, |other|
                    Path::new(&other.part_path).canonicalize().is_ok_and(|p|p==actual))) {
                    return Err("本机已有此任务，请直接在下载列表中继续".into());
                }
                portable::adopt(&mut task, path, &options["portable"], state_dir)?;
            } else {
                save(&task, state_dir)?;
            }
            tasks.insert(gid.clone(), Arc::new(Mutex::new(task)));
            Ok(json!(gid))
        }
        "tellHttpProgress" => {
            let ids = params.first().and_then(Value::as_array).ok_or("缺少任务列表")?;
            let mut queued = Vec::new();
            bt.queue_state(&mut queued);
            for shared in tasks.values() {
                let task = shared.lock().map_err(|e| e.to_string())?;
                if task.status == "waiting" {
                    queued.push((task.queue_order, task.gid.clone()));
                }
            }
            queued.sort_unstable_by_key(|row| row.0);
            let positions: HashMap<_, _> = queued.into_iter().enumerate()
                .map(|(index, (_, gid))| (gid, index + 1))
                .collect();
            let mut updates = Vec::with_capacity(ids.len());
            for id in ids.iter().filter_map(Value::as_str) {
                if let Some(shared) = tasks.get(id) {
                    let task = shared.lock().map_err(|e| e.to_string())?;
                    let mut update = summary(&task);
                    if let Some(position) = positions.get(id) {
                        update["queuePosition"] = json!(position);
                    }
                    updates.push(update);
                }
            }
            Ok(Value::Array(updates))
        }
        "tellActive" => {
            let mut result: Vec<Value> = tasks
                .values()
                .filter_map(|t| {
                    let t = t.lock().ok()?;
                    (t.status == "active").then(|| summary(&t))
                })
                .collect();
            result.extend(
                bt.rpc(method, params, 0)?
                    .as_array()
                    .cloned()
                    .unwrap_or_default(),
            );
            Ok(Value::Array(result))
        }
        "tellWaiting" => {
            let mut queued: Vec<_> = tasks
                .values()
                .filter_map(|t| {
                    let t = t.lock().ok()?;
                    match t.status.as_str() {
                        "waiting" => Some((t.queue_order, summary(&t))),
                        "paused" => Some((u64::MAX, summary(&t))),
                        _ => None,
                    }
                })
                .collect();
            if let Value::Array(bt_tasks) = bt.rpc(method, params, 0)? {
                queued.extend(bt_tasks.into_iter().map(|task| {
                    let order = if task["status"] == "waiting" {
                        task["queueOrder"].as_u64().unwrap_or_default()
                    } else {
                        u64::MAX
                    };
                    (order, task)
                }));
            }
            queued.sort_by_key(|(order, _)| *order);
            Ok(Value::Array(
                queued.into_iter().map(|(_, status)| status).collect(),
            ))
        }
        "previewReady" => {
            let gid = params.first().and_then(Value::as_str).ok_or("缺少任务 ID")?;
            let mut task = tasks.get(gid).ok_or("任务不存在")?.lock()
                .map_err(|e| e.to_string())?;
            preview::prepare(&mut task)?;
            Ok(json!(true))
        }
        "tellStatus" => {
            let gid = params
                .first()
                .and_then(Value::as_str)
                .ok_or("缺少任务 ID")?;
            let task = tasks
                .get(gid)
                .ok_or("任务不存在")?
                .lock()
                .map_err(|e| e.to_string())?;
            if params.get(1).and_then(Value::as_str) == Some("summary") {
                Ok(summary(&task))
            } else {
                Ok(status(&task))
            }
        }
        "changeConnections" => {
            let gid = params
                .first()
                .and_then(Value::as_str)
                .ok_or("缺少任务 ID")?;
            let count = params
                .get(1)
                .and_then(Value::as_u64)
                .filter(|n| (1..=MAX_HTTP_CONNECTIONS as u64).contains(n))
                .ok_or_else(|| format!("连接数必须为 1 到 {MAX_HTTP_CONNECTIONS}"))? as usize;
            let shared = tasks.get(gid).ok_or("任务不存在")?.clone();
            let mut t = shared.lock().map_err(|e| e.to_string())?;
            if !["active", "waiting", "paused", "error"].contains(&t.status.as_str()) {
                return Err("当前任务状态不支持调整连接数".to_string());
            }
            if t.connections != count {
                t.connections = count;
                if t.status == "active" && t.range_supported {
                    // Invalidate old workers before resuming persisted ranges.
                    // Their writes check generation under the shared IO lock.
                    t.generation += 1;
                    t.active_connections = 0;
                    archive_interrupted(&mut t);
                    t.speed = 0;
                    t.verification = verification::State::begin(queue.verification, true);
                    queue.launch_http(shared.clone(), t.generation, state_dir);
                }
                save(&t, state_dir)?;
            }
            Ok(json!(count))
        }
        "remove" | "removeHttpFiles" => {
            let gid = params.first().and_then(Value::as_str).ok_or("缺少任务 ID")?;
            remove_http_task(tasks, state_dir, gid, method == "removeHttpFiles")?;
            Ok(json!(gid))
        }
        "replaceHttpSource" | "skipHttpVerification" => {
            let gid = params.first().and_then(Value::as_str).ok_or("缺少任务 ID")?;
            let shared = tasks.get(gid).ok_or("任务不存在")?;
            let io = shared.lock().map_err(|e| e.to_string())?.io_lock.clone();
            let _guard = io.write().map_err(|e| e.to_string())?;
            let mut t = shared.lock().map_err(|e| e.to_string())?;
            let result = if method == "replaceHttpSource" {
                let url = params.get(1).and_then(Value::as_str).ok_or("缺少下载链接")?;
                let skip = match &params[2..] {
                    [] => false,
                    [Value::Bool(value)] => *value,
                    _ => return Err("无效的远程核对选项".into()),
                };
                resume::replace(&mut t, url, skip, state_dir, queue)?;
                json!(t.source)
            } else {
                let generation = params.get(1).and_then(Value::as_u64).ok_or("缺少本次核对编号")?;
                resume::skip_current(&mut t, generation, state_dir, queue)?;
                json!(gid)
            };
            if t.status == "active" {
                queue.launch_http(shared.clone(), t.generation, state_dir);
            }
            Ok(result)
        }
        "resumeQuarkShare" => resume_quark_share(params, tasks, state_dir, queue),
        "replaceQuarkShare" => quark_replacement::queue(params, tasks, state_dir, queue),
        "replaceQuarkDirect" => quark_replacement::queue_direct(params, tasks, state_dir, queue),
        "pause" | "unpause" => {
            let gid = params
                .first()
                .and_then(Value::as_str)
                .ok_or("缺少任务 ID")?;
            let shared = tasks.get(gid).ok_or("任务不存在")?.clone();
            let io = shared.lock().map_err(|e| e.to_string())?.io_lock.clone();
            let _guard = io.write().map_err(|e| e.to_string())?;
            let mut t = shared.lock().map_err(|e| e.to_string())?;
            if method == "pause" {
                if t.status == "active" || t.status == "waiting" {
                    t.status = "paused".to_string();
                    t.speed = 0;
                    t.generation += 1;
                    t.active_connections = 0;
                    archive_interrupted(&mut t);
                }
            } else if t.status == "paused" || t.status == "error" {
                requeue_http(&mut t, queue);
            }
            if method == "pause" && portable::eligible(&t) {
                if let Err(reason) = portable::attach(&t) {
                    t.integrity_status = format!("暂停成功，跨设备续传信息写入失败：{reason}");
                }
                verification::checkpoint(&mut t);
            }
            save(&t, state_dir)?;
            Ok(json!(gid))
        }
        "shutdown" => {
            bt.rpc("shutdown", &[], 0)?;
            for shared in tasks.values() {
                let io = shared.lock().map_err(|e| e.to_string())?.io_lock.clone();
                let _guard = io.write().map_err(|e| e.to_string())?;
                if let Ok(mut t) = shared.lock() {
                    if t.status == "active" {
                        t.status = "waiting".to_string();
                        t.speed = 0;
                        t.generation += 1;
                        t.active_connections = 0;
                        archive_interrupted(&mut t);
                        verification::checkpoint(&mut t);
                        let _ = save(&t, state_dir);
                    }
                }
            }
            Ok(json!("OK"))
        }
        _ => Err(format!("不支持的操作：{method}")),
    }
}

fn respond_json(request: Request, answer: Value) {
    let header =
        Header::from_bytes("Content-Type", "application/json").expect("valid content type");
    let _ = request.respond(Response::from_string(answer.to_string()).with_header(header));
}

#[cfg(target_os = "macos")]
fn http_worker_limit() -> usize {
    let mut limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: getrlimit writes to an initialized rlimit at this address.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } != 0 {
        return 1;
    }
    let desired = limit.rlim_max.min(8192);
    if limit.rlim_cur < desired {
        let raised = libc::rlimit {
            rlim_cur: desired,
            rlim_max: limit.rlim_max,
        };
        // SAFETY: raised is valid for this call. Only the process's soft limit changes.
        if unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &raised) } == 0 {
            limit = raised;
        }
    }
    // Reserve descriptors for the RPC server, probes, and task state. Budget for
    // a socket, a file, and a spare descriptor per worker with all slots in use.
    (limit.rlim_cur.saturating_sub(64) / (MAX_DOWNLOAD_TASKS as u64 * 3))
        .clamp(1, MAX_HTTP_CONNECTIONS as u64)
        as usize
}

#[cfg(not(target_os = "macos"))]
fn http_worker_limit() -> usize {
    MAX_HTTP_CONNECTIONS
}

fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let args: Vec<String> = std::env::args().collect();
    if quick_transfer::dispatch(&args)? {
        return Ok(());
    }
    #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
    if args.len() == 4 && args[1] == "--quark-session" {
        let result = quark_account::sync_account(Path::new(&args[2]), &args[3])?;
        serde_json::to_writer(std::io::stdout().lock(), &result)?;
        return Ok(());
    }
    #[cfg(target_os = "linux")]
    if args.len() == 4 && args[1] == "--browser-credentials" {
        let result = linux_credentials::browser_credentials(Path::new(&args[2]), &args[3])?;
        serde_json::to_writer(std::io::stdout().lock(), &result)?;
        return Ok(());
    }
    let max_args = if cfg!(target_os = "macos") { 6 } else { 5 };
    if !(4..=max_args).contains(&args.len()) {
        return Err("用法: clear_http_engine <port> <secret> <state-dir> [task-limit] [macOS parent-pid]".into());
    }
    #[cfg(target_os = "macos")]
    let parent_pid = args.get(5).map(|pid| pid.parse::<i32>()).transpose()?;
    let port: u16 = args[1].parse()?;
    let secret = &args[2];
    let state_dir = PathBuf::from(&args[3]);
    fs::create_dir_all(&state_dir)?;
    let mut tasks = HashMap::<String, Shared>::new();
    let limit = args
        .get(4)
        .map(|arg| arg.parse::<usize>())
        .transpose()?
        .unwrap_or(3);
    if !(1..=MAX_DOWNLOAD_TASKS).contains(&limit) {
        return Err(format!("同时下载任务数必须为 1 到 {MAX_DOWNLOAD_TASKS}").into());
    }
    let mut queue = DownloadQueue {
        limit,
        verification: verification::Mode::load(&state_dir),
        last_order: 0,
        http_worker_limit: http_worker_limit(),
    };
    let http_limit = Arc::new(Mutex::new(HttpLimit::default()));
    for entry in fs::read_dir(&state_dir)? {
        let path = entry?.path();
        if path.extension().and_then(|x| x.to_str()) != Some("json") {
            continue;
        }
        if let Ok(bytes) = fs::read(&path) {
            if let Ok(mut task) = serde_json::from_slice::<Task>(&bytes) {
                if task.status == "removed" {
                    continue;
                }
                task.http_limit = http_limit.clone();
                task.verification = verification::State::begin(queue.verification, task.status == "active");
                queue.last_order = queue.last_order.max(task.queue_order);
                if task.status == "active" {
                    task.status = if task.queue_order == 0 {
                        "paused"
                    } else {
                        "waiting"
                    }
                    .into();
                }
                tasks.insert(task.gid.clone(), Arc::new(Mutex::new(task)));
            }
        }
    }
    let mut bt = bt::BtEngine::new(&state_dir)?;
    queue.last_order = queue.last_order.max(bt.last_queue_order());
    let server = Server::http(format!("127.0.0.1:{port}"))?;
    let mut last_tick = Instant::now();
    loop {
        #[cfg(target_os = "macos")]
        if parent_pid.is_some_and(|pid| {
            extern "C" { fn getppid() -> i32; }
            unsafe { getppid() != pid }
        }) {
            let _ = rpc("shutdown", &[], &mut tasks, &mut bt, &state_dir, &http_limit, &mut queue);
            break;
        }
        queue.dispatch(&tasks, &bt, &state_dir);
        if let Some(mut request) = server.recv_timeout(Duration::from_millis(250))? {
            if let Some((gid, token)) = request
                .url()
                .strip_prefix("/preview/")
                .and_then(|value| value.split_once('/'))
            {
                if let Some(task) = tasks
                    .get(gid)
                    .filter(|_| token == preview::token(secret, gid))
                {
                    let task = task.clone();
                    thread::spawn(move || preview::serve(request, task));
                } else {
                    let _ = request.respond(Response::empty(404));
                }
                continue;
            }
            let mut body = String::new();
            let mut stop = false;
            let answer = if request.method().as_str() != "POST" || request.url() != "/jsonrpc" {
                json!({"error": {"message": "Not found"}})
            } else if request
                .as_reader()
                .take(16_777_217)
                .read_to_string(&mut body)
                .is_err()
                || body.len() > 16_777_216
            {
                json!({"error": {"message": "Invalid body"}})
            } else {
                match serde_json::from_str::<Value>(&body) {
                    Ok(input) => {
                        let method = input
                            .get("method")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .strip_prefix("clear.")
                            .unwrap_or("");
                        let params = input.get("params").and_then(Value::as_array);
                        let authenticated = params.and_then(|p| p.first()).and_then(Value::as_str)
                            == Some(&format!("token:{secret}"));
                        if !authenticated {
                            json!({"error": {"message": "Unauthorized"}})
                        } else {
                            let user_params = params.map(|p| &p[1..]).unwrap_or(&[]);
                            if method == "resolveMagnet" {
                                if let Some(source) = user_params.first().and_then(Value::as_str) {
                                    bt.resolve_magnet(request, source.to_string());
                                    continue;
                                }
                            }
                            if matches!(method, "resolveQuarkShareLink" | "previewCloudShare" | "validateUcAccount") {
                                let method = method.to_owned();
                                let params = user_params.to_vec();
                                let state_dir = state_dir.clone();
                                thread::spawn(move || {
                                    let result = match method.as_str() {
                                        "previewCloudShare" => cloud_share::preview(&params, &state_dir),
                                        "validateUcAccount" => params.first().and_then(Value::as_str)
                                            .filter(|cookie| !cookie.is_empty() && cookie.len() <= 16384)
                                            .ok_or_else(|| "UC 网盘会话无效".to_owned())
                                            .and_then(cloud_share::uc_nickname).map(|name| json!(name)),
                                        _ => resolve_quark_share_url(&params, &state_dir),
                                    };
                                    let answer = match result {
                                        Ok(url) => json!({"result": url}),
                                        Err(message) => json!({"error": {"message": message}}),
                                    };
                                    respond_json(request, answer);
                                });
                                continue;
                            }
                            match rpc(
                                method,
                                user_params,
                                &mut tasks,
                                &mut bt,
                                &state_dir,
                                &http_limit,
                                &mut queue,
                            ) {
                                Ok(result) => {
                                    stop = method == "shutdown";
                                    json!({"result": result})
                                }
                                Err(message) => json!({"error": {"message": message}}),
                            }
                        }
                    }
                    Err(_) => json!({"error": {"message": "Invalid JSON"}}),
                }
            };
            respond_json(request, answer);
            if stop {
                break;
            }
        }
        let elapsed = last_tick.elapsed();
        if elapsed >= Duration::from_secs(1) {
            for shared in tasks.values() {
                if let Ok(mut t) = shared.lock() {
                    if t.status == "active" {
                        if let Some((generation, previous, sampled_at)) = t.speed_sample {
                            if generation == t.generation {
                                let now = Instant::now();
                                t.speed = (t.completed.saturating_sub(previous) as f64
                                    / now.duration_since(sampled_at).as_secs_f64().max(0.001)) as u64;
                                t.speed_sample = Some((generation, t.completed, now));
                            }
                        }
                    } else {
                        t.speed = 0;
                        t.speed_sample = None;
                    }
                    for d in t.diagnostics.values_mut() {
                        d.speed = ((d.bytes.saturating_sub(d.previous_bytes)) as f64
                            / elapsed.as_secs_f64()) as u64;
                        d.peak_speed = d.peak_speed.max(d.speed);
                        d.previous_bytes = d.bytes;
                    }
                    if t.status == "active" {
                        let _ = save(&t, &state_dir);
                    }
                }
            }
            last_tick = Instant::now();
        }
    }
    Ok(())
}

#[cfg(test)]
mod diagnostic_tests {
    use super::*;

    pub(super) fn expired_share(dir: &Path) -> Task {
        serde_json::from_value(json!({
            "gid":"http-test", "source":"https://pan.quark.cn/s/example", "dir":dir,
            "connections":32, "status":"error", "filename":"movie.mkv",
            "output_path":dir.join("movie.mkv"), "part_path":dir.join("http-test.clear-part"),
            "total":100, "completed":20, "speed":0, "generation":4,
            "range_supported":true, "validator":"\"v1\"", "error":"分享的stoken过期",
            "segments":[{"start":50,"end":99,"done":8},{"start":0,"end":49,"done":12}],
            "quark_file":{"id":"file-1", "name":"movie.mkv", "size":100,
                          "token":"old-file-token", "session":"old-share-token"}
        })).unwrap()
    }

    fn share_renewal() -> [Value; 3] {
        [json!("http-test"), json!("https://pan.quark.cn/s/example"), json!({
            "id":"file-1", "name":"movie.mkv", "size":100, "parentId":"folder-1",
            "token":"new-file-token", "session":"new-share-token"
        })]
    }

    #[test]
    fn failed_share_summary_only_reports_identity_for_shared_files() {
        let mut task = expired_share(Path::new("unused"));
        task.quark_file.as_mut().unwrap().size = 0;
        let report = summary(&task);
        assert_eq!(report["quarkShareFile"], json!({
            "id":"file-1", "name":"movie.mkv", "size":100, "parentId":""
        }));
        assert!(!report.to_string().contains("old-file-token"));
        assert!(!report.to_string().contains("old-share-token"));
        task.status = "paused".into();
        assert!(summary(&task).get("quarkShareFile").is_none());
        task.status = "error".into();
        task.quark_file.as_mut().unwrap().personal = true;
        assert!(summary(&task).get("quarkShareFile").is_none());
    }

    #[test]
    fn renewing_a_failed_share_requires_the_same_file_and_intact_checkpoint() {
        let dir = std::env::temp_dir().join(format!(
            "lightly-quark-{}-{}", std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        fs::create_dir(&dir).unwrap();
        let original = expired_share(&dir);
        let part = Path::new(&original.part_path);
        let checkpoint = dir.join("http-test.json");
        save(&original, &dir).unwrap();
        let saved = fs::read(&checkpoint).unwrap();
        let shared = Arc::new(Mutex::new(original.clone()));
        let tasks = HashMap::from([(original.gid.clone(), shared.clone())]);
        let mut queue = DownloadQueue { limit: 1, last_order: 9, http_worker_limit: 2, verification: Default::default() };
        let params = share_renewal();
        for len in [0, 57, 101] {
            if len > 0 {
                fs::write(part, vec![1; len]).unwrap();
            }
            assert!(resume_quark_share(&params, &tasks, &dir, &mut queue).is_err());
        }
        fs::write(part, [1; 58]).unwrap();
        for (field, value) in [
            ("id", json!("file-2")), ("name", json!("another.mkv")), ("size", json!(99)),
            ("token", json!("  ")), ("session", json!("")), ("personal", json!(true)),
        ] {
            let mut mismatch = params.clone();
            mismatch[2][field] = value;
            assert!(resume_quark_share(&mismatch, &tasks, &dir, &mut queue).is_err());
        }
        let mut wrong_share = params.clone();
        wrong_share[1] = json!("https://pan.quark.cn/s/other");
        assert!(resume_quark_share(&wrong_share, &tasks, &dir, &mut queue).is_err());
        shared.lock().unwrap().validator = None;
        assert!(resume_quark_share(&params, &tasks, &dir, &mut queue).is_err());
        shared.lock().unwrap().validator = original.validator.clone();
        let mut altered = original.clone();
        altered.range_supported = false;
        assert!(validate_partial(&altered).is_err());
        altered = original.clone();
        altered.segments[1].end = 60;
        assert!(validate_partial(&altered).is_err());

        // Failure to write the replacement checkpoint rolls back the in-memory
        // authorization and queue order too.
        assert!(resume_quark_share(&params, &tasks, &dir.join("missing"), &mut queue).is_err());
        assert_eq!(queue.last_order, 9);
        assert_eq!(serde_json::to_vec(&*shared.lock().unwrap()).unwrap(), saved);
        assert_eq!(fs::read(&checkpoint).unwrap(), saved);
        assert_eq!(resume_quark_share(&params, &tasks, &dir, &mut queue).unwrap(), "http-test");
        assert!(resume_quark_share(&params, &tasks, &dir, &mut queue).is_err());
        let refreshed: Task = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
        assert_eq!(refreshed.status, "waiting");
        assert!(refreshed.error.is_empty());
        assert_eq!((refreshed.generation, refreshed.queue_order), (5, 10));
        assert_eq!(refreshed.validator, original.validator);
        assert_eq!(refreshed.completed, 20);
        assert_eq!(refreshed.part_path, original.part_path);
        assert_eq!(serde_json::to_value(&refreshed.segments).unwrap(),
                   serde_json::to_value(&original.segments).unwrap());
        let file = refreshed.quark_file.unwrap();
        assert_eq!(file.token, "new-file-token");
        assert_eq!(file.session, "new-share-token");
        assert_eq!(file.parent_id, "folder-1");
        assert_eq!(fs::read(part).unwrap(), [1; 58]);
        fs::remove_file(part).unwrap();
        fs::remove_file(checkpoint).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn bilibili_uses_backup_audio_after_a_rejected_redirect() {
        let server = Server::http("127.0.0.1:0").unwrap();
        let origin = format!("http://{}", server.server_addr());
        let responder = thread::spawn(move || {
            let primary = server.recv_timeout(Duration::from_secs(5)).unwrap().unwrap();
            assert_eq!(primary.url(), "/primary.m4s");
            primary
                .respond(Response::empty(302).with_header(
                    tiny_http::Header::from_bytes("Location", "/blocked").unwrap(),
                ))
                .unwrap();
            let backup = server.recv_timeout(Duration::from_secs(5)).unwrap().unwrap();
            assert_eq!(backup.url(), "/backup.m4s");
            backup.respond(Response::from_data(vec![1, 2, 3])).unwrap();
        });
        let http = Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::custom(|attempt| {
                attempt.error("unsupported media redirect")
            }))
            .build()
            .unwrap();
        let output = std::env::temp_dir().join(format!(
            "lightly-backup-audio-{}-{}",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos(),
        ));
        let downloaded = download_bilibili_audio(
            &http,
            &format!("{origin}/primary.m4s"),
            &[format!("{origin}/backup.m4s")],
            &output,
            || Ok(true),
        );
        responder.join().unwrap();
        assert!(downloaded.unwrap());
        let bytes = fs::read(&output);
        fs::remove_file(output).unwrap();
        assert_eq!(bytes.unwrap(), [1, 2, 3]);
    }

    #[test]
    fn publishing_never_overwrites_a_late_file() {
        let dir = std::env::temp_dir().join(format!(
            "lightly-publish-{}-{}",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        fs::create_dir(&dir).unwrap();
        let part = dir.join("http-test.clear-part");
        let output = dir.join("已存在.mp4");
        fs::write(&part, b"download").unwrap();
        fs::write(&output, b"existing").unwrap();
        assert!(publish_download(&part, &output).unwrap_err().contains("同名文件"));
        assert_eq!(fs::read(&output).unwrap(), b"existing");
        assert_eq!(fs::read(&part).unwrap(), b"download");
        fs::remove_file(&output).unwrap();
        publish_download(&part, &output).unwrap();
        assert_eq!(fs::read(&output).unwrap(), b"download");
        assert!(!part.exists());
        fs::remove_file(output).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn missing_or_truncated_partial_restarts_all_ranges() {
        let mut segments = vec![
            Segment { start: 0, end: 49, done: 12 },
            Segment { start: 50, end: 99, done: 8 },
        ];
        assert_eq!(check_partial_ranges(&mut segments, 58), 20);
        assert_eq!(check_partial_ranges(&mut segments, 57), 0);
        rebuild_range_gaps(&mut segments);
        assert_eq!(segments.len(), 1);
        assert_eq!((segments[0].start, segments[0].end, segments[0].done), (0, 99, 0));
        segments[0].done = 90;
        assert_eq!(check_partial_ranges(&mut segments, 0), 0);
        assert_eq!(segments[0].done, 0);
    }

    #[test]
    fn legacy_task_loads_and_diagnostics_are_transient() {
        let mut task: Task = serde_json::from_value(json!({
            "gid":"http-test", "source":"https://example.invalid/private", "dir":"test",
            "connections":8, "status":"active", "filename":"file", "output_path":"file",
            "part_path":"part", "total":100, "completed":0, "speed":0,
            "range_supported":true, "validator":null, "segments":[], "error":""
        }))
        .unwrap();
        assert!(task.diagnostics.is_empty());
        task.diagnostics.insert(
            0,
            ConnectionDiagnostic {
                segment: 0,
                attempt: 2,
                phase: "接收数据".into(),
                http_status: Some(206),
                header_wait_ms: Some(123),
                bytes: 4096,
                speed: 2048,
                final_url: Some("https://example.invalid/final".into()),
                remote_address: Some("127.0.0.1:80".into()),
                protocol: Some("HTTP/1.1".into()),
                peak_speed: 2048,
                previous_bytes: 0,
                written_bytes: 4096,
                read_us: 100,
                write_lock_wait_us: 2,
                write_us: 10,
                read_calls: 1,
                phase_started: Instant::now(),
                started: Instant::now(),
                last_data: Instant::now(),
            },
        );
        let compact = summary(&task);
        for key in ["connectionDiagnostics", "recentRequests", "addressStats"] {
            assert!(compact.get(key).is_none());
        }
        let snapshot = status(&task);
        assert_eq!(snapshot["connectionDiagnostics"][0]["speed"], 2048);
        assert_eq!(snapshot["connectionDiagnostics"][0]["http_status"], 206);
        assert_eq!(snapshot["connectionDiagnostics"][0]["header_wait_ms"], 123);
        assert!(snapshot["connectionDiagnostics"][0]["idleMs"].is_number());
        assert_eq!(snapshot["addressStats"][0]["received_bytes"], 4096);
        assert_eq!(
            snapshot["addressStats"][0]["peak_sampled_connection_bps"],
            2048
        );
        archive_interrupted(&mut task);
        assert_eq!(address_report(&task)[0]["received_bytes"], 4096);
        assert_eq!(address_report(&task)[0]["requests"], 1);
        let saved = serde_json::to_value(&task).unwrap();
        assert!(saved.get("diagnostics").is_none());
        assert!(saved.get("recent_requests").is_none());
    }
    #[test]
    fn github_default_branch_archive_uses_repository_name() {
        assert_eq!(
            filename("https://github.com/example/my-project/archive/HEAD.zip"),
            "my-project.zip"
        );
        assert_eq!(
            filename("https://example.com/example/my-project/archive/HEAD.zip"),
            "HEAD.zip"
        );
    }
    #[test]
    fn http_limit_keeps_credit_across_delayed_wakeups_and_short_reads() {
        let start = Instant::now();
        for kib in [1, 512, 3072, 8192, 16384, 131072] {
            let rate = kib * 1024;
            let mut limit = HttpLimit::default();
            limit.set_rate(rate, start);
            let mut total = 0_u64;
            // A Windows worker can wake later than the requested 10 ms.
            // Several workers may read (and return unused credit) at one tick.
            for tick in 1..=125 {
                let now = start + Duration::from_millis(tick * 16);
                while let Some((allowed, reserved_rate)) = limit.take(512 * 1024, now) {
                    let read = allowed.min(16 * 1024);
                    total += read as u64;
                    limit.refund(reserved_rate, allowed - read);
                    assert!(total <= rate * tick * 16 / 1000);
                }
            }
            // Two seconds, with at most one read still waiting for credit.
            assert!(total >= 2 * rate - (rate / 50).clamp(1, 64 * 1024), "{rate}: {total}");
        }
    }

    #[test]
    fn http_limit_bounds_idle_credit_and_resets_on_live_changes() {
        let mut limit = HttpLimit::default();
        let start = Instant::now();
        let now = start + Duration::from_secs(10);
        let buffer = 512 * 1024;
        limit.set_rate(10 * 1024 * 1024, start);
        let (allowed, rate) = limit.take(buffer, now).unwrap();
        assert_eq!(allowed, 64 * 1024);
        let mut burst = allowed;
        while let Some((n, _)) = limit.take(buffer, now) {
            burst += n;
        }
        assert_eq!(burst, 1024 * 1024);
        limit.set_rate(1024, now);
        limit.refund(rate, allowed);
        assert!(limit.take(buffer, now).is_none());
        assert!(limit.take(buffer, now + Duration::from_millis(20)).is_some());
        limit.set_rate(0, now + Duration::from_millis(20));
        assert_eq!(limit.take(buffer, now + Duration::from_millis(20)), Some((buffer, 0)));
    }

    #[test]
    fn throttled_blocks_yield_to_playback_more_often() {
        let mib = 1024 * 1024;
        assert_eq!(elastic_block_size(64 * mib, 2, mib, 0, 192 * 1024), 192 * 1024);
        assert_eq!(elastic_block_size(64 * mib, 8, mib, 0, 1024), MIN_TAIL_BLOCK);
        assert_eq!(elastic_block_size(123, 2, mib, 0, 192 * 1024), 123);
    }

    #[test]
    fn elastic_blocks_follow_speed_and_shrink_at_tail() {
        let mib = 1024 * 1024;
        assert_eq!(elastic_block_size(64 * mib, 4, mib, 0, 0), mib);
        assert_eq!(elastic_block_size(64 * mib, 4, mib, 2 * mib, 0), 5 * mib / 2);
        assert_eq!(elastic_block_size(64 * mib, 4, mib, 100 * mib, 0), 4 * mib);
        assert_eq!(elastic_block_size(mib, 4, mib, 2 * mib, 0), mib / 4);
        assert_eq!(elastic_block_size(123, 4, mib, 2 * mib, 0), 123);
    }
}
