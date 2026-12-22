//! Local integrity records are computed from incoming bytes, before those bytes
//! become resumable. They detect damage in transit or on disk; remote identity
//! is still checked independently by probe/If-Range and any supplied file SHA.
use super::*;
use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine as _};
use ring::digest::{Context, SHA256};
use std::collections::BTreeMap;

const BLOCK: u64 = 4 * 1024 * 1024;
const BAD: &str = "分段校验记录与下载进度不符，已保留文件";

// offset -> (byte count, SHA-256). Keep the current prefix too, so pausing
// needs no second pass over a large file and interrupted requests can split.
pub(super) type Checksums = BTreeMap<u64, (u64, String)>;

pub(super) fn matches(data: &[u8], expected: &str) -> bool {
    STANDARD_NO_PAD.encode(ring::digest::digest(&SHA256, data).as_ref()) == expected
}

pub(super) struct Writer {
    begin: u64,
    used: u64,
    hash: Context,
}

impl Writer {
    pub(super) fn new(offset: u64) -> Self {
        Self {
            begin: offset,
            used: 0,
            hash: Context::new(&SHA256),
        }
    }

    pub(super) fn push(&mut self, mut input: &[u8]) -> Vec<(u64, (u64, String))> {
        let mut records = Vec::with_capacity(1);
        while !input.is_empty() {
            let n = input.len().min((BLOCK - self.used) as usize);
            self.hash.update(&input[..n]);
            input = &input[n..];
            self.used += n as u64;
            let digest = STANDARD_NO_PAD.encode(self.hash.clone().finish().as_ref());
            records.push((self.begin, (self.used, digest)));
            if self.used == BLOCK {
                *self = Self::new(self.begin + BLOCK);
            }
        }
        records
    }
}

// Validate the extent map before using any offsets from an imported file.
// Adjacent completed ranges may have been merged by the portable format.
pub(super) fn validate(parts: &[Segment], checksums: &Checksums) -> Result<(), String> {
    let mut runs: Vec<_> = parts.iter().filter(|p| p.done > 0).collect();
    runs.sort_unstable_by_key(|p| p.start);
    let mut hashes = checksums.iter();
    for part in runs {
        let mut pos = part.start;
        let end = pos.checked_add(part.done).ok_or(BAD)?;
        while pos < end {
            let (&start, (len, digest)) = hashes.next().ok_or(BAD)?;
            if start != pos
                || *len == 0
                || *len > BLOCK.min(end - pos)
                || digest.len() != 43
                || !STANDARD_NO_PAD.decode(digest).is_ok_and(|v| v.len() == 32)
            {
                return Err(BAD.into());
            }
            pos += len;
        }
    }
    if hashes.next().is_some() {
        return Err(BAD.into());
    }
    Ok(())
}

