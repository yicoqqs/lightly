import os, base64, hashlib, http.server, json, pathlib, secrets, socket, subprocess, threading, time, urllib.request
import socketserver
import struct
ROOT=pathlib.Path(__file__).resolve().parents[1]
DATA=bytes(range(251))*(16*1024*1024//251)
SLOW_DATA=DATA*4
queue_gate = threading.Event()
queue_gate.set()
task_limit_gate = threading.Event()
restart_gate = threading.Event()
bt_tail_gate = threading.Event()
bt_requests = []
PIECE_SIZE = 16 * 1024
SELECTED_BYTES = b's' * (PIECE_SIZE + 3)
TORRENT_BYTES = SELECTED_BYTES + b'skipped'
pieces = b''.join(hashlib.sha1(TORRENT_BYTES[i:i + PIECE_SIZE]).digest()
                  for i in range(0, len(TORRENT_BYTES), PIECE_SIZE))
torrent_info = (
 b'd5:filesld6:lengthi16387e4:pathl12:selected.bineed6:lengthi7e4:pathl11:skipped.bineee'
 b'4:name12:selection-bt12:piece lengthi16384e6:pieces40:' + pieces + b'7:privatei1ee'
)
torrent_hash = hashlib.sha1(torrent_info).digest()

class TestPeer(socketserver.StreamRequestHandler):
 def handle(self):
  self.request.settimeout(8)
  try:
   hello = self.rfile.read(68)
   if hello[28:48] != torrent_hash:
    return
   self.wfile.write(b'\x13BitTorrent protocol' + bytes(8) + torrent_hash + b'-CD0001-012345678901')
   self.wfile.write(struct.pack('!IBB', 2, 5, 0xc0) + struct.pack('!IB', 1, 1))
   while True:
    prefix = self.rfile.read(4)
    if len(prefix) != 4:
     return
    length, = struct.unpack('!I', prefix)
    if length > 1024:
     return
    message = self.rfile.read(length)
    if len(message) == 13 and message[0] == 6:
     index, begin, size = struct.unpack('!III', message[1:])
     bt_requests.append(index)
     if index == 1 and not bt_tail_gate.wait(timeout=12):
      return
     offset = index * PIECE_SIZE + begin
     data = TORRENT_BYTES[offset:offset + size]
     self.wfile.write(struct.pack('!IBII', 9 + len(data), 7, index, begin) + data)
  except OSError:
   pass

peer = socketserver.ThreadingTCPServer(('127.0.0.1', 0), TestPeer)
peer.daemon_threads = True
threading.Thread(target=peer.serve_forever, daemon=True).start()

class Handler(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def do_GET(self):
  if self.path.startswith('/announce?'):
   compact_peer = socket.inet_aton('127.0.0.1') + struct.pack('!H', peer.server_address[1])
   data = b'd8:intervali60e5:peers6:' + compact_peer + b'e'
   self.send_response(200)
   self.send_header('Content-Length', str(len(data)))
   self.end_headers()
   self.wfile.write(data)
   return
  if self.path == '/queue-b.bin':
   queue_gate.wait(timeout=10)
  if self.path == '/queue-rejected.bin' and not self.server.retry_allowed:
   self.send_error(503)
   return
  data = SLOW_DATA if self.path == '/tail.bin' else DATA
  if self.path.startswith('/task-limit-'):
   task_limit_gate.wait(timeout=30)
   data = b'x'
  ranged=self.path!='/single.bin' and self.headers.get('Range') is not None
  start,end=0,len(data)-1
  if ranged:
   spec=self.headers.get('Range','bytes=0-').split('=')[1].split('-');start=int(spec[0]);end=min(int(spec[1]) if spec[1] else end,end)
  if self.path=='/tail.bin' and ranged:
   self.server.tail_ranges.append((start,end))
  interrupted = False
  if self.path == '/restart.bin' and ranged and end > start:
   with self.server.restart_lock:
    interrupted = not self.server.restart_offsets
    self.server.restart_offsets.append(start)
   if not interrupted and not restart_gate.wait(timeout=12):
    return
  try:
   self.send_response(206 if ranged else 200)
   if ranged:self.send_header('Content-Range',f'bytes {start}-{end}/{len(data)}')
   self.send_header('Content-Length',str(end-start+1));self.send_header('ETag','"integrity-v1"');self.end_headers()
   chunk=65536
   if interrupted:
    self.wfile.write(data[start:start + chunk])
    self.wfile.flush()
    self.close_connection = True
    return

   delay=.085 if self.path=='/tail.bin' else .005
   for i in range(start,end+1,chunk):
    self.wfile.write(data[i:min(i+chunk,end+1)]);self.wfile.flush();time.sleep(delay)
  except (ConnectionError,OSError):pass
server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
server.tail_ranges=[]
server.restart_offsets = []
server.restart_lock = threading.Lock()
server.retry_allowed = False
threading.Thread(target=server.serve_forever,daemon=True).start()
with socket.socket() as sock:sock.bind(('127.0.0.1',0));port=sock.getsockname()[1]
folder=ROOT/'.tools'/'http-integrity'/secrets.token_hex(6);folder.mkdir(parents=True)
secret=secrets.token_hex(24);opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
log=(folder/'engine.log').open('wb')
env=os.environ.copy()
for key in ['APPDATA','LOCALAPPDATA']:
 cache=folder/key;cache.mkdir();env[key]=str(cache)
def start_engine(limit=3):
 return subprocess.Popen(
  [os.environ.get('CLEAR_DOWNLOAD_HTTP_ENGINE_PATH') or
   str(ROOT/'rust-http-engine/target/release'/('clear_http_engine.exe' if os.name == 'nt' else 'clear_http_engine')),
   str(port), secret, str(folder/'state'), str(limit)],
  stdout=log, stderr=log, env=env)
p=start_engine()
def rpc(method,*args):
 req=urllib.request.Request(f'http://127.0.0.1:{port}/jsonrpc',data=json.dumps({'method':'clear.'+method,'params':['token:'+secret,*args]}).encode(),headers={'Content-Type':'application/json'})
 with opener.open(req,timeout=3) as r:answer=json.load(r)
 if 'error' in answer:raise RuntimeError(answer['error'])
 return answer['result']
def status(gid):return rpc('tellStatus',gid)
def wait_ready(process):
 deadline=time.monotonic()+20
 while True:
  try:rpc('getVersion');break
  except Exception:
   if process.poll() is not None or time.monotonic()>deadline:raise RuntimeError('Engine readiness failed; see '+str(folder/'engine.log'))
   time.sleep(.2)
try:
 wait_ready(p)
 account_cookie = 'session=local-test-only'
 assert rpc('getQuarkAccount') is None
 assert rpc('setQuarkAccount', 'Test Quark', account_cookie) == 'Test Quark'
 assert rpc('getQuarkAccount') == 'Test Quark'
 assert rpc('getQuarkPreviewCookie') == account_cookie
 if os.name == 'nt':
  encrypted = (folder/'state'/'quark-account.dpapi').read_bytes()
  assert account_cookie.encode() not in encrypted
 rpc('setQuarkAccount', 'Updated Quark', 'session=replaced')
 assert rpc('getQuarkPreviewCookie') == 'session=replaced'
 gid=rpc('addUri',[f'http://127.0.0.1:{server.server_port}/ranged.bin'],{'dir':str(folder),'split':'8'})
 deadline=time.monotonic()+15
 while int(status(gid)['completedLength'])==0:
  if time.monotonic()>deadline:raise RuntimeError('No download progress')
  time.sleep(.02)
 for count in [16,32,4,8]:
  rpc('changeConnections',gid,count);assert status(gid)['configuredConnections']==count;time.sleep(.025)
 rpc('pause',gid);assert status(gid)['status']=='paused';rpc('unpause',gid)
 for name,current in [('ranged.bin',gid),('single.bin',None)]:
  if current is None:current=rpc('addUri',[f'http://127.0.0.1:{server.server_port}/{name}'],{'dir':str(folder),'split':'32'})
  deadline=time.monotonic()+30
  while True:
   s=status(current)
   if s['status']=='complete':break
   if s['status']=='error' or time.monotonic()>deadline:raise RuntimeError(str(s))
   time.sleep(.05)
  assert hashlib.sha256((folder/name).read_bytes()).digest()==hashlib.sha256(DATA).digest(),name+' corrupted'
  if name=='ranged.bin':
   rows=s['recentRequests'];assert rows and any('readUs' in row and 'writeUs' in row for row in rows)
   stats=s['addressStats'];assert stats and stats[0]['final_url'].endswith('/ranged.bin')
   assert stats[0]['transport_peer'].startswith('127.0.0.1:')
   assert stats[0]['received_bytes']>=len(DATA) and stats[0]['average_connection_bps']>0
 tail=rpc('addUri',[f'http://127.0.0.1:{server.server_port}/tail.bin'],{'dir':str(folder),'split':'4'})
 deadline=time.monotonic()+45
 while True:
  s=status(tail)
  if s['status']=='complete':break
  if s['status']=='error' or time.monotonic()>deadline:raise RuntimeError('Tail splitting failed: '+str(s))
  time.sleep(.05)
 original_chunk=len(SLOW_DATA)//16
 assert (0,original_chunk-1) in server.tail_ranges,server.tail_ranges
 assert any(original_chunk<=start<len(SLOW_DATA)//2 and 1<end-start+1<original_chunk for start,end in server.tail_ranges),server.tail_ranges
 assert (folder/'tail.bin').read_bytes()==SLOW_DATA
 print('PASS: HTTP range size adapted during download and preserved file bytes',flush=True)
 expected=hashlib.sha256(DATA).hexdigest()
 gid=rpc('addUri',[f'http://127.0.0.1:{server.server_port}/verified.bin'],{'dir':str(folder),'split':'2','sha256':expected})
 deadline=time.monotonic()+40
 while True:
  s=status(gid)
  if s['status']=='complete':break
  if s['status']=='error' or time.monotonic()>deadline:raise RuntimeError('Checksum verification failed: '+str(s))
  time.sleep(.05)
 assert s['integrityStatus']=='SHA256 已通过'
 assert hashlib.sha256((folder/'verified.bin').read_bytes()).hexdigest()==expected
 # Bad expected hash must never publish a completed file.
 bad=rpc('addUri',[f'http://127.0.0.1:{server.server_port}/bad-hash.bin'],{'dir':str(folder),'split':'4','sha256':'0'*64})
 deadline=time.monotonic()+20
 while status(bad)['status']!='error':
  if time.monotonic()>deadline:raise RuntimeError('Wrong final hash was not rejected')
  time.sleep(.05)
 assert not (folder/'bad-hash.bin').exists()
 assert status(bad)['completedLength']=='0'
 print('PASS: concurrent writes, 8/16/32 switching, pause/resume, range/non-range SHA256 integrity and timing diagnostics',flush=True)
 limit = 512 * 1024
 rpc('setHttpDownloadLimit', limit)
 start = time.monotonic()
 downloads = {
  name: rpc('addUri', [f'http://127.0.0.1:{server.server_port}/{name}'],
            {'dir': str(folder), 'split': '4'})
  for name in ('limited-a.bin', 'limited-b.bin')
 }
 time.sleep(2)
 downloaded = sum(int(status(task)['completedLength']) for task in downloads.values())
 assert limit <= downloaded <= (time.monotonic() - start) * limit + 128 * 1024, downloaded
 # A high limit must be reachable even if the OS schedules reads in ~10 ms ticks.
 # Keep both tasks running so this also checks a live change to the shared budget.
 raised = 10 * 1024 * 1024
 start = time.monotonic()
 rpc('setHttpDownloadLimit', raised)
 time.sleep(1.5)
 delta = sum(int(status(task)['completedLength']) for task in downloads.values()) - downloaded
 elapsed = time.monotonic() - start
 assert raised * elapsed * .75 <= delta <= raised * elapsed + 128 * 1024, (delta, elapsed)
 rpc('setHttpDownloadLimit', 0)
 deadline = time.monotonic() + 15
 for name, task in downloads.items():
  while True:
   current = status(task)
   if current['status'] == 'complete': break
   if current['status'] == 'error' or time.monotonic() > deadline:
    raise RuntimeError('Download did not complete after clearing the speed limit: ' + str(current))
   time.sleep(.05)
  assert hashlib.sha256((folder / name).read_bytes()).hexdigest() == expected
 print('PASS: HTTP downloads share a limit, reach the raised limit and finish after it is cleared', flush=True)
 # An active-task removal can race with publication. Never unlink the final
 # path on the strength of a task id, even when the engine reports complete.
 published = folder / 'limited-a.bin'
 published.rename(folder / 'moved-a.bin')
 published.write_bytes(b'replacement')
 rpc('removeHttpFiles', downloads['limited-a.bin'])
 assert published.read_bytes() == b'replacement'
 print('PASS: late partial cleanup preserves a replacement at the published path', flush=True)
 rpc('setDownloadTaskLimit', 1)
 rpc('setHttpDownloadLimit', limit)
 # The client may lose an addUri response even when the task is accepted.
 request_id = secrets.token_hex(16)
 def submit_sample():
  return rpc('addUri', [f'http://127.0.0.1:{server.server_port}/cleanup.bin'],
             {'dir': str(folder), 'split': '1', 'submissionId': request_id})
 removed = submit_sample()
 assert removed == 'http-r-' + request_id and submit_sample() == removed
 deadline = time.monotonic() + 10
 while int(status(removed)['completedLength']) == 0:
  if time.monotonic() > deadline: raise RuntimeError('No partial file')
  time.sleep(.03)
 rpc('pause', removed)
 part = folder / (removed + '.clear-part')
 assert part.is_file()
 compact = rpc('tellStatus', removed, 'summary')
 assert not {'addressStats', 'recentRequests', 'connectionDiagnostics'}.intersection(compact)
 unrelated = folder / 'cleanup.bin'
 unrelated.write_bytes(b'not the partial file')
 rpc('removeHttpFiles', removed)
 assert unrelated.read_bytes() == b'not the partial file'
 assert not part.exists() and not (folder / 'state' / (removed + '.json')).exists()
 unrelated.unlink()
 duplicate = rpc('addUri', [f'http://127.0.0.1:{server.server_port}/cleanup.bin'],
                 {'dir': str(folder), 'split': '1', 'submissionId': secrets.token_hex(16)})
 assert duplicate != removed
 assert pathlib.Path(status(duplicate)['files'][0]['path']).name == 'cleanup.bin'
 rpc('removeHttpFiles', duplicate)
 a, b, c, rejected = [
  rpc('addUri', [f'http://127.0.0.1:{server.server_port}/queue-{name}.bin'],
      {'dir': str(folder), 'split': '4', **options})
  for name, options in [('a', {}), ('b', {}), ('c', {}), ('rejected', {})]
 ]
 assert [status(task)['status'] for task in (a, b, c, rejected)] == ['active', 'waiting', 'waiting', 'waiting']
 batch = rpc('tellHttpProgress', [a, b, c, rejected, removed])
 assert [row.get('queuePosition') for row in batch] == [None, 1, 2, 3]
 assert all('connectionDiagnostics' not in row for row in batch)
 torrent = 'ZDg6YW5ub3VuY2UyNzpodHRwOi8vMTI3LjAuMC4xOjEvYW5ub3VuY2U0OmluZm9kNjpsZW5ndGhpMTJlNDpuYW1lOTpoZWxsby50eHQxMjpwaWVjZSBsZW5ndGhpMTYzODRlNjpwaWVjZXMyMDoiWWNjs95AsG+YH7hdgjEujA7VEWVl'
 preview = rpc('inspectTorrent', torrent)
 assert preview['files'] == [{'index': 0, 'path': 'hello.txt', 'length': 12}], preview
 try:
  rpc('addTorrent', torrent, [], {'dir': str(folder), 'onlyFiles': [1]})
 except RuntimeError as error:
  assert '可下载文件列表' in str(error)
 else:
  raise AssertionError('Invalid torrent selection accepted')
 bt = rpc('addTorrent', torrent, [], {'dir': str(folder), 'onlyFiles': [0]})
 assert status(bt)['status'] == 'waiting'
 torrent_bytes = base64.b64decode(torrent)
 info_hash = hashlib.sha1(torrent_bytes.split(b'4:info', 1)[1][:-1]).hexdigest()
 magnet = rpc('addUri', ['magnet:?xt=urn:btih:' + info_hash],
              {'dir': str(folder), 'torrent': torrent, 'onlyFiles': [0]})
 assert status(magnet)['status'] == 'waiting'
 rpc('pause', magnet)
 quark = rpc('addQuarkShareFile', ['https://pan.quark.cn/s/example'],
             {'dir': str(folder), 'split': '4'},
             {'id': 'file-id', 'token': 'file-token', 'session': 'share-token',
              'name': 'CON.txt', 'size': 42})
 queued_share = status(quark)
 try:
  rpc('resolveQuarkShareLink', 'https://pan.quark.cn/s/example',
      {'id': 'file-id', 'name': 'test.txt', 'size': 42})
 except RuntimeError as error:
  assert '文件信息不完整' in str(error)
 else:
  raise AssertionError('Share link resolution accepted a file without share credentials')
 assert queued_share['status'] == 'waiting' and queued_share['provider'] == 'quark'
 assert pathlib.Path(queued_share['files'][0]['path']).name == '_CON.txt'
 assert 'share-token' not in json.dumps(queued_share) and 'file-token' not in json.dumps(queued_share)
 rpc('remove', quark)
 rpc('pause', c)
 rpc('pause', a)
 assert status(b)['status'] == 'active'
 rpc('unpause', a)
 waiting = [row['gid'] for row in rpc('tellWaiting') if row['status'] == 'waiting']
 assert waiting == [rejected, bt, a], waiting
 rpc('shutdown')
 assert p.wait(timeout=5) == 0
 queue_gate.clear()
 p = start_engine(1)
 wait_ready(p)
 for missing in (removed, duplicate):
  try: status(missing)
  except RuntimeError as error: assert '任务不存在' in str(error)
  else: raise AssertionError('Removed HTTP task returned after restart')
  assert not (folder / (missing + '.clear-part')).exists()
 print('PASS: idempotent HTTP retry, paused/active deletion, name reuse and restart', flush=True)
 assert rpc('getQuarkAccount') == 'Updated Quark'
 rpc('clearQuarkAccount')
 assert rpc('getQuarkPreviewCookie') is None
 if os.name == 'nt':
  assert not (folder/'state'/'quark-account.dpapi').exists()
 restored = [status(task)['status'] for task in (b, rejected, bt, a, c, magnet)]
 assert restored == ['active', 'waiting', 'waiting', 'waiting', 'paused', 'paused'], restored
 queue_gate.set()
 deadline = time.monotonic() + 20
 for task, expected_state in [(b, 'complete'), (rejected, 'error'), (bt, 'active')]:
  while status(task)['status'] != expected_state:
   if time.monotonic() > deadline:
    raise RuntimeError(f'Queue failed to reach {expected_state}: {status(task)}')
   time.sleep(.05)
 assert status(a)['status'] == 'waiting'
 rpc('unpause', rejected)
 waiting = [row['gid'] for row in rpc('tellWaiting') if row['status'] == 'waiting']
 assert waiting == [a, rejected], waiting
 server.retry_allowed = True
 rpc('pause', bt)
 for task in (a, rejected):
  while status(task)['status'] != 'complete':
   if time.monotonic() > deadline:
    raise RuntimeError('HTTP did not complete after pausing BT: ' + str(status(task)))
   time.sleep(.05)
 assert status(c)['status'] == 'paused' and status(magnet)['status'] == 'paused'
 rpc('remove', bt)
 rpc('unpause', magnet)
 while status(magnet)['status'] != 'active':
  if time.monotonic() > deadline:
   raise RuntimeError('Magnet did not resume: ' + str(status(magnet)))
  time.sleep(.05)
 print('PASS: mixed HTTP/torrent/magnet FIFO, selected-file validation, pause, retry and restart', flush=True)
 rpc('remove', magnet)
 tracker = f'http://127.0.0.1:{server.server_port}/announce'.encode()
 selected_torrent = base64.b64encode(
  b'd8:announce' + str(len(tracker)).encode() + b':' + tracker + b'4:info' + torrent_info + b'e'
 ).decode()
 bt = rpc('addTorrent', selected_torrent, [], {'dir': str(folder), 'onlyFiles': [0]})
 deadline = time.monotonic() + 15
 while int(status(bt)['completedLength']) < PIECE_SIZE:
  if time.monotonic() > deadline:
   raise RuntimeError('BT did not commit the first piece: ' + str(status(bt)))
  time.sleep(.05)
 assert status(bt)['status'] == 'active'
 rpc('pause', bt)
 rpc('shutdown')
 assert p.wait(timeout=5) == 0
 p = start_engine(1)
 wait_ready(p)
 assert status(bt)['status'] == 'paused'
 bt_requests.clear()
 bt_tail_gate.set()
 rpc('unpause', bt)
 deadline = time.monotonic() + 15
 while True:
  current = status(bt)
  if current['status'] == 'complete':
   break
  if current['status'] == 'error' or time.monotonic() > deadline:
   raise RuntimeError('Selected BT transfer failed: ' + str(current))
  time.sleep(.05)
 assert len(current['files']) == 1, current
 selected_path = pathlib.Path(current['files'][0]['path'])
 assert selected_path.read_bytes() == SELECTED_BYTES
 assert not (selected_path.parent / 'skipped.bin').exists()
 assert bt_requests and set(bt_requests) == {1}, bt_requests
 print('PASS: BT restart reused the first verified piece and published only the selected file', flush=True)
 interrupted = rpc('addUri', [f'http://127.0.0.1:{server.server_port}/restart.bin'],
                   {'dir': str(folder), 'split': '1', 'sha256': expected})
 deadline = time.monotonic() + 12
 while len(server.restart_offsets) < 2:
  if time.monotonic() > deadline:
   raise RuntimeError('HTTP did not retry after connection loss: ' + str(status(interrupted)))
  time.sleep(.05)
 checkpoint = int(status(interrupted)['completedLength'])
 assert checkpoint == 65536 and server.restart_offsets[:2] == [0, checkpoint], server.restart_offsets
 state_file = folder/'state'/f'{interrupted}.json'
 while json.loads(state_file.read_text(encoding='utf-8'))['completed'] != checkpoint:
  if time.monotonic() > deadline:
   raise RuntimeError('HTTP checkpoint was not persisted')
  time.sleep(.05)
 p.kill()
 p.wait(timeout=5)
 previous_requests = len(server.restart_offsets)
 p = start_engine(50)
 wait_ready(p)
 restart_gate.set()
 deadline = time.monotonic() + 15
 while status(interrupted)['status'] != 'complete':
  if time.monotonic() > deadline:
   raise RuntimeError('HTTP did not resume after restarting: ' + str(status(interrupted)))
  time.sleep(.05)
 assert server.restart_offsets[previous_requests] == checkpoint, server.restart_offsets
 assert hashlib.sha256((folder/'restart.bin').read_bytes()).hexdigest() == expected
 print('PASS: HTTP resumed the exact byte after a broken response and forced engine restart', flush=True)
 own_file = rpc('addQuarkCloudFile', ['quark-cloud:own-file'], {'dir': str(folder)},
                {'id': 'own-file', 'name': '个人文件.txt', 'size': 42})
 deadline = time.monotonic() + 5
 while status(own_file)['status'] != 'error':
  if time.monotonic() > deadline:
   raise RuntimeError('Personal file did not fail promptly without a connected account')
  time.sleep(.05)
 assert '连接夸克账号' in status(own_file)['errorMessage']
 print('PASS: personal Quark files enter the queue and require a connected account at dispatch', flush=True)
 assert rpc('setDownloadTaskLimit', 1) == 1
 assert rpc('setDownloadTaskLimit', 50) == 50
 try:
  rpc('setDownloadTaskLimit', 51)
 except RuntimeError as error:
  assert '1 到 50' in str(error)
 else:
  raise AssertionError('Download task limit accepted 51')
 tasks = [
  rpc('addUri', [f'http://127.0.0.1:{server.server_port}/task-limit-{i}.bin'],
      {'dir': str(folder), 'split': '1'})
  for i in range(51)
 ]
 assert [status(task)['status'] for task in tasks] == ['active'] * 50 + ['waiting']
 task_limit_gate.set()
 deadline = time.monotonic() + 15
 while any(status(task)['status'] != 'complete' for task in tasks):
  if time.monotonic() > deadline:
   raise RuntimeError('The 51 queued downloads did not finish after opening the gate')
  time.sleep(.05)
 print('PASS: 50 downloads are active and the 51st stays queued', flush=True)
finally:
 queue_gate.set()
 task_limit_gate.set()
 restart_gate.set()
 bt_tail_gate.set()
 try:rpc('shutdown')
 except Exception:pass
 try:p.wait(timeout=5)
 except subprocess.TimeoutExpired:p.terminate();p.wait()
 server.shutdown();log.close()
 peer.shutdown();peer.server_close()
