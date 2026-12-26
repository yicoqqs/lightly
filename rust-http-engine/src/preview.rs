use super::*;
use std::io::{self, ErrorKind};
pub(super) mod matroska;

const REQUEST_TTL: Duration = Duration::from_secs(2);

#[derive(Clone)]
pub(super) struct RangeRequest {
    offset: u64,
    segment: usize,
    donor: Option<usize>,
    requested: Instant,
}

pub(super) fn token(secret: &str, gid: &str) -> String {
    format!("{:x}", Sha256::digest(format!("preview:{secret}:{gid}")))
}

fn stopped(task: &Task) -> bool {
    matches!(task.status.as_str(), "paused" | "error")
}

fn supported(task: &Task) -> bool {
    task.bilibili_audio.is_none()
        && !task.bilibili_video
        && ((matches!(task.status.as_str(), "active" | "complete") && task.total > 0)
            || (stopped(task) && task.completed > 0))
}

pub(super) fn prepare(task: &mut Task) -> Result<(), String> {
    if task.bilibili_audio.is_some() || task.bilibili_video {
        return Err("分轨视频需要下载完成后播放".into());
    }
    if stopped(task) {
        task.preview_cues = local_preview(task)?.cues;
    } else if supported(task) {
        prioritize_mp4_index(task);
    } else {
        return Err("请等待下载开始并取得文件大小".into());
    }
    Ok(())
}

fn downloaded_end(task: &Task, offset: u64) -> u64 {
    let end = task.segments
        .iter()
        .find_map(|segment| {
            let end = segment.start.saturating_add(segment.done);
            (segment.start <= offset && offset < end).then_some(end)
        })
        .unwrap_or(offset);
    task.verification.preview_end(offset, end)
}

fn request_range(task: &mut Task, offset: u64) {
    if !task.range_supported || task.status != "active" {
        return;
    }
    if task.preview_request.as_ref().is_some_and(|request| {
        request.requested.elapsed() <= REQUEST_TTL
            && downloaded_end(task, request.offset) == request.offset
    }) {
        return;
    }
    let Some(segment) = task.segments.iter().position(|segment| {
        segment.start.saturating_add(segment.done) <= offset && offset <= segment.end
    }) else {
        return;
    };
    // Release a running connection for a pending playback range, keeping the
    // connection downloading the start of the file when possible.
    let donor = task
        .diagnostics
        .iter()
        .filter(|(index, _)| **index != segment)
        .max_by_key(|(index, diagnostic)| (**index != 0, diagnostic.last_data))
        .map(|(index, _)| *index);
    task.preview_request = Some(RangeRequest {
        offset,
        segment,
        donor,
        requested: Instant::now(),
    });
}

pub(super) fn should_yield(task: &Task, index: usize) -> bool {
    const MIN_SKIP: u64 = 256 * 1024;
    let Some(request) = &task.preview_request else {
        return false;
    };
    if !task.range_supported || request.requested.elapsed() > REQUEST_TTL {
        return false;
    }
    let Some(segment) = task.segments.get(request.segment) else {
        return false;
    };
    let next = segment.start.saturating_add(segment.done);
    if request.offset < next || request.offset > segment.end {
        return false;
    }
    if index == request.segment {
        return request.offset - next >= MIN_SKIP;
    }
    request.donor == Some(index) && !task.diagnostics.contains_key(&request.segment)
}

pub(super) fn take_priority(task: &mut Task, pending: &mut VecDeque<usize>) -> Option<usize> {
    let request = task.preview_request.as_ref()?;
    let offset = request.offset;
    if !task.range_supported || request.requested.elapsed() > REQUEST_TTL {
        task.preview_request = None;
        return None;
    }
    let position = pending.iter().position(|&index| {
        let segment = &task.segments[index];
        segment.start.saturating_add(segment.done) <= offset && offset <= segment.end
    })?;
    let index = pending.remove(position)?;
    task.preview_request = None;
    let segment = &mut task.segments[index];
    if offset == segment.start {
        return Some(index);
    }
    let suffix = Segment {
        start: offset,
        end: segment.end,
        done: 0,
    };
    segment.end = offset - 1;
    if segment.done < offset - segment.start {
        pending.insert(position, index);
    }
    let suffix_index = task.segments.len();
    task.segments.push(suffix);
    Some(suffix_index)
}

