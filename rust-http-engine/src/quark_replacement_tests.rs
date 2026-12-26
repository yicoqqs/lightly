use super::*;

const ORIGINAL: &str = "https://pan.quark.cn/s/example";
const REPLACEMENT: &str = "https://pan.quark.cn/s/newShare";
const DIRECT: &str = "https://dl-pc-zb.drive.quark.cn/path/object?token=mock-only%2B%2F&filename=a%26b.mkv";

fn direct_params(url: &str) -> [Value; 4] {
    [json!("http-test"), json!(ORIGINAL), json!(4), json!(url)]
}

fn selection() -> [Value; 5] {
    [
        json!("http-test"),
        json!(ORIGINAL),
        json!(4),
        json!(REPLACEMENT),
        json!({
            "id":"other-file", "name":"renamed.mkv", "size":100, "parentId":"other-folder",
            "token":"fresh-file-token", "session":"fresh-share-token"
        }),
    ]
}

struct Fixture {
    dir: PathBuf,
    tasks: HashMap<String, Shared>,
    queue: DownloadQueue,
}

impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!(
            "lightly-quark-replace-{}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            NEXT.fetch_add(1, Ordering::Relaxed),
        ));
        fs::create_dir(&dir).unwrap();
        let task = diagnostic_tests::expired_share(&dir);
        // Two completed ranges with an unwritten hole between them.
        let mut part = [0; 58];
        part[..12].fill(7);
        part[50..].fill(7);
        fs::write(&task.part_path, part).unwrap();
        save(&task, &dir).unwrap();
        Self {
            dir,
            tasks: HashMap::from([(task.gid.clone(), Arc::new(Mutex::new(task)))]),
            queue: DownloadQueue {
                limit: 1,
                last_order: 9,
                http_worker_limit: 2,
                verification: Default::default(),
            },
        }
    }

    fn submit(&mut self, params: &[Value]) -> Result<Value, String> {
        quark_replacement::queue(params, &mut self.tasks, &self.dir, &mut self.queue)
    }

    fn direct(&mut self, params: &[Value]) -> Result<Value, String> {
        quark_replacement::queue_direct(params, &self.tasks, &self.dir, &mut self.queue)
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        for name in ["http-test.clear-part", "http-test.json", "http-test.tmp", "movie.mkv"] {
            let _ = fs::remove_file(self.dir.join(name));
        }
        let _ = fs::remove_dir(&self.dir);
    }
}

#[test]
fn invalid_or_stale_selection_does_not_change_the_task() {
    let mut f = Fixture::new();
    let checkpoint = f.dir.join("http-test.json");
    let original = fs::read(&checkpoint).unwrap();
    for (index, value) in [
        (1, json!(REPLACEMENT)),
        (2, json!(3)),
        (3, json!("https://example.invalid/s/newShare")),
        (3, json!("https://pan.quark.cn/s/newShare?pwd=1234")),
    ] {
        let mut params = selection();
        params[index] = value;
        assert!(f.submit(&params).is_err());
    }
    for (key, value) in [
        ("id", json!("")),
        ("size", json!(0)),
        ("size", json!(101)),
        ("token", json!("")),
        ("session", json!("")),
        ("personal", json!(true)),
    ] {
        let mut params = selection();
        params[4][key] = value;
        assert!(f.submit(&params).is_err(), "{key}");
    }
    let live = f.tasks["http-test"].clone();
    live.lock().unwrap().quark_file.as_mut().unwrap().personal = true;
    assert!(f.submit(&selection()).is_err());
    live.lock().unwrap().quark_file.as_mut().unwrap().personal = false;

    // A failed checkpoint write must not consume a queue position.
    let missing = f.dir.join("missing");
    assert!(quark_replacement::queue(&selection(), &mut f.tasks, &missing, &mut f.queue).is_err());
    assert_eq!(f.queue.last_order, 9);
    assert_eq!(fs::read(checkpoint).unwrap(), original);
    assert_eq!(serde_json::to_vec(&*live.lock().unwrap()).unwrap(), original);
    assert!(live.lock().unwrap().pending_quark.is_none());
}

