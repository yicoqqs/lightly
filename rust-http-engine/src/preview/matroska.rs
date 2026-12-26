//! Read-only seek tables for a stopped, partially downloaded Matroska file.
//! Use the original SeekHead offsets. If Cues are missing, expose a short
//! in-memory Cues element there, without reading across holes or moving media.
use super::*;
use std::sync::OnceLock;

const SEGMENT: u64 = 0x18538067;
const SEEK_HEAD: u64 = 0x114d9b74;
const TRACKS: u64 = 0x1654ae6b;
const CLUSTER: u64 = 0x1f43b675;
const CUES: u64 = 0x1c53bb6b;

// Decode an EBML variable-length integer. IDs retain the width marker.
fn vint(bytes: &mut &[u8], id: bool) -> Option<u64> {
    let width = bytes.first()?.leading_zeros() as usize + 1;
    if width > if id { 4 } else { 8 } { return None; }
    let n = uint(bytes.get(..width)?)?;
    *bytes = &bytes[width..];
    Some(if id { n } else { n & ((1u64 << (7 * width)) - 1) })
}

fn uint(bytes: &[u8]) -> Option<u64> {
    if !(1..=8).contains(&bytes.len()) { return None; }
    Some(bytes.iter().fold(0, |n, b| (n << 8) | u64::from(*b)))
}

// A large element need not fit in our read window. Only read its header.
fn header(data: &[u8]) -> Option<(u64, usize, u64)> {
    let mut rest = data;
    let id = vint(&mut rest, true)?;
    let len = vint(&mut rest, false)?;
    Some((id, data.len() - rest.len(), len))
}

fn elements(mut bytes: &[u8]) -> impl Iterator<Item=(u64, &[u8])> {
    std::iter::from_fn(move || {
        let (id, head, len) = header(bytes)?;
        let end = head.checked_add(usize::try_from(len).ok()?)?;
        let body = bytes.get(head..end)?;
        bytes = &bytes[end..];
        Some((id, body))
    })
}

fn child(bytes: &[u8], id: u64) -> Option<u64> {
    elements(bytes).find(|e| e.0 == id).and_then(|e| uint(e.1))
}

struct Layout {
    base: u64,
    cues: u64,
    track: u64,
    first: u64,
    trailing_tags: Option<(u64, [u8; 3])>,
}

// mpv parses deferred headers in offset order. Advertising unavailable Tags
// after the Cues makes it wait for index construction before the first frame.
// In the preview only, represent this Seek entry by an equal-length EBML Void.
// Leave checksummed SeekHeads and nonstandard size encodings untouched.
fn trailing_tags(body: &[u8], start: usize, base: u64, prefix: u64) -> Option<(u64, [u8; 3])> {
    if elements(body).any(|(id,_)| id == 0xbf) { return None; }
    let mut pos = 0;
    while let Some((id, head, len)) = header(body.get(pos..)?) {
        let end = (pos + head).checked_add(usize::try_from(len).ok()?)?;
        let entry = body.get(pos+head..end)?;
        if id == 0x4dbb && head == 3 && child(entry, 0x53ab) == Some(0x1254c367)
            && base.checked_add(child(entry, 0x53ac)?)? >= prefix {
            return Some(((start+pos) as u64, [0xec, 0x40, len as u8]));
        }
        pos = end;
    }
    None
}

fn layout(bytes: &[u8], prefix: u64) -> Option<Layout> {
    let (0x1a45dfa3, head, len) = header(bytes)? else { return None; };
    let segment = head.checked_add(usize::try_from(len).ok()?)?;
    let (SEGMENT, head, _) = header(bytes.get(segment..)?)? else { return None; };
    let base = (segment + head) as u64;
    let mut pos = segment + head;
    let (mut track, mut cues) = (None, None);
    let mut tags = None;
    while let Some((id, size, len)) = header(bytes.get(pos..)?) {
        if id == CLUSTER {
            return Some(Layout {base, cues: cues?, track: track?, first: pos as u64, trailing_tags: tags});
        }
        let start = pos + size;
        pos = start.checked_add(usize::try_from(len).ok()?)?;
        let body = bytes.get(start..pos)?;
        match id {
            SEEK_HEAD => {
                tags = trailing_tags(body, start, base, prefix);
                for (_, entry) in elements(body).filter(|e| e.0 == 0x4dbb) {
                    if child(entry, 0x53ab) == Some(CUES) {
                        cues = base.checked_add(child(entry, 0x53ac)?);
                    }
                }
            }
            TRACKS => {
                track = elements(body).find_map(|(id, entry)| {
                    if id == 0xae && child(entry, 0x83) == Some(1) {
                        child(entry, 0xd7).filter(|&n| n > 0)
                    } else { None }
                });
            }
            _ => {}
        }
    }
    None
}

fn read_at<'a>(file: &mut fs::File, at: u64, end: u64, buf: &'a mut [u8]) -> Option<&'a [u8]> {
    let size = end.checked_sub(at)?.min(buf.len() as u64) as usize;
    file.seek(SeekFrom::Start(at)).ok()?;
    file.read_exact(&mut buf[..size]).ok()?;
    Some(&buf[..size])
}

