//! A new Quark share or signed CDN link is a candidate until the worker verifies the original
//! ranges. The public task, its output path and its old access stay intact.
use super::*;

pub(super) const DIRECT_FAILED: &str = "未更换夸克下载直链，原链接和进度已保留。";

// Older checkpoints also use this prefix. Retry the saved share only after
// explicit user action, and don't displace an earlier working direct link.
pub(super) fn can_retry_original(task: &Task) -> bool {
    if task.quark_direct.is_some() {
        task.error == resume::PRECONDITION
    } else {
        task.error.starts_with(DIRECT_FAILED)
    }
}

pub(super) fn can_skip(task: &Task) -> bool {
    task.quark_file.as_ref().is_some_and(|file| !file.personal)
        && quark::share_id(&task.source).is_some()
        && task.cloud_file.is_none() && !task.douyin_video && !task.bilibili_video
        && (task.pending_quark.is_some() || task.quark_direct.is_some() || task.quark_recheck)
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(untagged)]
pub(super) enum Candidate {
    // Retain the previous on-disk shape for queued share replacements.
    Share { source: String, file: quark::File },
    Direct { direct: quark::DirectLink },
}

impl Candidate {
    fn validate(&self, task: &Task) -> Result<(), String> {
        let original = task.quark_file.as_ref().ok_or("原任务不是夸克分享")?;
        if original.personal
            || quark::share_id(&task.source).is_none()
            || task.cloud_file.is_some()
            || task.douyin_video
            || task.bilibili_video
            || !matches!(task.status.as_str(), "active" | "waiting" | "paused" | "error")
            || (task.total > 0 && task.completed >= task.total)
        {
            return Err("只能更新未完成的夸克分享任务".into());
        }
        let Self::Share { source, file } = self else {
            return validate_partial(task);
        };
        let id = quark::share_id(source).ok_or("无效的夸克分享链接")?;
        if source != &format!("https://pan.quark.cn/s/{id}")
            || file.personal
            || file.id.trim().is_empty()
            || file.name.trim().is_empty()
            || file.parent_id.trim().is_empty()
            || file.token.trim().is_empty()
            || file.session.trim().is_empty()
            || file.size == 0
        {
            return Err("新夸克分享或文件信息无效，请重新选择".into());
        }
        if (original.size > 0 && original.size != file.size)
            || (task.total > 0 && task.total != file.size)
        {
            return Err("所选文件大小与原任务不一致，已保留原下载进度".into());
        }
        validate_partial(task)
    }

    fn install(self, task: &mut Task) {
        match self {
            Self::Share { source, file } => {
                task.source = source;
                task.quark_file = Some(file);
                task.quark_direct = None;
            }
            Self::Direct { direct } => task.quark_direct = Some(direct),
        }
    }
}

pub(super) fn resolve(
    task: &Task,
    http: &Client,
    state_dir: &Path,
) -> Result<Option<Arc<quark::Download>>, String> {
    let (source, file) = match &task.pending_quark {
        Some(Candidate::Direct { direct }) => return direct.download().map(Arc::new).map(Some),
        Some(Candidate::Share { source, file }) => (source, file),
        None => {
            let Some(file) = task.quark_file.as_ref() else { return Ok(None); };
            if let Some(direct) = &task.quark_direct {
                return direct.download().map(Arc::new).map(Some);
            }
            (&task.source, file)
        }
    };
    let id = if file.personal { None } else {
        Some(quark::share_id(source).ok_or("无效的夸克分享链接")?)
    };
    resolve_quark_download(http, id.as_deref(), file, state_dir).map(Arc::new).map(Some)
}

