// design.md §6.3 落地注「均衡器」：均衡器的 mpv 滤镜链。
//
// 前面几条是不依赖 libmpv 的纯逻辑。最后一条在随包的 Windows libmpv 上量
// 增益：`ao=pcm` 把「本来要送到声卡的 PCM」写成文件，再按频率量幅度——不出声、
// 不开窗口，但要用随包的 libmpv-2.dll，所以只在设了 YINXIA_MPV_TEST_LIB 时
// 才跑，缺省跳过。
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:yinxia/playback/audio_backend.dart';

import '../core_test_util.dart' show deleteTempDir;

const _low = 100.0;
const _high = 5000.0;

void main() {
  final dll = Platform.environment['YINXIA_MPV_TEST_LIB'];

  group('均衡器的 mpv 滤镜链', () {
    const prefix = 'format=format=floatp,lavfi=[';

    test('lavfi 前面挂着 mpv 自带的 format 滤镜，先把音频转成平面浮点', () {
      final chain = equalizerFilterChain(List.filled(kEqBandCount, 0));
      expect(chain, startsWith(prefix));
      expect(chain, endsWith(']'));
      // 七段在同一个 lavfi 滤镜图里。
      expect('lavfi='.allMatches(chain), hasLength(1));
      final graph = chain.substring(prefix.length, chain.length - 1);
      expect(graph.split(','), hasLength(kEqBandCount));
    });

    test('增益按各段的顺序写进去，保留一位小数', () {
      expect(
        equalizerFilterChain([6, 4, 2, 0, 0, 0, -12]),
        '$prefix'
        'equalizer=f=60:t=q:w=1:g=6.0,'
        'equalizer=f=150:t=q:w=1:g=4.0,'
        'equalizer=f=400:t=q:w=1:g=2.0,'
        'equalizer=f=1000:t=q:w=1:g=0.0,'
        'equalizer=f=2400:t=q:w=1:g=0.0,'
        'equalizer=f=6000:t=q:w=1:g=0.0,'
        'equalizer=f=16000:t=q:w=1:g=-12.0'
        ']',
      );
    });

    test('增益不够 7 个时只生成前几段，多了只取前 7 段', () {
      expect(
        equalizerFilterChain([3]),
        '${prefix}equalizer=f=60:t=q:w=1:g=3.0]',
      );
      expect(
        'equalizer='.allMatches(equalizerFilterChain(List.filled(9, 1))),
        hasLength(kEqBandCount),
      );
    });

    test('关掉均衡器是空串，不挂任何滤镜', () {
      expect(equalizerFilterChain(null), isEmpty);
      expect(equalizerFilterChain(const []), isEmpty);
    });

    test('随包的 libmpv：WAV 上均衡器真的压下了对应的频段', () async {
      MediaKit.ensureInitialized(libmpv: dll);
      final directory = await Directory.systemTemp.createTemp('yinxia-eq-');
      addTearDown(() => deleteTempDir(directory));
      final tone = File('${directory.path}/tone.wav');
      await tone.writeAsBytes(_toneWav());

      final plain = await _levels(tone.path, '${directory.path}/plain.wav', '');
      final equalized = await _levels(
        tone.path,
        '${directory.path}/eq.wav',
        equalizerFilterChain(const [-12, -12, 0, 0, 0, -12, 0]),
      );

      // 信号是 100 Hz 和 5 kHz 两个等幅的正弦，各 0.25。
      expect(_db(plain.$1), closeTo(-12.04, 0.5));
      expect(_db(plain.$2), closeTo(-12.04, 0.5));
      // 60 / 150 Hz 两段和 6 kHz 那一段各降 12 dB：100 Hz 落在前两段的带上，
      // 5 kHz 落在 6 kHz 那一段的边上（实测 -12.6 dB 和 -10 dB）。滤镜要是被
      // mpv 丢掉了，这两处都是 0 dB。
      expect(_db(equalized.$1 / plain.$1), lessThan(-10));
      expect(_db(equalized.$2 / plain.$2), lessThan(-8));
    },
        skip: (!Platform.isWindows || dll == null)
            ? '要设 YINXIA_MPV_TEST_LIB 指向随包的 libmpv-2.dll'
            : false);
  });
}

