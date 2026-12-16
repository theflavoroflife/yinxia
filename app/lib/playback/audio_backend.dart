// §6.3 的媒体后端抽象：PlayerService 只认这一层接口，不直接碰
// media_kit——media_kit 的 `Player` 要加载 libmpv 原生库，widget/纯逻辑
// 用例里起不来（和 CoreClient 不建 fake 的立场不同：那边分歧风险在
// 「Dart 与 C++ 的理解是否一致」，这边的分歧风险在「状态机/队列规则
// 是否按 §6.3 走」，后者不依赖真解码器，用假后端全测掉）。
//
// 这个文件不碰 IO，网页上也要编它（design.md §23.4）。真实现另放：
// media_kit（libmpv）的是 playback/media_kit_backend.dart，网页（`<audio>` 元素）
// 的是 playback/html_audio_backend.dart，都经开关文件 audio_backend_factory.dart
// 拿到；用例里用假实现（test/playback/fake_audio_backend.dart）。
library;

import 'dart:async';
import 'dart:math' as math;

/// 音量滑块的心理声学指数：0..1 的滑块位置 `v` 映射为线性振幅 `v^1.5`（§6.3）。
///
/// 原先直接用 libmpv 的三次曲线（`v^3`），滑块拉到 50% 时振幅只剩 0.125（-18 dB），
/// 在常见的系统音量下几乎听不到声音。改为 `v^1.5` 后：
///  · 100% → 振幅 1.000（0 dB）
///  ·  75% → 振幅 0.650（-3.7 dB）
///  ·  50% → 振幅 0.354（-9.0 dB，人耳体感约一半响度，清晰可闻）
///  ·  25% → 振幅 0.125（-18.1 dB，轻柔背景音仍可闻）
///  ·  10% → 振幅 0.032（-30.0 dB）
///  ·   0% → 0（静音）
/// PC（libmpv）和网页（`<audio>`）都经下面的函数换算，同一滑块位置两端一样响。
const kVolumeCurveExponent = 1.5;

/// 0..1 的音量控制值 → 线性振幅增益（0..1），网页 `<audio>.volume` 直接用它。
double volumeControlToAmplitude(double level) {
  final v = level.clamp(0.0, 1.0).toDouble();
  if (v <= 0.0) return 0.0;
  if (v >= 1.0) return 1.0;
  return math.pow(v, kVolumeCurveExponent).toDouble();
}

/// 0..1 的音量控制值 → 传给 libmpv 的百分比（0..100）。
///
/// libmpv 内部把 `volume` 按三次曲线换算成增益 `(mpv/100)^3`。为了让最终输出的
/// 线性振幅等于 `v^1.5`，传给 mpv 的值是 `(v^1.5)^(1/3) * 100 = sqrt(v) * 100`
/// （例如 50% → 70.71，libmpv 计算 0.7071^3 = 0.3536 = 0.5^1.5）。
double volumeControlToMpvPercent(double level) {
  final v = level.clamp(0.0, 1.0).toDouble();
  if (v <= 0.0) return 0.0;
  if (v >= 1.0) return 100.0;
  return math.pow(v, kVolumeCurveExponent / 3.0).toDouble() * 100.0;
}

/// 线性振幅（0..1）→ 对应的音量控制值（[volumeControlToAmplitude] 的反函数），
/// 给交叉淡化的等功率曲线用。
double amplitudeToVolumeControl(double amplitude) {
  final a = amplitude.clamp(0.0, 1.0).toDouble();
  if (a <= 0.0) return 0.0;
  if (a >= 1.0) return 1.0;
  return math.pow(a, 1.0 / kVolumeCurveExponent).toDouble();
}

/// libmpv 高精度重采样属性表（Windows / Android / iOS 原生端默认启用）：
/// mpv 缺省用较粗糙的 16 阶滤波与 0.90 自动截止频率（44.1→48 kHz 时高频略早滚降）。
/// 升级为 32 阶线性相位 sinc 插值、0.97 截止频率，高频平直延展至 21 kHz 以上且极低混叠，
/// 同时显式关闭 replaygain 避免带有音量标签的曲目被静默压低响度。
const kHighPrecisionResampleProperties = <String, String>{
  'audio-resample-filter-size': '32',
  'audio-resample-phase-shift': '10',
  'audio-resample-cutoff': '0.97',
  'audio-resample-linear': 'yes',
  'replaygain': 'no',
};

/// 均衡器的 7 段中心频率（Hz），顺序就是设置页滑块的顺序、config 里 gains 的顺序。
const kEqBands = [60.0, 150.0, 400.0, 1000.0, 2400.0, 6000.0, 16000.0];

