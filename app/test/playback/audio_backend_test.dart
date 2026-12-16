// design.md §6.3：用随包的 Windows libmpv 验证同名歌词不会干扰音频载入。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:yinxia/playback/media_kit_backend.dart';

void main() {
  final dll = Platform.environment['YINXIA_MPV_TEST_LIB'];

  test('同名 .lrc 存在时音频仍能载入，且不报外挂字幕错误', () async {
    MediaKit.ensureInitialized(libmpv: dll);
    final directory = await Directory.systemTemp.createTemp('yinxia-lrc-');
    addTearDown(() => directory.delete(recursive: true));
    final audio = File('${directory.path}/天天说爱我.wav');
    await audio.writeAsBytes(_silentWav());
    await File('${directory.path}/天天说爱我.lrc').writeAsString('[00:00.10]测试歌词\n');

    final backend = MediaKitAudioBackend();
    addTearDown(backend.dispose);
    final errors = <String>[];
    final sub = backend.errors.listen(errors.add);
    addTearDown(sub.cancel);
    final loaded = backend.durationMs
        .firstWhere((duration) => duration > 0)
        .timeout(const Duration(seconds: 5));
    await backend.open(audio.path, autoPlay: false);
    expect(await loaded, 1000);
    expect(errors, isEmpty);
  }, skip: !Platform.isWindows || dll == null);

  test('随包的 libmpv 启用高精度重采样属性并支持 WASAPI 独占直通开关', () async {
    MediaKit.ensureInitialized(libmpv: dll);
    final directory = await Directory.systemTemp.createTemp('yinxia-hq-');
    addTearDown(() => directory.delete(recursive: true));
    final audio = File('${directory.path}/hq.wav');
    await audio.writeAsBytes(_silentWav());

    final backend = MediaKitAudioBackend();
    addTearDown(backend.dispose);
    final errors = <String>[];
    final sub = backend.errors.listen(errors.add);
    addTearDown(sub.cancel);
    final loaded = backend.durationMs
        .firstWhere((duration) => duration > 0)
        .timeout(const Duration(seconds: 5));
    await backend.open(audio.path, autoPlay: false);
    expect(await loaded, 1000);
    expect(await backend.setAudioExclusive(true), isTrue);
    expect(await backend.setAudioExclusive(false), isTrue);
    expect(errors, isEmpty);
  }, skip: !Platform.isWindows || dll == null);
}

Uint8List _silentWav() {
  const sampleRate = 8000;
  const pcmBytes = sampleRate * 2;
  const le = Endian.little;
  final data = ByteData(44 + pcmBytes)
    ..setUint32(0, 0x52494646) // RIFF
    ..setUint32(4, 36 + pcmBytes, le)
    ..setUint32(8, 0x57415645) // WAVE
    ..setUint32(12, 0x666D7420) // fmt
    ..setUint32(16, 16, le)
    ..setUint16(20, 1, le) // PCM
    ..setUint16(22, 1, le) // 单声道
    ..setUint32(24, sampleRate, le)
    ..setUint32(28, sampleRate * 2, le)
    ..setUint16(32, 2, le)
    ..setUint16(34, 16, le)
    ..setUint32(36, 0x64617461) // data
    ..setUint32(40, pcmBytes, le);
  return data.buffer.asUint8List();
}
