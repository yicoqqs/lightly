//! HTTP parallelism is per generation. A lane can retire between requests
//! without rebuilding the task, unmapping a range, or invalidating a preview.
use super::*;
use std::sync::mpsc;

const SAMPLE: Duration = Duration::from_secs(2);

#[derive(Clone, Default)]
pub(super) struct Control {
    pub(super) target: usize,
    pub(super) reason: &'static str,
    cooldown: u8,
    pressure_hold: u8,
    pub(super) retire_on_read: bool,
    // Target and measured throughput just before the last growth experiment.
    probe: Option<(usize, u64)>,
    errors: usize,
    peer_bps: u64,
    slow: Option<usize>,
    reassigned: Vec<usize>,
}

fn ceiling(maximum: usize, limit: u64) -> usize {
    if limit == 0 {
        maximum
    } else {
        // Many contenders at a low shared rate mostly queue on the limiter.
        maximum
            .min(limit.div_ceil(MIN_ELASTIC_BLOCK) as usize)
            .max(1)
    }
}

impl Control {
    fn new(maximum: usize, limit: u64) -> Self {
        let cap = ceiling(maximum, limit);
        Self {
            target: cap.min(4),
            reason: if maximum == 1 {
                "单连接"
            } else if cap < maximum {
                "全局限速"
            } else {
                "初始并发"
            },
            ..Self::default()
        }
    }

    pub(super) fn reassignments(&self) -> usize {
        self.reassigned.len()
    }

    pub(super) fn should_reassign(&self, t: &Task, index: usize) -> bool {
        if self.slow != Some(index) {
            return false;
        }
        let s = &t.segments[index];
        s.end - s.start + 1 - s.done >= MIN_TAIL_BLOCK && t.preview_request.is_none()
    }

    pub(super) fn record(
        &mut self,
        d: &ConnectionDiagnostic,
        result: &Result<SegmentOutcome, String>,
    ) {
        if self.slow == Some(d.segment) {
            self.slow = None;
        }
        match result {
            Ok(SegmentOutcome::Reassigned) => self.reassigned.push(d.segment),
            Ok(SegmentOutcome::Finished)
                if d.http_status == Some(206) && d.written_bytes >= MIN_TAIL_BLOCK =>
            {
                // Include connection setup: restarting a small tail only helps
                // if a fresh connection can actually finish it sooner.
                let bps =
                    (d.written_bytes as f64 / d.started.elapsed().as_secs_f64().max(0.01)) as u64;
                self.peer_bps = if self.peer_bps == 0 {
                    bps
                } else {
                    (3 * self.peer_bps + bps) / 4
                };
            }
            Err(_) => {
                self.errors += 1;
                let busy = matches!(d.http_status, Some(429 | 503));
                if (busy || self.errors >= self.target.div_ceil(2).max(2))
                    && self.pressure_hold == 0
                {
                    self.target = self.target.div_ceil(2);
                    self.retire_on_read = false;
                    self.reason = if busy {
                        "服务器繁忙，降低并发"
                    } else {
                        "连续请求失败，降低并发"
                    };
                    self.probe = None;
                    self.cooldown = 4;
                    // One burst can reject all concurrent requests. Count it
                    // as a single pressure event across two sample windows.
                    self.pressure_hold = 2;
                }
            }
            _ => {}
        }
    }

    fn sample(&mut self, maximum: usize, limit: u64, bps: u64, saturated: bool) {
        let cap = ceiling(maximum, limit);
        self.pressure_hold = self.pressure_hold.saturating_sub(1);
        let errors = std::mem::take(&mut self.errors);
        if self.target > cap {
            self.target = cap;
            self.probe = None;
            self.reason = "全局限速";
            self.retire_on_read = true;
        }
        if self.cooldown > 0 {
            self.cooldown -= 1;
            return;
        }
        if !saturated || bps == 0 || errors > 0 {
            return;
        }
        if limit > 0 && bps >= limit.saturating_mul(9) / 10 {
            self.probe = None;
            self.reason = "已接近限速";
            return;
        }
        if let Some((previous, baseline)) = self.probe.take() {
            // Revert experiments that don't buy at least 10% throughput.
            if bps < baseline.saturating_add(baseline / 10) {
                self.target = previous.min(cap);
                self.retire_on_read = false;
                self.cooldown = 5;
                self.reason = "增加连接未提速，恢复原并发";
                return;
            }
        }
        if self.target < cap {
            self.probe = Some((self.target, bps));
            self.retire_on_read = false;
            self.target = (self.target + self.target.min(8)).min(cap);
            self.reason = "测试更高并发";
        } else {
            self.reason = if cap < maximum {
                "全局限速"
            } else {
                "达到连接上限"
            };
        }
    }
}

