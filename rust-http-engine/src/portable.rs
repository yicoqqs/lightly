use super::*;
pub(super) mod source;

const MAGIC: &[u8; 16] = b"LIGHTLY-PART-001";
const MAX: usize = 4 * 1024 * 1024;
const BAD: &str = "续传信息不完整或已损坏，请在原设备暂停任务后重新复制";

pub(super) fn eligible(t: &Task) -> bool {
    resume::direct(t)
        && matches!(t.status.as_str(), "paused" | "error")
        && t.range_supported
        && t.completed > 0
        && t.completed < t.total
}

fn trailer(path: &Path) -> Result<Option<(u64, Value)>, String> {
    let mut f = match fs::File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.to_string()),
    };
    let size = f.metadata().map_err(|e| e.to_string())?.len();
    if size < 52 {
        return Ok(None);
    }
    f.seek(SeekFrom::End(-52)).map_err(|e| e.to_string())?;
    let mut tail = [0u8; 52];
    f.read_exact(&mut tail).map_err(|_| BAD)?;
    if &tail[36..] != MAGIC {
        return Ok(None);
    }
    let n = u32::from_le_bytes(tail[32..36].try_into().unwrap()) as usize;
    if n > MAX || n as u64 > size - 52 {
        return Err(BAD.into());
    }
    let len = size - 52 - n as u64;
    f.seek(SeekFrom::Start(len)).map_err(|_| BAD)?;
    let mut bytes = vec![0; n];
    f.read_exact(&mut bytes).map_err(|_| BAD)?;
    if Sha256::digest(&bytes)[..] != tail[..32] {
        return Err(BAD.into());
    }
    let m: Value = serde_json::from_slice(&bytes).map_err(|_| BAD)?;
    if m["length"] != len || m["version"] != 1 {
        return Err(BAD.into());
    }
    Ok(Some((len, m)))
}

pub(super) fn data_len(t: &Task) -> Result<Option<u64>, String> {
    let Some((len, m)) = trailer(Path::new(&t.part_path))? else {
        return Ok(None);
    };
    if m["total"] != t.total
        || m["completed"] != t.completed
        || t.segments
            .iter()
            .any(|s| s.done > 0 && s.start.saturating_add(s.done) > len)
    {
        return Err(BAD.into());
    }
    Ok(Some(len))
}

pub(super) fn detach(t: &Task) -> Result<(), String> {
    if let Some(len) = data_len(t)? {
        OpenOptions::new()
            .write(true)
            .open(&t.part_path)
            .and_then(|f| f.set_len(len))
            .map_err(|e| e.to_string())?;
    }
    Ok(())
}

// Only an explicit export can carry a signed link. The choice does not
// persist into later pauses or a task that has switched sources.
pub(super) fn prepare(t: &Task, options: Option<&Value>) -> Result<(), String> {
    let include = match options {
        None => false,
        Some(v) if v["generation"].as_u64() == Some(t.generation) => {
            v["includeSource"].as_bool().ok_or("无效的续传选项")?
        }
        Some(_) => return Err("下载任务已改变，请重新选择续传文件".into()),
    };
    write_trailer(t, include)
}

pub(super) fn attach(t: &Task) -> Result<(), String> {
    write_trailer(t, false)
}

fn write_trailer(t: &Task, include: bool) -> Result<(), String> {
    let source = source::export(&t.source, include);
    if include && source.is_none() {
        return Err("链接包含账号凭据，不能写入续传文件".into());
    }
    let mut m = snapshot(t, source)?;
    let path = Path::new(&t.part_path);
    let mut f = OpenOptions::new()
        .read(true)
        .write(true)
        .open(path)
        .map_err(|e| e.to_string())?;
    let previous = trailer(path)?;
    let len = previous
        .as_ref()
        .map(|v| v.0)
        .unwrap_or(f.metadata().map_err(|e| e.to_string())?.len());
    m["length"] = json!(len);
    if previous.as_ref().is_some_and(|v| v.1 == m) {
        return Ok(());
    }
    let mut bytes = serde_json::to_vec(&m).map_err(|e| e.to_string())?;
    // A heavily fragmented download can outgrow the v1 footer. Keep the
    // ranges portable and force remote comparison instead of trusting
    // uncovered bytes or breaking older readers.
    if bytes.len() > MAX && m.get("checksums").is_some() {
        m.as_object_mut().unwrap().remove("checksums");
        m["validator"] = Value::Null;
        bytes = serde_json::to_vec(&m).map_err(|e| e.to_string())?;
    }
    if bytes.len() > MAX {
        return Err("续传记录超出大小限制".into());
    }
    let n = bytes.len() as u32;
    let digest = Sha256::digest(&bytes);
    bytes.extend_from_slice(&digest);
    bytes.extend_from_slice(&n.to_le_bytes());
    bytes.extend_from_slice(MAGIC);
    f.seek(SeekFrom::Start(len)).map_err(|e| e.to_string())?;
    if let Err(e) = f
        .write_all(&bytes)
        .and_then(|_| f.set_len(len + bytes.len() as u64))
        .and_then(|_| f.sync_data())
    {
        let _ = f.set_len(len);
        return Err(e.to_string());
    }
    Ok(())
}