/// 用 [af] 播一遍 [file]，把 mpv 的 PCM 输出写到 [dump]，返回其中 100 Hz 和
/// 5 kHz 两个分量的幅度。
Future<(double, double)> _levels(String file, String dump, String af) async {
  final player = Player(
    configuration: const PlayerConfiguration(vo: 'null'),
  );
  final disabled = <String>[];
  final logSub = player.stream.log.listen((m) {
    // mpv 配不起滤镜时不向调用方报错，只记这一条日志，然后不加滤镜地照常出声。
    if (m.text.contains('Disabling filter')) disabled.add(m.text.trim());
  });
  try {
    final native = player.platform as NativePlayer;
    // 不碰声卡：解码和滤镜之后的 PCM 直接写文件。
    await native.setProperty('ao', 'pcm');
    await native.setProperty('ao-pcm-file', dump);
    // 读回来对不上就不往下播：不出声的保证没了。
    expect(await native.getProperty('ao'), 'pcm');
    expect(await native.getProperty('ao-pcm-file'), dump);
    if (af.isNotEmpty) await native.setProperty('af', af);
    await player.open(Media(file), play: true);
    // ao=pcm 不按时间走，三秒的曲子一眨眼就「播完」；等不到说明文件没载入。
    await player.stream.completed
        .firstWhere((c) => c)
        .timeout(const Duration(seconds: 20));
    await player.stop();
  } finally {
    await logSub.cancel();
    await player.dispose();
  }
  expect(disabled, isEmpty, reason: 'mpv 把均衡器的滤镜丢掉了，没有生效');
  final bytes = File(dump).readAsBytesSync();
  return (_amplitude(bytes, _low), _amplitude(bytes, _high));
}

/// 3 秒的双音（100 Hz 和 5 kHz 各 0.25 的幅度），单声道 16 位 44.1 kHz——
/// 解码出来是交错格式，正是均衡器以前配不起来的那一种输入。
Uint8List _toneWav() {
  const rate = 44100;
  const frames = rate * 3;
  const le = Endian.little;
  final data = ByteData(44 + frames * 2)
    ..setUint32(0, 0x52494646) // RIFF
    ..setUint32(4, 36 + frames * 2, le)
    ..setUint32(8, 0x57415645) // WAVE
    ..setUint32(12, 0x666D7420) // fmt
    ..setUint32(16, 16, le)
    ..setUint16(20, 1, le) // PCM
    ..setUint16(22, 1, le) // 单声道
    ..setUint32(24, rate, le)
    ..setUint32(28, rate * 2, le)
    ..setUint16(32, 2, le)
    ..setUint16(34, 16, le)
    ..setUint32(36, 0x64617461) // data
    ..setUint32(40, frames * 2, le);
  for (var i = 0; i < frames; i++) {
    final sample = 0.25 * math.sin(2 * math.pi * _low * i / rate) +
        0.25 * math.sin(2 * math.pi * _high * i / rate);
    data.setInt16(44 + i * 2, (sample * 32767).round(), le);
  }
  return data.buffer.asUint8List();
}

/// mpv 的 `ao=pcm` 写的是带 WAV 头的单声道 PCM（WAVE_FORMAT_EXTENSIBLE：真正的
/// 格式码在 SubFormat 这个 GUID 的头 4 字节里，3 = IEEE 浮点，1 = 整数）。
/// 返回 (采样, 采样率)。
(List<double>, int) _readPcm(Uint8List bytes) {
  final bd = ByteData.sublistView(bytes);
  String tag(int offset) => String.fromCharCodes(bytes, offset, offset + 4);

  var format = 0;
  var bits = 0;
  var rate = 0;
  var dataOffset = -1;
  var dataEnd = 0;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final size = bd.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (tag(offset) == 'fmt ') {
      format = bd.getUint16(body, Endian.little);
      bits = bd.getUint16(body + 14, Endian.little);
      rate = bd.getUint32(body + 4, Endian.little);
      if (format == 0xFFFE) format = bd.getUint32(body + 24, Endian.little);
    } else if (tag(offset) == 'data') {
      dataOffset = body;
      dataEnd = math.min(body + size, bytes.length);
    }
    offset = body + size + (size & 1);
  }
  expect(dataOffset, greaterThanOrEqualTo(0), reason: 'mpv 没有写出 PCM');
  expect(rate, greaterThan(0), reason: 'WAV 头里没有采样率');
  expect([1, 3], contains(format), reason: '不认识的 PCM 格式 $format');
  expect(bits % 8, 0);

  final bytesPerSample = bits ~/ 8;
  final samples = <double>[];
  for (var i = dataOffset; i + bytesPerSample <= dataEnd; i += bytesPerSample) {
    if (format == 3) {
      samples.add(bd.getFloat32(i, Endian.little));
    } else if (bits == 16) {
      samples.add(bd.getInt16(i, Endian.little) / 32768);
    } else {
      samples.add(bd.getInt32(i, Endian.little) / 2147483648);
    }
  }
  return (samples, rate);
}

/// [bytes]（mpv 写出的 PCM）里 [frequency] 这一个分量的幅度：取正中间的一整秒。
double _amplitude(Uint8List bytes, double frequency) {
  final (samples, rate) = _readPcm(bytes);
  expect(samples.length, greaterThan(rate), reason: 'PCM 不足一秒');
  final start = (samples.length - rate) ~/ 2;
  var re = 0.0;
  var im = 0.0;
  for (var i = 0; i < rate; i++) {
    final angle = 2 * math.pi * frequency * i / rate;
    re += samples[start + i] * math.cos(angle);
    im -= samples[start + i] * math.sin(angle);
  }
  return 2 * math.sqrt(re * re + im * im) / rate;
}

double _db(double amplitude) => 20 * math.log(amplitude) / math.ln10;