#[test]
fn paused_check_survives_stale_worker_and_rejected_new_credentials() {
    let mut f = Fixture::new();
    f.submit(&selection()).unwrap();
    let live = f.tasks["http-test"].clone();
    let checkpoint = f.dir.join("http-test.json");
    {
        let mut t = live.lock().unwrap();
        t.status = "paused".into();
        t.generation += 1;
        archive_interrupted(&mut t);
        save(&t, &f.dir).unwrap();
    }
    // A delayed failure from the cancelled worker must not discard the choice.
    finish_run(live.clone(), 5, &f.dir, Err(resume::CONFLICT.into()));
    {
        let mut t = live.lock().unwrap();
        *t = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
        assert_eq!(t.status, "paused");
        assert!(matches!(&t.pending_quark,
            Some(quark_replacement::Candidate::Share { source, .. }) if source == REPLACEMENT));
        t.status = "active".into();
    }
    finish_run(live, 6, &f.dir, Err("新分享stoken过期".into()));
    let saved: Task = serde_json::from_slice(&fs::read(checkpoint).unwrap()).unwrap();
    assert_eq!(saved.status, "error");
    assert_eq!(saved.source, ORIGINAL);
    assert_eq!(saved.completed, 20);
    assert!(saved.pending_quark.is_none());
    assert!(saved.error.contains("新分享凭证无效"));
    assert!(!saved.error.contains("stoken"));
}

#[test]
fn invalid_direct_or_stale_request_keeps_the_entire_checkpoint() {
    let mut f = Fixture::new();
    let checkpoint = f.dir.join("http-test.json");
    let original = fs::read(&checkpoint).unwrap();
    for invalid in [
        ORIGINAL, "https://example.invalid/file", "http://dl-pc-zb.drive.quark.cn/file",
        "https://dl-pc-zb.drive.quark.cn.example.invalid/file",
        "https://login@dl-pc-zb.drive.quark.cn/file",
        "https://dl-pc-zb.drive.quark.cn:444/file",
        "https://dl-pc-zb.drive.quark.cn/f#fragment",
        "https://dl-pc-zb.drive.quark.cn/?token=x",
        "https://dl-pc-zb.drive.quark.cn/file\nhttps://pan.quark.cn/s/other",
    ] {
        assert!(f.direct(&direct_params(invalid)).is_err());
    }
    let mut stale = direct_params(DIRECT);
    stale[2] = json!(3);
    assert!(f.direct(&stale).is_err());
    assert_eq!(fs::read(checkpoint).unwrap(), original);
}

#[test]
#[cfg(windows)]
fn verified_direct_survives_restart_and_failed_replacement_without_disclosing_signatures() {
    let mut f = Fixture::new();
    let live = f.tasks["http-test"].clone();
    let checkpoint = f.dir.join("http-test.json");
    {
        let mut t = live.lock().unwrap();
        t.quark_direct = Some(quark::DirectLink::new(DIRECT).unwrap());
        t.status = "paused".into();
        save(&t, &f.dir).unwrap();
        let saved = fs::read_to_string(&checkpoint).unwrap();
        assert!(!saved.contains("mock-only") && !saved.contains("drive.quark.cn"));
        *t = serde_json::from_str(&saved).unwrap();
    }
    let updated = DIRECT.replace("mock-only", "second-test");
    f.direct(&direct_params(&updated)).unwrap();
    let http = Client::builder().no_proxy().build().unwrap();
    {
        let mut t = live.lock().unwrap();
        t.status = "active".into();
        assert_eq!(quark_replacement::resolve(&t, &http, &f.dir).unwrap().unwrap().url(), updated);
    }
    finish_run(live, 5, &f.dir, Err(resume::CONFLICT.into()));
    let t: Task = serde_json::from_slice(&fs::read(checkpoint).unwrap()).unwrap();
    assert!(t.pending_quark.is_none());
    assert_eq!(t.completed, 20);
    assert_eq!(quark_replacement::resolve(&t, &http, &f.dir).unwrap().unwrap().url(), DIRECT);
    assert_eq!(summary(&t)["sourceUrl"], ORIGINAL);
    assert!(!status(&t).to_string().contains("drive.quark.cn"));
}

#[test]
fn expired_direct_link_preserves_the_original_share_and_ranges() {
    rejected_direct(403);
}

#[test]
fn precondition_failure_does_not_compare_error_page_length_and_allows_original_share_retry() {
    rejected_direct(412);
}