pub(super) fn inspect(path: &Path) -> Result<Value, String> {
    if !path.is_absolute()
        || !path
            .extension()
            .is_some_and(|v| v.eq_ignore_ascii_case("clear-part"))
        || !fs::symlink_metadata(path).is_ok_and(|m| m.is_file())
    {
        return Err("请选择本地 .clear-part 临时文件".into());
    }
    let (_, m) = trailer(path)?
        .ok_or("文件没有续传信息。请先在原设备用新版暂停任务，或选择「定位续传文件」后再复制")?;
    let name = m["name"].as_str().ok_or(BAD)?;
    let total = m["total"].as_u64().ok_or(BAD)?;
    let completed = m["completed"].as_u64().ok_or(BAD)?;
    let length = m["length"].as_u64().ok_or(BAD)?;
    if name.is_empty()
        || name.len() > 200
        || sanitize_filename(name) != name
        || total > i64::MAX as u64
        || completed == 0
        || completed >= total
        || completed > length
        || length > total
        || (!m["source"].is_null() && !m["source"].is_string())
        || (!m["sha256"].is_null() && !m["sha256"].as_str().is_some_and(valid_hash))
    {
        return Err(BAD.into());
    }
    Ok(m)
}

pub(super) fn adopt(t: &mut Task, path: &Path, m: &Value, state: &Path) -> Result<(), String> {
    if source::http_source(&t.source).is_none() {
        return Err("请提供有效且不含账号密码的 HTTP 或 HTTPS 下载直链".into());
    }
    if path.parent() != Some(Path::new(&t.dir))
        || inspect(path)? != *m
        || m["name"] != t.filename
        || Path::new(&t.part_path).exists()
        || Path::new(&t.output_path) == path
    {
        return Err("文件已改变或存在同名任务，请重新选择".into());
    }
    restore(t, m, path)?;
    let target = Path::new(&t.part_path);
    fs::rename(path, target).map_err(|e| e.to_string())?;
    if let Err(error) = save(t, state) {
        fs::rename(target, path)
            .map_err(|_| format!("无法保存进度，文件保留在 {}", t.part_path))?;
        return Err(error);
    }
    Ok(())
}

fn snapshot(t: &Task, source: Option<&str>) -> Result<Value, String> {
    if !resume::direct(t)
        || !matches!(t.status.as_str(), "paused" | "error")
        || !t.range_supported
        || t.completed == 0
        || t.completed >= t.total
    {
        return Err("仅支持已暂停或失败、有分段进度的普通 HTTP 下载".into());
    }
    validate_partial(t)?;
    let mut parts = t.segments.clone();
    parts.sort_by_key(|s| s.start);
    let mut ranges: Vec<[u64; 2]> = Vec::new();
    for s in parts.into_iter().filter(|s| s.done > 0) {
        if let Some(last) = ranges.last_mut() {
            if last[0] + last[1] == s.start {
                last[1] += s.done;
                continue;
            }
        }
        ranges.push([s.start, s.done]);
    }
    if ranges.len() > 100_000 {
        return Err("分段数量超出续传包限制".into());
    }
    let mut m = json!({
        "version":1, "name":t.filename, "source":source, "total":t.total,
        "completed":t.completed, "ranges":ranges, "sha256":t.expected_sha256,
        "validator": if source.is_none() || t.single_response || t.source_conflict || t.remote_check.skipped() {None} else {t.validator.as_ref()}
    });
    if !t.checksums.is_empty() {
        integrity::validate(&t.segments, &t.checksums)?;
        m["checksums"] = serde_json::to_value(&t.checksums).map_err(|e| e.to_string())?;
    } else {
        m["validator"] = Value::Null;
    }
    Ok(m)
}

