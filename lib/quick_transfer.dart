import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'bookmark_store.dart';
import 'download_settings.dart';
import 'quick_transfer_files.dart';
import 'quick_transfer_protocol.dart';
import 'quick_transfer_thumbnails.dart';

enum QuickTransferStage {
  radar,
  selecting,
  starting,
  sharing,
  connecting,
  pairing,
  review,
  queued,
  receiving,
  received,
  history,
}

typedef QuickTransferSource = ({
  QuickTransferEntry entry,
  String localPath,
  File? file,
});
typedef QuickTransferInvitation = ({String ticket, String pixels, int width});
typedef QuickTransferReceipt = ({
  String name,
  String folder,
  int files,
  int bytes,
  DateTime at,
  List<String>? items,
});

extension QuickTransferReceiptIdentity on QuickTransferReceipt {
  Object get identity => (name, folder, files, bytes, at);
}

class QuickTransferPeer {
  QuickTransferPeer(this.name, {this.totalBytes});

  final String name;
  int? totalBytes;
  String status = '等待确认接收';
  int bytes = 0;
  int files = 0;

  double? get progress {
    if (status == '已完成') return 1;
    final total = totalBytes;
    if (total == null) return null;
    if (total == 0) return 0;
    return (bytes / total).clamp(0.0, 1.0).toDouble();
  }

  bool get finished => switch (status) {
    '已完成' || '传输失败' || '对方已取消' => true,
    _ => false,
  };
}

class QuickTransferController extends ChangeNotifier {
  QuickTransferController({
    required bool privateWindow,
    this.enginePath,
    this.onPartialsReceived,
    File? historyFile,
  }) : _historyFile = privateWindow
           ? null
           : historyFile?.path ??
                 DownloadSettingsStore.forCurrentUser().file?.parent.uri
                     .resolve('quick-transfer-history.json')
                     .toFilePath();

  final String? enginePath;
  final void Function(List<String> paths)? onPartialsReceived;
  final String? _historyFile;
  final _random = Random.secure();
  final _incomingOffers =
      <String, ({QuickTransferOffer offer, DateTime seen})>{};
  final _announcementSockets = <RawDatagramSocket>[];
  final _sockets = <Socket>{};
  final _selectedPaths = <String>{};
  final List<QuickTransferSource> _sources = [];
  final List<QuickTransferReceipt> _history = [];
  final List<QuickTransferPeer> peers = [];
  final _device = quickTransferDeviceName(Platform.localHostname);
  QuickTransferStage stage = QuickTransferStage.radar;
  RawDatagramSocket? _discovery;
  Timer? _expiry;
  Timer? _announcer;
  final _servers = <ServerSocket>[];
  QuickTransferThumbnails? _sendingThumbnails;
  QuickTransferIncomingThumbnails? _incomingThumbnails;
  Completer<String?>? _choice;
  var _discoveryVersion = 0;
  var _session = 0;
  bool _disposed = false;
  bool visible = false;
  bool scanning = false;
  bool choosing = false;
  String? error;
  String? senderName;
  QuickTransferInvitation? ipv4Invitation;
  QuickTransferInvitation? ipv6Invitation;
  int bytes = 0;
  int completed = 0;
  int speed = 0;
  String currentFile = '';
  String? receivedFolder;
  List<String> receivedPartials = const [];
  List<QuickTransferEntry> incoming = const [];
  bool _incomingSupportsSelection = false;
  Set<QuickTransferEntry> _incomingSelection = const {};
  late String destination = _readDestination() ?? _defaultDestination();

  File? get _destinationFile => _historyFile == null
      ? null
      : File.fromUri(
          File(_historyFile).parent.uri.resolve('quick-transfer-settings.json'),
        );

  Iterable<QuickTransferOffer> get offers =>
      _incomingOffers.values.map((value) => value.offer);
  List<QuickTransferSource> get sources => List.unmodifiable(_sources);
  bool get canSelectIncoming =>
      stage == QuickTransferStage.review && _incomingSupportsSelection;
  Set<QuickTransferEntry> get incomingSelection => _incomingSelection;
  bool get canReceive =>
      stage == QuickTransferStage.review &&
      incoming.isNotEmpty &&
      (!canSelectIncoming || _incomingSelection.isNotEmpty);

  void selectIncoming(Set<QuickTransferEntry> entries) {
    if (!canSelectIncoming) return;
    _incomingSelection = Set.unmodifiable(entries);
    _update();
  }

  bool get canSelectSources =>
      stage == QuickTransferStage.radar ||
      stage == QuickTransferStage.selecting;
  List<QuickTransferReceipt> get history => List.unmodifiable(_history);
  bool get active => switch (stage) {
    QuickTransferStage.starting ||
    QuickTransferStage.sharing ||
    QuickTransferStage.connecting ||
    QuickTransferStage.pairing ||
    QuickTransferStage.review ||
    QuickTransferStage.queued ||
    QuickTransferStage.receiving => true,
    _ => false,
  };

  static String _defaultDestination() {
    final env = Platform.environment;
    final linuxDownload = env['CLEAR_DOWNLOAD_DEFAULT_DIR'];
    final root = Platform.isWindows
        ? '${env['USERPROFILE'] ?? Directory.current.path}/Downloads'
        : linuxDownload == null
        ? '${env['HOME'] ?? Directory.current.path}/Downloads'
        : Directory(linuxDownload).parent.path;
    return Directory.fromUri(Directory('$root/快传').absolute.uri).path;
  }