fn rejected_direct(code: u16) {
    let mut f = Fixture::new();
    f.direct(&direct_params(DIRECT)).unwrap();
    let live = f.tasks["http-test"].clone();
    let mut t = live.lock().unwrap();
    let before = fs::read(&t.part_path).unwrap();
    t.status = "active".into();
    let mut prepared = t.clone();
    drop(t);
    let server = Server::http("127.0.0.1:0").unwrap();
    let download = quark::Download::with_headers(
        format!("http://{}/expired?token=mock-only", server.server_addr()).parse().unwrap(),
        None, "test-agent", "https://pan.quark.cn/".into(),
    );
    let worker = thread::spawn(move || {
        let request = server.recv_timeout(Duration::from_secs(3)).unwrap().unwrap();
        request.respond(Response::from_data(vec![b'x'; 262]).with_status_code(code)).unwrap();
    });
    let http = Client::builder().no_proxy().timeout(Duration::from_secs(4)).build().unwrap();
    let error = probe(&live, &mut prepared, &http, Some(&download)).unwrap_err();
    finish_run(live.clone(), prepared.generation, &f.dir, Err(error));
    worker.join().unwrap();
    let t = live.lock().unwrap();
    assert!(t.error.contains(&format!("HTTP {code}")));
    assert!(!t.error.contains("文件大小") && !t.error.contains("不支持分段"));
    if code == 403 {
        assert!(t.error.contains("更新下载链接"));
    } else {
        assert!(resume::terminal(&resume::check_status(code).unwrap_err()));
    }
    assert_eq!(t.source, ORIGINAL);
    assert_eq!(t.completed, 20);
    assert!(t.pending_quark.is_none() && t.quark_direct.is_none());
    assert!(!status(&t).to_string().contains("mock-only"));
    assert_eq!(fs::read(&t.part_path).unwrap(), before);
    assert_eq!(summary(&t)["quarkRetryOriginal"], true);
    let original = t.quark_file.as_ref().unwrap();
    let retry = [
        json!(t.gid), json!(t.source), json!(t.generation), json!(t.source),
        json!({"id":original.id,"name":original.name,"size":original.size,
            "parentId":"folder","token":"fresh-token","session":"fresh-session"}),
    ];
    drop(t);
    f.submit(&retry).unwrap();
    let mut t = live.lock().unwrap();
    assert_eq!(t.completed, 20);
    assert_eq!(t.source, ORIGINAL);
    assert!(summary(&t).get("quarkRetryOriginal").is_none());
    assert!(matches!(&t.pending_quark, Some(quark_replacement::Candidate::Share { source, file })
        if source == ORIGINAL && file.id == "file-1" && file.token == "fresh-token"));
    if code != 412 {
        return;
    }
    // Same share, file ID and strong ETag: only the holes need downloading.
    t.status = "active".into();
    let prepared = t.clone();
    drop(t);
    let server = Server::http("127.0.0.1:0").unwrap();
    let download = quark::Download::with_headers(
        format!("http://{}/refreshed", server.server_addr()).parse().unwrap(),
        None, "test-agent", "https://pan.quark.cn/".into(),
    );
    let worker = thread::spawn(move || {
        let mut ranges = vec![];
        for _ in 0..3 {
            let req = server.recv_timeout(Duration::from_secs(3)).unwrap().unwrap();
            let value = req.headers().iter().find(|h| h.field.equiv("Range")).unwrap().value.as_str();
            let (a, b) = value.strip_prefix("bytes=").unwrap().split_once('-').unwrap();
            let (a, b) = (a.parse::<usize>().unwrap(), b.parse::<usize>().unwrap());
            ranges.push((a, b));
            req.respond(Response::from_data(vec![7; b - a + 1]).with_status_code(206)
                .with_header(Header::from_bytes("Content-Range", format!("bytes {a}-{b}/100")).unwrap())
                .with_header(Header::from_bytes("ETag", "\"v1\"").unwrap())).unwrap();
        }
        ranges
    });
    let generation = prepared.generation;
    let result = run_resolved(live.clone(), prepared, &f.dir, 2, true, http, Some(Arc::new(download)));
    finish_run(live.clone(), generation, &f.dir, result);
    let mut ranges = worker.join().unwrap();
    ranges.sort_unstable();
    assert_eq!(ranges, [(0, 0), (12, 49), (58, 99)]);
    let t = live.lock().unwrap();
    assert_eq!(t.status, "complete", "{}", t.error);
    assert_eq!(fs::read(&t.output_path).unwrap(), vec![7; 100]);
}