pub(super) fn queue(
    params: &[Value],
    tasks: &mut HashMap<String, Shared>,
    state_dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<Value, String> {
    let [Value::String(gid), Value::String(previous), generation, Value::String(source), file] =
        params
    else {
        return Err("缺少原任务或新夸克分享文件信息".into());
    };
    let candidate = Candidate::Share {
        source: source.clone(),
        file: serde_json::from_value(file.clone()).map_err(|_| "无效的夸克分享文件信息")?,
    };
    submit(gid, previous, generation, candidate, tasks, state_dir, queue)
}

pub(super) fn queue_direct(
    params: &[Value],
    tasks: &HashMap<String, Shared>,
    state_dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<Value, String> {
    let [Value::String(gid), Value::String(previous), generation, Value::String(url)] = params
    else {
        return Err("缺少原任务或夸克下载直链".into());
    };
    let candidate = Candidate::Direct { direct: quark::DirectLink::new(url)? };
    submit(gid, previous, generation, candidate, tasks, state_dir, queue)
}

fn submit(
    gid: &str,
    previous: &str,
    generation: &Value,
    candidate: Candidate,
    tasks: &HashMap<String, Shared>,
    state_dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<Value, String> {
    let shared = tasks.get(gid).ok_or("原下载任务不存在")?;
    let io = shared.lock().map_err(|e| e.to_string())?.io_lock.clone();
    let _guard = io.write().map_err(|e| e.to_string())?;
    let mut task = shared.lock().map_err(|e| e.to_string())?;
    if !gid.starts_with("http-")
        || !gid.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        || task.gid != gid
        || task.source != previous
        || generation.as_u64() != Some(task.generation)
    {
        return Err("原下载任务已变化，请重新选择".into());
    }
    candidate.validate(&task)?;
    let mut next = task.clone();
    next.pending_quark = Some(candidate);
    resume::restart(&mut task, next, false, state_dir, queue)?;
    if task.status == "active" {
        queue.launch_http(shared.clone(), task.generation, state_dir);
    }
    Ok(json!(gid))
}

// Runs only on the worker's private copy. Even a matching ETag cannot identify
// two different share objects. Pin reads to the new version while comparing
// every saved byte, or compare and fill gaps from a single response.
pub(super) fn probe(
    shared: &Shared,
    task: &mut Task,
    http: &Client,
    download: &quark::Download,
    candidate: Candidate,
) -> Result<(), String> {
    candidate.validate(task)?;
    if task.completed == 0 {
        task.segments.clear();
        task.checksums.clear();
        candidate.install(task);
        super::probe(shared, task, http, Some(download))?;
        if task.total == 0 || (task.quark_direct.is_some() && !task.range_supported) {
            return Err("无法确认新链接的文件大小或分段支持，已保留原任务".into());
        }
        return Ok(());
    }
    let response = download.request(http)
        .header(RANGE, "bytes=0-0")
        .header(reqwest::header::ACCEPT_ENCODING, "identity")
        .send()
        .map_err(request_error)?;
    resume::check_probe(&response, task.total)?;
    let tag = resume::validator(response.headers()).map(str::to_owned);
    drop(response);
    // A user-provided CDN URL cannot prove share/file identity, even with
    // the same ETag and length. Compare all committed extents on a new URL.
    let same_object = matches!(&candidate, Candidate::Share { source, file }
        if task.quark_direct.is_none() && source == &task.source
            && task.quark_file.as_ref().is_some_and(|old| old.id == file.id));
    if !same_object || task.quark_recheck || !tag.as_deref().is_some_and(resume::strong)
        || tag != task.validator || resume::requested(task)
    {
        compare_or_skip(shared, task, http, download, tag)?;
    }
    candidate.install(task);
    Ok(())
}

// Called only after a fresh, exact bytes=0-0 response for the original length.
// Old ranges are not authenticated by a different share's ETag. A one-time
// skip can pin new requests, but cannot promote that tag into a saved validator.
pub(super) fn compare_or_skip(
    shared: &Shared,
    task: &mut Task,
    http: &Client,
    download: &quark::Download,
    tag: Option<String>,
) -> Result<(), String> {
    task.checksums.clear();
    if resume::requested(task) {
        validate_partial(task)?;
        if task.source_conflict || task.completed == 0 || task.completed >= task.total {
            return Err("任务已变化，无法跳过本次校验".into());
        }
        if let Some(previous) = &task.verification.comparison_tag {
            if tag.as_ref() != Some(previous) {
                return Err("校验期间夸克文件版本已变化，请重新校验".into());
            }
        }
        task.validator = None;
        task.remote_check = resume::RemoteCheck::Skipped(tag.filter(|v| resume::strong(v)));
        task.quark_recheck = true;
        return Ok(());
    }
    {
        let mut live = shared.lock().map_err(|e| e.to_string())?;
        if live.generation != task.generation || live.status != "active" {
            return Err("校验已取消".into());
        }
        live.verification.comparison_tag = tag.clone().filter(|v| resume::strong(v));
    }
    // Compare to the actual local bytes. The single-stream verifier can
    // produce transient checksums; Quark does not maintain them after resume.
    let result = resume::verify(task, shared, http, tag.as_deref(), Some(download));
    {
        let mut live = shared.lock().map_err(|e| e.to_string())?;
        if live.generation == task.generation {
            live.verification.finish_phase();
        }
    }
    result?;
    task.checksums.clear();
    task.validator = tag;
    task.quark_recheck = false;
    task.source_conflict = false;
    Ok(())
}
