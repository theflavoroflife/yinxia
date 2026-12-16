// AudioBackend 的 media_kit（libmpv）实现（design.md §6.3）：App 运行时用的那一个。
//
// 和接口分开放（design.md §23.4）：media_kit 要加载 libmpv 原生库，网页上没有。
// player_providers.dart 经开关文件 audio_backend_factory.dart 拿后端，不直接
// import 这里。
import 'dart:async';

import 'package:media_kit/media_kit.dart';

import 'audio_backend.dart';

/// media_kit（libmpv）的真实现。切换曲目复用同一个 `Player`（open 会替换
/// 当前源），不销毁重建。交叉淡化（FR-5.7）要两首同时出声，所以那种时候
/// App 里有两个实例、轮流当「当前」——随包的 libmpv 上验过两个能同时播
/// （2026-12-10，Windows：都处于播放中、进度各自往前走）。
class MediaKitAudioBackend implements AudioBackend {
  MediaKitAudioBackend() : _player = Player();

  final Player _player;

  // 歌词由音匣单独读取。mpv 自动探测同名 .lrc 时，外挂字幕的读取错误
  // 会经 media_kit 当成播放错误上报，导致音频已经载入却被 PlayerService 跳过；
  // 同一步把 libswresample 切到高精度线性相位 sinc 重采样（见 kHighPrecisionResampleProperties）。
  late final _initAudioPipeline = _configureAudioPipeline();

  Future<void> _configureAudioPipeline() async {
    final native = _native;
    if (native == null) return;
    await native.setProperty('sub-auto', 'no');
    for (final entry in kHighPrecisionResampleProperties.entries) {
      await native.setProperty(entry.key, entry.value);
    }
  }

  @override
  Future<void> open(String uri, {required bool autoPlay}) async {
    await _initAudioPipeline;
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
      // 抵消 mpv 内部的三次曲线，让最终线性振幅对齐 v^1.5（见 audio_backend.dart）。
      _player.setVolume(volumeControlToMpvPercent(level));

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
  Future<bool> setAudioExclusive(bool enabled) async {
    final native = _native;
    if (native == null) return false;
    await native.setProperty('audio-exclusive', enabled ? 'yes' : 'no');
    return true;
  }

  @override
  Future<bool> setEqualizer(List<double>? gainsDb) async {
    final native = _native;
    if (native == null) return false;
    _watchEqLog();
    // 每次都整条重设：播放中改过一次增益，量下来不丢帧、没有断口（design.md
    // §6.3 落地注「均衡器」）；在线改参数的 af-command 在随包的 libmpv 上不可用。
    await native.setProperty('af', equalizerFilterChain(gainsDb));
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