// The destination and identifier come only from the receiving app. Never
// deserialize a remote Task, local paths, provider state or credentials.
fn restore(t: &mut Task, m: &Value, path: &Path) -> Result<(), String> {
    let bad = "续传包的分段记录无效";
    if !t.gid.starts_with("http-r-") || !resume::direct(t) || m["version"] != 1 {
        return Err(bad.into());
    }
    t.total = m["total"].as_u64().ok_or(bad)?;
    t.completed = m["completed"].as_u64().ok_or(bad)?;
    let ranges = m["ranges"].as_array().ok_or(bad)?;
    if t.completed == 0
        || t.completed >= t.total
        || t.total > i64::MAX as u64
        || ranges.len() > 100_000
    {
        return Err(bad.into());
    }
    let mut end = 0;
    for r in ranges {
        let start = r[0].as_u64().ok_or(bad)?;
        let len = r[1].as_u64().ok_or(bad)?;
        if start < end || start >= t.total || len == 0 || len > t.total - start {
            return Err(bad.into());
        }
        if start > end {
            t.segments.push(Segment {
                start: end,
                end: start - 1,
                done: 0,
            });
        }
        end = start + len;
        t.segments.push(Segment {
            start,
            end: end - 1,
            done: len,
        });
    }
    if end < t.total {
        t.segments.push(Segment {
            start: end,
            end: t.total - 1,
            done: 0,
        });
    }
    t.range_supported = true;
    let len = m["length"].as_u64().ok_or(bad)?;
    if end > t.total
        || len > t.total
        || len != trailer(path)?.ok_or(BAD)?.0
        || t.segments
            .iter()
            .any(|s| s.done > 0 && s.start + s.done > len)
        || t.segments.iter().map(|s| s.done).sum::<u64>() != t.completed
    {
        return Err(bad.into());
    }
    // A link recovered locally is not proof of the original resource.
    t.validator = None;
    t.checksums = match m.get("checksums") {
        Some(v) => {
            let hashes = serde_json::from_value(v.clone()).map_err(|_| BAD)?;
            integrity::validate(&t.segments, &hashes)?;
            hashes
        }
        None => integrity::Checksums::new(),
    };
    if !t.checksums.is_empty() {
        t.validator = m["source"]
            .as_str()
            .and_then(|old| resume::renewed_validator(old, &t.source, m["validator"].as_str()));
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;

    fn partial() -> (PathBuf, Task) {
        let dir = std::env::temp_dir().join(format!(
            "lightly-part-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir(&dir).unwrap();
        let mut t = crate::diagnostic_tests::expired_share(&dir);
        t.quark_file = None;
        t.source = "https://modelscope.cn/models/example/resolve/main/a.gguf".into();
        t.status = "paused".into();
        fs::write(&t.part_path, vec![9; 58]).unwrap();
        t.checksums.extend(integrity::Writer::new(0).push(&[9; 12]));
        t.checksums.extend(integrity::Writer::new(50).push(&[9; 8]));
        (dir, t)
    }

    #[test]
    fn portable_round_trip_keeps_disjoint_ranges_and_source() {
        let (dir, t) = partial();
        let path = Path::new(&t.part_path);
        attach(&t).unwrap();
        let saved = fs::read(path).unwrap();
        attach(&t).unwrap();
        assert_eq!(saved, fs::read(path).unwrap());
        let copy = dir.join("copy.clear-part");
        fs::copy(path, &copy).unwrap();
        let m = inspect(&copy).unwrap();
        assert_eq!(m["ranges"], json!([[0, 12], [50, 8]]));
        let mut other = t.clone();
        other.gid = "http-r-other".into();
        other.part_path = dir
            .join("http-r-other.clear-part")
            .to_string_lossy()
            .into_owned();
        other.segments.clear();
        other.validator = None;
        adopt(&mut other, &copy, &m, &dir).unwrap();
        assert_eq!(other.validator, t.validator);
        assert_eq!(other.checksums, t.checksums);
        assert_eq!(other.completed, 20);
        detach(&other).unwrap();
        assert_eq!(fs::read(&other.part_path).unwrap(), vec![9; 58]);
        assert_eq!(fs::read(path).unwrap(), saved);
        fs::remove_file(dir.join("http-r-other.json")).unwrap();
        fs::remove_file(other.part_path).unwrap();
        fs::remove_file(path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn signed_url_omitted_and_broken_metadata_rejected() {
        let (dir, mut t) = partial();
        t.source.push_str("?signature=private");
        let path = Path::new(&t.part_path);
        assert!(inspect(path).is_err());
        attach(&t).unwrap();
        let m = inspect(path).unwrap();
        assert!(m["source"].is_null() && m["validator"].is_null());
        let mut bytes = fs::read(path).unwrap();
        assert!(!String::from_utf8_lossy(&bytes).contains("private"));
        bytes[60] ^= 1;
        fs::write(path, &bytes).unwrap();
        assert!(inspect(path).is_err());
        assert!(detach(&t).is_err());
        assert_eq!(fs::read(path).unwrap(), bytes);
        fs::remove_file(path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn legacy_or_changed_source_requires_remote_comparison() {
        let (dir, t) = partial();
        attach(&t).unwrap();
        let path = Path::new(&t.part_path);
        let mut m = inspect(path).unwrap();
        let mut other = t.clone();
        other.gid = "http-r-test".into();
        other.segments.clear();
        other.source.push_str("?revision=new");
        restore(&mut other, &m, path).unwrap();
        assert!(other.validator.is_none());
        assert_eq!(other.checksums, t.checksums);
        other.source = t.source.clone();
        other.segments.clear();
        m["checksums"].as_object_mut().unwrap().remove("0");
        assert!(restore(&mut other, &m, path).is_err());
        other.segments.clear();
        m.as_object_mut().unwrap().remove("checksums");
        restore(&mut other, &m, path).unwrap();
        assert!(other.validator.is_none());
        assert!(other.checksums.is_empty());
        fs::remove_file(path).unwrap();
        fs::remove_dir(dir).unwrap();
    }
}
