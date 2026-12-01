// ignore_for_file: avoid_print, deprecated_export_use
//
// 一次性探针：验证随包的 libmpv 支持 gapless-audio 和 lavfi equalizer（FR-5.7 / 5.8）。
// 2026-12-01 结论：media_kit_libs_windows_audio **和** _video 两个 flavor 的 libmpv
// 都没有可用的 libavfilter（aresample 缺席 → Disabling filter lavfi），所以均衡器
// 在随包的解码库上设了不出声；换 flavor 没用（已试过并回退），要自己带一份完整
// ffmpeg 的 libmpv 才行。换 DLL 后记得删 build/windows/x64/libmpv 让插件重新解压。
// 跑法（app/ 下）：dart run tool/mpv_probe.dart
import 'dart:io';
import 'dart:math' as math;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit/src/player/native/player/real.dart';

Future<void> main() async {
  final dll = Platform.script
      .resolve('../build/windows/x64/runner/Release/libmpv-2.dll')
      .toFilePath();
  MediaKit.ensureInitialized(libmpv: dll);
  final player = Player(
      configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn));
  final sub = player.stream.log
      .listen((m) => print('[mpv:${m.prefix}] ${m.level} ${m.text}'));
  final native = player.platform as NativePlayer;
  await native.setProperty('gapless-audio', 'yes');
  print('gapless-audio=${await native.getProperty('gapless-audio')}');
  await native.setProperty('af',
      'lavfi=[equalizer=f=60:t=q:w=1:g=3.0,equalizer=f=1000:t=q:w=1:g=-2.0]');
  print('af=${await native.getProperty('af')}');
  final wav = File('${Directory.systemTemp.path}/yx_probe.wav');
  // 1 秒 440Hz 单声道 16bit 44.1kHz
  final data = BytesBuilder();
  const n = 44100;
  for (var i = 0; i < n; i++) {
    final v = (32767 * 0.3 * math.sin(i * 2 * math.pi * 440 / 44100)).round();
    data.add([v & 0xff, (v >> 8) & 0xff]);
  }
  final pcm = data.takeBytes();
  final header = <int>[
    0x52,
    0x49,
    0x46,
    0x46,
    36 + pcm.length,
    0,
    0,
    0,
    0x57,
    0x41,
    0x56,
    0x45,
    0x66,
    0x6d,
    0x74,
    0x20,
    16,
    0,
    0,
    0,
    1,
    0,
    1,
    0,
    0x44,
    0xac,
    0,
    0,
    0x44,
    0xac,
    0,
    0,
    2,
    0,
    16,
    0,
    0x64,
    0x61,
    0x74,
    0x61,
    pcm.length,
    0,
    0,
    0
  ];
  wav.writeAsBytesSync(header + pcm);
  await player.open(Media(wav.path));
  await player.play();
  await Future.delayed(const Duration(milliseconds: 800));
  print('audio-params=${await native.getProperty('audio-params')}');
  print('core-idle=${await native.getProperty('core-idle')}');
  await Future.delayed(const Duration(milliseconds: 300));
  await player.stop();
  await sub.cancel();
  await player.dispose();
}