fn select_slow(t: &Task, now: Instant) -> Option<usize> {
    let control = &t.scheduler;
    if control.reassignments() >= t.connections.saturating_mul(2).min(32)
        || control.target < 2
        || control.peer_bps == 0
        || t.preview_request.is_some()
    {
        return None;
    }
    t.diagnostics
        .iter()
        .filter_map(|(&i, d)| {
            // A spurious low one-second sample is not enough. Require a slow
            // lifetime average and several seconds of work left at this rate.
            let age = now.saturating_duration_since(d.started);
            if d.http_status != Some(206) || age < SAMPLE || control.reassigned.contains(&i) {
                return None;
            }
            let s = &t.segments[i];
            let remaining = s.end - s.start + 1 - s.done;
            let bps = (d.written_bytes as f64 / age.as_secs_f64()) as u64;
            (remaining >= MIN_TAIL_BLOCK
                && remaining > bps.saturating_mul(2)
                && bps < control.peer_bps / 5
                && d.speed < control.peer_bps / 4)
                .then_some((bps, i))
        })
        .min()
        .map(|(_, i)| i)
}

fn next(t: &mut Task, pending: &mut VecDeque<usize>) -> Result<Option<usize>, String> {
    let Some(index) = preview::take_priority(t, pending).or_else(|| pending.pop_front()) else {
        return Ok(None);
    };
    if t.range_supported {
        let workers = t.scheduler.target as u64;
        let startup = (t.total / (workers * 4)).max(1024 * 1024);
        let segment = &t.segments[index];
        let first = segment.start + segment.done;
        let remaining = segment.end - first + 1;
        let limit = t
            .http_limit
            .lock()
            .map_err(|e| e.to_string())?
            .bytes_per_second;
        let block = elastic_block_size(remaining, workers, startup, t.speed, limit);
        if block < remaining {
            let suffix = Segment {
                start: first + block,
                end: segment.end,
                done: 0,
            };
            t.segments[index].end = suffix.start - 1;
            pending.push_front(t.segments.len());
            t.segments.push(suffix);
        }
    }
    Ok(Some(index))
}

fn work(
    task: &Shared,
    generation: u64,
    pending: &Mutex<VecDeque<usize>>,
    lane: usize,
    transfer: &impl Fn(usize, usize) -> Result<SegmentOutcome, String>,
) -> Result<(), String> {
    loop {
        let index = {
            let mut queue = pending.lock().map_err(|e| e.to_string())?;
            let mut t = task.lock().map_err(|e| e.to_string())?;
            if t.generation != generation || t.status != "active" || lane >= t.scheduler.target {
                return Ok(());
            }
            next(&mut t, &mut queue)?
        };
        let Some(index) = index else {
            return Ok(());
        };
        match transfer(lane, index)? {
            SegmentOutcome::Finished => {}
            SegmentOutcome::Yielded => {
                pending.lock().map_err(|e| e.to_string())?.push_front(index);
            }
            SegmentOutcome::Reassigned | SegmentOutcome::Retired => {
                // The previous request and its writer are gone before a new
                // owner can claim the suffix at start + done.
                pending.lock().map_err(|e| e.to_string())?.push_front(index);
                // Notify the coordinator even if the other lanes already
                // finished. It can split a long tail over idle lanes.
                return Ok(());
            }
        }
    }
}

// Wake the coordinator on exit (including panic), avoiding a sample-window
// delay at completion or an idle operating-system thread per configured lane.
struct Finished(usize, mpsc::Sender<usize>);
impl Drop for Finished {
    fn drop(&mut self) {
        let _ = self.1.send(self.0);
    }
}

