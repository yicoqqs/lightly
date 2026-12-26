//! A new URL's strong ETag pins the comparison requests to one version.
//! It is not proof that any existing bytes match that version.
use super::*;
use reqwest::header::{ACCEPT_ENCODING, CONTENT_ENCODING};
use std::sync::OnceLock;

const BLOCK: u64 = 8 * 1024 * 1024;
const BUFFER: usize = 256 * 1024;

// Keep each digest in one request, even for unaligned records left by a pause.
// Validated records are at most 4 MiB, so a boundary always fits in BLOCK.
fn blocks<'a>(
    segments: &'a [Segment],
    checksums: &'a integrity::Checksums,
) -> impl Iterator<Item = (u64, u64)> + 'a {
    segments.iter().flat_map(move |s| {
        let mut pos = s.start;
        let end = s.start + s.done;
        std::iter::from_fn(move || {
            if pos == end {
                return None;
            }
            let start = pos;
            let limit = end.min(start.saturating_add(BLOCK));
            pos = if checksums.is_empty() || limit == end {
                limit
            } else {
                *checksums.range(start + 1..=limit).next_back()?.0
            };
            Some((start, pos - 1))
        })
    })
}

struct Comparison<'a> {
    task: &'a Task,
    shared: &'a Shared,
    http: &'a Client,
    download: Option<&'a quark::Download>,
    tag: &'a str,
    failed: OnceLock<String>,
    started: Instant,
    progress: Mutex<(u64, Instant)>,
}

impl Comparison<'_> {
    fn check(&self) -> Result<(), String> {
        if self.failed.get().is_some() {
            return Err("校验已取消".into());
        }
        let live = self.shared.lock().map_err(|e| e.to_string())?;
        current(&live, self.task.generation)
    }

    fn response(&self, start: u64, end: u64) -> Result<reqwest::blocking::Response, String> {
        self.check()?;
        let response = request_source(self.http, &self.task.source, self.download)
            .header(RANGE, format!("bytes={start}-{end}"))
            .header(IF_RANGE, self.tag)
            .header(ACCEPT_ENCODING, "identity")
            .send()
            .map_err(request_error)?;
        let code = response.status().as_u16();
        check_status(code)?;
        match code {
            200 => return Err(CHANGED.into()),
            206 => (),
            429 | 500..=599 => {
                return Err(format!(
                    "校验时服务器繁忙（HTTP {code}），已保留进度，请稍后重试"
                ))
            }
            _ => return Err(format!("校验请求失败（HTTP {code}），已保留进度")),
        }
        let headers = response.headers();
        let range = headers
            .get(CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_content_range);
        if range != Some((start, end, self.task.total))
            || response
                .content_length()
                .is_some_and(|n| n != end - start + 1)
            || headers
                .get(CONTENT_ENCODING)
                .is_some_and(|v| !v.as_bytes().eq_ignore_ascii_case(b"identity"))
        {
            return Err(WRONG_RANGE.into());
        }
        if super::strong_etag(headers) != Some(self.tag) {
            return Err(CHANGED.into());
        }
        Ok(response)
    }

    fn advance(&self, n: u64) -> Result<(), String> {
        let mut progress = self.progress.lock().map_err(|e| e.to_string())?;
        progress.0 += n;
        let checked = progress.0;
        if checked == 0
            || checked == self.task.completed
            || progress.1.elapsed() >= Duration::from_millis(250)
        {
            let mut live = self.shared.lock().map_err(|e| e.to_string())?;
            current(&live, self.task.generation)?;
            if self.failed.get().is_some() {
                return Err("校验已取消".into());
            }
            verification::report(
                &mut live,
                "remote",
                checked,
                self.task.completed,
                self.started,
            );
            progress.1 = Instant::now();
        }
        Ok(())
    }

    fn read_remote(&self, stream: &mut impl Read, mut buf: &mut [u8]) -> Result<(), String> {
        while !buf.is_empty() {
            self.check()?;
            let allowance = self
                .task
                .http_limit
                .lock()
                .map_err(|e| e.to_string())?
                .take(buf.len().min(BUFFER), Instant::now());
            let Some((allowed, rate)) = allowance else {
                thread::sleep(Duration::from_millis(10));
                continue;
            };
            let n = stream.read(&mut buf[..allowed]).unwrap_or(0);
            if rate != 0 && n < allowed {
                self.task
                    .http_limit
                    .lock()
                    .map_err(|e| e.to_string())?
                    .refund(rate, allowed - n);
            }
            if n == 0 {
                return Err("校验连接中断，已保留进度，请重试".into());
            }
            buf = &mut buf[n..];
        }
        Ok(())
    }

    fn scan(&self, pending: &Mutex<impl Iterator<Item = (u64, u64)>>) -> Result<(), String> {
        self.check()?;
        // Only legacy tasks need an independent file cursor for each worker.
        let hashes = &self.task.checksums;
        let mut file = if hashes.is_empty() {
            Some(fs::File::open(&self.task.part_path).map_err(|e| e.to_string())?)
        } else {
            None
        };
        let mut remote = Vec::new();
        let mut local = Vec::new();
        loop {
            let next = pending.lock().map_err(|e| e.to_string())?.next();
            let Some((start, end)) = next else {
                return Ok(());
            };
            let mut stream = self.response(start, end)?;
            if let Some(file) = &mut file {
                file.seek(SeekFrom::Start(start))
                    .map_err(|e| e.to_string())?;
            }
            let mut pos = start;
            while pos <= end {
                let matches = if let Some(file) = &mut file {
                    remote.resize((end - pos + 1).min(BUFFER as u64) as usize, 0);
                    self.read_remote(&mut stream, &mut remote)?;
                    local.resize(remote.len(), 0);
                    let _guard = self.task.io_lock.read().map_err(|e| e.to_string())?;
                    self.check()?;
                    file.read_exact(&mut local).map_err(|e| e.to_string())?;
                    local == remote
                } else {
                    let (len, digest) = hashes.get(&pos).ok_or(WRONG_RANGE)?;
                    remote.resize(*len as usize, 0);
                    self.read_remote(&mut stream, &mut remote)?;
                    integrity::matches(&remote, digest)
                };
                if !matches {
                    return Err(CONFLICT.into());
                }
                self.advance(remote.len() as u64)?;
                pos += remote.len() as u64;
            }
        }
    }
}