#[test]
fn range_probe_distinguishes_status_invalid_ranges_and_file_size() {
    let http = Client::builder().no_proxy().timeout(Duration::from_secs(4)).build().unwrap();
    for (code, range, len, reason) in [
        (200, None, 100, "未按请求返回分段"),
        (429, None, 10, "HTTP 429"),
        (503, None, 10, "HTTP 503"),
        (206, None, 1, "分段范围无效"),
        (206, Some("bytes 1-1/100"), 1, "分段范围无效"),
        (206, Some("bytes 0-0/100"), 2, "分段长度或编码异常"),
        (206, Some("bytes 0-0/101"), 1, "原任务 100 字节，服务器返回 101 字节"),
    ] {
        let server = Server::http("127.0.0.1:0").unwrap();
        let url = format!("http://{}/probe", server.server_addr());
        let worker = thread::spawn(move || {
            let request = server.recv_timeout(Duration::from_secs(3)).unwrap().unwrap();
            let mut response = Response::from_data(vec![0; len]).with_status_code(code);
            if let Some(value) = range {
                response = response.with_header(Header::from_bytes("Content-Range", value).unwrap());
            }
            request.respond(response).unwrap();
        });
        let response = http.get(url).header(RANGE, "bytes=0-0").send().unwrap();
        let error = resume::check_probe(&response, 100).unwrap_err();
        assert!(error.contains(reason), "{error}");
        assert_eq!(error.contains("大小不一致"), range == Some("bytes 0-0/101"));
        worker.join().unwrap();
    }
}