  void _update() {
    if (!_disposed) notifyListeners();
  }

  void setVisible(bool value) {
    if (visible == value) return;
    visible = value;
    if (value && stage == QuickTransferStage.radar) {
      unawaited(search());
    } else if (!value) {
      _stopSearch();
    }
    _update();
  }

  Future<Object?> _helper(String action, [String? argument]) async {
    final path =
        enginePath ??
        Platform.environment['CLEAR_DOWNLOAD_ENGINE_PATH'] ??
        Platform.environment['CLEAR_DOWNLOAD_HTTP_ENGINE_PATH'] ??
        '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}'
            'clear_http_engine${Platform.isWindows ? '.exe' : ''}';
    final result = await Process.run(
      path,
      ['--quick-transfer-$action', if (argument != null) argument],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) throw const FormatException('无法初始化快传组件');
    return jsonDecode(result.stdout as String);
  }

  Future<List<QuickTransferLink>> _links() async {
    final values = (await _helper('network')) as List;
    final links = values
        .cast<Map>()
        .map(
          (value) => QuickTransferLink(
            InternetAddress(value['ip'] as String),
            InternetAddress(value['mask'] as String),
            InternetAddress(value['broadcast'] as String),
          ),
        )
        .where((link) => link.address != link.broadcast)
        .toList();
    return links;
  }

  Future<List<InternetAddress>> _publicIpv6Addresses(
    InternetAddress? primary,
  ) async {
    try {
      final interfaces = await NetworkInterface.list();
      final preferred = interfaces
          .where((link) => link.addresses.contains(primary))
          .firstOrNull;
      return <InternetAddress>{
        ...?preferred?.addresses,
        for (final link in interfaces) ...link.addresses,
      }.where(isQuickTransferPublicIpv6Address).toList();
    } on SocketException {
      return [];
    }
  }

