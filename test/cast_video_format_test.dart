import 'dart:convert';

import 'package:clear_download/cast_video_format.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object> _dovi(int profile, int compatibility) => {
  'side_data_type': 'DOVI configuration record',
  'dv_profile': profile,
  'dv_bl_signal_compatibility_id': compatibility,
};

CastHdr? _detect({String? transfer, Object? sideData}) {
  final json = jsonEncode({
    'streams': [
      {
        'codec_type': 'video',
        'codec_name': 'hevc',
        'pix_fmt': 'yuv420p10le',
        if (transfer != null) 'color_transfer': transfer,
        if (sideData != null) 'side_data_list': sideData,
      },
    ],
  });
  return parseCastLocalTracks(json)!.hdr;
}

void main() {
  test('Dolby Vision profile 5 takes precedence over transfer tags', () {
    final records = [
      {'side_data_type': 'Content light level metadata'},
      _dovi(5, 0),
    ];
    expect(_detect(sideData: records), CastHdr.dolbyVision5);
    expect(
      _detect(transfer: 'smpte2084', sideData: records),
      CastHdr.dolbyVision5,
    );
  });

  test('compatible Dolby Vision streams use the base layer', () {
    expect(_detect(sideData: [_dovi(8, 1)]), CastHdr.pq);
    expect(_detect(sideData: [_dovi(7, 6)]), CastHdr.pq);
    expect(_detect(sideData: [_dovi(8, 4)]), CastHdr.hlg);
    expect(_detect(sideData: [_dovi(8, 2)]), isNull);
    expect(_detect(transfer: 'smpte2084', sideData: [_dovi(8, 2)]), isNull);
    expect(
      _detect(transfer: 'arib-std-b67', sideData: [_dovi(8, 0)]),
      CastHdr.hlg,
    );
  });

  test('ordinary HDR, SDR and untagged 10-bit sources remain distinct', () {
    expect(_detect(transfer: 'smpte2084'), CastHdr.pq);
    expect(_detect(transfer: 'arib-std-b67'), CastHdr.hlg);
    expect(_detect(transfer: 'bt709'), isNull);
    expect(_detect(), isNull);
    expect(_detect(sideData: [_dovi(8, 0)]), isNull);
    expect(_detect(sideData: 'invalid'), isNull);
    expect(
      _detect(sideData: [
        null,
        {'side_data_type': 'Other', 'dv_profile': 5},
      ]),
      isNull,
    );
  });

  test('selects the first non-cover video for local and preview data', () {
    final json = jsonEncode({
      'streams': [
        {
          'codec_type': 'video',
          'codec_name': 'mjpeg',
          'disposition': {'attached_pic': 1},
          'color_transfer': 'smpte2084',
        },
        {'codec_type': 'audio', 'index': 1, 'codec_name': 'eac3'},
        {
          'codec_type': 'video',
          'codec_name': 'hevc',
          'width': 3840,
          'height': 1608,
          'side_data_list': [_dovi(5, 0)],
        },
        {'codec_type': 'video', 'color_transfer': 'arib-std-b67'},
      ],
    });
    final local = parseCastLocalTracks(json)!;
    expect(local.hdr, CastHdr.dolbyVision5);
    expect(local.videoCodec, 'hevc');
    expect(local.audioStream, 1);
    final preview = parseCastLocalTracks(json, format: parseCastVideoFormat(json))!;
    expect(preview.hdr, local.hdr);
    expect(preview.format?.width, 3840);
    expect(preview.format?.height, 1608);
  });
}