fn verify_candidate(strong: bool, corrupt: bool, direct: bool) {
    let mut f = Fixture::new();
    let submitted = if direct { f.direct(&direct_params(DIRECT)) } else { f.submit(&selection()) };
    assert_eq!(submitted.unwrap(), json!("http-test"));
    let live = f.tasks["http-test"].clone();
    let prepared = {
        let mut task = live.lock().unwrap();
        // Simulate a restart while the proposed share was waiting in the queue.
        let saved = fs::read_to_string(f.dir.join("http-test.json")).unwrap();
        assert!(!saved.contains("mock-only"));
        if !direct || cfg!(windows) {
            *task = serde_json::from_str(&saved).unwrap();
        }
        assert_eq!(task.status, "waiting");
        assert_eq!(task.generation, 5);
        assert!(task.pending_quark.is_some());
        assert_eq!(task.source, ORIGINAL);
        let report = summary(&task);
        assert_eq!(report["sourceUrl"], ORIGINAL);
        assert!(!report.to_string().contains("fresh-file-token"));
        assert!(!report.to_string().contains("fresh-share-token"));
        assert!(!status(&task).to_string().contains("mock-only"));
        task.status = "active".into();
        task.clone()
    };
    let server = Server::http("127.0.0.1:0").unwrap();
    let download = quark::Download::with_headers(
        format!("http://{}/selected", server.server_addr())
            .parse()
            .unwrap(),
        (!direct).then(|| "test=fixture".into()),
        "test-agent",
        "https://pan.quark.cn/".into(),
    );
    let worker = thread::spawn(move || {
        let mut ranges = vec![];
        while let Some(req) = server.recv_timeout(Duration::from_secs(3)).unwrap() {
            let header = |key: &'static str| {
                req.headers()
                    .iter()
                    .find(|h| h.field.equiv(key))
                    .map(|h| h.value.as_str())
            };
            assert_eq!(req.url(), "/selected");
            assert_eq!(header("Cookie"), (!direct).then_some("test=fixture"));
            let (a, b) = header("Range")
                .unwrap()
                .strip_prefix("bytes=")
                .unwrap()
                .split_once('-')
                .unwrap();
            let (a, b) = (a.parse::<usize>().unwrap(), b.parse::<usize>().unwrap());
            if strong && b > 0 {
                assert_eq!(header("If-Range"), Some("\"v1\""));
            }
            ranges.push((a, b));
            let mut data = vec![7; b - a + 1];
            if corrupt && (a..=b).contains(&57) {
                data[57 - a] = 9;
            }
            let mut response = Response::from_data(data)
                .with_status_code(206)
                .with_header(
                    Header::from_bytes("Content-Range", format!("bytes {a}-{b}/100")).unwrap(),
                );
            if strong {
                // The same ETag on a different object cannot identify its bytes.
                response = response.with_header(Header::from_bytes("ETag", "\"v1\"").unwrap());
            }
            req.respond(response).unwrap();
            if ranges.len() == (if !strong { 2 } else if corrupt { 3 } else { 5 }) {
                break;
            }
        }
        ranges
    });
    let http = Client::builder()
        .no_proxy()
        .resolve("pan.quark.cn", "127.0.0.1:1".parse().unwrap())
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    let generation = prepared.generation;
    if direct {
        let signed = quark_replacement::resolve(&prepared, &http, &f.dir).unwrap().unwrap();
        assert_eq!(signed.url(), DIRECT);
        let request = signed.request(&http).build().unwrap();
        assert!(!request.headers().contains_key("cookie"));
        assert_eq!(request.headers()[REFERER], "https://pan.quark.cn/");
    }
    let result = run_resolved(live.clone(), prepared, &f.dir, 2, true, http, Some(Arc::new(download)));
    finish_run(live.clone(), generation, &f.dir, result);
    let mut ranges = worker.join().unwrap();
    let saved: Task = serde_json::from_slice(&fs::read(f.dir.join("http-test.json")).unwrap()).unwrap();
    let task = live.lock().unwrap();
    assert_eq!(saved.status, task.status, "{}", task.error);
    assert_eq!(saved.source, task.source);
    assert_eq!(saved.completed, task.completed);
    assert!(task.pending_quark.is_none() && saved.pending_quark.is_none());
    assert!(saved.quark_direct.is_none() && task.quark_direct.is_none());
    if strong {
        assert_eq!(&ranges[..3], &[(0, 0), (0, 11), (50, 57)]);
        if !corrupt {
            ranges[3..].sort_unstable();
            assert_eq!(&ranges[3..], &[(12, 49), (58, 99)]);
        }
    } else {
        assert_eq!(ranges, [(0, 0), (0, 99)]);
    }
    if corrupt {
        let bytes = fs::read(&task.part_path).unwrap();
        assert_eq!(&bytes[..12], &[7; 12]);
        assert_eq!(&bytes[50..58], &[7; 8]);
        assert_eq!(task.status, "error");
        assert!(!task.source_conflict);
        assert!(task.error.contains("不一致"), "{}", task.error);
        assert_eq!(task.completed, 20);
        assert_eq!(task.source, ORIGINAL);
        assert_eq!(task.quark_file.as_ref().unwrap().id, "file-1");
        assert!(!Path::new(&task.output_path).exists());
    } else {
        assert_eq!(task.status, "complete", "{}", task.error);
        assert_eq!(task.source, if direct { ORIGINAL } else { REPLACEMENT });
        assert_eq!(task.quark_file.as_ref().unwrap().id, if direct { "file-1" } else { "other-file" });
        assert_eq!(task.filename, "movie.mkv");
        assert_eq!(task.completed, 100);
        assert_eq!(fs::read(&task.output_path).unwrap(), vec![7; 100]);
    }
}

#[test]
fn another_share_with_the_same_etag_must_match_all_saved_ranges() {
    verify_candidate(true, false, false);
    verify_candidate(true, true, false);
}

#[test]
fn a_share_without_a_strong_tag_must_match_in_one_response() {
    verify_candidate(false, false, false);
    verify_candidate(false, true, false);
}

#[test]
fn signed_direct_bypasses_share_api_but_checks_every_saved_extent() {
    for strong in [true, false] {
        verify_candidate(strong, false, true);
        verify_candidate(strong, true, true);
    }
}

