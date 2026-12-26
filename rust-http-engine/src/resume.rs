use super::*;

mod compare;

pub(super) const CONFLICT: &str =
    "已下载内容与下载源不一致，已保留原进度。请换回原文件链接，或另建任务重新下载";

// Never persist a decision to trust a replacement link. A pin used to
// fetch this run's missing bytes cannot authenticate earlier ranges.
#[derive(Default, Clone)]
pub(super) enum RemoteCheck {
    #[default]
    Required,
    Requested(u64),
    Skipped(Option<String>),
}

impl RemoteCheck {
    pub fn skipped(&self) -> bool {
        matches!(self, Self::Skipped(_))
    }

    pub fn pin(&self) -> Option<&str> {
        match self {
            Self::Skipped(tag) => tag.as_deref(),
            _ => None,
        }
    }
}

pub(super) fn requested(t: &Task) -> bool {
    matches!(t.remote_check, RemoteCheck::Requested(generation) if generation == t.generation)
}

pub(super) fn can_skip(t: &Task) -> bool {
    t.status == "active"
        && t.range_supported
        && !t.source_conflict
        && t.completed > 0
        && t.completed < t.total
        && matches!(t.verification.phase, "remote" | "stream")
        && t.verification.checked < t.verification.total
        && (direct(t) || quark_replacement::can_skip(t))
}

pub(super) fn direct(t: &Task) -> bool {
    t.quark_file.is_none()
        && t.cloud_file.is_none()
        && !t.douyin_video
        && !t.bilibili_video
        && (t.source.starts_with("https://") || t.source.starts_with("http://"))
}