  Future<void> search() async {
    if (!visible || stage != QuickTransferStage.radar) return;
    _stopSearch();
    final version = _discoveryVersion;
    error = null;
    scanning = true;
    _update();
    try {
      final links = await _links();
      if (version != _discoveryVersion) return;
      if (links.isEmpty) {
        throw const FormatException('当前没有可搜索的 IPv4 网段，可粘贴连接信息接收');
      }
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        quickTransferPort,
        reuseAddress: true,
      );
      if (version != _discoveryVersion) {
        socket.close();
        return;
      }
      _discovery = socket;
      socket.readEventsEnabled = true;
      socket.writeEventsEnabled = false;
      socket.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          while (true) {
            final packet = socket.receive();
            if (packet == null) break;
            if (packet.data.length > 1200 ||
                !links.any((link) => link.contains(packet.address)) ||
                links.any((link) => link.address == packet.address)) {
              continue;
            }
            try {
              final offer = QuickTransferOffer.parse(
                jsonDecode(utf8.decode(packet.data)),
                packet.address,
              );
              if (offer == null ||
                  (_incomingOffers.length >= 24 &&
                      !_incomingOffers.containsKey(offer.id))) {
                continue;
              }
              final existing = _incomingOffers[offer.id]?.offer;
              _incomingOffers[offer.id] = (offer: offer, seen: DateTime.now());
              if (existing == null ||
                  existing.name != offer.name ||
                  existing.address != offer.address ||
                  existing.port != offer.port ||
                  existing.requiresCode != offer.requiresCode ||
                  existing.thumbnails != offer.thumbnails ||
                  existing.selectFiles != offer.selectFiles ||
                  existing.partialRanges != offer.partialRanges ||
                  existing.fingerprint != offer.fingerprint) {
                _update();
              }
            } on FormatException {
              // Ignore datagrams from unrelated applications.
            }
          }
        },
        onError: (Object cause) {
          if (version != _discoveryVersion) return;
          _stopSearch();
          error = _message(cause);
          _update();
        },
      );
      _expiry = Timer.periodic(const Duration(seconds: 1), (_) {
        final now = DateTime.now();
        final before = _incomingOffers.length;
        _incomingOffers.removeWhere(
          (_, value) => now.difference(value.seen) > const Duration(seconds: 3),
        );
        if (before != _incomingOffers.length) _update();
      });
    } catch (cause) {
      if (version != _discoveryVersion) return;
      _stopSearch();
      error = _message(cause);
      _update();
    }
  }

  void _stopSearch() {
    _discoveryVersion++;
    _expiry?.cancel();
    _expiry = null;
    _discovery?.close();
    _discovery = null;
    _incomingOffers.clear();
    scanning = false;
  }

  void _go(QuickTransferStage next) {
    stage = next;
    if (next != QuickTransferStage.radar) _stopSearch();
    _update();
  }

  void selectFiles() {
    error = null;
    _go(QuickTransferStage.selecting);
  }

  Future<void> addPaths(List<String> paths) async {
    if (!canSelectSources || choosing || paths.isEmpty) {
      return;
    }
    choosing = true;
    error = null;
    _update();
    final session = _session;
    final added = <QuickTransferSource>[];
    final addedPaths = <String>{};
    Future<void> add(String path, List<String> parts) async {
      if (!_current(session)) return;
      if (_sources.length + added.length >= quickTransferEntryLimit ||
          parts.length > 32) {
        throw const FormatException('文件或目录层级超过快传限制');
      }
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        added.add((
          entry: QuickTransferEntry(parts, true, null),
          localPath: path,
          file: null,
        ));
        await for (final child in Directory(path).list(followLinks: false)) {
          if (child is Link) continue;
          await add(child.path, [...parts, _baseName(child.path)]);
        }
      } else if (type == FileSystemEntityType.file) {
        final file = File(path);
        added.add((
          entry: await QuickTransferPartial.entryFor(file, parts),
          localPath: path,
          file: file,
        ));
      } else {
        throw const FormatException('所选项目不是普通文件或文件夹');
      }
    }

    try {
      for (final raw in paths) {
        if (!_current(session)) return;
        final path = File(raw).absolute.path;
        if (_selectedPaths.contains(path) || !addedPaths.add(path)) continue;
        await add(path, [_baseName(path)]);
      }
      if (!_current(session) || !canSelectSources) return;
      if (added.isNotEmpty) {
        parseQuickTransferEntries(
          [
            ..._sources,
            ...added,
          ].map((source) => source.entry.toJson()).toList(),
          windows: Platform.isWindows,
          partialRanges: true,
        );
        _selectedPaths.addAll(addedPaths);
        _sources.addAll(added);
      }
    } catch (cause) {
      if (_current(session)) error = _message(cause);
    } finally {
      if (_current(session)) {
        choosing = false;
        _update();
      }
    }
  }

  void clearSelection() {
    if (choosing) return;
    _sources.clear();
    _selectedPaths.clear();
    error = null;
    _update();
  }

  void removeSource(QuickTransferSource selected) {
    if (!canSelectSources || choosing || !_sources.contains(selected)) return;
    final path = selected.entry.path.join('/');
    _sources.removeWhere((source) {
      final name = source.entry.path.join('/');
      return name == path || name.startsWith('$path/');
    });
    if (selected.entry.path.length == 1) {
      _selectedPaths.remove(selected.localPath);
    }
    error = null;
    _update();
  }

  void removePeerRecord(QuickTransferPeer peer) {
    if (peer.finished && peers.remove(peer)) _update();
  }

  void clearPeerRecords() {
    final previousCount = peers.length;
    peers.removeWhere((peer) => peer.finished);
    if (peers.length != previousCount) _update();
  }

  static String _baseName(String path) =>
      (Platform.isWindows ? path.replaceAll('/', '\\') : path)
          .split(Platform.pathSeparator)
          .lastWhere((part) => part.isNotEmpty, orElse: () => '');

  Future<void> beginSending(String pairingCode) async {
    if (!canSelectSources || _sources.isEmpty || choosing) {
      return;
    }
    final code = pairingCode.trim();
    if (utf8.encode(code).length > 128 ||
        code.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      error = '配对码格式无效';
      _update();
      return;
    }
    final selectionStage = stage;
    final session = ++_session;
    final items = List<QuickTransferSource>.of(_sources);
    final totalBytes = quickTransferTotalBytes(
      items.map((source) => source.entry),
    );
    ipv4Invitation = null;
    ipv6Invitation = null;
    peers.clear();
    error = null;
    _go(QuickTransferStage.starting);
    try {
      final links = await _links();
      if (!_current(session)) return;
      final ipv6Addresses = await _publicIpv6Addresses(
        links.firstOrNull?.address,
      );
      if (!_current(session)) return;
      if (links.isEmpty && ipv6Addresses.isEmpty) {
        throw const FormatException('当前网络没有可用的 IPv4 或公网 IPv6 地址');
      }
      final routedIpv4 = links
          .map((link) => link.address)
          .where(isQuickTransferPrivateAddress)
          .firstOrNull;
      final identity = (await _helper('identity')) as Map;
      if (!_current(session)) return;
      final context = SecurityContext()
        ..useCertificateChainBytes(
          utf8.encode(identity['certificate'] as String),
        )
        ..usePrivateKeyBytes(utf8.encode(identity['key'] as String));
      final id = transferHex(List.generate(16, (_) => _random.nextInt(256)));
      final key = transferHex(List.generate(16, (_) => _random.nextInt(256)));
      QuickTransferOffer makeOffer(
        ServerSocket server,
        InternetAddress address,
      ) => QuickTransferOffer(
        id: id,
        name: _device,
        address: address,
        port: server.port,
        fingerprint: identity['fingerprint'] as String,
        requiresCode: code.isNotEmpty,
        thumbnails: true,
        selectFiles: true,
        partialRanges: items.any((item) => item.entry.partial != null),
        deviceType: 'desktop',
      );

      final shares = <(ServerSocket, QuickTransferOffer)>[];
      QuickTransferOffer? lanOffer;
      if (links.isNotEmpty) {
        final server = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          0,
          backlog: 8,
        );
        if (!_current(session)) {
          await server.close();
          return;
        }
        _servers.add(server);
        lanOffer = makeOffer(server, links.first.address);
        shares.add((server, lanOffer));
      }
      for (final address in ipv6Addresses) {
        final ServerSocket server;
        try {
          server = await ServerSocket.bind(
            address,
            0,
            backlog: 8,
            v6Only: true,
          );
        } on SocketException {
          continue;
        }
        if (!_current(session)) {
          await server.close();
          return;
        }
        _servers.add(server);
        shares.add((server, makeOffer(server, address)));
        break;
      }
      if (shares.isEmpty) {
        throw const FormatException('无法启动 IPv6 文件快传');
      }
      final message = lanOffer == null
          ? null
          : utf8.encode(jsonEncode(lanOffer.toJson()));
      final broadcasts =
          <({RawDatagramSocket socket, InternetAddress address})>[];
      for (final link in links) {
        try {
          final socket = await RawDatagramSocket.bind(link.address, 0);
          if (!_current(session)) {
            socket.close();
            return;
          }
          socket.broadcastEnabled = true;
          _announcementSockets.add(socket);
          broadcasts.add((socket: socket, address: link.broadcast));
        } on SocketException {
          // The other interfaces and the QR still work if an adapter disappears.
        }
      }
      final thumbnails = _sendingThumbnails = QuickTransferThumbnails(
        videoSize: 192,
      );
      for (final (server, offer) in shares) {
        final isIpv6 = offer.address.type == InternetAddressType.IPv6;
        final routedAddress = isIpv6 ? offer.address : routedIpv4;
        final invite = offer.toJson(ticket: true);
        final ticket = jsonEncode({
          ...invite,
          if (routedAddress != null) 'host': routedAddress.address,
          if (routedAddress != null) 'crossSubnetKey': key,
        });
        final qr =
            (await _helper('qr', isIpv6 ? ticket : jsonEncode(invite))) as Map;
        if (!_current(session)) return;
        final invitation = (
          ticket: ticket,
          pixels: qr['pixels'] as String,
          width: qr['width'] as int,
        );
        if (isIpv6) {
          ipv6Invitation = invitation;
        } else {
          ipv4Invitation = invitation;
        }
        final crossSubnetKey = routedAddress == null ? null : key;
        server.listen(
          (raw) {
            final sameSubnet =
                !isIpv6 &&
                links.any((link) => link.contains(raw.remoteAddress));
            final routed = isIpv6
                ? isQuickTransferIpv6Address(raw.remoteAddress)
                : isQuickTransferPrivateAddress(raw.remoteAddress);
            if (!_current(session) ||
                _sockets.length >= 4 ||
                (!sameSubnet && (crossSubnetKey == null || !routed))) {
              raw.destroy();
              return;
            }
            _sockets.add(raw);
            unawaited(
              _sendPeer(
                session,
                raw,
                context,
                offer,
                code,
                items,
                thumbnails,
                totalBytes: totalBytes,
                requiredCrossSubnetKey: sameSubnet ? null : crossSubnetKey,
              ),
            );
          },
          onError: (Object cause) {
            if (_current(session)) _fail(cause, selectionStage);
          },
        );
      }
      final start = DateTime.now();
      void announce() {
        if (message == null) return;
        for (final target in broadcasts) {
          try {
            target.socket.send(message, target.address, quickTransferPort);
          } on SocketException {
            // A dead network adapter does not affect connected peers.
          }
        }
      }

      _go(QuickTransferStage.sharing);
      announce();
      _announcer = Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (_sockets.isEmpty &&
            DateTime.now().difference(start) > const Duration(minutes: 10)) {
          _fail(const FormatException('发送邀请已结束，请重新开始发送'), selectionStage);
          return;
        }
        announce();
      });
    } catch (cause) {
      if (_current(session)) _fail(cause, selectionStage);
    }
  }

  Future<void> _sendPeer(
    int session,
    Socket raw,
    SecurityContext context,
    QuickTransferOffer offer,
    String code,
    List<QuickTransferSource> items,
    QuickTransferThumbnails thumbnails, {
    required int? totalBytes,
    required String? requiredCrossSubnetKey,
  }) async {
    QuickTransferWire? wire;
    QuickTransferPeer? peer;
    try {
      final secure = await SecureSocket.secureServer(
        raw,
        context,
      ).timeout(const Duration(seconds: 8));
      if (!_current(session)) {
        secure.destroy();
        return;
      }
      _sockets.remove(raw);
      _sockets.add(secure);
      wire = QuickTransferWire(secure);
      wire.timeout = code.isEmpty
          ? const Duration(seconds: 8)
          : const Duration(seconds: 115);
      Map? request;
      for (var attempt = 0; attempt < 5; attempt++) {
        final value = await wire.message(limit: 1024);
        if (value is! Map || value['id'] != offer.id) return;
        if (requiredCrossSubnetKey != null) {
          final key = value['crossSubnetKey'];
          if (key is! String ||
              !transferBytesEqual(
                ascii.encode(requiredCrossSubnetKey),
                utf8.encode(key),
              )) {
            return;
          }
        }
        if (code.isEmpty && value['verifyCode'] != true) {
          request = value;
          break;
        }
        final given = value['pairingCode'];
        final matched =
            code.isNotEmpty &&
            value['verifyCode'] == true &&
            given is String &&
            transferBytesEqual(utf8.encode(code), utf8.encode(given));
        if (!matched) {
          await Future<void>.delayed(const Duration(milliseconds: 650));
        }
        wire.writeByte(matched ? 1 : 0);
        await wire.flush();
        if (matched) {
          request = value;
          break;
        }
        if (code.isEmpty || value['verifyCode'] != true) return;
      }
      if (request == null || !_current(session)) return;
      final compact = offer.partialRanges && request['partialRanges'] == true;
      final peerItems = !offer.partialRanges || compact
          ? items
          : [
              for (final source in items)
                (
                  file: source.file,
                  localPath: source.localPath,
                  entry: source.entry.forPeer(partialRanges: false),
                ),
            ];
      final currentPeer = QuickTransferPeer(
        quickTransferDeviceName(request['name']?.toString() ?? ''),
        totalBytes: identical(peerItems, items)
            ? totalBytes
            : quickTransferTotalBytes(peerItems.map((s) => s.entry)),
      );
      peer = currentPeer;
      if (peers.length >= 24) peers.removeWhere((peer) => peer.finished);
      peers.add(currentPeer);
      _update();
      wire.timeout = const Duration(seconds: 120);
      wire.writeByte(1);
      await wire.writeMessage(
        peerItems.map((source) => source.entry.toJson()).toList(),
      );
      final accepted = await _awaitAcceptance(
        wire,
        peerItems,
        request['thumbnails'] == true,
        thumbnails,
        selectFiles: offer.selectFiles && request['selectFiles'] == true,
      );
      if (accepted == null) {
        currentPeer.status = '对方已取消';
        return;
      }
      if (!_current(session)) return;
      wire.timeout = const Duration(seconds: 45);
      currentPeer.totalBytes = quickTransferTotalBytes(
        accepted.map((source) => source.entry),
      );
      currentPeer.status = '正在发送';
      _update();
      final clock = Stopwatch()..start();
      var sent = 0;
      for (final source in accepted) {
        if (!_current(session)) return;
        final file = source.file;
        if (file == null) continue;
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw const FileSystemException('所选文件已变更');
        }
        sent += await wire.sendFile(file, source.entry.bytes, (size) {
          currentPeer.bytes = sent + size;
          if (clock.elapsedMilliseconds >= 250) {
            clock.reset();
            _update();
          }
        }, partial: source.entry.partial);
        currentPeer.bytes = sent;
        currentPeer.files++;
        _update();
      }
      currentPeer.status = await wire.byte() == 1 ? '已完成' : '传输失败';
    } catch (_) {
      if (peer != null) peer.status = '传输失败';
    } finally {
      _sockets.remove(raw);
      if (wire != null) {
        _sockets.remove(wire.socket);
        wire.destroy();
      } else {
        raw.destroy();
      }
      if (_current(session)) _update();
    }
  }

  Future<List<QuickTransferSource>?> _awaitAcceptance(
    QuickTransferWire wire,
    List<QuickTransferSource> items,
    bool previews,
    QuickTransferThumbnails thumbnails, {
    required bool selectFiles,
  }) async {
    var response = await wire.byte();
    while (previews && response == quickTransferThumbnailRequest) {
      final index = await wire.int32();
      final source = index >= 0 && index < items.length ? items[index] : null;
      final file = source?.file;
      final thumbnail = file == null
          ? null
          : await thumbnails
                .forFile(file, source!.entry)
                .timeout(const Duration(seconds: 3), onTimeout: () => null);
      await wire.writeThumbnail(thumbnail);
      response = await wire.byte();
    }
    if (response == 1) return items;
    if (response == 0) return null;
    if (response != quickTransferSelectionRequest || !selectFiles) {
      throw const FormatException('无效的接收确认');
    }
    final count = await wire.int32();
    if (count < 1 || count > items.length) {
      throw const FormatException('选择的接收文件无效');
    }
    final selected = <int>[];
    for (var index = 0; index < count; index++) {
      selected.add(await wire.int32());
    }
    final indices = quickTransferSelectionWithParents(
      items.map((source) => source.entry).toList(),
      selected,
    );
    return [for (final index in indices) items[index]];
  }

  Future<void> connectTicket(String input) async {
    if (stage != QuickTransferStage.radar) return;
    final session = _session;
    try {
      final parsed = QuickTransferOffer.parseTicket(input);
      if (parsed == null) throw const FormatException();
      final (:offer, :crossSubnetKey) = parsed;
      final routed =
          crossSubnetKey != null &&
          (isQuickTransferPrivateAddress(offer.address) ||
              isQuickTransferIpv6Address(offer.address));
      final sameSubnet = routed
          ? false
          : (await _links()).any((link) => link.contains(offer.address));
      if (!_current(session) || !visible || stage != QuickTransferStage.radar) {
        return;
      }
      if (!routed && !sameSubnet) {
        throw const FormatException('这份连接信息仅支持同网段，请让发送方使用新版轻在内网重新复制连接信息');
      }
      await _connect(offer, crossSubnetKey: crossSubnetKey);
    } catch (cause) {
      if (!_current(session) || !visible || stage != QuickTransferStage.radar) {
        return;
      }
      error = cause is FormatException && cause.message.isNotEmpty
          ? cause.message
          : '快传连接信息无效';
      _update();
    }
  }

  Future<void> connect(QuickTransferOffer offer) => _connect(offer);

  Future<void> _connect(
    QuickTransferOffer offer, {
    String? crossSubnetKey,
  }) async {
    if (stage != QuickTransferStage.radar) return;
    final session = ++_session;
    senderName = offer.name;
    receivedFolder = null;
    receivedPartials = const [];
    incoming = const [];
    _incomingSupportsSelection = false;
    _incomingSelection = const {};
    error = null;
    _go(QuickTransferStage.connecting);
    QuickTransferWire? wire;
    try {
      final secure = await SecureSocket.connect(
        offer.address,
        offer.port,
        context: SecurityContext(),
        onBadCertificate: (certificate) =>
            transferCertificateMatches(certificate, offer.fingerprint),
        timeout: const Duration(seconds: 8),
      );
      final certificate = secure.peerCertificate;
      if (!_current(session) ||
          certificate == null ||
          !transferCertificateMatches(certificate, offer.fingerprint)) {
        secure.destroy();
        if (!_current(session)) return;
        throw const FormatException('发送方身份校验失败');
      }
      _sockets.add(secure);
      wire = QuickTransferWire(secure);
      final request = <String, Object>{
        'id': offer.id,
        'name': _device,
        'queue': offer.queue,
        if (offer.thumbnails) 'thumbnails': true,
        if (offer.selectFiles) 'selectFiles': true,
        if (offer.partialRanges) 'partialRanges': true,
        if (crossSubnetKey != null) 'crossSubnetKey': crossSubnetKey,
      };
      if (offer.requiresCode) {
        var accepted = false;
        for (var attempt = 0; attempt < 5; attempt++) {
          error = attempt > 0 ? '配对码不正确，请重试' : null;
          final code = await _ask(
            QuickTransferStage.pairing,
            const Duration(seconds: 105),
          );
          if (code == null || !_current(session)) return;
          await wire.writeMessage({
            ...request,
            'verifyCode': true,
            'pairingCode': code,
          });
          if (await wire.byte() == 1) {
            accepted = true;
            break;
          }
        }
        if (!accepted) throw const FormatException('配对次数已用完，请重新连接');
      } else {
        await wire.writeMessage(request);
      }
      error = null;
      if (await wire.byte() != 1) throw const FormatException('发送方拒绝了连接');
      final entries = parseQuickTransferEntries(
        await wire.message(),
        windows: Platform.isWindows,
        partialRanges: offer.partialRanges,
      );
      if (!_current(session)) return;
      incoming = entries;
      _incomingSupportsSelection = offer.selectFiles;
      final previews = offer.thumbnails
          ? QuickTransferIncomingThumbnails(wire)
          : null;
      _incomingThumbnails = previews;
      destination = _readDestination() ?? destination;
      final target = await _ask(
        QuickTransferStage.review,
        const Duration(seconds: 110),
      );
      if (!_current(session)) return;
      final selected = target != null && offer.selectFiles
          ? quickTransferSelectionWithParents(entries, [
              for (final (index, entry) in entries.indexed)
                if (_incomingSelection.contains(entry)) index,
            ], windows: Platform.isWindows)
          : null;
      _incomingThumbnails = null;
      await previews?.finish();
      if (!_current(session)) return;
      if (target == null) {
        wire.writeByte(0);
        await wire.flush();
        if (_current(session)) home();
        return;
      }
      await _receive(
        session,
        wire,
        offer,
        Directory(target),
        selected == null
            ? entries
            : [for (final index in selected) entries[index]],
        selection: selected?.length == entries.length ? null : selected,
      );
    } catch (cause) {
      if (_current(session)) {
        _fail(
          crossSubnetKey != null && cause is SocketException
              ? const FormatException('无法连接发送方，请检查分享状态、连接信息和网络连通性')
              : cause,
          QuickTransferStage.radar,
        );
      }
    } finally {
      if (wire != null) {
        _sockets.remove(wire.socket);
        wire.destroy();
      }
    }
  }

  Future<Uint8List?> readIncomingThumbnail(QuickTransferEntry entry) {
    final previews = _incomingThumbnails;
    if (previews == null || !supportsQuickTransferThumbnail(entry)) {
      return Future.value();
    }
    return previews.read(incoming.indexOf(entry));
  }

  Future<String?> _ask(QuickTransferStage next, Duration timeout) async {
    final choice = Completer<String?>();
    _choice = choice;
    _go(next);
    try {
      return await choice.future.timeout(timeout);
    } finally {
      if (identical(_choice, choice)) _choice = null;
    }
  }

  void submit(String value) {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) choice.complete(value);
  }

  void receiveSelected() {
    if (canReceive) submit(destination);
  }

  void reject() {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) choice.complete(null);
  }

  String? _readDestination() {
    final file = _destinationFile;
    if (file == null || !file.existsSync()) return null;
    try {
      final value = jsonDecode(file.readAsStringSync());
      final path = value is Map ? value['destination'] : null;
      return path is String &&
              !path.contains('\x00') &&
              Directory(path).isAbsolute
          ? path
          : null;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  bool updateDestination(String path) {
    final normalized = Platform.isWindows ? path.replaceAll('/', r'\') : path;
    if (normalized.contains('\x00') || !Directory(normalized).isAbsolute) {
      error = '请输入完整的保存目录路径';
      _update();
      return false;
    }
    destination = Directory.fromUri(
      Directory(normalized).uri.normalizePath(),
    ).path;
    error = null;
    if (_destinationFile case final file?) {
      try {
        withProfileFileWriteLock(file, () {
          _replaceProfileJson(file.path, {'destination': destination});
        });
      } on FileSystemException {
        error = '本次保存位置已更改，无法记住该目录';
      }
    }
    _update();
    return true;
  }

  Future<void> _receive(
    int session,
    QuickTransferWire wire,
    QuickTransferOffer offer,
    Directory root,
    List<QuickTransferEntry> entries, {
    required List<int>? selection,
  }) async {
    await root.create(recursive: true);
    if (entries.any((entry) => entry.partial != null)) {
      await checkQuickTransferSpace(root, entries);
    }
    final staging = await root.createTemp('.lightly-transfer-');
    try {
      if (!_current(session)) return;
      incoming = entries;
      bytes = completed = speed = 0;
      currentFile = '';
      if (selection == null) {
        wire.writeByte(1);
      } else {
        wire.writeByte(quickTransferSelectionRequest);
        wire.writeInt(selection.length);
        for (final index in selection) {
          wire.writeInt(index);
        }
      }
      await wire.flush();
      if (offer.queue) {
        wire.timeout = const Duration(seconds: 15);
        while (true) {
          final state = await wire.byte();
          if (state == 1) break;
          if (state != 0) throw const FormatException('无效的传输排队状态');
          if (stage != QuickTransferStage.queued && _current(session)) {
            _go(QuickTransferStage.queued);
          }
        }
      }
      if (!_current(session)) return;
      wire.timeout = const Duration(seconds: 45);
      _go(QuickTransferStage.receiving);
      final clock = Stopwatch()..start();
      var lastReport = 0;
      var received = 0;
      final partials = <QuickTransferEntry>[];
      for (final entry in entries) {
        if (!_current(session)) return;
        final path = '${staging.path}/${entry.path.join('/')}';
        if (entry.directory) {
          await Directory(path).create();
        } else {
          currentFile = entry.path.last;
          received += await wire.receiveFile(File(path), entry.bytes, (size) {
            if (!_current(session)) return;
            bytes = received + size;
            final elapsed = clock.elapsedMilliseconds;
            if (elapsed - lastReport >= 250) {
              speed = bytes * 1000 ~/ elapsed;
              lastReport = elapsed;
              _update();
            }
          }, partial: entry.partial);
          if (!_current(session)) return;
          if (entry.partial != null) {
            partials.add(entry);
          } else if (path.toLowerCase().endsWith('.clear-part')) {
            // Older senders transmit a complete file, even for sparse tasks.
            // Only offer to resume if a valid task trailer was actually saved.
            try {
              final saved = await QuickTransferPartial.entryFor(
                File(path),
                entry.path,
              );
              if (saved.partial != null) partials.add(entry);
            } on FormatException {
              // A legacy or unrelated .clear-part remains an ordinary file.
            }
          }
          completed++;
          bytes = received;
          _update();
        }
      }
      if (!_current(session)) return;
      final items = publishQuickTransferFiles(staging, root, entries);
      receivedFolder = root.path;
      receivedPartials = quickTransferPublishedPaths(
        root,
        entries,
        items,
        partials,
      );
      final receipt = (
        name: offer.name,
        folder: root.path,
        files: completed,
        bytes: received,
        at: DateTime.now(),
        items: items,
      );
      try {
        _saveReceipt(receipt);
      } on FileSystemException {
        _history.insert(0, receipt);
        error = '文件已保存，写入接收历史失败';
      }
      _go(QuickTransferStage.received);
      try {
        wire.writeByte(1);
        await wire.flush();
      } catch (_) {
        // The completed and verified files remain available if the peer disconnected.
      }
      if (_current(session) && receivedPartials.isNotEmpty) {
        // An optional UI prompt must not turn a published transfer into a
        // failed transfer or cause the peer to resend already saved files.
        try {
          onPartialsReceived?.call(receivedPartials);
        } catch (cause) {
          if (kDebugMode) debugPrint('Quick transfer resume prompt: $cause');
        }
      }
    } finally {
      try {
        if (await staging.exists()) await staging.delete(recursive: true);
      } on FileSystemException catch (cause) {
        if (kDebugMode) debugPrint('Quick transfer staging cleanup: $cause');
      }
    }
  }

  void showHistory() {
    error = null;
    try {
      final saved = _readHistory();
      if (_historyFile != null) {
        _history
          ..clear()
          ..addAll(saved);
      }
    } on FormatException {
      error = '无法读取接收历史';
    } on FileSystemException {
      error = '无法读取接收历史';
    }
    _go(QuickTransferStage.history);
  }

  void removeHistoryRecord(QuickTransferReceipt receipt) => _changeHistory((
    saved,
  ) {
    final index = saved.indexWhere((item) => item.identity == receipt.identity);
    if (index >= 0) saved.removeAt(index);
  }, '无法删除接收记录');

  void clearHistory() => _changeHistory((saved) => saved.clear(), '无法清空接收历史');

  Future<List<QuickTransferEntry>?> readHistoryFiles(
    QuickTransferReceipt receipt,
  ) async {
    final directory = Directory(receipt.folder).absolute;
    if (!await directory.exists()) return null;

    final rootDepth = directory.uri.pathSegments.length - 1;
    final entries = <QuickTransferEntry>[];
    Future<void> readEntry(FileSystemEntity entity) async {
      final parts = entity.uri.pathSegments
          .skip(rootDepth)
          .where((part) => part.isNotEmpty)
          .toList();
      if (entity is Directory) {
        entries.add(QuickTransferEntry(parts, true, null));
      } else if (entity is File) {
        final stat = await entity.stat();
        if (stat.type == FileSystemEntityType.file) {
          entries.add(QuickTransferEntry(parts, false, stat.size));
        }
      }
    }

    if (receipt.items case final items?) {
      for (final name in items) {
        final child = File.fromUri(
          directory.uri.resolveUri(Uri(pathSegments: [name])),
        );
        final type = await FileSystemEntity.type(
          child.path,
          followLinks: false,
        );
        if (type == FileSystemEntityType.directory) {
          final folder = Directory(child.path);
          await readEntry(folder);
          await for (final item in folder.list(
            recursive: true,
            followLinks: false,
          )) {
            await readEntry(item);
          }
        } else if (type == FileSystemEntityType.file) {
          await readEntry(child);
        }
      }
    } else {
      await for (final entity in directory.list(
        recursive: true,
        followLinks: false,
      )) {
        await readEntry(entity);
      }
    }
    entries.sort((a, b) => a.path.join('/').compareTo(b.path.join('/')));
    return entries;
  }

  void _changeHistory(
    void Function(List<QuickTransferReceipt>) edit,
    String failure,
  ) {
    try {
      _editHistory(edit);
      error = null;
    } on FormatException {
      error = failure;
    } on FileSystemException {
      error = failure;
    }
    _update();
  }

  List<QuickTransferReceipt> _readHistory() {
    final path = _historyFile;
    if (path == null || !File(path).existsSync()) return [];
    final value = jsonDecode(File(path).readAsStringSync());
    if (value is! List) throw const FormatException();
    return value
        .whereType<Map>()
        .where(
          (item) =>
              item['name'] is String &&
              item['folder'] is String &&
              item['files'] is int &&
              item['bytes'] is int &&
              item['at'] is String &&
              DateTime.tryParse(item['at'] as String) != null,
        )
        .map(
          (item) => (
            name: item['name'] as String,
            folder: item['folder'] as String,
            files: item['files'] as int,
            bytes: item['bytes'] as int,
            at: DateTime.parse(item['at'] as String),
            items: switch (item['items']) {
              List value =>
                value
                    .whereType<String>()
                    .where(_historyItemName)
                    .take(quickTransferEntryLimit)
                    .toList(),
              _ => null,
            },
          ),
        )
        .take(100)
        .toList();
  }

  static bool _historyItemName(String name) =>
      name.trim().isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains('\x00') &&
      (!Platform.isWindows || (!name.contains(r'\') && !name.contains(':')));

  void _saveReceipt(QuickTransferReceipt receipt) {
    if (_historyFile == null) {
      _history.insert(0, receipt);
      return;
    }
    _editHistory((saved) {
      if (saved.length == 100) saved.removeLast();
      saved.insert(0, receipt);
    }, recoverMalformed: true);
  }

  void _editHistory(
    void Function(List<QuickTransferReceipt>) edit, {
    bool recoverMalformed = false,
  }) {
    final path = _historyFile;
    if (path == null) {
      edit(_history);
      return;
    }
    final file = File(path);
    withProfileFileWriteLock(file, () {
      List<QuickTransferReceipt> saved;
      try {
        saved = _readHistory();
      } on FormatException {
        if (!recoverMalformed) rethrow;
        saved = [];
      }
      edit(saved);
      _replaceProfileJson(path, [
        for (final item in saved)
          {
            'name': item.name,
            'folder': item.folder,
            'files': item.files,
            'bytes': item.bytes,
            'at': item.at.toIso8601String(),
            if (item.items != null) 'items': item.items,
          },
      ]);
      _history
        ..clear()
        ..addAll(saved);
    });
  }

  void _replaceProfileJson(String path, Object value) {
    final temporary = File('$path.${_random.nextInt(1 << 32)}.tmp');
    try {
      temporary.writeAsStringSync(jsonEncode(value), flush: true);
      temporary.renameSync(path);
    } finally {
      if (temporary.existsSync()) temporary.deleteSync();
    }
  }

  bool _current(int session) => !_disposed && session == _session;

  void _stopSession() {
    _session++;
    _sendingThumbnails?.dispose();
    _sendingThumbnails = null;
    _incomingThumbnails?.close();
    _incomingThumbnails = null;
    _incomingSupportsSelection = false;
    _incomingSelection = const {};
    if (_choice case final choice? when !choice.isCompleted) {
      choice.complete(null);
    }
    _choice = null;
    _announcer?.cancel();
    _announcer = null;
    for (final server in _servers) {
      server.close().ignore();
    }
    _servers.clear();
    for (final socket in _announcementSockets) {
      socket.close();
    }
    _announcementSockets.clear();
    ipv4Invitation = null;
    ipv6Invitation = null;
    final connections = _sockets.toList();
    _sockets.clear();
    for (final socket in connections) {
      socket.destroy();
    }
    choosing = false;
  }

  void home() {
    _stopSession();
    receivedPartials = const [];
    error = null;
    _go(QuickTransferStage.radar);
    if (visible) unawaited(search());
  }

  void _fail(Object cause, QuickTransferStage next) {
    if (kDebugMode) debugPrint('Quick transfer: $cause');
    _stopSession();
    error = _message(cause);
    _go(next);
  }

  static String _message(Object cause) => switch (cause) {
    FormatException(:final message) => message.isEmpty ? '快传数据不正确' : message,
    TimeoutException() => '连接或传输超时，请重试',
    FileSystemException() => '无法读取或保存文件，请检查路径和可用空间',
    ProcessException() => '无法启动快传组件，请使用完整的轻安装包',
    HandshakeException() => '无法验证发送方身份，请重新连接',
    _ => '快传连接失败，请确认设备处于同一局域网',
  };

  @override
  void dispose() {
    _disposed = true;
    _stopSearch();
    _stopSession();
    super.dispose();
  }
}