enum Mp4Index {
    Missing(u64),
    Ready(u64),
}

fn mp4_index(task: &Task, available_end: impl Fn(u64) -> u64) -> Option<Mp4Index> {
    let mut file = fs::File::open(&task.part_path).ok()?;
    let limit = if task.total == 0 { task.completed } else { task.total };
    let mut offset = 0_u64;
    let mut seen_media = false;
    // Walk the known top-level boxes without scanning or reading the media.
    for _ in 0..32 {
        if offset >= limit {
            return (stopped(task) && task.total == 0).then_some(Mp4Index::Missing(limit));
        }
        let available = available_end(offset);
        if available - offset < 8 {
            return (seen_media || stopped(task)).then_some(Mp4Index::Missing(available));
        }
        file.seek(SeekFrom::Start(offset)).ok()?;
        let mut header = [0; 8];
        file.read_exact(&mut header).ok()?;
        let kind = &header[4..];
        if offset == 0 && kind != b"ftyp" {
            return None;
        }
        let mut size = u32::from_be_bytes(header[..4].try_into().ok()?) as u64;
        if size == 1 {
            if available - offset < 16 {
                return (seen_media || stopped(task)).then_some(Mp4Index::Missing(available));
            }
            let mut wide = [0; 8];
            file.read_exact(&mut wide).ok()?;
            size = u64::from_be_bytes(wide);
            if size < 16 {
                return None;
            }
        } else if size == 0 {
            size = limit - offset;
        }
        if size < 8 || size > limit - offset {
            return (stopped(task) && task.total == 0).then_some(Mp4Index::Missing(limit));
        }
        let end = offset + size;
        if kind == b"moov" {
            return Some(if available < end {
                Mp4Index::Missing(available)
            } else {
                Mp4Index::Ready(offset)
            });
        }
        seen_media |= kind == b"mdat";
        offset = end;
    }
    None
}

fn is_mp4(task: &Task) -> bool {
    let extension = Path::new(&task.filename).extension().and_then(|value| value.to_str());
    extension.is_some_and(|value| {
        ["mp4", "m4v", "mov"].iter().any(|kind| value.eq_ignore_ascii_case(kind))
    })
}

fn prioritize_mp4_index(task: &mut Task) {
    if task.range_supported && task.status == "active" && is_mp4(task) {
        if let Some(Mp4Index::Missing(offset)) = mp4_index(task, |i| downloaded_end(task, i)) {
            request_range(task, offset);
        }
    }
}

struct LocalPreview {
    prefix: u64,
    // Some MP4s have their index after the media. Keep its original byte
    // offsets seekable without ever streaming the gap before it.
    index_range: Option<(u64, u64)>,
    cues: Option<Arc<matroska::Index>>,
}

impl LocalPreview {
    fn end_at(&self, start: u64) -> u64 {
        if start < self.prefix {
            self.prefix
        } else if let Some((_, b)) = self.index_range.filter(|&(a, b)| a <= start && start < b) {
            b
        } else {
            start
        }
    }
}

fn local_preview(task: &Task) -> Result<LocalPreview, String> {
    let missing = "视频开头尚未下载，请先续传";
    if task.completed == 0 {
        return Err(missing.into());
    }
    // The part can be sparse or have a portable resume trailer. Only expose
    // actual written prefixes, joining adjacent segments once per request.
    let mut ranges: Vec<(u64, u64)> = Vec::new();
    for s in checked_partial_segments(task)? {
        let end = task.verification.preview_end(s.start, s.start + s.done);
        if end <= s.start {
            continue;
        }
        if let Some(last) = ranges.last_mut().filter(|r| r.1 == s.start) {
            last.1 = end;
        } else {
            ranges.push((s.start, end));
        }
    }
    let prefix = ranges.first().filter(|r| r.0 == 0).ok_or(missing)?.1;
    let mut local = LocalPreview { prefix, index_range: None, cues: None };
    if is_mp4(task) {
        let range_at = |i| ranges.iter().find(|&&(a, b)| a <= i && i < b).copied();
        match mp4_index(task, |i| range_at(i).map_or(i, |r| r.1)) {
            Some(Mp4Index::Missing(_)) => {
                return Err("视频索引尚未下载完整，请先续传再播放".into());
            }
            Some(Mp4Index::Ready(i)) if i >= prefix => local.index_range = range_at(i),
            _ => {}
        }
    } else if Path::new(&task.filename).extension().and_then(|v| v.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("mkv") || ext.eq_ignore_ascii_case("webm"))
    {
        matroska::prepare(task, &ranges, &mut local);
    }
    Ok(local)
}

