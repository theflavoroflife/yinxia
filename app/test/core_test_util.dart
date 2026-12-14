// 需要**真的加载核心共享库**的那些用例共用的辅助代码。
//
// 和 core/tests/ffi_test_util.h 是对称的：那边验的是 C++ 侧的 yx_call，这边
// 验的是 Dart 侧把它包起来之后还对不对。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/ffi/library_loader.dart';

/// 核心库在不在。没 `cmake --build` 过的机器上整组跳过，而不是报一堆
/// 看不懂的加载失败——这些用例测的是绑定，不是构建系统。
bool get coreLibraryAvailable {
  try {
    openCoreLibrary();
    return true;
  } on Object {
    return false;
  }
}

/// 跳过时打印的理由，顺便告诉人怎么让它跑起来。
const String kNoCoreLibraryReason = '没找到核心共享库。先 `cmake --build build`，或者用环境变量 '
    '$kCoreLibraryEnvVar 指到 libyinxia_core.dll/so 上。';

/// 一个临时数据目录 + 一个开好的 CoreClient。用 addTearDown 自动收尾，
/// 用例里不用写 try/finally。
class CoreFixture {
  CoreFixture._(this.dir, this.core);

  final Directory dir;
  final CoreClient core;

  /// [registerTeardown] 为 false 时不挂 addTearDown，收尾改由调用方在
  /// **testWidgets 的 body 里**调 [finishInBody]。原因：testWidgets 把整
  /// 个用例跑在 FakeAsync 里，teardown 阶段没有任何东西会泵微任务——
  /// teardown 里第一个 `await core.*` 就永远挂住（`_serialized` 的微任务
  /// 链没人跑）。普通 test() 没这个问题，默认路径照旧。
  static Future<CoreFixture> open({bool registerTeardown = true}) async {
    final dir = Directory.systemTemp.createTempSync('yinxia_dart_test_');
    final core = await FfiCoreClient.init(dataDir: dir.path);
    final fixture = CoreFixture._(dir, core);
    if (registerTeardown) {
      addTearDown(() async {
        await fixture.finishInBody();
      });
    }
    return fixture;
  }

  /// dispose + 删临时目录。widget 测试里必须在 body 的 await 链里调用
  /// （见 [open] 的注释），断言挂了导致没走到也无所谓——systemTemp
  /// 操作系统自己会清。
  Future<void> finishInBody() async {
    await core.dispose();
    // Windows 上 sqlite 的文件句柄偶尔还没松开，删不掉就算了。
    deleteTempDir(dir);
  }

  /// 临时目录下的一个子路径。
  String sub(String relative) =>
      '${dir.path}${Platform.pathSeparator}$relative';
}

/// 写一个最小的合法 PCM WAV（8000Hz / 单声道 / 16bit 静音）。
///
/// 和 core/tests/audio_fixture.h 的 writeWav 是同一个格式：扫描器会真的用
/// TagLib 去读它，内容是一堆 'x' 的话 FileRef 直接 isNull，那条分支就测不到。
void writeWav(String path, {int durationMs = 500}) {
  const sampleRate = 8000;
  const channels = 1;
  const bits = 16;
  final frames = sampleRate * durationMs ~/ 1000;
  final dataBytes = frames * channels * (bits ~/ 8);

  final header = BytesBuilder();
  void ascii(String s) => header.add(s.codeUnits);
  void le(int value, int bytes) {
    final b = ByteData(8)..setUint64(0, value, Endian.little);
    header.add(b.buffer.asUint8List(0, bytes));
  }

  ascii('RIFF');
  le(36 + dataBytes, 4);
  ascii('WAVEfmt ');
  le(16, 4); // fmt chunk 长度
  le(1, 2); // PCM
  le(channels, 2);
  le(sampleRate, 4);
  le(sampleRate * channels * (bits ~/ 8), 4); // byte rate
  le(channels * (bits ~/ 8), 2); // block align
  le(bits, 2);
  ascii('data');
  le(dataBytes, 4);

  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    Uint8List.fromList([...header.takeBytes(), ...Uint8List(dataBytes)]),
  );
}

