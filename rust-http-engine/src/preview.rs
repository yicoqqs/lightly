use super::*;
use std::io::{self, ErrorKind};

pub(super) fn token(secret: &str, gid: &str) -> String {
    format!("{:x}", Sha256::digest(format!("preview:{secret}:{gid}")))
}

pub(super) fn supported(task: &Task) -> bool {
    task.bilibili_audio.is_none()
        && !task.bilibili_video
        && matches!(task.status.as_str(), "active" | "complete")
        && task.total > 0
}

pub(super) fn should_yield(task: &Task, index: usize) -> bool {
    const MIN_SKIP: u64 = 256 * 1024;
    let Some((offset, requested)) = task.preview_offset else {
        return false;
    };
    if !task.range_supported || requested.elapsed() > Duration::from_secs(2) {
        return false;
    }
    let segment = &task.segments[index];
    let next = segment.start.saturating_add(segment.done);
    offset <= segment.end && offset.saturating_sub(next) >= MIN_SKIP
}

pub(super) fn take_priority(task: &mut Task, pending: &mut VecDeque<usize>) -> Option<usize> {
    let (offset, requested) = task.preview_offset?;
    if !task.range_supported || requested.elapsed() > Duration::from_secs(2) {
        task.preview_offset = None;
        return None;
    }
    let position = pending.iter().position(|&index| {
        let segment = &task.segments[index];
        segment.start.saturating_add(segment.done) <= offset && offset <= segment.end
    })?;
    let index = pending.remove(position)?;
    task.preview_offset = None;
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

struct MediaReader {
    task: Shared,
    offset: u64,
    end: u64,
    total: u64,
    generation: u64,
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
                let (path, available) = if task.status == "complete" {
                    (&task.output_path, self.end)
                } else {
                    let available = task
                        .segments
                        .iter()
                        .find_map(|segment| {
                            let end = segment.start.saturating_add(segment.done);
                            (segment.start <= self.offset && self.offset < end).then_some(end)
                        })
                        .unwrap_or(self.offset);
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
                if task.range_supported {
                    task.preview_offset = Some((self.offset, Instant::now()));
                }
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
    };
    let response = Response::new(status.into(), headers, reader, Some(length), None)
        .with_chunked_threshold(usize::MAX);
    let _ = request.respond(response);
}

#[cfg(test)]
mod tests {
    use super::*;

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
            if state.preview_offset.is_some() {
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
