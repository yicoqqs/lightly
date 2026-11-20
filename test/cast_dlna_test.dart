import 'package:flutter_test/flutter_test.dart';

import 'package:clear_download/dlna_cast.dart';

void main() {
  const description = '''
<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>&#23458;&#21381;&#30005;&#35270;</friendlyName>
    <manufacturer>Xiaomi</manufacturer>
    <modelName>Mi TV 4A</modelName>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
        <controlURL>/upnp/control/ConnectionManager</controlURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <controlURL>/upnp/control/AVTransport1</controlURL>
        <eventSubURL>/upnp/event/AVTransport1</eventSubURL>
        <SCPDURL>/AVTransport1.xml</SCPDURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <controlURL>/upnp/control/RenderingControl1</controlURL>
      </service>
    </serviceList>
  </device>
</root>''';

  test('parses a MediaRenderer description', () {
    final device = parseDeviceDescription(
      description,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(device, isNotNull);
    expect(device!.name, '客厅电视');
    expect(device.model, 'Mi TV 4A');
    expect(device.manufacturer, 'Xiaomi');
    expect(
      device.controlUrl.toString(),
      'http://192.168.1.10:49152/upnp/control/AVTransport1',
    );
    expect(device.serviceType, 'urn:schemas-upnp-org:service:AVTransport:1');
    expect(device.host, '192.168.1.10');
    expect(
      device.renderingControlUrl.toString(),
      'http://192.168.1.10:49152/upnp/control/RenderingControl1',
    );
    expect(
      device.renderingControlType,
      'urn:schemas-upnp-org:service:RenderingControl:1',
    );
  });

  test('round-trips a device through JSON', () {
    final device = parseDeviceDescription(
      description,
      'http://192.168.1.10:49152/description.xml',
    )!;
    final restored = CastDevice.fromJson(device.toJson());
    expect(restored, isNotNull);
    expect(restored!.controlUrl, device.controlUrl);
    expect(restored.name, device.name);
    expect(restored.renderingControlUrl, device.renderingControlUrl);
  });

  test('resolves an absolute control URL', () {
    final xml = description.replaceFirst(
      '/upnp/control/AVTransport1',
      'http://192.168.1.10:8080/control',
    );
    final device = parseDeviceDescription(
      xml,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(device!.controlUrl.toString(), 'http://192.168.1.10:8080/control');
  });

  test('ignores devices without AVTransport', () {
    final xml = description.replaceFirst(
      '<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>',
      '<serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>',
    );
    expect(parseDeviceDescription(xml, 'http://x/'), isNull);
  });

  test('unescapes XML entities in the friendly name', () {
    final xml = description.replaceFirst(
      '&#23458;&#21381;&#30005;&#35270;',
      '&amp;Living Room',
    );
    final device = parseDeviceDescription(xml, 'http://x/');
    expect(device!.name, '&Living Room');
  });

  test('formats a clock position for AVTransport', () {
    expect(
      escapeXml('a&b<c>"d"'),
      'a&amp;b&lt;c&gt;&quot;d&quot;',
    );
  });
}