pub(super) fn run(
    task: &Shared,
    generation: u64,
    worker_limit: usize,
    transfer: impl Fn(usize, usize) -> Result<SegmentOutcome, String> + Sync,
) -> Result<(), String> {
    let (maximum, pending, mut previous) = {
        let mut t = task.lock().map_err(|e| e.to_string())?;
        if t.generation != generation || t.status != "active" {
            return Ok(());
        }
        let pending = t
            .segments
            .iter()
            .enumerate()
            .filter_map(|(i, s)| (t.total == 0 || s.done < s.end - s.start + 1).then_some(i))
            .collect::<VecDeque<_>>();
        if pending.is_empty() {
            return Ok(());
        }
        let maximum = if t.range_supported {
            let useful = t
                .total
                .saturating_sub(t.completed)
                .div_ceil(MIN_TAIL_BLOCK)
                .max(pending.len() as u64);
            t.connections.clamp(1, worker_limit).min(useful as usize)
        } else {
            1
        };
        let rate = t
            .http_limit
            .lock()
            .map_err(|e| e.to_string())?
            .bytes_per_second;
        t.scheduler = Control::new(maximum, rate);
        (maximum, Mutex::new(pending), t.completed)
    };
    let mut sampled = Instant::now();
    let (tx, rx) = mpsc::channel();
    thread::scope(|scope| {
        let mut workers = HashMap::new();
        let mut failure = None;
        let pending = &pending;
        let transfer = &transfer;
        loop {
            let target = {
                let queue = pending.lock().map_err(|e| e.to_string())?;
                let mut t = task.lock().map_err(|e| e.to_string())?;
                if t.generation != generation || t.status != "active" || failure.is_some() {
                    sampled = Instant::now();
                    0
                } else {
                    let now = Instant::now();
                    let elapsed = now.duration_since(sampled);
                    if elapsed >= SAMPLE {
                        let bps = (t.completed.saturating_sub(previous) as f64
                            / elapsed.as_secs_f64()) as u64;
                        sampled = now;
                        previous = t.completed;
                        let rate = t
                            .http_limit
                            .lock()
                            .map_err(|e| e.to_string())?
                            .bytes_per_second;
                        let saturated = !queue.is_empty() && workers.len() >= t.scheduler.target;
                        t.scheduler.sample(maximum, rate, bps, saturated);
                        if rate != 0 {
                            t.scheduler.slow = None;
                        } else if t.scheduler.slow.is_none() {
                            t.scheduler.slow = select_slow(&t, now);
                        }
                    }
                    if queue.is_empty() {
                        0
                    } else {
                        let useful = t
                            .total
                            .saturating_sub(t.completed)
                            .div_ceil(MIN_TAIL_BLOCK)
                            .max(queue.len() as u64);
                        t.scheduler.target.min(useful as usize)
                    }
                }
            };
            for lane in 0..target {
                if workers.len() >= target {
                    break;
                }
                if workers.contains_key(&lane) {
                    continue;
                }
                // Lane zero is reserved for each task. Every extra worker
                // needs a process-wide permit and returns it on retirement.
                let permit = if lane == 0 {
                    None
                } else if let Some(p) = WorkerPermit::try_claim() {
                    Some(p)
                } else {
                    break;
                };
                let tx = tx.clone();
                match thread::Builder::new().spawn_scoped(scope, move || {
                    let _done = Finished(lane, tx);
                    let _permit = permit;
                    work(task, generation, pending, lane, transfer)
                }) {
                    Ok(handle) => {
                        workers.insert(lane, handle);
                    }
                    Err(e) if workers.is_empty() => return Err(format!("无法创建下载线程：{e}")),
                    Err(_) => break,
                }
            }
            if workers.is_empty() {
                break;
            }
            let delay = SAMPLE.saturating_sub(sampled.elapsed());
            let Ok(lane) = rx.recv_timeout(delay) else {
                continue;
            };
            let Some(handle) = workers.remove(&lane) else {
                continue;
            };
            if let Err(error) = handle
                .join()
                .unwrap_or_else(|_| Err("下载线程异常退出".into()))
            {
                let mut t = task.lock().map_err(|e| e.to_string())?;
                if t.generation == generation && t.status == "active" {
                    t.status = "error".into();
                    if error == resume::CHANGED {
                        t.single_response = true;
                    }
                    t.speed = 0;
                    t.error = error.clone();
                }
                failure.get_or_insert(error);
            }
        }
        failure.map_or(Ok(()), Err)
    })
}
#[cfg(test)]
mod tests {
    use super::*;

    fn diagnostic(index: usize, status: u16) -> ConnectionDiagnostic {
        let now = Instant::now();
        ConnectionDiagnostic {
            segment: index,
            attempt: 1,
            phase: String::new(),
            http_status: Some(status),
            header_wait_ms: Some(20),
            bytes: MIN_TAIL_BLOCK,
            speed: 16 * 1024,
            final_url: None,
            remote_address: None,
            protocol: None,
            peak_speed: 16 * 1024,
            written_bytes: MIN_TAIL_BLOCK,
            read_us: 0,
            write_lock_wait_us: 0,
            write_us: 0,
            read_calls: 1,
            phase_started: now,
            previous_bytes: 0,
            started: now,
            last_data: now,
        }
    }