// Scan outside the task mutex. Only publish the plan after the entire scan
// succeeds and the generation is still current. A transient disk error is
// different from a checksum mismatch and must not invalidate any progress.
pub(super) fn check(
    t: &mut Task,
    shared: &Shared,
    final_pass: bool,
) -> Result<Option<String>, String> {
    if t.completed == 0 {
        t.checksums.clear();
        return Ok(None);
    }
    let legacy = t.checksums.is_empty();
    if !legacy {
        validate(&t.segments, &t.checksums)?;
    }
    let mut whole = (final_pass && t.expected_sha256.is_some()).then(|| Context::new(&SHA256));
    let mut file = match fs::File::open(&t.part_path) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && !final_pass => {
            t.checksums.clear();
            for part in &mut t.segments {
                part.done = 0;
            }
            t.completed = 0;
            return Ok(None);
        }
        Err(e) => return Err(e.to_string()),
    };
    let file_len = file.metadata().map_err(|e| e.to_string())?.len();
    let mut parts = t.segments.clone();
    parts.sort_unstable_by_key(|p| p.start);
    let mut plan = Vec::new();
    let mut valid = Checksums::new();
    let mut buffer = vec![0u8; 512 * 1024];
    let mut processed = 0u64;
    let started = Instant::now();
    let mut last = None;
    let phase = if final_pass { "final" } else { "local" };
    let mut offset = 0;
    let mut good = 0;
    for part in parts.iter().filter(|s| s.done > 0) {
        let mut pos = part.start;
        let end = pos
            .checked_add(part.done)
            .filter(|e| *e <= t.total)
            .ok_or(BAD)?;
        if pos < offset {
            return Err(BAD.into());
        }
        if pos != offset {
            file.seek(SeekFrom::Start(pos)).map_err(|e| e.to_string())?;
        }
        while pos < end {
            let len = if legacy {
                BLOCK.min(end - pos)
            } else {
                t.checksums[&pos].0
            };
            {
                let mut live = shared.lock().map_err(|e| e.to_string())?;
                if live.generation != t.generation || live.status != "active" {
                    return Err("校验已取消".into());
                }
                if !final_pass && last.is_none() {
                    live.local_verification_passes += 1;
                }
                if last.is_none_or(|at: Instant| at.elapsed() >= Duration::from_millis(200)) {
                    verification::report(&mut live, phase, processed, t.completed, started);
                    last = Some(Instant::now());
                }
            }
            if pos + len <= file_len {
                let mut digest = Context::new(&SHA256);
                let mut left = len;
                while left > 0 {
                    let n = left.min(buffer.len() as u64) as usize;
                    file.read_exact(&mut buffer[..n])
                        .map_err(|e| e.to_string())?;
                    digest.update(&buffer[..n]);
                    if let Some(ref mut h) = whole {
                        h.update(&buffer[..n]);
                    }
                    left -= n as u64;
                }
                let actual = STANDARD_NO_PAD.encode(digest.finish().as_ref());
                if legacy || t.checksums[&pos].1 == actual {
                    if good < pos {
                        plan.push(Segment {
                            start: good,
                            end: pos - 1,
                            done: 0,
                        });
                    }
                    plan.push(Segment {
                        start: pos,
                        end: pos + len - 1,
                        done: len,
                    });
                    valid.insert(pos, (len, actual));
                    good = pos + len;
                }
            }
            pos += len;
            processed += len;
        }
        offset = end;
    }
    if processed != t.completed {
        return Err(BAD.into());
    }
    if good < t.total {
        plan.push(Segment {
            start: good,
            end: t.total - 1,
            done: 0,
        });
    }
    t.completed = valid.values().map(|(len, _)| *len).sum();
    t.segments = plan;
    t.checksums = valid;
    Ok(whole.map(|h| {
        h.finish()
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect()
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn partial_writes_replace_the_prefix_and_cross_a_block_boundary() {
        let mut writer = Writer::new(19);
        let mut map = Checksums::new();
        map.extend(writer.push(&vec![8; BLOCK as usize - 1]));
        map.extend(writer.push(&[2, 9, 3]));
        map.extend(writer.push(&[4]));
        let part = Segment {
            start: 19,
            end: 19 + BLOCK + 2,
            done: BLOCK + 3,
        };
        validate(&[part.clone()], &map).unwrap();
        assert_eq!(map.len(), 2);
        assert_eq!(map[&19].0, BLOCK);
        assert_eq!(map[&(19 + BLOCK)].0, 3);
        let digest = STANDARD_NO_PAD.encode(Sha256::digest([9, 3, 4]));
        assert_eq!(map[&(19 + BLOCK)].1, digest);
        map.remove(&19);
        assert!(validate(&[part], &map).is_err());
    }

    #[test]
    fn final_scan_keeps_good_blocks_on_both_sides_of_damage() {
        let dir = std::env::temp_dir().join(format!(
            "lightly-check-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir(&dir).unwrap();
        let mut t = crate::diagnostic_tests::expired_share(&dir);
        t.quark_file = None;
        t.status = "active".into();
        t.completed = 100;
        t.segments = vec![Segment {
            start: 0,
            end: 99,
            done: 100,
        }];
        for (start, len) in [(0, 20), (20, 47), (67, 33)] {
            t.checksums.extend(Writer::new(start).push(&vec![2; len]));
        }
        let mut data = vec![2; 100];
        data[44] = 4;
        fs::write(&t.part_path, &data).unwrap();
        let shared = Arc::new(Mutex::new(t.clone()));
        check(&mut t, &shared, true).unwrap();
        assert_eq!(t.completed, 53);
        assert_eq!(
            t.segments
                .iter()
                .map(|s| (s.start, s.end, s.done))
                .collect::<Vec<_>>(),
            [(0, 19, 20), (20, 66, 0), (67, 99, 33)]
        );
        validate(&t.segments, &t.checksums).unwrap();
        assert_eq!(fs::read(&t.part_path).unwrap(), data);
        fs::remove_file(&t.part_path).unwrap();
        fs::remove_dir(dir).unwrap();
    }
}