struct MediaReader {
    task: Shared,
    offset: u64,
    end: u64,
    total: u64,
    generation: u64,
    prepare_index: bool,
    local_file: Option<fs::File>,
    local_cues: Option<Arc<matroska::Index>>,
}

impl Read for MediaReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() || self.offset >= self.end {
            return Ok(0);
        }
        let deadline = Instant::now() + Duration::from_secs(45);
        loop {
            {
                let mut task = self
                    .task
                    .lock()
                    .map_err(|_| io::Error::other("Preview state unavailable"))?;
                if !supported(&task)
                    || task.total != self.total
                    || task.generation != self.generation
                {
                    return Err(io::Error::new(ErrorKind::InvalidData, "Download changed"));
                }
                if let Some(file) = &mut self.local_file {
                    if !stopped(&task) {
                        return Err(io::Error::new(ErrorKind::InvalidData, "Download resumed"));
                    }
                    let count = (self.end - self.offset).min(buffer.len() as u64) as usize;
                    if let Some(index) = self.local_cues.as_ref().filter(|c| self.offset >= c.start()) {
                        // The index has already been built outside the task lock.
                        let start = (self.offset - index.start()) as usize;
                        let data = index.bytes(file).and_then(|b| b.get(start..start + count))
                            .ok_or_else(|| io::Error::other("Preview index unavailable"))?;
                        buffer[..count].copy_from_slice(data);
                    } else {
                        file.read_exact(&mut buffer[..count])?;
                        if let Some(index) = &self.local_cues {
                            index.apply_header(self.offset, &mut buffer[..count]);
                        }
                    }
                    self.offset += count as u64;
                    return Ok(count);
                }
                if self.prepare_index && downloaded_end(&task, 0) >= 16 {
                    self.prepare_index = false;
                    prioritize_mp4_index(&mut task);
                }
                let (path, available) = if task.status == "complete" {
                    (&task.output_path, self.end)
                } else {
                    let available = downloaded_end(&task, self.offset);
                    (&task.part_path, available.min(self.end))
                };
                if available > self.offset {
                    // Release the file before unlocking so completion can rename it on Windows.
                    let mut file = fs::File::open(path)?;
                    file.seek(SeekFrom::Start(self.offset))?;
                    let count = (available - self.offset).min(buffer.len() as u64) as usize;
                    file.read_exact(&mut buffer[..count])?;
                    self.offset += count as u64;
                    return Ok(count);
                }
                // A running download may fail while a reader is waiting.
                if stopped(&task) {
                    return Ok(0);
                }
                request_range(&mut task, self.offset);
            }
            if Instant::now() >= deadline {
                return Err(io::Error::new(ErrorKind::TimedOut, "Waiting for download"));
            }
            thread::sleep(Duration::from_millis(80));
        }
    }
}

fn parse_range(value: &str, total: u64) -> Option<(u64, u64)> {
    let (start, end) = value.strip_prefix("bytes=")?.split_once('-')?;
    if start.is_empty() {
        let suffix = end.parse::<u64>().ok()?.min(total);
        return (suffix > 0).then_some((total - suffix, total));
    }
    let start = start.parse::<u64>().ok()?;
    let end = if end.is_empty() {
        total
    } else {
        end.parse::<u64>().ok()?.saturating_add(1).min(total)
    };
    (start < end).then_some((start, end))
}