pub(super) fn verify(
    t: &Task,
    shared: &Shared,
    http: &Client,
    strong_tag: &str,
    segments: &[Segment],
    download: Option<&quark::Download>,
) -> Result<(), String> {
    if t.completed == 0 {
        return Ok(());
    }
    if !t.checksums.is_empty() {
        integrity::validate(segments, &t.checksums)?;
    }
    let now = Instant::now();
    let job = Comparison {
        task: t,
        shared,
        http,
        tag: strong_tag,
        download,
        failed: OnceLock::new(),
        started: now,
        progress: Mutex::new((0, now)),
    };
    job.advance(0)?;
    let pending = Mutex::new(blocks(segments, &t.checksums));
    let run = || {
        if let Err(error) = job.scan(&pending) {
            // A worker may still be waiting for a network read. Close the
            // skip action as soon as a peer reports a failure, before join.
            if let Ok(mut live) = shared.lock() {
                if job.failed.set(error).is_ok() && live.generation == t.generation {
                    live.verification.finish_phase();
                }
            } else {
                let _ = job.failed.set(error);
            }
        }
    };
    let lanes = t
        .connections
        .min(http_worker_limit())
        .min(4)
        .min(t.completed.div_ceil(BLOCK) as usize);
    // The current download task supplies one lane. Fall back to fewer
    // threads if a process-wide permit or a worker cannot be acquired.
    thread::scope(|scope| {
        let mut workers = Vec::new();
        for _ in 1..lanes {
            let Some(permit) = WorkerPermit::try_claim() else {
                break;
            };
            let work = &run;
            let Ok(handle) = thread::Builder::new().spawn_scoped(scope, move || {
                let _permit = permit;
                work();
            }) else {
                break;
            };
            workers.push(handle);
        }
        run();
        for worker in workers {
            if worker.join().is_err() {
                let _ = job.failed.set("校验线程异常退出，已保留进度".into());
            }
        }
    });
    if let Some(error) = job.failed.into_inner() {
        return Err(error);
    }
    if job.progress.into_inner().map_err(|e| e.to_string())?.0 != t.completed {
        return Err(WRONG_RANGE.into());
    }
    let live = shared.lock().map_err(|e| e.to_string())?;
    current(&live, t.generation)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tiny_http::{Header, Response, Server};

    #[test]
    fn range_plan_never_reads_a_gap() {
        let segments = [
            Segment {
                start: 0,
                end: BLOCK,
                done: BLOCK + 1,
            },
            Segment {
                start: BLOCK + 1,
                end: BLOCK + 3,
                done: 0,
            },
            Segment {
                start: BLOCK + 4,
                end: BLOCK + 7,
                done: 4,
            },
        ];
        assert_eq!(
            blocks(&segments, &integrity::Checksums::new()).collect::<Vec<_>>(),
            [(0, BLOCK - 1), (BLOCK, BLOCK), (BLOCK + 4, BLOCK + 7)]
        );
        // A one-byte prefix shifts both 4 MiB digests past their normal boundaries.
        let mid = 1 + BLOCK / 2;
        let mut hashes = integrity::Checksums::new();
        for (start, len) in [(0, 1), (1, BLOCK / 2), (mid, BLOCK / 2), (BLOCK + 4, 4)] {
            hashes.insert(start, (len, String::new()));
        }
        assert_eq!(
            blocks(&segments, &hashes).collect::<Vec<_>>(),
            [(0, mid - 1), (mid, BLOCK), (BLOCK + 4, BLOCK + 7)]
        );
    }

    fn fixture(server: &Server, done: u64) -> (Task, Shared, Client) {
        let mut t = crate::diagnostic_tests::expired_share(Path::new("unused"));
        t.part_path = std::env::temp_dir()
            .join(format!(
                "lightly-compare-{}-{}",
                std::process::id(),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ))
            .to_string_lossy()
            .into_owned();
        t.status = "active".into();
        t.source = format!("http://{}/model", server.server_addr());
        t.quark_file = None;
        t.completed = done;
        t.total = done + 1;
        t.segments = vec![Segment {
            start: 0,
            end: done - 1,
            done,
        }];
        let mut data = vec![7; done as usize];
        data[done as usize - 1] = 9;
        fs::write(&t.part_path, data).unwrap();
        let live = Arc::new(Mutex::new(t.clone()));
        (t, live, Client::builder().no_proxy().build().unwrap())
    }

    #[test]
    fn all_remote_blocks_must_match_without_reopening_the_partial_file() {
        let server = Server::http("127.0.0.1:0").unwrap();
        let (mut t, live, http) = fixture(&server, 12);
        fs::remove_file(&t.part_path).unwrap();
        t.checksums.extend(integrity::Writer::new(0).push(&[7; 5]));
        t.checksums.extend(integrity::Writer::new(5).push(&[8; 7]));
        let responder = thread::spawn(move || {
            for mismatch in [None, Some(0), Some(11)] {
                let mut bytes = [vec![7; 5], vec![8; 7]].concat();
                if let Some(index) = mismatch {
                    bytes[index] ^= 1;
                }
                server
                    .recv_timeout(Duration::from_secs(5))
                    .unwrap()
                    .unwrap()
                    .respond(
                        Response::from_data(bytes)
                            .with_status_code(206)
                            .with_header(
                                Header::from_bytes("Content-Range", "bytes 0-11/13").unwrap(),
                            )
                            .with_header(Header::from_bytes("ETag", "\"new\"").unwrap()),
                    )
                    .unwrap();
            }
        });
        let check = || verify(&t, &live, &http, "\"new\"", &t.segments, None);
        check().unwrap();
        assert_eq!(live.lock().unwrap().verification.checked, 12);
        for _ in 0..2 {
            assert!(check().unwrap_err().contains("内容与下载源不一致"));
            assert_eq!(live.lock().unwrap().completed, 12);
        }
        responder.join().unwrap();
        t.checksums.remove(&5);
        assert!(verify(&t, &live, &http, "\"new\"", &t.segments, None)
            .unwrap_err()
            .contains("校验记录"));
    }

    #[test]
    fn long_prefix_uses_independent_readers_pinned_to_new_tag() {
        if http_worker_limit() < 2 {
            return;
        }
        let server = Server::http("127.0.0.1:0").unwrap();
        let (t, live, http) = fixture(&server, BLOCK + 1);
        let responder = thread::spawn(move || {
            // Neither response may start before both requests arrive.
            let receive = || {
                server
                    .recv_timeout(Duration::from_secs(5))
                    .unwrap()
                    .unwrap()
            };
            let requests = [receive(), receive()];
            for request in requests {
                let header = |key: &'static str| {
                    request
                        .headers()
                        .iter()
                        .find(|h| h.field.equiv(key))
                        .unwrap()
                        .value
                        .as_str()
                };
                assert_eq!(header("If-Range"), "\"new\"");
                let (first, last, data) = if header("Range") == format!("bytes=0-{}", BLOCK - 1) {
                    (0, BLOCK - 1, vec![7; BLOCK as usize])
                } else {
                    assert_eq!(header("Range"), format!("bytes={BLOCK}-{BLOCK}"));
                    (BLOCK, BLOCK, vec![9])
                };
                request
                    .respond(
                        Response::from_data(data)
                            .with_status_code(206)
                            .with_header(
                                Header::from_bytes(
                                    "Content-Range",
                                    format!("bytes {first}-{last}/{}", BLOCK + 2),
                                )
                                .unwrap(),
                            )
                            .with_header(Header::from_bytes("ETag", "\"new\"").unwrap()),
                    )
                    .unwrap();
            }
        });
        let result = verify(&t, &live, &http, "\"new\"", &t.segments, None);
        responder.join().unwrap();
        fs::remove_file(&t.part_path).unwrap();
        result.unwrap();
        let state = live.lock().unwrap();
        assert_eq!(state.completed, t.completed);
        assert!(state.integrity_status.contains("100%"));
        assert!(state.integrity_status.contains("iB/s"));
    }

    #[test]
    fn rate_limit_is_not_a_version_change_and_pause_aborts_before_network() {
        let server = Server::http("127.0.0.1:0").unwrap();
        let (t, live, http) = fixture(&server, 12);
        let respond = thread::spawn(move || {
            server
                .recv_timeout(Duration::from_secs(5))
                .unwrap()
                .unwrap()
                .respond(Response::empty(429))
                .unwrap();
        });
        let check = || verify(&t, &live, &http, "\"new\"", &t.segments, None);
        let error = check().unwrap_err();
        respond.join().unwrap();
        assert!(error.contains("429"));
        live.lock().unwrap().generation += 1;
        assert_eq!(check().unwrap_err(), "校验已取消");
        assert_eq!(live.lock().unwrap().completed, 12);
        fs::remove_file(t.part_path).unwrap();
    }
}
