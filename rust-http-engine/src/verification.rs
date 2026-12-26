//! Local verification is independent from remote identity and final publication.
//! A checkpoint stamp is only a scheduling hint, never proof of file content.
use super::*;
use std::collections::BTreeMap;

#[derive(Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Mode {
    #[default]
    Smart,
    Strict,
}

impl Mode {
    pub(super) fn load(dir: &Path) -> Self {
        fs::read(dir.join("http-verification"))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    pub(super) fn set(&mut self, params: &[Value], dir: &Path) -> Result<Value, String> {
        let [value] = params else {
            return Err("请选择智能校验或严格校验".into());
        };
        let mode = serde_json::from_value(value.clone()).map_err(|_| "无效的 HTTP 续传校验模式")?;
        if *self != mode {
            // Queued work can start before the UI reconnects to a new engine.
            let tmp = dir.join("http-verification.tmp");
            fs::write(&tmp, value.to_string())
                .and_then(|_| fs::rename(tmp, dir.join("http-verification")))
                .map_err(|e| e.to_string())?;
            *self = mode;
        }
        Ok(value.clone())
    }
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Stamp {
    len: u64,
    modified: SystemTime,
    completed: u64,
}

fn stamp(t: &Task) -> Option<Stamp> {
    let m = fs::symlink_metadata(&t.part_path).ok()?;
    if !m.is_file() {
        return None;
    }
    Some(Stamp {
        len: m.len(),
        modified: m.modified().ok()?,
        completed: t.completed,
    })
}

// Updating just the URL in the footer preserves an existing smart checkpoint.
// Never mark a file changed outside the engine as verified.
pub(super) fn prepare_partial(t: &mut Task, options: Option<&Value>) -> Result<(), String> {
    let cached = t.local_stamp.is_some() && t.local_stamp == stamp(t);
    portable::prepare(t, options)?;
    if cached {
        t.local_stamp = stamp(t);
    }
    Ok(())
}

// Called with exclusive disk access, after writing any portable footer.
pub(super) fn checkpoint(t: &mut Task) {
    if t.verification.cacheable && !t.checksums.is_empty() && t.verification.pending.is_empty() {
        t.local_stamp = stamp(t);
    }
    t.verification.cacheable = false;
}

#[derive(Clone, Default)]
pub(super) struct State {
    pub mode: Mode,
    pub phase: &'static str,
    pub checked: u64,
    pub total: u64,
    pub speed: u64,
    pub eta: Option<u64>,
    pub reused: u64,
    pub background: u64,
    pub interrupted: bool,
    pub repairing: bool,
    // Runtime only. Covers the verified ranges before any remote comparison
    // writes. Only skip_current can transfer this to its replacement worker.
    pub local_check: Option<Stamp>,
    // Runtime only: refuse a skip if the re-probe selects a different version.
    pub comparison_tag: Option<String>,
    cacheable: bool,
    // Old completed blocks only. Downloads always write disjoint gaps.
    pending: BTreeMap<u64, u64>,
}

impl State {
    pub fn begin(mode: Mode, interrupted: bool) -> Self {
        Self {
            mode,
            interrupted,
            ..Self::default()
        }
    }

    pub fn finish_phase(&mut self) {
        self.local_check = None;
        self.comparison_tag = None;
        self.phase = "";
        self.checked = 0;
        self.total = 0;
        self.speed = 0;
        self.eta = None;
    }

    pub fn preview_end(&self, offset: u64, end: u64) -> u64 {
        if self
            .pending
            .range(..=offset)
            .next_back()
            .is_some_and(|(start, len)| offset < start + len)
        {
            return offset;
        }
        self.pending
            .range(offset..)
            .next()
            .map_or(end, |(start, _)| end.min(*start))
    }
}

pub(super) fn detach(t: &mut Task) -> Result<(), String> {
    let cached =
        t.verification.mode == Mode::Smart && t.local_stamp.is_some() && t.local_stamp == stamp(t);
    portable::detach(t)?;
    // Removing the portable footer changes both length and modification time.
    // Check the new stamp again after the network probe.
    if cached || t.verification.repairing {
        t.verification.local_check = stamp(t);
    }
    Ok(())
}

pub(super) fn unchanged(t: &Task) -> bool {
    t.verification.local_check.is_some() && t.verification.local_check == stamp(t)
}

pub(super) fn check_local(t: &mut Task, shared: &Shared) -> Result<(), String> {
    let mut initial = stamp(t);
    let before = t.completed;
    integrity::check(t, shared, false)?;
    t.damaged_bytes = t.damaged_bytes.saturating_add(before - t.completed);
    // Dropping bad blocks changes the plan, not the on-disk file.
    if let Some(s) = &mut initial {
        s.completed = t.completed;
    }
    t.verification.local_check = initial.filter(|s| Some(s) == stamp(t).as_ref());
    Ok(())
}

// The caller holds the generation's I/O guard. A stream can write holes
// while comparing old ranges. Track just these writes, never their progress.
pub(super) fn write_gap(
    t: &mut Task,
    shared: &Shared,
    file: &mut fs::File,
    bytes: &[u8],
) -> Result<(), String> {
    let tracked = t.verification.local_check.is_some();
    let valid = tracked && unchanged(t);
    file.write_all(bytes).map_err(|e| e.to_string())?;
    if tracked {
        t.verification.local_check = if valid { stamp(t) } else { None };
        let mut live = shared.lock().map_err(|e| e.to_string())?;
        active(&live, t.generation)?;
        live.verification.local_check = t.verification.local_check.clone();
    }
    Ok(())
}

// A crash can leave partial writes at the advancing edge of each connection.
// The full final scan also checks older blocks even if timestamps were preserved.
pub(super) fn plan(t: &mut Task, strong_version: bool) {
    if unchanged(t) {
        t.verification.reused = t.completed;
        return;
    }
    let state = &mut t.verification;
    state.local_check = None;
    if !strong_version || t.completed >= t.total || t.single_response {
        return;
    }
    if state.interrupted {
        let mut edge = |end: u64| {
            if let Some((&offset, (len, _))) = t.checksums.range(..end).next_back() {
                state.pending.insert(offset, *len);
            }
        };
        for s in &t.segments {
            if s.done > 0 && s.done <= s.end - s.start {
                edge(s.start + s.done);
            }
        }
        edge(t.total);
    } else {
        state
            .pending
            .extend(t.checksums.iter().map(|(&off, (len, _))| (off, *len)));
    }
    state.background = state.pending.values().sum();
    state.reused = t.completed - state.background;
}

pub(super) fn report(t: &mut Task, phase: &'static str, checked: u64, total: u64, start: Instant) {
    let state = &mut t.verification;
    let elapsed = start.elapsed().as_secs_f64();
    state.phase = phase;
    state.checked = checked;
    state.total = total;
    state.speed = (checked as f64 / elapsed.max(0.001)) as u64;
    state.eta = (state.speed > 0 && elapsed >= 0.25)
        .then(|| total.saturating_sub(checked).div_ceil(state.speed));
    let percent = checked.saturating_mul(100) / total.max(1);
    let title = match phase {
        "local" => "正在校验本地分段",
        "background" => "后台校验",
        "final" => "正在校验完整文件",
        "remote" => "正在校验续传内容",
        _ => "正在校验并补齐文件",
    };
    let mut text = format!("{title} {percent}%");
    if state.speed != 0 {
        let kib = state.speed as f64 / 1024.0;
        if kib < 1024.0 {
            text.push_str(&format!(" · {kib:.1} KiB/s"));
        } else {
            text.push_str(&format!(" · {:.1} MiB/s", kib / 1024.0));
        }
    }
    if let Some(s) = state.eta.filter(|&s| s > 0) {
        let remaining = if s >= 3600 {
            format!("{} 小时 {} 分", s / 3600, s / 60 % 60)
        } else if s >= 60 {
            format!("{} 分 {} 秒", s / 60, s % 60)
        } else {
            format!("{s} 秒")
        };
        text.push_str(&format!(" · 预计剩余 {remaining}"));
    }
    t.integrity_status = text;
}

pub(super) fn start(t: &mut Task, mut state: State) -> integrity::Checksums {
    state.finish_phase();
    state.interrupted = false;
    state.repairing = false;
    state.cacheable = true;
    t.local_stamp = None;
    if t.completed == 0 {
        state.pending.clear();
        state.background = 0;
        state.reused = 0;
    }
    let work = state
        .pending
        .keys()
        .map(|&off| (off, t.checksums[&off].clone()))
        .collect();
    t.verification = state;
    work
}

fn active(t: &Task, generation: u64) -> Result<(), String> {
    if t.generation != generation || t.status != "active" {
        return Err("校验已取消".into());
    }
    Ok(())
}

fn scan(task: &Shared, generation: u64, work: &integrity::Checksums) -> Result<(), String> {
    let started = Instant::now();
    let (path, io, total) = {
        let mut live = task.lock().map_err(|e| e.to_string())?;
        active(&live, generation)?;
        let total = live.verification.background;
        report(&mut live, "background", 0, total, started);
        (live.part_path.clone(), live.io_lock.clone(), total)
    };
    let mut file = fs::File::open(path).map_err(|e| e.to_string())?;
    let mut data = Vec::new();
    let mut checked = 0;
    let mut last = started;
    let mut position = 0;
    for (&offset, (len, hash)) in work {
        {
            let _io = io.read().map_err(|e| e.to_string())?;
            {
                let mut live = task.lock().map_err(|e| e.to_string())?;
                active(&live, generation)?;
                // When the last gap finishes before this pass, hand the
                // remaining work to the mandatory whole-file scan.
                if live.completed == live.total {
                    live.verification.pending.clear();
                    live.verification.finish_phase();
                    live.integrity_status.clear();
                    return Ok(());
                }
            }
            if position != offset {
                file.seek(SeekFrom::Start(offset))
                    .map_err(|e| e.to_string())?;
            }
            data.resize(*len as usize, 0);
            file.read_exact(&mut data).map_err(|e| e.to_string())?;
        }
        let ok = integrity::matches(&data, hash);
        position = offset + len;
        checked += len;
        let mut live = task.lock().map_err(|e| e.to_string())?;
        active(&live, generation)?;
        if ok {
            live.verification.pending.remove(&offset);
        }
        if checked == total || last.elapsed() >= Duration::from_millis(200) {
            report(&mut live, "background", checked, total, started);
            last = Instant::now();
        }
    }
    let mut live = task.lock().map_err(|e| e.to_string())?;
    active(&live, generation)?;
    live.verification.finish_phase();
    live.integrity_status = if live.verification.pending.is_empty() {
        String::new()
    } else {
        "发现损坏分段，下载剩余内容后自动修复".into()
    };
    Ok(())
}

// Never rearrange live segment indices while scheduler workers hold them.
// Rebuild only after both sides have finished, from the current checksums.
pub(super) fn download(
    task: &Shared,
    generation: u64,
    work: integrity::Checksums,
    state_dir: &Path,
    run: impl Fn() -> Result<(), String>,
) -> Result<(), String> {
    if work.is_empty() {
        return run();
    }
    thread::scope(|scope| {
        let scan = thread::Builder::new()
            .spawn_scoped(scope, || scan(task, generation, &work))
            .map_err(|e| e.to_string())?;
        let result = run();
        let report = scan.join().map_err(|_| "后台校验线程退出，已保留进度")?;
        result?;
        report
    })?;
    {
        let io = task.lock().map_err(|e| e.to_string())?.io_lock.clone();
        let _io = io.write().map_err(|e| e.to_string())?;
        let mut t = task.lock().map_err(|e| e.to_string())?;
        active(&t, generation)?;
        if t.verification.pending.is_empty() {
            return Ok(());
        }
        if t.completed != t.total {
            return Err("下载文件长度不匹配".into());
        }
        integrity::validate(&t.segments, &t.checksums)?;
        for offset in t.verification.pending.keys() {
            if t.checksums.get(offset) != work.get(offset) {
                return Err("分段状态已改变，请重试".into());
            }
        }
        let mut segments = Vec::with_capacity(t.checksums.len());
        let mut damaged = 0;
        for (&start, (len, _)) in &t.checksums {
            let done = if t.verification.pending.contains_key(&start) {
                damaged += len;
                0
            } else {
                *len
            };
            segments.push(Segment {
                start,
                end: start + len - 1,
                done,
            });
        }
        for offset in std::mem::take(&mut t.verification.pending).keys() {
            t.checksums.remove(offset);
        }
        t.damaged_bytes = t.damaged_bytes.saturating_add(damaged);
        t.completed -= damaged;
        t.segments = segments;
        t.preview_request = None;
        t.speed_sample = Some((generation, t.completed, Instant::now()));
        t.integrity_status = "正在补下载损坏的分段".into();
        save(&t, state_dir)?;
    }
    run()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crash_checks_only_the_last_block_of_each_incomplete_range() {
        let mut t = crate::diagnostic_tests::expired_share(Path::new("unused"));
        t.verification = State::begin(Mode::Smart, true);
        for (pos, n) in [(0, 7), (7, 5), (50, 6), (56, 2)] {
            t.checksums
                .extend(integrity::Writer::new(pos).push(&vec![3; n]));
        }
        plan(&mut t, true);
        assert_eq!(t.verification.background, 7);
        assert_eq!(t.verification.reused, 13);
        assert_eq!(t.verification.preview_end(1, 12), 7);
        assert_eq!(t.verification.preview_end(9, 12), 9);
        assert_eq!(t.verification.preview_end(50, 58), 56);
        assert_eq!(t.verification.preview_end(60, 90), 90);
    }

    #[test]
    fn speed_eta_and_phase_are_separate_from_download_progress() {
        let mut t = crate::diagnostic_tests::expired_share(Path::new("unused"));
        let held = t.completed;
        report(
            &mut t,
            "background",
            1024 * 1024,
            128 * 1024 * 1024,
            Instant::now() - Duration::from_secs(1),
        );
        assert!(t.verification.speed > 0);
        assert!(t.verification.eta.is_some_and(|s| s >= 127));
        assert!(t.integrity_status.contains("预计剩余"));
        assert_eq!(t.completed, held);
        report(&mut t, "final", 0, 150, Instant::now());
        assert!(t.verification.eta.is_none());
        assert_eq!(t.verification.phase, "final");
        assert!(!t.integrity_status.contains("预计剩余"));
    }
}