pub(super) fn serve(request: Request, task: Shared) {
    let (source_total, generation, local) = {
        let Ok(mut task) = task.lock() else {
            let _ = request.respond(Response::empty(503));
            return;
        };
        if !supported(&task) {
            let _ = request.respond(Response::empty(409));
            return;
        }
        let local = if stopped(&task) {
            let Ok(layout) = local_preview(&task) else {
                let _ = request.respond(Response::empty(409));
                return;
            };
            task.preview_cues = layout.cues.clone();
            let Ok(file) = fs::File::open(&task.part_path) else {
                let _ = request.respond(Response::empty(404));
                return;
            };
            Some((layout, file))
        } else {
            None
        };
        (task.total, task.generation, local)
    };
    if !matches!(request.method().as_str(), "GET" | "HEAD") {
        let _ = request.respond(Response::empty(405));
        return;
    }
    let range = request
        .headers()
        .iter()
        .find(|header| header.field.equiv("Range"));
    let total = match &local {
        Some((layout, _)) if layout.index_range.is_none() && layout.cues.is_none() => layout.prefix,
        _ => source_total,
    };
    let (start, mut end) = match range {
        Some(header) => match parse_range(header.value.as_str(), total) {
            Some(interval) => interval,
            None => {
                let header =
                    Header::from_bytes("Content-Range", format!("bytes */{total}")).unwrap();
                let _ = request.respond(Response::empty(416).with_header(header));
                return;
            }
        },
        None => (0, total),
    };
    let mut local_cues = None;
    let local_file = if let Some((layout, mut file)) = local {
        if let Some(index) = layout.cues.as_ref().filter(|c| start >= c.start()) {
            let len = index.bytes(&mut file).map_or(0, |bytes| bytes.len() as u64);
            end = end.min(index.start() + len);
        } else {
            end = end.min(layout.end_at(start));
        }
        if end <= start {
            let header = Header::from_bytes("Content-Range", format!("bytes */{total}")).unwrap();
            let _ = request.respond(Response::empty(416).with_header(header));
            return;
        }
        local_cues = layout.cues;
        if !local_cues.as_ref().is_some_and(|c| start >= c.start())
            && file.seek(SeekFrom::Start(start)).is_err() {
            let _ = request.respond(Response::empty(503));
            return;
        }
        Some(file)
    } else {
        None
    };
    let Ok(length) = usize::try_from(end - start) else {
        let _ = request.respond(Response::empty(503));
        return;
    };
    let mut headers = vec![
        Header::from_bytes("Accept-Ranges", "bytes").unwrap(),
        Header::from_bytes("Content-Type", "application/octet-stream").unwrap(),
        Header::from_bytes("Cache-Control", "no-store").unwrap(),
    ];
    if range.is_some() {
        headers.push(
            Header::from_bytes(
                "Content-Range",
                format!("bytes {start}-{}/{total}", end - 1),
            )
            .unwrap(),
        );
    }
    let status = if range.is_some() { 206 } else { 200 };
    let reader = MediaReader {
        task,
        offset: start,
        end,
        total: source_total,
        generation,
        prepare_index: start == 0,
        local_file,
        local_cues,
    };
    let response = Response::new(status.into(), headers, reader, Some(length), None)
        .with_chunked_threshold(usize::MAX);
    let _ = request.respond(response);
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Part(PathBuf);

    impl Drop for Part {
        fn drop(&mut self) {
            let _ = fs::remove_file(self.0.join("http-test.clear-part"));
            let _ = fs::remove_dir(&self.0);
        }
    }

    fn stopped_video(data: &[u8]) -> (Part, Task) {
        static ID: AtomicUsize = AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!(
            "clear-stopped-video-{}-{}-{}",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos(),
            ID.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&dir).unwrap();
        let task = diagnostic_tests::expired_share(&dir);
        fs::write(&task.part_path, data).unwrap();
        (Part(dir), task)
    }

    #[test]
    fn mkv_preview_synthesizes_missing_cues_without_exposing_holes_or_writing_to_disk() {
        // Minimal EBML header and SeekHead point to Cues/Tags in the missing tail.
        let mut data = vec![0x1a,0x45,0xdf,0xa3,0x80, 0x18,0x53,0x80,0x67,0xff];
        let base = data.len();
        data.extend([0x11,0x4d,0x9b,0x74,0x9c]);
        data.extend([0x4d,0xbb,0x8b,0x53,0xab,0x84,0x1c,0x53,0xbb,0x6b,0x53,0xac,0x81,200]);
        let tag = data.len();
        data.extend([0x4d,0xbb,0x8b,0x53,0xab,0x84,0x12,0x54,0xc3,0x67,0x53,0xac,0x81,250]);
        data.extend([0x16,0x54,0xae,0x6b,0x90,
            0xae,0x86,0xd7,0x81,1,0x83,0x81,2,
            0xae,0x86,0xd7,0x81,2,0x83,0x81,1]);
        let mut offsets = vec![];
        for (ts, track, flags) in [(0,2,0x80),(10,1,0x80),(20,2,0),(30,2,0x80)] {
            offsets.push((data.len()-base) as u8);
            data.extend([0x1f,0x43,0xb6,0x75,0x8a,0xe7,0x81,ts,0xa3,0x85,0x80|track,0,0,flags,0]);
        }
        let prefix = data.len() as u64;
        data.resize(300, 0xaa);
        let (_part, mut task) = stopped_video(&data);
        task.total = 300;
        task.completed = prefix;
        task.segments = vec![Segment { start: 0, end: 299, done: prefix }];
        prepare(&mut task).unwrap();
        let first = task.preview_cues.clone().unwrap();
        prepare(&mut task).unwrap();
        assert!(Arc::ptr_eq(&first, task.preview_cues.as_ref().unwrap()));
        let live = Arc::new(Mutex::new(task));
        let server = Server::http("127.0.0.1:0").unwrap();
        let url = format!("http://{}/preview", server.server_addr());
        let shared = live.clone();
        let handle = thread::spawn(move || {
            for _ in 0..4 {
                let r = server.recv_timeout(Duration::from_secs(5)).unwrap().unwrap();
                serve(r, shared.clone());
            }
        });
        let client = Client::builder().no_proxy().timeout(Duration::from_secs(3)).build().unwrap();
        let get = |range: &str| client.get(&url).header(RANGE, range).send().unwrap();
        let head = get("bytes=0-");
        assert_eq!(head.headers()[CONTENT_RANGE],format!("bytes 0-{}/300",prefix-1));
        let body = head.bytes().unwrap();
        assert_eq!(&body[tag..tag+3], &[0xec,0x40,0x0b]);
        assert_eq!(&body[tag+3..], &data[tag+3..prefix as usize]);
        assert_eq!(get("bytes=180-").status(),416);
        let index = get("bytes=210-");
        assert_eq!(index.status(),206);
        let cues = index.bytes().unwrap();
        assert_eq!(&cues[..4], &[0x1c,0x53,0xbb,0x6b]);
        // Exactly two video keyframes. Audio and dependent frames are excluded.
        assert_eq!(&cues[8..], &[
            0xbb,0x8b,0xb3,0x81,0,0xb7,0x86,0xf7,0x81,2,0xf1,0x81,offsets[0],
            0xbb,0x8b,0xb3,0x81,30,0xb7,0x86,0xf7,0x81,2,0xf1,0x81,offsets[3],
        ]);
        assert_eq!(&get("bytes=212-217").bytes().unwrap()[..], &cues[2..8]);
        handle.join().unwrap();
        let mut task = live.lock().unwrap();
        assert_eq!(fs::read(&task.part_path).unwrap(), data);
        assert_eq!(task.completed, prefix);
        task.generation += 1;
        // If the original Cues are later available, prefer the on-disk index.
        data[210..210+cues.len()].copy_from_slice(&cues);
        fs::write(&task.part_path, data).unwrap();
        task.segments[0].end = 209;
        task.segments.push(Segment {start:210,end:299,done:90});
        task.completed += 90;
        let local = local_preview(&task).unwrap();
        assert!(local.cues.is_none());
        assert_eq!(local.index_range, Some((210,300)));
    }

    #[test]
    fn failed_preview_serves_only_the_contiguous_prefix_without_retrying() {
        let data: Vec<u8> = (0..100).collect();
        let (_part, mut task) = stopped_video(&data);
        // Use out-of-order segments and a preallocated file with a gap.
        task.segments[1].start = 6;
        task.segments[1].done = 6;
        task.segments.push(Segment { start: 0, end: 5, done: 6 });
        let original = serde_json::to_vec(&task).unwrap();
        prepare(&mut task).unwrap();
        let live = Arc::new(Mutex::new(task));
        let server = Server::http("127.0.0.1:0").unwrap();
        let url = format!("http://{}/preview", server.server_addr());
        let shared = live.clone();
        let handle = thread::spawn(move || {
            for _ in 0..4 {
                let r = server.recv_timeout(Duration::from_secs(5)).unwrap().unwrap();
                serve(r, shared.clone());
            }
        });
        let client = Client::builder().no_proxy().timeout(Duration::from_secs(3)).build().unwrap();
        let head = client.head(&url).send().unwrap();
        assert_eq!(head.headers()["content-length"], "12");
        assert_eq!(client.get(&url).send().unwrap().bytes().unwrap().as_ref(), &data[..12]);
        let seek = client.get(&url).header(RANGE, "bytes=4-80").send().unwrap();
        assert_eq!(seek.status(), 206);
        assert_eq!(seek.headers()[CONTENT_RANGE], "bytes 4-11/12");
        assert_eq!(seek.bytes().unwrap().as_ref(), &data[4..12]);
        let gap = client.get(&url).header(RANGE, "bytes=12-").send().unwrap();
        assert_eq!(gap.status(), 416);
        assert_eq!(gap.headers()[CONTENT_RANGE], "bytes */12");
        handle.join().unwrap();
        let task = live.lock().unwrap();
        assert_eq!(serde_json::to_vec(&*task).unwrap(), original);
        assert_eq!(fs::read(&task.part_path).unwrap(), data);
        assert!(task.preview_request.is_none());
    }

    #[test]
    fn paused_sequential_preview_does_not_restart_or_expose_a_trailer() {
        let (_part, mut task) = stopped_video(&[7; 20]);
        task.status = "paused".into();
        task.source = "https://example.invalid/file.mkv".into();
        task.quark_file = None;
        task.segments = vec![Segment { start: 0, end: 99, done: 20 }];
        task.range_supported = false;
        prepare(&mut task).unwrap();
        assert_eq!(local_preview(&task).unwrap().prefix, 20);
        task.range_supported = true;
        portable::attach(&task).unwrap();
        assert!(fs::metadata(&task.part_path).unwrap().len() > task.total);
        assert_eq!(local_preview(&task).unwrap().prefix, 20);
        assert_eq!(task.status, "paused");
        assert!(task.preview_request.is_none());
    }

    #[test]
    fn unknown_length_sequential_preview_is_bounded_by_written_bytes() {
        let (_part, mut task) = stopped_video(&[7; 40]);
        task.quark_file = None;
        task.total = 0;
        task.range_supported = false;
        task.segments = vec![Segment { start: 0, end: 0, done: 20 }];
        assert!(supported(&task));
        prepare(&mut task).unwrap();
        assert_eq!(local_preview(&task).unwrap().prefix, 20);
        task.segments[0].done = 40;
        assert!(prepare(&mut task).is_err());
    }

    #[test]
    fn stopped_preview_checks_file_header_and_mp4_tail_index() {
        let mut data = [0; 100];
        data[..8].copy_from_slice(b"\0\0\0\x10ftyp");
        data[16..24].copy_from_slice(b"\0\0\0\x44mdat");
        data[84..92].copy_from_slice(b"\0\0\0\x10moov");
        let (_part, mut task) = stopped_video(&data);
        task.filename = "video.mp4".into();
        task.segments = vec![
            Segment { start: 0, end: 83, done: 0 },
            Segment { start: 84, end: 99, done: 12 },
        ];
        task.completed = 12;
        assert!(prepare(&mut task).unwrap_err().contains("开头"));
        task.segments[0].done = 16;
        task.completed += 16;
        assert!(prepare(&mut task).unwrap_err().contains("索引"));
        task.segments[0].done = 40;
        task.completed += 24;
        assert!(prepare(&mut task).unwrap_err().contains("索引"));
        task.segments[1].done = 16;
        task.completed += 4;
        let layout = local_preview(&task).unwrap();
        assert_eq!(layout.end_at(0), 40);
        assert_eq!(layout.end_at(41), 41);
        assert_eq!(layout.end_at(84), 100);
        fs::write(&task.part_path, &data[..30]).unwrap();
        assert!(prepare(&mut task).is_err());
    }

    #[test]
    fn mp4_preview_prioritizes_the_missing_index_after_media() {
        let path = std::env::temp_dir().join(format!(
            "clear-preview-index-{}-{}",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let mut head = Vec::new();
        head.extend(16_u32.to_be_bytes());
        head.extend(b"ftypisom\0\0\0\0");
        head.extend(84_u32.to_be_bytes());
        head.extend(b"mdat");
        fs::write(&path, &head).unwrap();
        let mut task: Task = serde_json::from_value(json!({
            "gid": "http-preview", "source": "https://example.invalid/video.mp4",
            "dir": "", "connections": 8, "status": "active", "filename": "video.mp4",
            "output_path": "video.mp4", "part_path": path, "total": 128, "completed": 24,
            "speed": 0, "range_supported": true, "validator": null, "error": "",
            "segments": [
                {"start": 0, "end": 39, "done": 24},
                {"start": 40, "end": 79, "done": 0},
                {"start": 80, "end": 127, "done": 0}
            ]
        }))
        .unwrap();

        prioritize_mp4_index(&mut task);
        let mut pending = VecDeque::from([1, 2]);
        assert_eq!(task.preview_request.as_ref().unwrap().offset, 100);
        assert_eq!(take_priority(&mut task, &mut pending), Some(3));
        assert_eq!(task.segments[3].start, 100);
        assert_eq!(task.segments[2].end, 99);
        assert_eq!(pending, VecDeque::from([1, 2]));
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn preview_waits_for_written_bytes_and_survives_publish() {
        let path = std::env::temp_dir().join(format!(
            "clear-preview-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let output = path.with_extension("mp4");
        fs::write(&path, [1, 2, 0, 0, 5, 6]).unwrap();
        let state: Task = serde_json::from_value(json!({
            "gid": "http-preview", "source": "https://example.invalid/video.mp4",
            "dir": "", "connections": 2, "status": "active", "filename": "video.mp4",
            "output_path": output, "part_path": path, "total": 6, "completed": 4,
            "speed": 0, "range_supported": true, "validator": null, "error": "",
            "segments": [
                {"start": 0, "end": 3, "done": 2},
                {"start": 4, "end": 5, "done": 2}
            ]
        }))
        .unwrap();
        let task = Arc::new(Mutex::new(state));
        let mut reader = MediaReader {
            task: task.clone(),
            offset: 0,
            end: 6,
            total: 6,
            generation: 0,
            prepare_index: false,
            local_file: None,
            local_cues: None,
        };
        let mut buffer = [0; 6];
        assert_eq!(reader.read(&mut buffer).unwrap(), 2);
        let worker = thread::spawn(move || {
            reader.read_exact(&mut buffer[2..]).unwrap();
            buffer
        });
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            let mut state = task.lock().unwrap();
            if state.preview_request.is_some() {
                let mut pending = VecDeque::from([0]);
                assert_eq!(take_priority(&mut state, &mut pending), Some(2));
                assert!(pending.is_empty());
                fs::write(&path, [1, 2, 3, 4, 5, 6]).unwrap();
                fs::rename(&path, &output).unwrap();
                state.status = "complete".into();
                break;
            }
            drop(state);
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(worker.join().unwrap(), [1, 2, 3, 4, 5, 6]);
        fs::remove_file(output).unwrap();
    }

    #[test]
    fn preview_accepts_open_ended_and_suffix_ranges() {
        assert_eq!(parse_range("bytes=4-", 6), Some((4, 6)));
        assert_eq!(parse_range("bytes=-2", 6), Some((4, 6)));
        assert_eq!(parse_range("bytes=1-2", 6), Some((1, 3)));
        assert_eq!(parse_range("bytes=6-", 6), None);
        assert_eq!(parse_range("bytes=0-1,4-5", 6), None);
    }
}