    #[test]
    fn probes_only_while_busy_and_rolls_back_when_extra_lanes_do_not_help() {
        let mut ctl = Control::new(12, 0);
        assert_eq!(ctl.target, 4);
        ctl.sample(12, 0, 1000, false);
        assert_eq!(ctl.target, 4);
        ctl.sample(12, 0, 1000, true);
        assert_eq!(ctl.target, 8);
        ctl.sample(12, 0, 1500, true);
        assert_eq!(ctl.target, 12);
        ctl.sample(12, 0, 1540, true);
        assert_eq!(ctl.target, 8);
        assert!(!ctl.retire_on_read);
        // One noisy sample must not immediately restart probing.
        ctl.sample(12, 0, 1999, true);
        assert_eq!(ctl.target, 8);
        ctl.sample(12, MIN_ELASTIC_BLOCK, 123, true);
        assert_eq!(ctl.target, 1);
        assert!(ctl.retire_on_read);
        assert_eq!(Control::new(1, 0).target, 1);
    }

    #[test]
    fn server_pressure_halves_once_per_burst_and_recovers() {
        let mut ctl = Control::new(32, 0);
        for code in [429, 503, 503, 429] {
            ctl.record(&diagnostic(0, code), &Err("busy".into()));
        }
        assert_eq!(ctl.target, 2);
        for _ in 0..4 {
            ctl.sample(32, 0, 1200, true);
            assert_eq!(ctl.target, 2);
        }
        ctl.sample(32, 0, 1200, true);
        assert_eq!(ctl.target, 4);
    }

    #[test]
    fn slow_tail_needs_evidence_and_cannot_churn() {
        let mut t = crate::diagnostic_tests::expired_share(Path::new("unused"));
        t.scheduler = Control::new(4, 0);
        t.segments = vec![Segment {
            start: 0,
            end: MAX_ELASTIC_BLOCK - 1,
            done: MIN_TAIL_BLOCK,
        }];
        let d = diagnostic(0, 206);
        let start = d.started;
        t.diagnostics.insert(0, d);
        assert_eq!(select_slow(&t, start + SAMPLE), None);
        t.scheduler.peer_bps = 1024 * 1024;
        assert_eq!(select_slow(&t, start), None);
        assert_eq!(select_slow(&t, start + SAMPLE), Some(0));
        t.scheduler.slow = Some(0);
        assert!(t.scheduler.should_reassign(&t, 0));
        t.scheduler
            .record(&t.diagnostics[&0], &Ok(SegmentOutcome::Reassigned));
        assert_eq!(select_slow(&t, start + SAMPLE + SAMPLE), None);
        assert_eq!(t.scheduler.reassignments(), 1);
    }

    #[test]
    fn replacement_workers_only_claim_the_unwritten_suffix() {
        let mut t = crate::diagnostic_tests::expired_share(Path::new("unused"));
        t.status = "active".into();
        t.total = 8 * 1024 * 1024;
        t.completed = 0;
        t.segments = vec![Segment {
            start: 0,
            end: t.total - 1,
            done: 0,
        }];
        let generation = t.generation;
        let task = Arc::new(Mutex::new(t));
        let intervals = Mutex::new(Vec::new());
        run(&task, generation, 3, |lane, index| {
            assert!(lane < 3);
            let mut t = task.lock().unwrap();
            let seg = &mut t.segments[index];
            let start = seg.start + seg.done;
            let interrupt = start == 0;
            let end = if interrupt {
                MIN_TAIL_BLOCK
            } else {
                seg.end + 1
            };
            intervals.lock().unwrap().push((start, end));
            seg.done += end - start;
            t.completed += end - start;
            Ok(if interrupt {
                SegmentOutcome::Reassigned
            } else {
                SegmentOutcome::Finished
            })
        })
        .unwrap();
        let mut ranges = intervals.into_inner().unwrap();
        ranges.sort_unstable();
        assert_eq!(ranges[0], (0, MIN_TAIL_BLOCK));
        assert!(ranges.windows(2).all(|p| p[0].1 == p[1].0));
        let t = task.lock().unwrap();
        assert_eq!(t.total, t.completed);
        assert_eq!(ranges.last().unwrap().1, t.total);
    }
}