pub(super) fn replace(
    t: &mut Task,
    url: &str,
    skip: bool,
    dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<(), String> {
    if !direct(t) || !matches!(t.status.as_str(), "paused" | "error" | "waiting" | "active") {
        return Err("只能更新未完成的普通 HTTP 下载".into());
    }
    if t.total > 0 && t.completed >= t.total {
        return Err("文件已下载完毕，请等待最终校验".into());
    }
    let parsed = reqwest::Url::parse(url).map_err(|_| "无效的下载链接")?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || (t.source.starts_with("https://") && parsed.scheme() != "https")
    {
        return Err("请使用有效的同一文件直链，HTTPS 链接不能降级".into());
    }
    if t.completed > 0 {
        validate_partial(t)?;
    }
    let mut next = t.clone();
    next.source = parsed.to_string();
    next.source_conflict = t.source_conflict && next.source == t.source;
    if skip && next.source_conflict {
        return Err("此链接的文件内容已确认不一致，请更换为原文件的链接".into());
    }
    if t.completed == 0 {
        next.total = 0;
        next.range_supported = false;
        next.segments.clear();
        next.checksums.clear();
    }
    // Keep a candidate only. The next 206 probe must still match its size
    // and strong ETag before any saved range can be reused.
    next.validator = if t.single_response || t.checksums.is_empty() || t.source_conflict {
        None
    } else {
        renewed_validator(&t.source, &next.source, t.validator.as_deref())
    };
    next.single_response = false;
    restart(t, next, skip, dir, queue)
}

pub(super) fn skip_current(
    t: &mut Task,
    generation: u64,
    dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<(), String> {
    if t.generation != generation || !can_skip(t) {
        return Err("本次远程核对已经结束或任务已改变，请刷新任务".into());
    }
    validate_partial(t)?;
    // This is the same comparison interrupted by the user. Carry its local
    // result only across this successful restart, never a pause or link change.
    let checked = t.verification.local_check.clone();
    let tag = t.verification.comparison_tag.clone();
    let same_mode = t.verification.mode == queue.verification;
    restart(t, t.clone(), true, dir, queue)?;
    t.verification.comparison_tag = tag;
    if same_mode {
        t.verification.local_check = checked;
    }
    Ok(())
}

// The RPC owns the exclusive I/O guard and task lock. Commit the new
// generation before invalidating any in-flight work or taking a queue slot.
pub(super) fn restart(
    t: &mut Task,
    mut next: Task,
    skip: bool,
    dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<(), String> {
    let last_order = queue.last_order;
    verification::checkpoint(&mut next);
    requeue_http(&mut next, queue);
    if matches!(t.status.as_str(), "active" | "waiting") {
        queue.last_order = last_order;
        next.queue_order = t.queue_order;
        next.status = t.status.clone();
    }
    next.speed = 0;
    next.speed_sample = None;
    next.preview_request = None;
    next.verification = verification::State::begin(queue.verification, false);
    if skip && next.completed > 0 {
        next.remote_check = RemoteCheck::Requested(next.generation);
    }
    if let Err(error) = save(&next, dir) {
        queue.last_order = last_order;
        return Err(error);
    }
    *t = next;
    Ok(())
}

pub(super) fn confirm_source(
    t: &mut Task,
    shared: &Shared,
    http: &Client,
    current: Option<String>,
) -> Result<(), String> {
    let skip = requested(t) && !t.source_conflict && t.completed > 0 && t.completed < t.total;
    prepare_local(t, shared, current.as_deref())?;
    let needs_comparison = t.single_response
        || (t.completed > 0
            && (t.source_conflict
                || !current.as_deref().is_some_and(strong)
                || t.validator != current));
    if needs_comparison && skip && t.completed > 0 {
        validate_partial(t)?;
        integrity::validate(&t.segments, &t.checksums)?;
        t.validator = None;
        t.remote_check = RemoteCheck::Skipped(current.filter(|s| strong(s)));
        return Ok(());
    }
    if needs_comparison {
        // Keep the local scan's digests and repair plan even if the user skips
        // the upcoming comparison. No bytes from the new response are trusted.
        {
            let _io = t.io_lock.read().map_err(|e| e.to_string())?;
            let mut live = shared.lock().map_err(|e| e.to_string())?;
            self::current(&live, t.generation)?;
            if live.completed != t.completed || live.checksums.is_empty() && !t.checksums.is_empty()
            {
                live.completed = t.completed;
                live.segments.clone_from(&t.segments);
                live.checksums.clone_from(&t.checksums);
                live.damaged_bytes = t.damaged_bytes;
                live.local_stamp = None;
            }
            live.verification.local_check = t.verification.local_check.clone();
        }
        let tag = if t.single_response {
            None
        } else {
            current.as_deref()
        };
        verify(t, shared, http, tag, None)?;
    }
    t.remote_check = RemoteCheck::Required;
    t.validator = current;
    t.source_conflict = false;
    Ok(())
}

pub(super) fn strong(value: &str) -> bool {
    value.len() > 2
        && value.len() <= 1024
        && value.starts_with('"')
        && value.ends_with('"')
        && value[1..value.len() - 1]
            .bytes()
            .all(|b| b == b'!' || (b'#'..=b'~').contains(&b))
}

fn strong_etag(headers: &HeaderMap) -> Option<&str> {
    let mut tags = headers.get_all(ETAG).iter();
    let value = tags.next()?.to_str().ok()?;
    (tags.next().is_none() && strong(value)).then_some(value)
}

// Ignore only recognized signing fields on an otherwise identical object
// URL. Keep every other parameter byte-for-byte, including repeated keys,
// file selection, object version, revision and query order.
fn resource(url: &str) -> Option<reqwest::Url> {
    let mut url = reqwest::Url::parse(url).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    url.set_fragment(None);
    let Some(query) = url.query() else {
        return Some(url);
    };
    let object_path = url
        .path()
        .rsplit('/')
        .next()
        .is_some_and(|s| s.contains('.'));
    let fields = query
        .split('&')
        .filter(|field| {
            let Some((key, _)) = field.split_once('=') else {
                return true;
            };
            match key.to_ascii_lowercase().as_str() {
                "expires"
                | "signature"
                | "ossaccesskeyid"
                | "awsaccesskeyid"
                | "x-oss-signature"
                | "x-oss-signature-version"
                | "x-oss-date"
                | "x-oss-expires"
                | "x-oss-credential"
                | "x-oss-security-token"
                | "security-token"
                | "x-amz-signature"
                | "x-amz-algorithm"
                | "x-amz-date"
                | "x-amz-expires"
                | "x-amz-credential"
                | "x-amz-security-token"
                | "x-amz-signedheaders" => false,
                // Opaque download endpoints sometimes use a token as the file ID.
                "auth_key" | "token" if object_path => false,
                _ => true,
            }
        })
        .collect::<Vec<_>>();
    let identity = (!fields.is_empty()).then(|| fields.join("&"));
    url.set_query(identity.as_deref());
    Some(url)
}

pub(super) fn renewed_validator(old: &str, new: &str, tag: Option<&str>) -> Option<String> {
    let tag = tag.filter(|v| strong(v))?;
    (resource(old)? == resource(new)?).then(|| tag.to_owned())
}

pub(super) fn validator(headers: &HeaderMap) -> Option<&str> {
    if headers.contains_key(ETAG) {
        let tag = headers.get(ETAG)?.to_str().ok()?;
        return strong_etag(headers).or_else(|| tag.starts_with("W/").then_some(tag));
    }
    headers
        .get(LAST_MODIFIED)?
        .to_str()
        .ok()
        .filter(|s| !s.contains('"'))
}

pub(super) const PRECONDITION: &str = "服务器拒绝了下载请求（HTTP 412），请重新获取下载授权";

pub(super) fn check_status(status: u16) -> Result<(), String> {
    match status {
        401 | 403 | 404 | 410 => Err(format!(
            "下载链接不可用（HTTP {status}），请检查权限或更新下载链接，已保留进度"
        )),
        412 => Err(PRECONDITION.into()),
        416 => Err("服务器拒绝分段范围，请检查文件大小或更新下载链接，已保留进度".into()),
        _ => Ok(()),
    }
}

// An error page's Content-Length is unrelated to the requested file. Only
// compare totals after the server has confirmed the exact probe range.
pub(super) fn check_probe(response: &reqwest::blocking::Response, expected: u64) -> Result<(), String> {
    let code = response.status().as_u16();
    check_status(code)?;
    match code {
        206 => (),
        200 => return Err("服务器未按请求返回分段（HTTP 200），无法确认续传支持".into()),
        429 => return Err("服务器限制了请求频率（HTTP 429），请稍后重试".into()),
        _ => return Err(format!("分段请求失败（HTTP {code}），无法确认文件大小")),
    }
    let range = response.headers().get(CONTENT_RANGE)
        .and_then(|value| value.to_str().ok())
        .and_then(parse_content_range);
    let Some((0, 0, total)) = range.filter(|r| r.2 > 0) else {
        return Err("服务器返回的分段范围无效（HTTP 206），无法确认文件大小".into());
    };
    if !identity_range(response, 1) {
        return Err("服务器返回的分段长度或编码异常（HTTP 206），无法安全续传".into());
    }
    if total != expected {
        return Err(format!("文件大小不一致，原任务 {expected} 字节，服务器返回 {total} 字节"));
    }
    Ok(())
}

pub(super) fn identity_range(response: &reqwest::blocking::Response, len: u64) -> bool {
    response.content_length().is_none_or(|n| n == len)
        && response
            .headers()
            .get(reqwest::header::CONTENT_ENCODING)
            .is_none_or(|v| v.as_bytes().eq_ignore_ascii_case(b"identity"))
}

pub(super) const CHANGED: &str = "下载源版本标识不稳定，已保留进度，请重试以校验已有内容";
pub(super) const WRONG_RANGE: &str = "服务器返回的分段范围不匹配，已保留进度";

pub(super) fn terminal(error: &str) -> bool {
    matches!(error, CHANGED | WRONG_RANGE | PRECONDITION)
        || error.starts_with("下载链接不可用（HTTP ")
        || error.starts_with("服务器拒绝分段范围")
}

fn current(t: &Task, generation: u64) -> Result<(), String> {
    if t.status != "active" || t.generation != generation {
        return Err("校验已取消".into());
    }
    Ok(())
}

// Check the range map first. A smart resume can verify old blocks in
// parallel with new ranges, or as the remote comparison streams past them.
pub(super) fn prepare_local(
    t: &mut Task,
    shared: &Shared,
    tag: Option<&str>,
) -> Result<(), String> {
    if t.completed == 0 {
        return Ok(());
    }
    // Only reuse a completed check after a skip or immediate repair. A
    // regular strict resume still scans the file before downloading.
    if (requested(t) || t.verification.repairing)
        && verification::unchanged(t)
        && !t.checksums.is_empty()
    {
        validate_partial(t)?;
        integrity::validate(&t.segments, &t.checksums)?;
        t.verification.reused = t.completed;
        return Ok(());
    }
    if t.verification.mode == verification::Mode::Smart && validate_partial(t).is_ok() {
        if !t.checksums.is_empty() {
            integrity::validate(&t.segments, &t.checksums)?;
            verification::plan(t, tag.is_some_and(strong));
            return Ok(());
        }
        if !requested(t) && (t.single_response || !tag.is_some_and(strong)) {
            // Legacy blocks acquire digests during the one required stream.
            return Ok(());
        }
    }
    verification::check_local(t, shared)
}

// Strong ETag: compare every completed prefix under the same If-Range,
// then let the regular scheduler request only gaps. Without a strong tag,
// a single response must cover both the comparisons and the missing bytes.
// In that case only write holes and commit their progress after all checks.
pub(super) fn verify(
    t: &mut Task,
    shared: &Shared,
    http: &Client,
    tag: Option<&str>,
    download: Option<&quark::Download>,
) -> Result<(), String> {
    validate_partial(t)?;
    let mut segments = t.segments.clone();
    rebuild_range_gaps(&mut segments);
    // Adjacent completed blocks often number in the thousands on large models.
    // One range per contiguous extent avoids paying for a redirect per block.
    segments.dedup_by(|next, prev| {
        if next.done > 0 && prev.done > 0 && next.start == prev.end + 1 {
            prev.end = next.end;
            prev.done += next.done;
            true
        } else {
            false
        }
    });
    if let Some(tag) = tag.filter(|s| strong(s)) {
        return compare::verify(t, shared, http, tag, &segments, download);
    }
    let started = Instant::now();
    {
        let mut live = shared.lock().map_err(|e| e.to_string())?;
        current(&live, t.generation)?;
        verification::report(&mut live, "stream", 0, t.total, started);
    }
    let mut file = OpenOptions::new()
        .create(t.completed == 0)
        .read(true)
        .write(true)
        .open(&t.part_path)
        .map_err(|e| e.to_string())?;
    let mut stream = request_source(http, &t.source, download)
        .header(RANGE, format!("bytes=0-{}", t.total - 1))
        .header(reqwest::header::ACCEPT_ENCODING, "identity")
        .send()
        .map_err(request_error)?;
    let status = stream.status().as_u16();
    check_status(status)?;
    if status != 206 {
        return Err(format!("校验请求失败（HTTP {status}），已保留进度"));
    }
    if stream
        .headers()
        .get(CONTENT_RANGE)
        .and_then(|v| v.to_str().ok())
        .and_then(parse_content_range)
        != Some((0, t.total - 1, t.total))
        || !identity_range(&stream, t.total)
    {
        return Err(WRONG_RANGE.into());
    }
    let legacy = t.checksums.is_empty();
    let mut remote = vec![0u8; 256 * 1024];
    let mut local = vec![0u8; remote.len()];
    let mut block = Vec::new();
    let mut checked = 0u64;
    let mut last_update = None;
    let io = t.io_lock.clone();
    for seg in segments {
        let compare = seg.done > 0;
        file.seek(SeekFrom::Start(seg.start))
            .map_err(|e| e.to_string())?;
        let mut left = seg.end - seg.start + 1;
        let mut digest = integrity::Writer::new(seg.start);
        while left > 0 {
            {
                let mut live = shared.lock().map_err(|e| e.to_string())?;
                current(&live, t.generation)?;
                if last_update.is_none_or(|at: Instant| at.elapsed() >= Duration::from_millis(250))
                {
                    verification::report(&mut live, "stream", checked, t.total, started);
                    last_update = Some(Instant::now());
                }
            }
            // For a pinned block, compare the remote digest to the original
            // before repairing any local damage. Never overwrite a good
            // prefix with a conflicting version.
            let record = if compare && !legacy {
                let offset = checked - block.len() as u64;
                Some((offset, t.checksums.get(&offset).ok_or("缺少分段校验记录")?))
            } else {
                None
            };
            let max = record.map_or(left, |(_, (len, _))| len - block.len() as u64);
            let allowance = t
                .http_limit
                .lock()
                .map_err(|e| e.to_string())?
                .take(max.min(remote.len() as u64) as usize, Instant::now());
            let Some((n, _)) = allowance else {
                thread::sleep(Duration::from_millis(10));
                continue;
            };
            stream
                .read_exact(&mut remote[..n])
                .map_err(|_| "校验连接中断，已保留进度，请重试")?;
            let _guard = io.read().map_err(|e| e.to_string())?;
            current(&*shared.lock().map_err(|e| e.to_string())?, t.generation)?;
            if let Some((offset, (len, expected))) = record {
                block.extend_from_slice(&remote[..n]);
                if block.len() == *len as usize {
                    if !integrity::matches(&block, expected) {
                        return Err(CONFLICT.into());
                    }
                    if t.verification.reused == 0
                        && t.verification.mode == verification::Mode::Smart
                    {
                        local.resize(block.len(), 0);
                        file.read_exact(&mut local).map_err(|e| e.to_string())?;
                        if local != block {
                            file.seek(SeekFrom::Start(offset))
                                .map_err(|e| e.to_string())?;
                            file.write_all(&block).map_err(|e| e.to_string())?;
                            t.damaged_bytes = t.damaged_bytes.saturating_add(*len);
                        }
                    }
                    block.clear();
                }
            } else if compare {
                file.read_exact(&mut local[..n])
                    .map_err(|e| e.to_string())?;
                if local[..n] != remote[..n] {
                    return Err(CONFLICT.into());
                }
                t.checksums.extend(digest.push(&remote[..n]));
            } else {
                verification::write_gap(t, shared, &mut file, &remote[..n])?;
                t.checksums.extend(digest.push(&remote[..n]));
            }
            checked += n as u64;
            left -= n as u64;
        }
    }
    file.sync_data().map_err(|e| e.to_string())?;
    // The stream coalesces adjacent gaps before writing. A newly hashed
    // block may cross an old worker boundary, so discard those boundaries.
    t.segments = vec![Segment {
        start: 0,
        end: t.total - 1,
        done: t.total,
    }];
    integrity::validate(&t.segments, &t.checksums)?;
    t.completed = t.total;
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    use tiny_http::{Header, Response, Server};

    fn fixture() -> (PathBuf, Task) {
        let dir = std::env::temp_dir().join(format!(
            "lightly-resume-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir(&dir).unwrap();
        let mut task = crate::diagnostic_tests::expired_share(&dir);
        task.quark_file = None;
        task.source = "https://example.org/model".into();
        task.status = "active".into();
        task.error.clear();
        let mut part = vec![0; 58];
        part[..12].fill(7);
        part[50..].fill(7);
        fs::write(&task.part_path, part).unwrap();
        (dir, task)
    }

    fn simulate(tag: Option<&'static str>, corrupt: bool, status: u16, force: bool) {
        let (dir, mut t) = fixture();
        let server = Server::http("127.0.0.1:0").unwrap();
        t.source = format!("http://{}/model", server.server_addr());
        t.single_response = force;
        let live = Arc::new(Mutex::new(t.clone()));
        let worker = thread::spawn(move || {
            let mut requests = vec![];
            while let Some(req) = server.recv_timeout(Duration::from_secs(2)).unwrap() {
                let header = |key: &'static str| {
                    req.headers()
                        .iter()
                        .find(|h| h.field.equiv(key))
                        .map(|h| h.value.as_str().to_string())
                };
                let range = header("Range").unwrap();
                let (a, b) = range.trim_start_matches("bytes=").split_once('-').unwrap();
                let (a, b) = (a.parse::<usize>().unwrap(), b.parse::<usize>().unwrap());
                requests.push((a, b, header("If-Range")));
                let mut data = vec![7u8; b - a + 1];
                if corrupt && (a..=b).contains(&57) {
                    data[57 - a] = 9;
                }
                let mut reply = Response::from_data(data)
                    .with_status_code(status)
                    .with_header(
                        Header::from_bytes("Content-Range", format!("bytes {a}-{b}/100")).unwrap(),
                    );
                if let Some(value) = tag {
                    reply = reply.with_header(Header::from_bytes("ETag", value).unwrap());
                }
                req.respond(reply).unwrap();
                if status != 206 || b == 99 || b == 57 || tag == Some("\"v1\"") && !force {
                    break;
                }
            }
            requests
        });
        let http = Client::builder().no_proxy().build().unwrap();
        let result = probe(&live, &mut t, &http, None);
        let requests = worker.join().unwrap();
        let part = fs::read(&t.part_path).unwrap();
        if status == 403 {
            assert!(terminal(&result.unwrap_err()));
            assert_eq!(requests.len(), 1);
        } else if corrupt {
            assert!(result.unwrap_err().contains("内容与下载源不一致"));
            assert_eq!(t.completed, 20);
            assert_eq!(t.validator.as_deref(), Some("\"v1\""));
            assert_eq!(&part[50..58], &[7; 8]);
        } else {
            result.unwrap();
            if tag.is_none() || force {
                assert_eq!(requests[1], (0, 99, None));
                assert_eq!(part, vec![7; 100]);
                assert_eq!(t.completed, 100);
                integrity::validate(&t.segments, &t.checksums).unwrap();
            } else if tag == Some("\"v1\"") {
                assert_eq!(requests.len(), 1);
            } else {
                assert_eq!(
                    requests[1..],
                    [
                        (0, 11, Some("\"v2\"".into())),
                        (50, 57, Some("\"v2\"".into()))
                    ]
                );
                assert_eq!(t.completed, 20);
                assert_eq!(t.validator.as_deref(), tag);
            }
        }
        fs::remove_file(&t.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn paused_generation_cannot_write_or_publish() {
        let (dir, mut t) = fixture();
        let original = fs::read(&t.part_path).unwrap();
        let live = Arc::new(Mutex::new(t.clone()));
        live.lock().unwrap().generation += 1;
        let http = Client::builder().no_proxy().build().unwrap();
        assert_eq!(
            verify(&mut t, &live, &http, None, None).unwrap_err(),
            "校验已取消"
        );
        assert_eq!(fs::read(&t.part_path).unwrap(), original);
        assert_eq!(t.completed, 20);
        fs::remove_file(&t.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn only_authentication_fields_can_change_on_refresh() {
        let original =
            "https://example.org/file.gguf?Revision=main&FilePath=A&Expires=1&Signature=x";
        let renew = |url| renewed_validator(original, url, Some("\"v1\""));
        assert_eq!(renew("https://example.org/file.gguf?X-Oss-Date=2&Revision=main&FilePath=A&x-oss-signature=y").as_deref(), Some("\"v1\""));
        for other in [
            "https://other.org/file.gguf?Revision=main&FilePath=A",
            "https://example.org:8443/file.gguf?Revision=main&FilePath=A",
            "https://example.org/file.gguf?Revision=main&FilePath=B",
            "https://example.org/file.gguf?Revision=main&FilePath=A&FilePath=B",
            "https://example.org/file.gguf?Revision=main&FilePath=A&versionId=2",
        ] {
            assert!(renew(other).is_none(), "{other}");
        }
        assert!(renewed_validator(
            "https://example.org/get?token=a",
            "https://example.org/get?token=b",
            Some("\"v1\"")
        )
        .is_none());
    }

    #[test]
    fn weak_dates_and_ambiguous_tags_do_not_pin_a_refresh() {
        for tag in [
            "W/\"v1\"",
            "Mon, 21 Dec 2026 15:30:00 GMT",
            "\"a\", \"b\"",
            "\"\"",
            "\"a b\"",
        ] {
            assert!(!strong(tag));
        }
        let mut headers = HeaderMap::new();
        headers.insert(LAST_MODIFIED, HeaderValue::from_static("\"v1\""));
        assert!(validator(&headers).is_none());
        headers.append(ETAG, HeaderValue::from_static("\"v1\""));
        headers.append(ETAG, HeaderValue::from_static("\"v2\""));
        assert!(validator(&headers).is_none());
    }

    #[test]
    fn matching_tag_defers_disk_scan_but_final_verification_catches_damage() {
        let (dir, mut t) = fixture();
        t.checksums.extend(integrity::Writer::new(0).push(&[7; 12]));
        t.checksums.extend(integrity::Writer::new(50).push(&[7; 8]));
        let mut bytes = fs::read(&t.part_path).unwrap();
        bytes[56] ^= 1;
        fs::write(&t.part_path, bytes).unwrap();
        let live = Arc::new(Mutex::new(t.clone()));
        prepare_local(&mut t, &live, Some("\"v1\"")).unwrap();
        assert_eq!(t.completed, 20);
        assert!(live.lock().unwrap().integrity_status.is_empty());
        integrity::check(&mut t, &live, true).unwrap();
        assert_eq!(t.completed, 12);
        fs::remove_file(&t.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn unchanged_validator_skips_recheck() {
        simulate(Some("\"v1\""), false, 206, false);
    }
    #[test]
    fn changed_validator_checks_all_prefixes() {
        simulate(Some("\"v2\""), false, 206, false);
    }
    #[test]
    fn missing_validator_fills_only_gaps() {
        simulate(None, false, 206, false);
    }
    #[test]
    fn unstable_segments_use_single_response() {
        simulate(Some("\"v1\""), false, 206, true);
    }
    #[test]
    fn expired_url_stops_immediately() {
        simulate(None, false, 403, false);
    }
    #[test]
    fn mismatch_in_second_prefix_keeps_checkpoint() {
        simulate(None, true, 206, false);
        simulate(Some("\"v2\""), true, 206, false);
    }

    #[test]
    fn local_result_only_follows_a_successful_skip_of_this_comparison() {
        let (dir, mut t) = fixture();
        let mut queue = DownloadQueue {
            limit: 1,
            verification: verification::Mode::Strict,
            last_order: 1,
            http_worker_limit: 2,
        };
        t.verification = verification::State::begin(queue.verification, false);
        let live = Arc::new(Mutex::new(t.clone()));
        prepare_local(&mut t, &live, Some("\"v2\"")).unwrap();
        verification::report(&mut t, "remote", 1, 20, Instant::now());
        let generation = t.generation;
        assert!(verification::unchanged(&t));
        assert!(skip_current(&mut t, generation, &dir.join("missing"), &mut queue).is_err());
        assert_eq!(t.generation, generation);
        assert!(can_skip(&t) && verification::unchanged(&t));

        let mut changed = t.clone();
        replace(
            &mut changed,
            "https://example.org/other",
            true,
            &dir,
            &mut queue,
        )
        .unwrap();
        assert!(!verification::unchanged(&changed));

        skip_current(&mut t, generation, &dir, &mut queue).unwrap();
        assert!(requested(&t) && verification::unchanged(&t));
        let checkpoint = dir.join("http-test.json");
        let saved: Task = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
        assert!(!requested(&saved) && !verification::unchanged(&saved));
        requeue_http(&mut t, &mut queue);
        assert!(!requested(&t) && !verification::unchanged(&t));
        fs::remove_file(checkpoint).unwrap();
        fs::remove_file(&t.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn queued_source_keeps_its_place_and_skip_does_not_survive_restart() {
        let (dir, mut task) = fixture();
        let mut queue = DownloadQueue {
            limit: 1,
            verification: Default::default(),
            last_order: 9,
            http_worker_limit: 2,
        };
        task.status = "waiting".into();
        task.queue_order = 4;
        let original_generation = task.generation;
        replace(&mut task, "https://example.org/new", true, &dir, &mut queue).unwrap();
        assert_eq!(task.status, "waiting");
        assert_eq!((task.queue_order, queue.last_order), (4, 9));
        assert_eq!(task.generation, original_generation + 1);
        assert!(requested(&task));
        let checkpoint = dir.join("http-test.json");
        let saved: Task = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
        assert!(!requested(&saved));
        assert!(!saved.remote_check.skipped());
        assert!(saved.validator.is_none());
        fs::remove_file(checkpoint).unwrap();
        fs::remove_file(&task.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn new_source_never_interrupts_active_work_on_failure_or_skips_final_check() {
        let (dir, mut task) = fixture();
        let mut queue = DownloadQueue {
            limit: 1,
            verification: Default::default(),
            last_order: 9,
            http_worker_limit: 2,
        };
        let generation = task.generation;
        let old = task.source.clone();
        assert!(replace(
            &mut task,
            "https://example.org/other",
            true,
            &dir.join("missing"),
            &mut queue
        )
        .is_err());
        assert_eq!(task.generation, generation);
        assert_eq!(task.source, old);
        assert_eq!(task.status, "active");
        assert!(!requested(&task));
        for phase in ["local", "background", "final", ""] {
            task.verification.phase = phase;
            task.verification.total = 20;
            assert!(skip_current(&mut task, generation, &dir, &mut queue).is_err());
        }
        task.source_conflict = true;
        task.verification.phase = "remote";
        assert!(!can_skip(&task));
        assert!(replace(&mut task, &old, true, &dir, &mut queue).is_err());
        fs::remove_file(&task.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn replacement_requires_revalidation_and_durable_save() {
        let (dir, mut task) = fixture();
        let mut queue = DownloadQueue {
            limit: 1,
            verification: Default::default(),
            last_order: 1,
            http_worker_limit: 4,
        };
        let url = "https://example.org/new";
        task.status = "complete".into();
        assert!(replace(&mut task, url, false, &dir, &mut queue).is_err());
        task.status = "paused".into();
        assert!(replace(&mut task, "http://example.org/new", false, &dir, &mut queue).is_err());
        assert!(replace(&mut task, url, false, &dir.join("missing"), &mut queue).is_err());
        assert_eq!(queue.last_order, 1);
        assert_eq!(task.source, "https://example.org/model");
        replace(&mut task, url, false, &dir, &mut queue).unwrap();
        let checkpoint = dir.join("http-test.json");
        let saved: Task = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
        assert_eq!(saved.source, url);
        assert_eq!(saved.completed, 20);
        assert!(saved.validator.is_none());
        assert_eq!(saved.status, "waiting");
        fs::remove_file(checkpoint).unwrap();
        fs::remove_file(&task.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }
}