// Read only the start of each cluster, skipping frame payloads by declared
// length. Do not use audio keyframes or assume every cluster begins a GOP.
fn key_time(mut bytes: &[u8], track: u64) -> Option<u64> {
    let mut timestamp = None;
    while let Some((id, head, len)) = header(bytes) {
        let end = head.checked_add(usize::try_from(len).ok()?)?;
        let mut body = bytes.get(head..end.min(bytes.len()))?;
        if id == 0xe7 {
            timestamp = uint(body);
        } else if id == 0xa3 && vint(&mut body, false)? == track {
            let delta = i16::from_be_bytes(body.get(..2)?.try_into().ok()?);
            if body.get(2)? & 0x80 == 0 { return None; }
            return timestamp?.checked_add_signed(delta as i64);
        }
        bytes = bytes.get(end..)?;
    }
    None
}

fn put_uint(bytes: &mut Vec<u8>, id: u8, n: u64) {
    let size = (8 - n.leading_zeros() as usize / 8).max(1);
    bytes.extend([id, 0x80 | size as u8]);
    bytes.extend_from_slice(&n.to_be_bytes()[8-size..]);
}

fn encode(points: &[(u64, u64)], track: u64, room: u64) -> Option<Vec<u8>> {
    let mut cues = Vec::new();
    let mut step = 1;
    while step < points.len() {
        cues.clear();
        cues.extend_from_slice(&(CUES as u32).to_be_bytes());
        cues.extend([0;4]);
        for &(time, offset) in points.iter().step_by(step) {
            let point = cues.len();
            cues.extend([0xbb, 0]);
            put_uint(&mut cues, 0xb3, time);
            let positions = cues.len();
            cues.extend([0xb7, 0]);
            put_uint(&mut cues, 0xf7, track);
            put_uint(&mut cues, 0xf1, offset);
            cues[positions+1] = 0x80 | (cues.len() - positions - 2) as u8;
            cues[point+1] = 0x80 | (cues.len() - point - 2) as u8;
        }
        if cues.len() as u64 <= room {
            let size = 0x10000000 | (cues.len() - 8) as u32;
            cues[4..8].copy_from_slice(&size.to_be_bytes());
            return Some(cues);
        }
        step *= 2;
    }
    None
}

pub(crate) struct Index {
    layout: Layout,
    prefix: u64,
    total: u64,
    generation: u64,
    modified: SystemTime,
    bytes: OnceLock<Option<Vec<u8>>>,
}

impl Index {
    pub(super) fn start(&self) -> u64 { self.layout.cues }

    pub(super) fn apply_header(&self, offset: u64, bytes: &mut [u8]) {
        if let Some((at, patch)) = self.layout.trailing_tags {
            for (i, byte) in patch.into_iter().enumerate() {
                if let Some(delta) = (at + i as u64).checked_sub(offset) {
                    if let Some(dst) = bytes.get_mut(delta as usize) { *dst = byte; }
                }
            }
        }
    }

    fn build(&self, file: &mut fs::File) -> Option<Vec<u8>> {
        let mut offset = self.layout.first;
        let mut points = Vec::<(u64,u64)>::new();
        let mut buf = [0u8; 512];
        // Bound I/O and memory even for malformed containers.
        let started = Instant::now();
        for _ in 0..65_536 {
            if offset >= self.prefix || started.elapsed() > Duration::from_secs(45) { break; }
            let data = read_at(file, offset, self.prefix, &mut buf)?;
            let Some((id, head, len)) = header(data) else { break; };
            let next = offset.checked_add(head as u64)?.checked_add(len)?;
            if id == CLUSTER {
                let end = (next-offset).min(data.len() as u64) as usize;
                if let Some(time) = key_time(&data[head..end], self.layout.track) {
                    if points.last().is_none_or(|p| p.0 < time) {
                        points.push((time, offset - self.layout.base));
                    }
                }
            }
            offset = next;
        }
        encode(&points, self.layout.track, self.total-self.start())
    }

    pub(super) fn bytes(&self, file: &mut fs::File) -> Option<&[u8]> {
        self.bytes.get_or_init(|| self.build(file)).as_deref()
    }
}

pub(super) fn prepare(task: &Task, ranges: &[(u64,u64)], local: &mut LocalPreview) -> Option<()> {
    if task.total <= local.prefix { return None; }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_FLAG_RANDOM_ACCESS: avoid reading ahead into the video payload.
        options.custom_flags(0x1000_0000);
    }
    let mut file = options.open(&task.part_path).ok()?;
    let modified = file.metadata().ok()?.modified().ok()?;
    if let Some(index) = &task.preview_cues {
        if index.prefix == local.prefix && index.total == task.total &&
            index.modified == modified && index.generation == task.generation {
            local.cues = Some(index.clone());
            return Some(());
        }
    }
    let mut buf = vec![0; 1024*1024];
    let layout = layout(read_at(&mut file, 0, local.prefix, &mut buf)?, local.prefix)?;
    let at = layout.cues;
    if at < local.prefix || at >= task.total { return None; }
    if let Some(&(a,b)) = ranges.iter().find(|&&(a,b)| a <= at && at < b) {
        if let Some((CUES, head, len)) = header(read_at(&mut file, at, b, &mut buf[..12])?) {
            if head as u64 + len <= b - at {
                local.index_range = Some((a, b));
                return Some(());
            }
        }
    }
    let index = Arc::new(Index {
        layout, prefix: local.prefix, total: task.total, generation: task.generation,
        modified, bytes: OnceLock::new(),
    });
    let pending = index.clone();
    // Starting playback does not wait for the scan. A seek that requests
    // the table early waits only on this index, never on the engine lock.
    let _ = thread::Builder::new().name("mkv-preview".into()).spawn(move || {
        pending.bytes(&mut file);
    });
    local.cues = Some(index);
    Some(())
}