/// 均衡器每段的增益范围（±dB）。
const kEqGainLimit = 12.0;

/// 均衡器的 mpv 滤镜链（`af` 属性的值）：增益按 [kEqBands] 的顺序，null（或
/// 一段都没有）= 关，返回空串、不挂任何滤镜。
///
/// lavfi 前面必须挂一个 mpv 自带的 `format` 滤镜（2026-12-10）。FFmpeg 的
/// `equalizer` 只收平面格式（s16p / fltp……），而随包的 libmpv 里 libavfilter 没有
/// 格式转换滤镜 `aresample`：解码器交上来的是交错格式（WAV / FLAC / APE）时
/// 整条 lavfi 配不起来，mpv 只在日志里记一条 `Disabling filter lavfi`，照常
/// 不加均衡地出声（MP3 / AAC / DSD 解码出来本来就是平面浮点，所以这些格式上
/// 一直是好的）。`format` 是 libmpv 自己的滤镜，由它调用 libswresample 把数据
/// 换成平面浮点，不经过 libavfilter；输入已经是平面浮点时它什么都不做。
/// 实测数字和考虑过的别的做法见 design.md §6.3 落地注「均衡器」。
String equalizerFilterChain(List<double>? gainsDb) {
  if (gainsDb == null || gainsDb.isEmpty) return '';
  final bands = [
    for (var i = 0; i < kEqBands.length && i < gainsDb.length; i++)
      'equalizer=f=${kEqBands[i].round()}:t=q:w=1:g=${gainsDb[i].toStringAsFixed(1)}',
  ].join(',');
  return 'format=format=floatp,lavfi=[$bands]';
}

/// 后端约定：
///  · `open` 是异步的——文件拉不开、解码不了这类失败**优先走 [errors]
///    流**（media_kit 把 open 的失败也发在 stream.error 上），open 自身
///    的 Future 只承载「请求已提交」；
///  · 音量接收 0..1 的控制值，后端负责换算到自己的量程（§6.3）；
///  · 所有流都是 broadcast：谁订阅谁收，先后顺序由订阅方保证。
abstract class AudioBackend {
  /// 打开并（autoPlay 时）开始播放。URI 兼容 http(s)——试听（§6.4）与
  /// 本地文件走同一入口。
  Future<void> open(String uri, {required bool autoPlay});

  Future<void> play();
  Future<void> pause();

  /// 跳到位置（毫秒）。
  Future<void> seek(int positionMs);

  /// 0..1 的音量控制值，包含淡入淡出 / 交叉淡化的倍率。两端统一按
  /// [volumeControlToAmplitude]（`v^1.5`）换算成线性振幅增益。
  Future<void> setVolume(double level);

  /// 播放速度（1.0 = 原速，FR-5.3）。变速不变调；换曲后沿用。
  Future<void> setRate(double rate);

  /// 无缝播放（FR-5.7）：切下一首时不留静音间隙。返回 false = 后端不支持。
  /// 默认实现给假后端用（当成支持）。
  Future<bool> setGapless(bool enabled) async => true;

  /// Windows WASAPI 独占直通（`audio-exclusive`）：绕过系统混音器与强制重采样，
  /// 切歌后生效。返回 false = 当前后端不支持。
  Future<bool> setAudioExclusive(bool enabled) async => false;

  /// 均衡器（FR-5.8）：按 [kEqBands] 顺序的增益（dB），null = 关。返回 false =
  /// 后端拒绝了（没有这个属性）。滤镜在实际出声时才初始化，到那时才发现配不
  /// 起来的话走 [equalizerSupported] 报出来。
  Future<bool> setEqualizer(List<double>? gainsDb) async => true;

  /// 均衡器到底能不能用：发过 false 就是「这个构建的解码库配不出均衡器的
  /// 滤镜」。滤镜要到出声那一刻才初始化，配不起来时 mpv 不向调用方报错。
  Stream<bool> get equalizerSupported => const Stream.empty();

  Future<void> dispose();

  /// 当前位置（毫秒），节流由后端定（media_kit 大约每 100ms 一条）。
  Stream<int> get positionMs;

  /// 总时长（毫秒）。还没拿到时长时是 0。
  Stream<int> get durationMs;

  /// 当前曲目自然播完。手动 next 不走这条。
  Stream<bool> get completed;

  /// 播放中与否（含 open 后的自动播）。
  Stream<bool> get playing;

  /// 打开/解码失败的描述。发到这条流的错误会让 PlayerService 走
  /// 「通知用户 + 自动下一首」（§6.3 的错误分支）。
  Stream<String> get errors;
}

/// [kEqBands] 的段数——config 层只认这个数，不 import 列表本身。
const kEqBandCount = 7;