fn skip_replacement(direct: bool, strong: bool) -> Fixture {
    let mut f = Fixture::new();
    if direct {
        f.direct(&direct_params(DIRECT)).unwrap();
    } else {
        f.submit(&selection()).unwrap();
    }
    let live = f.tasks["http-test"].clone();
    let mut t = live.lock().unwrap();
    t.status = "active".into();
    let old = t.generation;
    assert!(!resume::can_skip(&t));
    let (phase, total) = if strong { ("remote", 20) } else { ("stream", 100) };
    t.verification.comparison_tag = strong.then(|| "\"v2\"".into());
    verification::report(&mut t, phase, 1, total, Instant::now());
    assert_eq!(summary(&t)["canSkipRemoteVerification"], true);
    assert!(resume::skip_current(&mut t, old - 1, &f.dir, &mut f.queue).is_err());
    resume::skip_current(&mut t, old, &f.dir, &mut f.queue).unwrap();
    assert_eq!(t.generation, old + 1);
    assert_eq!(t.verification.comparison_tag.as_deref(), strong.then_some("\"v2\""));
    assert_eq!(t.status, "active");
    assert!(!resume::can_skip(&t));
    assert_eq!(t.completed, 20);
    assert_eq!(t.source, ORIGINAL);
    drop(t);
    finish_run(live.clone(), old, &f.dir, Err(resume::CONFLICT.into()));
    assert!(live.lock().unwrap().pending_quark.is_some());
    let saved: Task = serde_json::from_slice(&fs::read(f.dir.join("http-test.json")).unwrap()).unwrap();
    assert!(saved.pending_quark.is_some());
    assert!(matches!(saved.remote_check, resume::RemoteCheck::Required));
    f
}

#[test]
fn explicit_quark_skip_reprobes_and_downloads_only_gaps_for_this_run() {
    for (direct, strong) in [(false, true), (true, false), (false, false), (true, true)] {
        let f = skip_replacement(direct, strong);
        let live = f.tasks["http-test"].clone();
        let prepared = live.lock().unwrap().clone();
        let generation = prepared.generation;
        let checkpoint = f.dir.join("http-test.json");
        let server = Server::http("127.0.0.1:0").unwrap();
        let download = quark::Download::with_headers(
            format!("http://{}/skip", server.server_addr()).parse().unwrap(),
            None, "test-agent", "https://pan.quark.cn/".into(),
        );
        let worker = thread::spawn(move || {
            let mut ranges = vec![];
            for i in 0..3 {
                let req = server.recv_timeout(Duration::from_secs(3)).unwrap().unwrap();
                let header = |name: &'static str| req.headers().iter()
                    .find(|h| h.field.equiv(name)).map(|h| h.value.as_str());
                let (start, end) = header("Range").unwrap().strip_prefix("bytes=").unwrap()
                    .split_once('-').unwrap();
                let (start, end) = (start.parse::<usize>().unwrap(), end.parse::<usize>().unwrap());
                if i == 0 {
                    assert_eq!((start, end), (0, 0));
                } else {
                    assert!(matches!((start, end), (12, 49) | (58, 99)));
                    assert_eq!(header("If-Range"), strong.then_some("\"v2\""));
                }
                if i == 1 {
                    // Shutdown after accepting the new source must require a fresh
                    // comparison. Its ETag cannot vouch for the old saved bytes.
                    let saved: Task = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
                    assert!(saved.pending_quark.is_none());
                    assert!(saved.quark_recheck);
                    assert!(saved.validator.is_none());
                    assert!(matches!(saved.remote_check, resume::RemoteCheck::Required));
                }
                ranges.push((start, end));
                let mut response = Response::from_data(vec![7; end - start + 1])
                    .with_status_code(206)
                    .with_header(Header::from_bytes("Content-Range", format!("bytes {start}-{end}/100")).unwrap());
                if strong {
                    response = response.with_header(Header::from_bytes("ETag", "\"v2\"").unwrap());
                }
                req.respond(response).unwrap();
            }
            ranges
        });
        let http = Client::builder().no_proxy().timeout(Duration::from_secs(4)).build().unwrap();
        let result = run_resolved(live.clone(), prepared, &f.dir, 2, true, http, Some(Arc::new(download)));
        finish_run(live.clone(), generation, &f.dir, result);
        let mut ranges = worker.join().unwrap();
        ranges.sort_unstable();
        assert_eq!(ranges, [(0, 0), (12, 49), (58, 99)]);
        let t = live.lock().unwrap();
        assert_eq!(t.status, "complete", "{}", t.error);
        assert_eq!(t.source, if direct { ORIGINAL } else { REPLACEMENT });
        assert_eq!(fs::read(&t.output_path).unwrap(), vec![7; 100]);
    }
}