/// 写一个最小的合法 PNG（1x1，用现成的字节序列）。封面用例需要它能被 stb 解开。
final Uint8List kOnePixelPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // 签名
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR 长度 + 类型
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, // 1x1
  0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, // 8bit truecolor + CRC
  0xDE,
  0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, // IDAT 长度 + 类型
  0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00,
  0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, // 数据 + CRC
  0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, // IEND
  0xAE, 0x42, 0x60, 0x82,
]);

/// 轮询到扫描结束。核心是异步扫的，查询之前必须等它收尾。
Future<void> waitForScan(CoreClient core,
    {Duration timeout = const Duration(seconds: 20)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final status = await core.call('library.scan.status');
    if (status['running'] != true) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('扫描在 $timeout 内没有结束');
}

/// widget 用例里等扫描结束。testWidgets 的 FakeAsync 里 fake timer 不走真实
/// 时间，[waitForScan] 那种 `Future.delayed` 轮询会挂死——只能一边 pump 送帧，
/// 一边让真实时间流逝给扫描线程。
///
/// 上限按**真实时间**算，不按 pump 的次数：空着的界面上一次 pump 不到一毫秒，
/// 400 次加起来扫描线程可能还没写完盘（机器忙的时候尤其），按次数放行的结果是
/// 用例拿到一个空的曲库，报出来的却是「trackIds must not be empty」这种看不出
/// 由来的错。到上限还没扫完就直接报「扫描没有结束」。
Future<void> pumpUntilScanFinishes(WidgetTester tester, CoreClient core,
    {Duration timeout = const Duration(seconds: 30)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final status = await core.call('library.scan.status');
    if (status['running'] != true) return;
    await tester.pump(const Duration(milliseconds: 50));
  }
  fail('扫描在 $timeout（真实时间）内没有结束');
}

/// 用例收尾时删掉临时目录。删不掉不算用例失败：Windows 上刚写出来的文件常被
/// 杀毒软件 / 搜索索引占着，`deleteSync` 偶发「另一个程序正在使用此文件」。
/// 这是 systemTemp 下的目录，操作系统自己会清。
void deleteTempDir(Directory dir) {
  try {
    dir.deleteSync(recursive: true);
  } on FileSystemException {
    // 见上。
  }
}

/// 构建树里那个假 ffmpeg（`core/tests/fake/fake_ffmpeg.cpp`）的路径，没有就
/// 返回 null。
///
/// 转码用例要是去调真 ffmpeg，就变成"这台机器装没装 ffmpeg"的测试了，而且
/// 一个目录转下来要几十秒。假的那个只认约定、不碰音频，几毫秒就返回。
///
/// 位置是从核心库推出来的：CMake 把它放在 `<build>/core/tests/fakebin/`，
/// 而核心库在 `<build>/core/`。
String? get fakeFfmpegPath {
  final exe = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
  final lib = Platform.environment[kCoreLibraryEnvVar];
  final roots = <String>[
    if (lib != null && lib.isNotEmpty) File(lib).parent.path,
    '../build/core',
    '../build-notaglib/core',
  ];
  for (final root in roots) {
    final candidate = File('$root/tests/fakebin/$exe');
    if (candidate.existsSync()) return candidate.absolute.path;
  }
  return null;
}

/// 假 ffmpeg 的约定：一个"音频文件"的内容就是假 ffprobe 要吐出来的探测结果。
/// 和 `core/tests/transcode_fixture.h` 是同一份约定。
void writeFakeAudio(String path,
    {String codec = 'pcm_s16le', int sampleRate = 44100}) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(
    '{"streams":[{"codec_name":"$codec","codec_type":"audio",'
    '"sample_rate":"$sampleRate"}], "format": {"format_name":"x"}}',
  );
}
