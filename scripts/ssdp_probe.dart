// SSDP 诊断脚本：在每块网卡上发送 M-SEARCH，并打印收到的所有 SSDP 响应。
// 用法（项目根目录）：
//   .tools\source\flutter-stable\bin\cache\dart-sdk\bin\dart.exe run scripts\ssdp_probe.dart
//
// 把完整输出发回来，即可判断是「组播没发对网卡」「防火墙拦了响应」还是「设备根本不是 DLNA」。
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  print('=== 本机 IPv4 网卡 ===');
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
  );
  final sockets = <RawDatagramSocket>[];
  final listeners = <StreamSubscription<RawSocketEvent>>[];
  var responses = 0;

  void onPacket(RawSocketEvent event, RawDatagramSocket socket) {
    if (event != RawSocketEvent.read) return;
    while (true) {
      final datagram = socket.receive();
      if (datagram == null) break;
      final text = utf8.decode(datagram.data, allowMalformed: true);
      final upper = text.toUpperCase();
      if (!upper.startsWith('HTTP/1.1 200') && !upper.startsWith('NOTIFY')) {
        continue;
      }
      responses++;
      print('\n--- 第 $responses 条响应（来自 ${datagram.address.address}:${datagram.port}）---');
      for (final line in const LineSplitter().convert(text)) {
        if (line.trim().isNotEmpty) print('  $line');
      }
    }
  }

  for (final interface in interfaces) {
    final addresses = interface.addresses
        .where((a) => a.type == InternetAddressType.IPv4 && !a.isLoopback)
        .map((a) => a.address)
        .join(', ');
    print('  ${interface.name}: $addresses');
    for (final address in interface.addresses.where(
      (a) => a.type == InternetAddressType.IPv4 && !a.isLoopback,
    )) {
      try {
        final socket = await RawDatagramSocket.bind(address, 0);
        socket.broadcastEnabled = true;
        try {
          socket.joinMulticast(InternetAddress('239.255.255.250'), interface);
        } catch (_) {}
        listeners.add(socket.listen((e) => onPacket(e, socket)));
        sockets.add(socket);
      } catch (e) {
        print('  绑定 ${address.address} 失败: $e');
      }
    }
  }

  if (sockets.isEmpty) {
    print('没有可用网卡，退出。');
    return;
  }

  const multicast = '239.255.255.250';
  void search() {
    for (final st in const [
      'urn:schemas-upnp-org:device:MediaRenderer:1',
      'ssdp:all',
    ]) {
      final message =
          'M-SEARCH * HTTP/1.1\r\n'
          'HOST: $multicast:1900\r\n'
          'MAN: "ssdp:discover"\r\n'
          'MX: 2\r\n'
          'ST: $st\r\n\r\n';
      for (final socket in sockets) {
        try {
          socket.send(utf8.encode(message), InternetAddress(multicast), 1900);
        } catch (_) {}
      }
    }
  }

  print('\n=== 开始搜索（监听 8 秒）===');
  search();
  Timer(const Duration(milliseconds: 500), search);
  Timer(const Duration(milliseconds: 1500), search);
  Timer(const Duration(milliseconds: 3000), search);

  await Future<void>.delayed(const Duration(seconds: 8));

  for (final listener in listeners) {
    await listener.cancel();
  }
  for (final socket in sockets) {
    socket.close();
  }
  print('\n=== 结束：共收到 $responses 条 SSDP 响应 ===');
  if (responses == 0) {
    print('没有收到任何响应。可能原因：');
    print(' 1) 组播被 Windows 防火墙拦截（允许「dart.exe / 轻」访问专用网络）；');
    print(' 2) 设备不是 DLNA/UPnP，而是 Chromecast / AirPlay / Miracast；');
    print(' 3) 电脑与设备不在同一子网（隔了路由或访客网络）。');
  }
}
