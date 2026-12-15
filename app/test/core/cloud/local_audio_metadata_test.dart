import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/local_audio_metadata.dart';

Uint8List _synchsafe(int value) => Uint8List.fromList([
      (value >> 21) & 0x7F,
      (value >> 14) & 0x7F,
      (value >> 7) & 0x7F,
      value & 0x7F,
    ]);

Uint8List _u32be(int v) => Uint8List.fromList([
      (v >> 24) & 0xFF,
      (v >> 16) & 0xFF,
      (v >> 8) & 0xFF,
      v & 0xFF,
    ]);

Uint8List _u32le(int v) => Uint8List.fromList([
      v & 0xFF,
      (v >> 8) & 0xFF,
      (v >> 16) & 0xFF,
      (v >> 24) & 0xFF,
    ]);

Uint8List _id3Frame(String id, Uint8List payload,
    {bool synchsafeSize = false}) {
  final b = BytesBuilder();
  b.add(ascii.encode(id));
  b.add(synchsafeSize ? _synchsafe(payload.length) : _u32be(payload.length));
  b.add(const [0, 0]); // flags
  b.add(payload);
  return b.takeBytes();
}

void main() {
  test('文件名拆解：识别音轨号、艺术家 - 标题与上级目录专辑名', () {
    final m1 = parseFilenameMetadata('叶惠美/03. 周杰伦 - 晴天.flac');
    expect(m1.trackNo, 3);
    expect(m1.artist, '周杰伦');
    expect(m1.title, '晴天');
    expect(m1.album, '叶惠美');
    expect(m1.format, 'flac');

    final m2 = parseFilenameMetadata('纯标题.mp3');
    expect(m2.title, '纯标题');
    expect(m2.artist, '');
    expect(m2.album, '');
    expect(m2.format, 'mp3');

    expect(isSupportedLocalAudioFile('demo.MP3'), isTrue);
    expect(isSupportedLocalAudioFile('demo.flac'), isTrue);
    expect(isSupportedLocalAudioFile('readme.txt'), isFalse);
    expect(isLrcFile('01.LRC'), isTrue);
    expect(lrcMatchKey('Folder/01. Song.flac'),
        lrcMatchKey('Folder\\01. Song.lrc'));
  });

  test('ID3v2.3：提取 UTF-8/UTF-16 文本帧与 APIC 内嵌封面', () {
    final tit2 = Uint8List.fromList([3, ...utf8.encode('以父之名')]);
    // UTF-16LE with BOM: "周杰伦"
    final tpe1 = BytesBuilder()
      ..addByte(1)
      ..add(const [0xFF, 0xFE]);
    for (final cu in '周杰伦'.codeUnits) {
      tpe1.add([cu & 0xFF, (cu >> 8) & 0xFF]);
    }
    final talb = Uint8List.fromList([3, ...utf8.encode('叶惠美')]);
    final trck = Uint8List.fromList([0, ...latin1.encode('1/11')]);
    final fakeJpeg = Uint8List.fromList(List.generate(32, (i) => i + 1));
    final apic = BytesBuilder()
      ..addByte(0) // latin1
      ..add(latin1.encode('image/jpeg'))
      ..addByte(0)
      ..addByte(3) // front cover
      ..addByte(0) // empty description
      ..add(fakeJpeg);

    final body = BytesBuilder()
      ..add(_id3Frame('TIT2', tit2))
      ..add(_id3Frame('TPE1', tpe1.takeBytes()))
      ..add(_id3Frame('TALB', talb))
      ..add(_id3Frame('TRCK', trck))
      ..add(_id3Frame('APIC', apic.takeBytes()));
    final bodyBytes = body.takeBytes();

    final mp3 = BytesBuilder()
      ..add(ascii.encode('ID3'))
      ..add(const [3, 0, 0]) // v2.3, no flags
      ..add(_synchsafe(bodyBytes.length))
      ..add(bodyBytes);

    final meta = parseLocalAudioMeta(
      relativePath: 'fallback.mp3',
      headerBytes: mp3.takeBytes(),
    );
    expect(meta.title, '以父之名');
    expect(meta.artist, '周杰伦');
    expect(meta.album, '叶惠美');
    expect(meta.trackNo, 1);
    expect(meta.coverMime, 'image/jpeg');
    expect(meta.coverBytes, fakeJpeg);
  });

  test('FLAC：提取 STREAMINFO 精确时长、VORBIS_COMMENT 与 PICTURE 封面', () {
    // STREAMINFO (34 bytes): sampleRate = 44100 (0x0AC44), totalSamples = 44100 * 120 = 5292000
    final streamInfo = Uint8List(34);
    const sampleRate = 44100;
    const totalSamples = 44100 * 120;
    streamInfo[10] = (sampleRate >> 12) & 0xFF;
    streamInfo[11] = (sampleRate >> 4) & 0xFF;
    streamInfo[12] = ((sampleRate & 0x0F) << 4);
    streamInfo[13] = (totalSamples >> 32) & 0x0F;
    streamInfo[14] = (totalSamples >> 24) & 0xFF;
    streamInfo[15] = (totalSamples >> 16) & 0xFF;
    streamInfo[16] = (totalSamples >> 8) & 0xFF;
    streamInfo[17] = totalSamples & 0xFF;

    // VORBIS_COMMENT
    final comments = ['TITLE=七里香', 'ARTIST=周杰伦', 'ALBUM=七里香', 'TRACKNUMBER=02'];
    final vc = BytesBuilder()
      ..add(_u32le(4))
      ..add(ascii.encode('test'))
      ..add(_u32le(comments.length));
    for (final c in comments) {
      final raw = utf8.encode(c);
      vc
        ..add(_u32le(raw.length))
        ..add(raw);
    }
    final vcBytes = vc.takeBytes();

    // PICTURE
    final pngBytes = Uint8List.fromList(List.generate(24, (i) => 0x80 + i));
    final mime = utf8.encode('image/png');
    final pic = BytesBuilder()
      ..add(_u32be(3)) // front cover
      ..add(_u32be(mime.length))
      ..add(mime)
      ..add(_u32be(0)) // desc
      ..add(_u32be(100))
      ..add(_u32be(100))
      ..add(_u32be(24))
      ..add(_u32be(0))
      ..add(_u32be(pngBytes.length))
      ..add(pngBytes);
    final picBytes = pic.takeBytes();

    final flac = BytesBuilder()
      ..add(ascii.encode('fLaC'))
      // block 0: STREAMINFO
      ..add([0x00, 0, 0, streamInfo.length])
      ..add(streamInfo)
      // block 4: VORBIS_COMMENT
      ..add([
        0x04,
        (vcBytes.length >> 16) & 0xFF,
        (vcBytes.length >> 8) & 0xFF,
        vcBytes.length & 0xFF
      ])
      ..add(vcBytes)
      // block 6: PICTURE (last = 0x80 | 6)
      ..add([
        0x86,
        (picBytes.length >> 16) & 0xFF,
        (picBytes.length >> 8) & 0xFF,
        picBytes.length & 0xFF
      ])
      ..add(picBytes);

    final meta = parseLocalAudioMeta(
      relativePath: 'track.flac',
      headerBytes: flac.takeBytes(),
    );
    expect(meta.title, '七里香');
    expect(meta.artist, '周杰伦');
    expect(meta.album, '七里香');
    expect(meta.trackNo, 2);
    expect(meta.durationMs, 120000);
    expect(meta.coverMime, 'image/png');
    expect(meta.coverBytes, pngBytes);
  });

  test('probeHeaderBytesNeeded 识别超过初始切片的大 ID3v2 标签', () {
    final huge = BytesBuilder()
      ..add(ascii.encode('ID3'))
      ..add(const [3, 0, 0])
      ..add(_synchsafe(600000))
      ..add(Uint8List(1024));
    expect(probeHeaderBytesNeeded(huge.takeBytes()), 600010);
  });
}
