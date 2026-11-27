use base64::{engine::general_purpose::STANDARD, Engine as _};
use librqbit::storage::{
    filesystem::FilesystemStorageFactory, BoxStorageFactory, StorageFactory, TorrentStorage,
};
use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, MagnetPeerStats, ManagedTorrent,
    ManagedTorrentShared, Session, SessionOptions, TorrentMetadata, TorrentStatsState,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{atomic::Ordering, Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tiny_http::{Header, Request, Response};
use tokio::runtime::Runtime;

#[derive(Serialize, Deserialize)]
struct BtTask {
    gid: String,
    source: String,
    dir: String,
    name: String,
    status: String,
    error: String,
    torrent_bytes: Option<String>,
    #[serde(default)]
    only_files: Option<Vec<usize>>,
    #[serde(default)]
    initial_peers: Vec<SocketAddr>,
    #[serde(default)]
    generation: u64,
    #[serde(default)]
    queue_order: u64,
    #[serde(skip)]
    handle: Option<Arc<ManagedTorrent>>,
    #[serde(skip)]
    in_flight: bool,
    #[serde(skip)]
    reception: PeerReception,
}

type Shared = Arc<Mutex<BtTask>>;

const TRACKERLESS_HTTPS_FALLBACK: &str = "https://tracker.tamersunion.org/announce";

struct PreviewPeers {
    hash: String,
    peers: Vec<SocketAddr>,
    resolved_at: Instant,
}

#[derive(Default)]
struct PeerReception {
    samples: HashMap<String, (u64, Option<Instant>)>,
    last_received: Option<Instant>,
    piece_coverage: Option<(Instant, usize, usize)>,
}

impl PeerReception {
    fn observe(&mut self, peers: impl Iterator<Item = (String, u64)>, now: Instant) -> usize {
        let mut previous = std::mem::take(&mut self.samples);
        let mut receiving = 0;
        for (peer, bytes) in peers {
            let (old_bytes, mut last) = previous.remove(&peer).unwrap_or_default();
            if bytes > old_bytes {
                last = Some(now);
                self.last_received = Some(now);
            }
            if last.is_some_and(|time| now.duration_since(time) <= Duration::from_secs(10)) {
                receiving += 1;
            }
            self.samples.insert(peer, (bytes, last));
        }
        receiving
    }
}

pub struct BtEngine {
    runtime: Runtime,
    session: Arc<Session>,
    tasks: HashMap<String, Shared>,
    state_dir: PathBuf,
    preview_peers: Arc<Mutex<VecDeque<PreviewPeers>>>,
}

#[derive(Clone)]
struct SelectedFileStorage {
    indices: Vec<usize>,
    cache_dir: PathBuf,
}

impl StorageFactory for SelectedFileStorage {
    type Storage = Box<dyn TorrentStorage>;

    fn create(
        &self,
        shared: &ManagedTorrentShared,
        metadata: &TorrentMetadata,
    ) -> anyhow::Result<Self::Storage> {
        Ok(Box::new(
            FilesystemStorageFactory::default().create(shared, metadata)?,
        ))
    }

    fn create_and_init(
        &self,
        shared: &ManagedTorrentShared,
        metadata: &TorrentMetadata,
    ) -> anyhow::Result<Self::Storage> {
        let mut storage = self.create(shared, metadata)?;
        let mut files = metadata.file_infos.clone();
        // Shared pieces may contain bytes from unchecked files. Keep those bytes
        // in the engine state so checksums and resume work without publishing them.
        let cache_dir = std::path::absolute(&self.cache_dir)?;
        for (index, file) in files.iter_mut().enumerate() {
            if !file.attrs.padding && self.indices.binary_search(&index).is_err() {
                file.relative_filename = cache_dir.join(index.to_string());
            }
        }
        storage.init(
            shared,
            &TorrentMetadata {
                info: metadata.info.clone(),
                torrent_bytes: metadata.torrent_bytes.clone(),
                info_bytes: metadata.info_bytes.clone(),
                file_infos: files,
            },
        )?;
        Ok(storage)
    }

    fn clone_box(&self) -> BoxStorageFactory {
        Box::new(self.clone())
    }
}

fn selection_cache(state_dir: &Path, gid: &str) -> PathBuf {
    state_dir.join("bt-parts").join(gid)
}

fn validate_selection(value: &Value, selectable: Vec<bool>) -> Result<Vec<usize>, String> {
    let mut files: Vec<usize> =
        serde_json::from_value(value.clone()).map_err(|_| "请选择要下载的文件")?;
    files.sort_unstable();
    files.dedup();
    if files.is_empty() {
        return Err("请选择要下载的文件".into());
    }
    if files.iter().any(|&id| selectable.get(id) != Some(&true)) {
        return Err("所选文件不在种子的可下载文件列表中".into());
    }
    Ok(files)
}

fn save(task: &BtTask, dir: &Path) -> Result<(), String> {
    let path = dir.join(format!("{}.json", task.gid));
    let temp = dir.join(format!("{}.tmp", task.gid));
    fs::write(&temp, serde_json::to_vec(task).map_err(|e| e.to_string())?)
        .map_err(|e| e.to_string())?;
    fs::rename(temp, path).map_err(|e| e.to_string())
}

fn status(task: &mut BtTask) -> Value {
    let state = task.status.as_str();
    let mut total = 0;
    let mut completed = 0;
    let mut checking = false;
    let mut checked_bytes = 0;
    let mut speed = 0;
    let mut files = Vec::new();
    let mut name = task.name.clone();
    let mut info_hash = String::new();
    let mut peers_connected = 0;
    let mut peers_seen = 0;
    let mut peers_receiving = None;
    let mut received_bytes = None;
    let mut last_received_seconds = None;
    let mut piece_coverage = None;
    if let Some(handle) = &task.handle {
        let stats = handle.stats();
        info_hash = handle.info_hash().as_string();
        total = stats.total_bytes;
        checking = matches!(stats.state, TorrentStatsState::Initializing { .. });
        if checking {
            checked_bytes = stats.progress_bytes;
        } else {
            completed = stats.progress_bytes;
        }
        speed = stats
            .live
            .as_ref()
            .map_or(0, |live| live.download_speed.as_bytes());
        if let Some(live) = &stats.live {
            peers_connected = live.snapshot.peer_stats.live;
            peers_seen = live.snapshot.peer_stats.seen;
            received_bytes = Some(live.snapshot.fetched_bytes);
            if let Some(live) = handle.live() {
                let now = Instant::now();
                if task.reception.piece_coverage.is_none_or(|(sampled, _, _)| {
                    now.duration_since(sampled) >= Duration::from_secs(5)
                }) {
                    task.reception.piece_coverage = live
                        .selected_piece_coverage()
                        .map(|(covered, missing)| (now, covered, missing));
                }
                piece_coverage = task
                    .reception
                    .piece_coverage
                    .map(|(_, covered, missing)| json!({"covered": covered, "missing": missing}));
                let peers = live.per_peer_stats_snapshot(Default::default()).peers;
                peers_receiving = Some(
                    task.reception.observe(
                        peers
                            .into_iter()
                            .map(|(addr, peer)| (addr, peer.counters.fetched_bytes)),
                        now,
                    ),
                );
                last_received_seconds = task
                    .reception
                    .last_received
                    .map(|time| now.duration_since(time).as_secs());
            }
        }
        if let Some(value) = handle.name() {
            name = value;
        }
        let root = handle.output_folder();
        if let Ok(paths) = handle.with_metadata(|metadata| {
            metadata
                .info
                .iter_file_details()
                .enumerate()
                .filter(|(index, file)| {
                    !file.attrs().padding
                        && task
                            .only_files
                            .as_ref()
                            .is_none_or(|ids| ids.contains(index))
                })
                .map(|(_, file)| {
                    root.join(file.filename.to_pathbuf())
                        .to_string_lossy()
                        .into_owned()
                })
                .collect::<Vec<_>>()
        }) {
            files = paths
                .into_iter()
                .map(|path| json!({"path": path, "uris": [{"uri": task.source}]}))
                .collect();
        }
    }
    json!({
        "gid": task.gid,
        "source": task.source,
        "status": state,
        "dir": task.dir,
        "totalLength": total.to_string(),
        "completedLength": completed.to_string(),
        "checkingLocalFiles": checking,
        "checkedLength": checked_bytes.to_string(),
        "downloadSpeed": speed.to_string(),
        "infoHash": info_hash,
        "peersConnected": peers_connected,
        "peersSeen": peers_seen,
        "peersReceiving": peers_receiving,
        "receivedBytes": received_bytes,
        "lastReceivedSeconds": last_received_seconds,
        "pieceCoverage": piece_coverage,
        "errorMessage": task.error,
        "queueOrder": task.queue_order,
        "files": files,
        "bittorrent": {"info": {"name": name}},
    })
}

fn sync_state(task: &mut BtTask, state_dir: &Path) {
    if task.status != "active" {
        return;
    }
    if let Some(handle) = &task.handle {
        let stats = handle.stats();
        if let Some(error) = stats.error {
            task.status = "error".to_string();
            task.error = error;
            let _ = save(task, state_dir);
        } else if stats.finished {
            task.status = "complete".to_string();
            let _ = save(task, state_dir);
        }
    }
}

impl BtEngine {
    pub fn resolve_magnet(&self, request: Request, source: String) {
        let session = self.session.clone();
        let preview_peers = self.preview_peers.clone();
        self.runtime.spawn(async move {
            let stats = Arc::new(MagnetPeerStats::default());
            let result = async {
                let magnet =
                    librqbit::Magnet::parse(&source).map_err(|e| format!("磁力链接无效：{e}"))?;
                let options = AddTorrentOptions {
                    list_only: true,
                    magnet_peer_stats: Some(stats.clone()),
                    trackers: magnet
                        .trackers
                        .is_empty()
                        .then(|| vec![TRACKERLESS_HTTPS_FALLBACK.to_string()]),
                    ..Default::default()
                };
                let response = tokio::time::timeout(
                    Duration::from_secs(60),
                    session.add_torrent(AddTorrent::from_url(source), Some(options)),
                )
                .await
                .map_err(|_| {
                    let candidates = stats.unique_addresses.load(Ordering::Relaxed);
                    if candidates == 0 {
                        "解析超时：没有收到可尝试的 BT 节点地址".to_string()
                    } else {
                        format!("解析超时：发现 {candidates} 个候选节点，未收到完整的种子信息")
                    }
                })?
                .map_err(|e| format!("无法解析磁力链接：{e:#}"))?;
                let AddTorrentResponse::ListOnly(preview) = response else {
                    return Err("无法读取种子文件列表".to_string());
                };
                let files = preview
                    .info
                    .iter_file_details()
                    .enumerate()
                    .filter(|(_, file)| !file.attrs().padding)
                    .map(|(index, file)| {
                        json!({
                            "index": index,
                            "path": file.filename.to_pathbuf().to_string_lossy(),
                            "length": file.len,
                        })
                    })
                    .collect::<Vec<_>>();
                let hash = preview.info_hash.as_string();
                let mut cache = preview_peers.lock().unwrap();
                cache.retain(|entry| entry.hash != hash);
                if cache.len() >= 32 {
                    cache.pop_front();
                }
                cache.push_back(PreviewPeers {
                    hash,
                    peers: preview.seen_peers.into_iter().take(256).collect(),
                    resolved_at: Instant::now(),
                });
                Ok(json!({"files": files, "torrent": STANDARD.encode(preview.torrent_bytes)}))
            }
            .await;
            let dht = session.get_dht().map(|dht| dht.stats());
            let diagnostics = json!({
                "dhtAddresses": stats.dht_addresses.load(Ordering::Relaxed),
                "trackerAddresses": stats.tracker_addresses.load(Ordering::Relaxed),
                "uniqueAddresses": stats.unique_addresses.load(Ordering::Relaxed),
                "failedMetadataRequests": stats.failed_metadata_requests.load(Ordering::Relaxed),
                "dhtRoutingNodes": dht.as_ref().map_or(0, |dht| dht.routing_table_size + dht.routing_table_size_v6),
            });
            let answer = match result {
                Ok(value) => json!({"result": value}),
                Err(message) => json!({"error": {"message": message, "diagnostics": diagnostics}}),
            };
            let header =
                Header::from_bytes("Content-Type", "application/json").expect("valid content type");
            let _ = request.respond(Response::from_string(answer.to_string()).with_header(header));
        });
    }

    pub fn new(state_dir: &Path) -> Result<Self, String> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|e| e.to_string())?;
        let trackers = [
            "udp://tracker.opentrackr.com:1337/announce",
            "udp://open.stealth.si:80/announce",
            "udp://tracker.torrent.eu.org:451/announce",
        ]
        .into_iter()
        .map(str::parse)
        .collect::<Result<_, _>>()
        .map_err(|e| format!("BT tracker 地址无效：{e}"))?;
        let mut options = SessionOptions {
            trackers,
            ..Default::default()
        };
        if let Some(dht) = options.dht.as_mut() {
            dht.bootstrap_addrs = Some(
                [
                    "dht.transmissionbt.com:6881",
                    "dht.libtorrent.org:25401",
                    "router.bittorrent.com:6881",
                ]
                .into_iter()
                .map(str::to_owned)
                .collect(),
            );
            // Each engine owns its cache; a persisted port may be occupied by
            // another running instance, so bind a fresh port on each launch.
            dht.port = Some(0);
            if let Some(persistence) = dht.persistence.as_mut() {
                persistence.config_filename = Some(state_dir.join("dht-cache.json"));
            }
        }
        let session = runtime
            .block_on(Session::new_with_opts(
                state_dir.join("bt-default"),
                options,
            ))
            .map_err(|e| format!("{e:#}"))?;
        let mut tasks = HashMap::new();
        for entry in fs::read_dir(state_dir).map_err(|e| e.to_string())? {
            let path = entry.map_err(|e| e.to_string())?.path();
            if !path
                .file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|s| s.starts_with("bt-"))
                || path.extension().and_then(|s| s.to_str()) != Some("json")
            {
                continue;
            }
            if let Ok(bytes) = fs::read(&path) {
                if let Ok(mut task) = serde_json::from_slice::<BtTask>(&bytes) {
                    if path.file_stem().and_then(|name| name.to_str()) != Some(&task.gid) {
                        continue;
                    }
                    if task.status == "active" {
                        task.status = if task.queue_order == 0 {
                            "paused"
                        } else {
                            "waiting"
                        }
                        .into();
                    }
                    tasks.insert(task.gid.clone(), Arc::new(Mutex::new(task)));
                }
            }
        }
        Ok(Self {
            runtime,
            session,
            tasks,
            state_dir: state_dir.to_path_buf(),
            preview_peers: Arc::default(),
        })
    }

    fn launch(&self, task: Shared) {
        {
            let mut t = task.lock().unwrap();
            if t.in_flight {
                return;
            }
            t.in_flight = true;
        }
        let session = self.session.clone();
        let state_dir = self.state_dir.clone();
        self.runtime.spawn(async move {
            let (source, torrent_bytes, dir, only_files, gid, initial_peers) = {
                let t = task.lock().unwrap();
                (
                    t.source.clone(),
                    t.torrent_bytes.clone(),
                    t.dir.clone(),
                    t.only_files.clone(),
                    t.gid.clone(),
                    t.initial_peers.clone(),
                )
            };
            let add = match torrent_bytes {
                Some(data) => match STANDARD.decode(data) {
                    Ok(bytes) => AddTorrent::from_bytes(bytes),
                    Err(error) => {
                        let mut t = task.lock().unwrap();
                        t.in_flight = false;
                        t.status = "error".to_string();
                        t.error = error.to_string();
                        let _ = save(&t, &state_dir);
                        return;
                    }
                },
                None => AddTorrent::from_url(source),
            };
            let cache_dir = selection_cache(&state_dir, &gid);
            let storage_factory = only_files.as_ref().map(|indices| {
                Box::new(SelectedFileStorage {
                    indices: indices.clone(),
                    cache_dir: cache_dir.clone(),
                }) as BoxStorageFactory
            });
            let options = AddTorrentOptions {
                output_folder: Some(dir),
                only_files,
                storage_factory,
                fastresume_folder: Some(cache_dir.join("resume")),
                initial_peers: Some(initial_peers),
                overwrite: true,
                ..Default::default()
            };
            let result = session
                .add_torrent(add, Some(options))
                .await
                .map_err(|error| format!("无法获取种子或连接节点：{error:#}"))
                .and_then(|response| {
                    if matches!(response, AddTorrentResponse::AlreadyManaged(..)) {
                        return Err("相同的种子已在下载引擎中，请使用已有任务".to_string());
                    }
                    Ok(response)
                });
            match result {
                Ok(response) => {
                    if let Some(handle) = response.into_handle() {
                        let current = {
                            let mut t = task.lock().unwrap();
                            if let Some(metadata) = handle.metadata.load().as_ref() {
                                t.torrent_bytes = Some(STANDARD.encode(&metadata.torrent_bytes));
                            }
                            if let Some(name) = handle.name() {
                                t.name = name;
                            }
                            let current = t.status == "active";
                            if current {
                                t.handle = Some(handle.clone());
                                t.in_flight = false;
                            }
                            let _ = save(&t, &state_dir);
                            current
                        };
                        if !current {
                            if !handle.is_paused() {
                                let _ = session.pause(&handle).await;
                            }
                            let removed = {
                                let mut t = task.lock().unwrap();
                                if t.status != "removed" {
                                    t.handle = Some(handle.clone());
                                    t.in_flight = false;
                                    false
                                } else {
                                    true
                                }
                            };
                            if removed {
                                let _ = session
                                    .delete(librqbit::api::TorrentIdOrHash::Id(handle.id()), false)
                                    .await;
                                drop(handle);
                                let _ = fs::remove_dir_all(&cache_dir);
                                task.lock().unwrap().in_flight = false;
                            }
                        }
                    } else {
                        let mut t = task.lock().unwrap();
                        t.in_flight = false;
                        if t.status == "active" {
                            t.status = "error".into();
                            t.error = "BT 引擎未返回下载任务".into();
                            let _ = save(&t, &state_dir);
                        }
                    }
                }
                Err(error) => {
                    let mut t = task.lock().unwrap();
                    t.in_flight = false;
                    if t.status == "active" {
                        t.status = "error".to_string();
                        t.error = error;
                        let _ = save(&t, &state_dir);
                    }
                }
            }
        });
    }

    pub fn last_queue_order(&self) -> u64 {
        self.tasks
            .values()
            .filter_map(|task| task.lock().ok().map(|t| t.queue_order))
            .max()
            .unwrap_or(0)
    }

    pub fn queue_state(&self, waiting: &mut Vec<(u64, String)>) -> usize {
        let mut active = 0;
        for shared in self.tasks.values() {
            if let Ok(mut task) = shared.lock() {
                sync_state(&mut task, &self.state_dir);
                if task.in_flight || task.status == "active" {
                    active += 1;
                } else if task.status == "waiting" {
                    waiting.push((task.queue_order, task.gid.clone()));
                }
            }
        }
        active
    }

    pub fn activate(&self, gid: &str) -> bool {
        let shared = &self.tasks[gid];
        let Ok(mut task) = shared.lock() else {
            return false;
        };
        if task.status != "waiting" || task.in_flight {
            return false;
        }
        task.status = "active".into();
        let result = save(&task, &self.state_dir).and_then(|_| {
            if let Some(handle) = &task.handle {
                self.runtime
                    .block_on(self.session.unpause(handle))
                    .map_err(|e| e.to_string())
            } else {
                Ok(())
            }
        });
        if let Err(error) = result {
            task.status = "error".into();
            task.error = error;
            let _ = save(&task, &self.state_dir);
            return false;
        }
        let needs_launch = task.handle.is_none();
        drop(task);
        if needs_launch {
            self.launch(shared.clone());
        }
        true
    }

    pub fn rpc(
        &mut self,
        method: &str,
        params: &[Value],
        queue_order: u64,
    ) -> Result<Value, String> {
        match method {
            "inspectTorrent" => {
                let encoded = params
                    .first()
                    .and_then(Value::as_str)
                    .ok_or("缺少种子文件")?;
                let bytes = STANDARD.decode(encoded).map_err(|_| "种子信息无效")?;
                let metadata = librqbit::torrent_from_bytes(&bytes)
                    .map_err(|e| format!("种子文件无效：{e:#}"))?;
                let info = metadata
                    .info
                    .data
                    .validate()
                    .map_err(|e| format!("种子文件无效：{e:#}"))?;
                let files = info
                    .iter_file_details()
                    .enumerate()
                    .filter(|(_, file)| !file.attrs().padding)
                    .map(|(index, file)| {
                        json!({
                            "index": index,
                            "path": file.filename.to_pathbuf().to_string_lossy(),
                            "length": file.len,
                        })
                    })
                    .collect::<Vec<_>>();
                Ok(json!({"files": files, "torrent": encoded}))
            }
            "addUri" | "addTorrent" => {
                let source = if method == "addUri" {
                    params
                        .first()
                        .and_then(Value::as_array)
                        .and_then(|a| a.first())
                        .and_then(Value::as_str)
                        .ok_or("缺少磁力链接")?
                        .to_string()
                } else {
                    String::new()
                };
                let options = params
                    .get(if method == "addUri" { 1 } else { 2 })
                    .ok_or("缺少下载选项")?;
                let (bytes, only_files, initial_peers) = if method == "addTorrent" {
                    let encoded = params
                        .first()
                        .and_then(Value::as_str)
                        .ok_or("缺少种子文件")?;
                    let decoded = STANDARD.decode(encoded).map_err(|e| e.to_string())?;
                    let metadata = librqbit::torrent_from_bytes(&decoded)
                        .map_err(|e| format!("种子文件无效：{e:#}"))?;
                    let info = metadata
                        .info
                        .data
                        .validate()
                        .map_err(|e| format!("种子文件无效：{e:#}"))?;
                    let files = options
                        .get("onlyFiles")
                        .map(|value| {
                            validate_selection(
                                value,
                                info.iter_file_details()
                                    .map(|file| !file.attrs().padding)
                                    .collect(),
                            )
                        })
                        .transpose()?;
                    (encoded.to_string(), files, Vec::new())
                } else {
                    let magnet = librqbit::Magnet::parse(&source)
                        .map_err(|e| format!("磁力链接无效：{e}"))?;
                    let encoded = options
                        .get("torrent")
                        .and_then(Value::as_str)
                        .ok_or("请先解析磁力链接")?;
                    let decoded = STANDARD.decode(encoded).map_err(|_| "种子信息无效")?;
                    let metadata = librqbit::torrent_from_bytes(&decoded)
                        .map_err(|e| format!("种子文件无效：{e:#}"))?;
                    if magnet.as_id20() != Some(metadata.info_hash) {
                        return Err("种子信息与磁力链接不匹配".to_string());
                    }
                    let info = metadata
                        .info
                        .data
                        .validate()
                        .map_err(|e| format!("种子文件无效：{e:#}"))?;
                    let selectable = info
                        .iter_file_details()
                        .map(|file| !file.attrs().padding)
                        .collect::<Vec<_>>();
                    let files = validate_selection(&options["onlyFiles"], selectable)?;
                    let hash = metadata.info_hash.as_string();
                    let initial_peers = self
                        .preview_peers
                        .lock()
                        .unwrap()
                        .iter()
                        .find(|entry| {
                            entry.hash == hash
                                && entry.resolved_at.elapsed() < Duration::from_secs(600)
                        })
                        .map(|entry| entry.peers.clone())
                        .unwrap_or_default();
                    (encoded.to_string(), Some(files), initial_peers)
                };
                let dir = options
                    .get("dir")
                    .and_then(Value::as_str)
                    .ok_or("缺少下载目录")?;
                fs::create_dir_all(dir).map_err(|e| e.to_string())?;
                let gid = format!(
                    "bt-{:x}-{:x}",
                    SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .map_err(|e| e.to_string())?
                        .as_nanos(),
                    std::process::id()
                );
                let task = BtTask {
                    gid: gid.clone(),
                    source,
                    dir: dir.to_string(),
                    name: "正在获取种子信息".to_string(),
                    status: "waiting".to_string(),
                    error: String::new(),
                    torrent_bytes: Some(bytes),
                    only_files,
                    initial_peers,
                    generation: 0,
                    queue_order,
                    handle: None,
                    in_flight: false,
                    reception: PeerReception::default(),
                };
                save(&task, &self.state_dir)?;
                self.tasks.insert(gid.clone(), Arc::new(Mutex::new(task)));
                Ok(json!(gid))
            }
            "tellActive" | "tellWaiting" => Ok(Value::Array(
                self.tasks
                    .values()
                    .filter_map(|task| {
                        let mut task = task.lock().ok()?;
                        sync_state(&mut task, &self.state_dir);
                        let value = status(&mut task);
                        let state = value.get("status")?.as_str()?;
                        let included = if method == "tellActive" {
                            state == "active"
                        } else {
                            state == "paused" || state == "waiting"
                        };
                        included.then_some(value)
                    })
                    .collect(),
            )),
            "tellStatus" => {
                let gid = params
                    .first()
                    .and_then(Value::as_str)
                    .ok_or("缺少任务 ID")?;
                let mut task = self
                    .tasks
                    .get(gid)
                    .ok_or("任务不存在")?
                    .lock()
                    .map_err(|e| e.to_string())?;
                sync_state(&mut task, &self.state_dir);
                Ok(status(&mut task))
            }
            "pause" | "unpause" | "remove" => {
                let gid = params
                    .first()
                    .and_then(Value::as_str)
                    .ok_or("缺少任务 ID")?;
                let shared = self.tasks.get(gid).ok_or("任务不存在")?.clone();
                let handle = {
                    let mut t = shared.lock().map_err(|e| e.to_string())?;
                    sync_state(&mut t, &self.state_dir);
                    match method {
                        "pause" if matches!(t.status.as_str(), "active" | "waiting") => {
                            if let Some(handle) = &t.handle {
                                if t.status == "active" && !handle.is_paused() {
                                    self.runtime
                                        .block_on(self.session.pause(handle))
                                        .map_err(|e| e.to_string())?;
                                }
                            }
                            t.status = "paused".to_string();
                        }
                        "unpause" if t.status == "paused" || t.status == "error" => {
                            t.status = "waiting".to_string();
                            t.queue_order = queue_order;
                            t.error.clear();
                            t.reception = PeerReception::default();
                        }
                        "remove" => t.status = "removed".to_string(),
                        _ => return Ok(json!(gid)),
                    }
                    t.generation += 1;
                    save(&t, &self.state_dir)?;
                    if method == "remove" {
                        t.handle.take()
                    } else {
                        None
                    }
                };
                if let Some(handle) = handle {
                    self.runtime
                        .block_on(
                            self.session
                                .delete(librqbit::api::TorrentIdOrHash::Id(handle.id()), false),
                        )
                        .map_err(|e| e.to_string())?;
                }
                if method == "remove" && !self.tasks[gid].lock().unwrap().in_flight {
                    let _ = fs::remove_dir_all(selection_cache(&self.state_dir, gid));
                }
                Ok(json!(gid))
            }
            "shutdown" => {
                for shared in self.tasks.values() {
                    if let Ok(mut task) = shared.lock() {
                        if task.status == "active" {
                            task.status = "waiting".to_string();
                            task.generation += 1;
                            let _ = save(&task, &self.state_dir);
                        }
                    }
                }
                self.runtime.block_on(self.session.stop());
                Ok(json!("OK"))
            }
            _ => Err(format!("不支持的 BT 操作：{method}")),
        }
    }
}
