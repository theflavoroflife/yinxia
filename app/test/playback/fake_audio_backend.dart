// PlayerService 用例的假媒体后端（audio_backend.dart 文件头的立场注：
// 这边的分歧风险在状态机，不在跨语言契约，所以允许 fake）。形态对齐
// media_kit 的真行为：
//  · open 的失败**默认发在 [errors] 流上**而不是抛（真后端的约定），
//    [throwOnOpen] 可以切换成抛的形态，两种路径都得测；
//  · 事件都靠测试代码显式驱动（[setPlaying] / [tick] / [complete] /
//    [fail]）——PlayerService 的所有反应都是对事件的反应。
import 'dart:async';

import 'package:yinxia/playback/audio_backend.dart';

class FakeAudioBackend implements AudioBackend {
  FakeAudioBackend({this.trackDurationMs = 200000});

  /// open 成功后回报的总时长。
  final int trackDurationMs;

  final _playing = StreamController<bool>.broadcast();
  final _completed = StreamController<bool>.broadcast();
  final _position = StreamController<int>.broadcast();
  final _duration = StreamController<int>.broadcast();
  final _errors = StreamController<String>.broadcast();

  /// open 过的 URI，按顺序。
  final opened = <String>[];

  /// seek 过的位置，按顺序。
  final seeks = <int>[];

  /// 最近一次收到的 0..1 音量控制值，包含淡入淡出倍率。
  double? lastVolumeLinear;
  final volumesAtOpen = <double?>[];
  final volumesAtPlay = <double?>[];
  final volumesAtPause = <double?>[];
  double? volumeAtDispose;

  bool disposed = false;
  int disposeCount = 0;

  /// 模拟原生命令已开始，但尚未完成。
  Future<void> Function(String uri)? beforeOpen;
  Future<void> Function(int positionMs)? beforeSeek;

  /// 非空时下一次 open 抛这个（用完自动复位）。
  Object? throwOnOpen;

  /// 非空时下一次 open 把这条消息发到 [errors] 流（用完自动复位）——
  /// media_kit 的默认失败形态。
  String? errorOnOpen;

  /// 为 true 时 open() 立即返回、不主动发 duration / playing（模拟浏览器 `<audio>`
  /// 这种异步载入的后端，由测试代码稍后手动驱动 setPlaying 或 fail）。
  bool deferPlayEvent = false;

  @override
  Future<void> open(String uri, {required bool autoPlay}) async {
    opened.add(uri);
    volumesAtOpen.add(lastVolumeLinear);
    final before = beforeOpen;
    if (before != null) await before(uri);
    final thrown = throwOnOpen;
    if (thrown != null) {
      throwOnOpen = null;
      throw thrown;
    }
    final errored = errorOnOpen;
    if (errored != null) {
      errorOnOpen = null;
      _errors.add(errored);
      return;
    }
    if (deferPlayEvent) return;
    _duration.add(trackDurationMs);
    if (autoPlay) setPlaying(true);
  }

  @override
  Future<void> play() async {
    volumesAtPlay.add(lastVolumeLinear);
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    volumesAtPause.add(lastVolumeLinear);
    _playing.add(false);
  }

  @override
  Future<void> seek(int positionMs) async {
    seeks.add(positionMs);
    final before = beforeSeek;
    if (before != null) await before(positionMs);
  }

  @override
  Future<void> setVolume(double linear) async => lastVolumeLinear = linear;

  /// 最近一次收到的倍速。
  double lastRate = 1.0;

  @override
  Future<void> setRate(double rate) async => lastRate = rate;

  /// 最近一次收到的无缝播放开关 / 独占直通 / 均衡器增益（null = 关）。
  bool? lastGapless;
  bool? lastAudioExclusive;
  List<double>? lastEq;

  @override
  Future<bool> setGapless(bool enabled) async {
    lastGapless = enabled;
    return true;
  }

  @override
  Future<bool> setAudioExclusive(bool enabled) async {
    lastAudioExclusive = enabled;
    return true;
  }

  @override
  Future<bool> setEqualizer(List<double>? gainsDb) async {
    lastEq = gainsDb == null ? null : List.of(gainsDb);
    return true;
  }

  @override
  Stream<bool> get equalizerSupported => const Stream.empty();

  @override
  Future<void> dispose() async {
    disposeCount++;
    volumeAtDispose = lastVolumeLinear;
    disposed = true;
  }

  @override
  Stream<int> get positionMs => _position.stream;

  @override
  Stream<int> get durationMs => _duration.stream;

  @override
  Stream<bool> get completed => _completed.stream;

  @override
  Stream<bool> get playing => _playing.stream;

  @override
  Stream<String> get errors => _errors.stream;

  // —— 测试驱动 ——

  /// 播放状态变化（open autoPlay / pause / play 的回报）。
  void setPlaying(bool value) => _playing.add(value);

  /// 位置事件（毫秒）。
  void tick(int ms) => _position.add(ms);

  /// 当前曲自然播完。
  void complete() => _completed.add(true);

  /// 播放中途的解码错误。
  void fail(String message) => _errors.add(message);

  Future<void> close() async {
    await _playing.close();
    await _completed.close();
    await _position.close();
    await _duration.close();
    await _errors.close();
  }
}
