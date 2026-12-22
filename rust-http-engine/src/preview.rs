use super::*;
use std::io::{self, ErrorKind};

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

pub(super) fn supported(task: &Task) -> bool {
    task.bilibili_audio.is_none()
        && !task.bilibili_video
        && matches!(task.status.as_str(), "active" | "complete")
        && task.total > 0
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

fn mp4_index_gap(task: &Task) -> Option<u64> {
    let mut file = fs::File::open(&task.part_path).ok()?;
    let mut offset = 0_u64;
    let mut seen_media = false;
    // Walk the known top-level boxes without scanning or reading the media.
    for _ in 0..32 {
        if offset >= task.total {
            return None;
        }
        let available = downloaded_end(task, offset);
        if available - offset < 8 {
            return seen_media.then_some(available);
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
                return seen_media.then_some(available);
            }
            let mut wide = [0; 8];
            file.read_exact(&mut wide).ok()?;
            size = u64::from_be_bytes(wide);
            if size < 16 {
                return None;
            }
        } else if size == 0 {
            size = task.total - offset;
        }
        if size < 8 || size > task.total - offset {
            return None;
        }
        let end = offset + size;
        if kind == b"moov" {
            return (seen_media && available < end).then_some(available);
        }
        seen_media |= kind == b"mdat";
        offset = end;
    }
    None
}

pub(super) fn prioritize_mp4_index(task: &mut Task) {
    let extension = Path::new(&task.filename).extension().and_then(|value| value.to_str());
    if task.range_supported
        && task.status == "active"
        && extension.is_some_and(|value| {
            ["mp4", "m4v", "mov"].iter().any(|kind| value.eq_ignore_ascii_case(kind))
        })
    {
        if let Some(offset) = mp4_index_gap(task) {
            request_range(task, offset);
        }
    }
}

struct MediaReader {
    task: Shared,
    offset: u64,
    end: u64,
    total: u64,
    generation: u64,
    prepare_index: bool,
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
    let (total, generation) = {
        let Ok(task) = task.lock() else {
            let _ = request.respond(Response::empty(503));
            return;
        };
        if !supported(&task) {
            let _ = request.respond(Response::empty(409));
            return;
        }
        (task.total, task.generation)
    };
    if !matches!(request.method().as_str(), "GET" | "HEAD") {
        let _ = request.respond(Response::empty(405));
        return;
    }
    let range = request
        .headers()
        .iter()
        .find(|header| header.field.equiv("Range"));
    let (start, end) = match range {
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
        total,
        generation,
        prepare_index: start == 0,
    };
    let response = Response::new(status.into(), headers, reader, Some(length), None)
        .with_chunked_threshold(usize::MAX);
    let _ = request.respond(response);
}

#[cfg(test)]
mod tests {
    use super::*;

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
