// §6.3 的媒体后端抽象：PlayerService 只认这一层接口，不直接碰
// media_kit——media_kit 的 `Player` 要加载 libmpv 原生库，widget/纯逻辑
// 用例里起不来（和 CoreClient 不建 fake 的立场不同：那边分歧风险在
// 「Dart 与 C++ 的理解是否一致」，这边的分歧风险在「状态机/队列规则
// 是否按 §6.3 走」，后者不依赖真解码器，用假后端全测掉）。
//
// 真实现是 [MediaKitAudioBackend]（App 运行时用）；用例里用假实现
// （test/playback/fake_audio_backend.dart）。
library;

import 'dart:async';

import 'package:media_kit/media_kit.dart';

/// 均衡器的 7 段中心频率（Hz），顺序就是设置页滑块的顺序、config 里 gains 的顺序。
const kEqBands = [60.0, 150.0, 400.0, 1000.0, 2400.0, 6000.0, 16000.0];

/// 均衡器每段的增益范围（±dB）。
const kEqGainLimit = 12.0;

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

  /// 0..1 的音量控制值，包含淡入淡出 / 交叉淡化的倍率。控制值不是振幅：
  /// libmpv 把它按三次曲线换算成增益（控制值 50 = 振幅的 1/8）。
  Future<void> setVolume(double level);

  /// 播放速度（1.0 = 原速，FR-5.3）。变速不变调；换曲后沿用。
  Future<void> setRate(double rate);

  /// 无缝播放（FR-5.7）：切下一首时不留静音间隙。返回 false = 后端不支持。
  /// 默认实现给假后端用（当成支持）。
  Future<bool> setGapless(bool enabled) async => true;

  /// 均衡器（FR-5.8）：按 [kEqBands] 顺序的增益（dB），null = 关。返回 false =
  /// 后端拒绝了（没有这个属性）。滤镜在实际出声时才初始化，到那时才发现滤镜
  /// 缺席的话走 [equalizerSupported] 报出来。
  Future<bool> setEqualizer(List<double>? gainsDb) async => true;

  /// 均衡器到底能不能用：发过 false 就是「这个构建的解码库没有均衡器滤镜」
  /// （随包的 libmpv 是 audio 版、不带 libavfilter，2026-12-01 探针验过）。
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

/// media_kit（libmpv）的真实现。切换曲目复用同一个 `Player`（open 会替换
/// 当前源），不销毁重建。交叉淡化（FR-5.7）要两首同时出声，所以那种时候
/// App 里有两个实例、轮流当「当前」——随包的 libmpv 上验过两个能同时播
/// （2026-12-10，Windows：都处于播放中、进度各自往前走）。
class MediaKitAudioBackend implements AudioBackend {
  MediaKitAudioBackend() : _player = Player();

  final Player _player;

  // 歌词由音匣单独读取。mpv 自动探测同名 .lrc 时，外挂字幕的读取错误
  // 会经 media_kit 当成播放错误上报，导致音频已经载入却被 PlayerService 跳过。
  late final _disableSubtitleAutoload = _native?.setProperty('sub-auto', 'no');

  @override
  Future<void> open(String uri, {required bool autoPlay}) async {
    await _disableSubtitleAutoload;
    await _player.open(Media(uri), play: autoPlay);
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(int positionMs) async {
    // open 返回时 mpv 还没真载入文件：这时的 seek 被静默丢掉（启动恢复
    // 断点就是这么丢的——暂停着 open 完立刻 seek，按播放从 0 开始）。
    // 时长出来 = 文件载入完，等到它再 seek；直播流没有时长，等不到就算了。
    if (_player.state.duration == Duration.zero) {
      try {
        await _player.stream.duration
            .firstWhere((d) => d > Duration.zero)
            .timeout(_loadTimeout);
      } on Object {
        // 超时 / 流关了：照旧 seek 一次，丢了也只是从头播。
      }
    }
    await _player.seek(Duration(milliseconds: positionMs));
  }

  static const _loadTimeout = Duration(seconds: 5);

  @override
  Future<void> setVolume(double level) =>
      // media_kit 原样传给 mpv，mpv 将 0..100 的控制值按三次曲线换算成增益。
      _player.setVolume(level * 100);

  @override
  Future<void> setRate(double rate) =>
      // mpv 的 speed 属性：audio-pitch-correction 缺省开（scaletempo2），
      // 变速不变调。它是播放器级属性，open 换曲不会重置。
      _player.setRate(rate);

  @override
  Future<bool> setGapless(bool enabled) async {
    final native = _native;
    if (native == null) return false;
    // mpv 缺省是 weak（同格式才无缝）；yes 强制连不同编码也接着放。
    await native.setProperty('gapless-audio', enabled ? 'yes' : 'weak');
    return true;
  }

  @override
  Future<bool> setEqualizer(List<double>? gainsDb) async {
    final native = _native;
    if (native == null) return false;
    _watchEqLog();
    if (gainsDb == null) {
      await native.setProperty('af', '');
      return true;
    }
    final chain = [
      for (var i = 0; i < kEqBands.length && i < gainsDb.length; i++)
        'equalizer=f=${kEqBands[i].round()}:t=q:w=1:g=${gainsDb[i].toStringAsFixed(1)}',
    ].join(',');
    await native.setProperty('af', 'lavfi=[$chain]');
    return true;
  }

  @override
  Stream<bool> get equalizerSupported => _eqSupported.stream;

  /// mpv 的日志（缺省只放 error 级）：滤镜图配不起来时 mpv 不报错给调用方，
  /// 只在出声那一刻记一条「Disabling filter lavfi」——均衡器能不能用只有这里知道。
  void _watchEqLog() {
    _logSub ??= _player.stream.log.listen((m) {
      if (m.text.contains('Disabling filter lavfi')) {
        _eqSupported.add(false);
      }
    });
  }

  final _eqSupported = StreamController<bool>.broadcast();
  StreamSubscription<PlayerLog>? _logSub;

  /// mpv 原生实例（设属性用）。media_kit 没把它当公开 API 导出，但 setProperty
  /// 只在它上面；拿不到就当不支持。
  NativePlayer? get _native => _player.platform is NativePlayer
      ? _player.platform as NativePlayer
      : null;

  @override
  Future<void> dispose() {
    _logSub?.cancel();
    _eqSupported.close();
    return _player.dispose();
  }

  @override
  Stream<int> get positionMs =>
      _player.stream.position.map((d) => d.inMilliseconds);

  @override
  Stream<int> get durationMs =>
      _player.stream.duration.map((d) => d.inMilliseconds);

  @override
  Stream<bool> get completed => _player.stream.completed;

  @override
  Stream<bool> get playing => _player.stream.playing;

  @override
  Stream<String> get errors => _player.stream.error;
}

/// [kEqBands] 的段数——config 层只认这个数，不 import 列表本身。
const kEqBandCount = 7;