#[test]
fn skipped_quark_comparison_still_rejects_invalid_probe_without_touching_progress() {
    for (direct, code, range) in [
        (true, 200, None),
        (false, 206, Some("bytes 0-0/101")),
        (true, 206, Some("bytes 1-1/100")),
        // Correct range and length but the strong version disappeared.
        (false, 206, Some("bytes 0-0/100")),
        (false, 412, None),
    ] {
        let f = skip_replacement(direct, true);
        let live = f.tasks["http-test"].clone();
        let mut prepared = live.lock().unwrap().clone();
        let before = fs::read(&prepared.part_path).unwrap();
        let server = Server::http("127.0.0.1:0").unwrap();
        let download = quark::Download::with_headers(
            format!("http://{}/invalid", server.server_addr()).parse().unwrap(),
            None, "test-agent", "https://pan.quark.cn/".into(),
        );
        let worker = thread::spawn(move || {
            let req = server.recv_timeout(Duration::from_secs(3)).unwrap().unwrap();
            let mut response = Response::from_data(vec![7]).with_status_code(code);
            if let Some(value) = range {
                response = response.with_header(Header::from_bytes("Content-Range", value).unwrap());
            }
            req.respond(response).unwrap();
        });
        let http = Client::builder().no_proxy().timeout(Duration::from_secs(4)).build().unwrap();
        let error = probe(&live, &mut prepared, &http, Some(&download)).unwrap_err();
        finish_run(live.clone(), prepared.generation, &f.dir, Err(error));
        worker.join().unwrap();
        let saved: Task = serde_json::from_slice(&fs::read(f.dir.join("http-test.json")).unwrap()).unwrap();
        assert_eq!(saved.status, "error");
        assert_eq!(saved.source, ORIGINAL);
        assert_eq!(saved.completed, 20);
        assert_eq!(saved.validator.as_deref(), Some("\"v1\""));
        assert!(saved.pending_quark.is_none() && saved.quark_direct.is_none());
        assert_eq!(fs::read(&saved.part_path).unwrap(), before);
    }
}

#[test]
fn resumed_quark_task_must_compare_again_after_an_interrupted_skip() {
    let f = Fixture::new();
    let live = f.tasks["http-test"].clone();
    let mut prepared = {
        let mut t = live.lock().unwrap();
        t.status = "active".into();
        t.validator = None;
        t.quark_recheck = true;
        t.remote_check = resume::RemoteCheck::Skipped(Some("\"v2\"".into()));
        save(&t, &f.dir).unwrap();
        *t = serde_json::from_slice(&fs::read(f.dir.join("http-test.json")).unwrap()).unwrap();
        t.clone()
    };
    let before = fs::read(&prepared.part_path).unwrap();
    let server = Server::http("127.0.0.1:0").unwrap();
    let download = quark::Download::with_headers(
        format!("http://{}/resume", server.server_addr()).parse().unwrap(),
        None, "test-agent", "https://pan.quark.cn/".into(),
    );
    let worker = thread::spawn(move || {
        for end in [0, 11] {
            let req = server.recv_timeout(Duration::from_secs(3)).unwrap().unwrap();
            let value = req.headers().iter().find(|h| h.field.equiv("Range")).unwrap().value.as_str();
            assert_eq!(value, format!("bytes=0-{end}"));
            req.respond(Response::from_data(vec![9; end + 1]).with_status_code(206)
                .with_header(Header::from_bytes("Content-Range", format!("bytes 0-{end}/100")).unwrap())
                .with_header(Header::from_bytes("ETag", "\"v2\"").unwrap())).unwrap();
        }
    });
    let http = Client::builder().no_proxy().timeout(Duration::from_secs(4)).build().unwrap();
    let error = probe(&live, &mut prepared, &http, Some(&download)).unwrap_err();
    worker.join().unwrap();
    assert_eq!(error, resume::CONFLICT);
    assert_eq!(prepared.completed, 20);
    assert_eq!(fs::read(&prepared.part_path).unwrap(), before);
}
