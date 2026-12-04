// §6.3 的 PlayerService：状态机（Idle/Loading/Playing/Paused/Error）+
// 队列驱动（拿 PlaybackQueue 的规则）+ 进度/音量持久化 + 错误自动下一首。
//
// 依赖全部注入，这一层自己不 import media_kit / FFI 仓库：
//  · [AudioBackend] — 真解码器或假后端（audio_backend.dart 的立场注）；
//  · recordPlay / savePosition / persistSession — 三个回调把 history /
//    play_state / config.json 的写法隔在外面，用例里换成内存桩就能把
//    状态机全测掉；
//  · resolvePath — trackId → 可播放 URI（本地文件是 root 拼接的绝对
//    路径，试听是 http）。返回 null = 曲目已不在库里：按错误分支处理。
//
// 通知（SnackBar 的内容）走 [notices] 广播流，由当前挂载的 UI 接收。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'audio_backend.dart';
import 'playback_queue.dart';

/// 倍速范围（FR-5.3：0.5×–2×）。
const kMinRate = 0.5;
const kMaxRate = 2.0;

/// 淡入淡出（FR-5.7）的时长：开头 [kFadeInMs] 淡入、结尾 [kFadeOutMs] 淡出。
const kFadeInMs = 600;
const kFadeOutMs = 1500;
const _transportFadeMs = 180;
const _transportFadeStep = Duration(milliseconds: 16);

/// §6.3 的状态机。
enum PlayerStatus {
  /// 没有队列（或 sequential 播完即停之后）。
  idle,

  /// open 已发、还没开始播。
  loading,

  playing,

  paused,

  /// 最后一次打开失败。会自动跳下一首，这个状态只在跳转的间隙出现。
  error,
}

typedef PlaybackSession = ({
  String trackId,
  int positionMs,
  List<String> queueIds,
  int queueIndex,
});

class PlayerService extends ChangeNotifier {
  PlayerService({
    required AudioBackend backend,
    required Future<void> Function(String trackId) recordPlay,
    required Future<void> Function(String trackId, int positionMs) savePosition,
    required Future<void> Function(PlaybackSession session) persistSession,
    required Future<String?> Function(String trackId) resolvePath,
  })  : _backend = backend,
        _recordPlay = recordPlay,
        _savePosition = savePosition,
        _persistSession = persistSession,
        _resolvePath = resolvePath {
    _subscriptions = [
      _backend.playing.listen(_onPlaying),
      _backend.completed.listen(_onCompleted),
      _backend.positionMs.listen(_onPosition),
      _backend.durationMs.listen(_onDuration),
      _backend.errors.listen(_onBackendError),
    ];
  }

  final AudioBackend _backend;
  final Future<void> Function(String trackId) _recordPlay;
  final Future<void> Function(String trackId, int positionMs) _savePosition;
  final Future<void> Function(PlaybackSession session) _persistSession;
  final Future<String?> Function(String trackId) _resolvePath;

  final _notices = StreamController<String>.broadcast();

  /// 给 UI 的提示流（§6.3：解码失败 → 「无法播放 <标题>…」）。措辞在
  /// 这层定（标题拿不到就给 id），展示（SnackBar）在 UI 层。
  Stream<String> get notices => _notices.stream;

  final PlaybackQueue _queue = PlaybackQueue();

  PlayerStatus _status = PlayerStatus.idle;

  /// 状态变了就 notifyListeners；UI watch 整个 service（想要细粒度自己
  /// select）。
  PlayerStatus get status => _status;

  String? get currentId => _queue.currentId;

  PlayMode get mode => _queue.mode;

  int _positionMs = 0;
  int get positionMs => _positionMs;

  int _durationMs = 0;
  int get durationMs => _durationMs;

  /// 滑块位置 0..1（§6.3）。初始 1.0 是「还没从
  /// config 读进来」的占位——provider 构造时立刻 setVolume。
  double _volume = 1.0;
  double get volume => _volume;

  /// 倍速（FR-5.3，[kMinRate]–[kMaxRate]）。和音量一样由 provider 从
  /// config 接上。
  double _rate = 1.0;
  double get rate => _rate;

  /// 淡入淡出（FR-5.7）。用音量斜坡做——mpv 的 afade 滤镜和均衡器一样靠
  /// libavfilter，随包的 libmpv 没有；真·交叉淡化（两首叠着放）要两个播放器，
  /// 不在 v1。斜坡只动后端音量，[volume]（用户设的）不变。
  bool _fade = false;
  bool get fade => _fade;

  /// 当前后端音量相对用户音量的倍率（0..1）。
  double _ramp = 1.0;
  Timer? _rampTimer;
  bool _fadingToSilence = false;
  int? _pendingPauseToken;
  bool _fadeInPending = false;

  /// 本曲（或这次恢复）开始出声的时刻；null = 还没开始，不出淡入。
  int? _fadeStartedAt;

  /// 队列切换立即生效；解析、打开和 seek 只为仍然有效的曲目更新状态。
  int _openToken = 0;
  int? _backendToken;
  Future<void> _backendWork = Future.value();
  Future<void> _positionWrites = Future.value();
  late final List<StreamSubscription<Object?>> _subscriptions;
  bool _stopped = false;
  Future<void>? _shutdownFuture;

  bool _isCurrent(int token) => !_stopped && token == _openToken;
  bool get _receivesBackendEvents => !_stopped && _backendToken == _openToken;

  /// 进度落库节流（§6.3：每 5s）。上次写库的位置。
  int _lastSaveMs = 0;

  /// 本曲是否已记过 history（开始播才记，seek 不重复记）。
  String? _recordedId;

  /// loading 期间 errors 流上收到的 open 失败，open 链返回后处置。
  String? _pendingOpenError;
  bool _waitingForRestoreSeek = false;

  /// 连续打开失败的次数。真开始播了（或用户手动换曲）清零；够到队列
  /// 长度说明整队都坏——repeatAll/shuffle 下 next 永远有下一首，不设
  /// 这个上限就是一个无穷跳转的死循环。
  int _failStreak = 0;

  /// sequential 自然播完停下了（cursor 还在最后一首）。这时按 ▶ 应该
  /// 从队首重来，而不是把最后一首再放一遍。
  bool _ended = false;

  /// 队列（入队顺序的 id 拷贝）。播放栏的「队列」面板用。
  List<String> get queueIds => _queue.ids;

  // —— 对外 API（§6.3 的清单） ——

  /// 点列表某行：整个视图顺序入队，从该行开始（§6.3 队列规则）。
  Future<void> playQueue(List<String> ids, {int startIndex = 0}) async {
    if (_stopped) return;
    final save = _saveNow();
    _queue.playQueue(ids, startIndex: startIndex);
    _userAction();
    await _openCurrent();
    await save;
  }

  /// 试听（§6.4）：直接把流地址交给后端，不走队列/历史/断点——那是
  /// 「本地库的曲」才有的待遇；队列清空，免得「下一首」跳回本地库。
  Future<void> playStream(String url) async {
    if (_stopped) return;
    final save = _saveNow();
    _queue.playQueue(const []);
    _userAction();
    final fadePrevious = _status == PlayerStatus.playing;
    final token = _beginOpen();
    await _openUriResolved(url,
        id: null, token: token, autoPlay: true, fadePrevious: fadePrevious);
    await save;
  }

  Future<void> toggle() async {
    if (_stopped) return;
    switch (_status) {
      case PlayerStatus.playing:
        await _pauseWithFade();
      case PlayerStatus.paused:
        if (_receivesBackendEvents) {
          final token = _openToken;
          await _runBackend(token, () async {
            if (_status != PlayerStatus.paused) return;
            if (_fade) await _muteForFade();
            if (_isCurrent(token)) await _backend.play();
          });
        }
      case PlayerStatus.error:
        if (_queue.isEmpty) return;
        _userAction();
        await _openCurrent();
      case PlayerStatus.idle:
        // 空队列没得 toggle；有队列（比如 sequential 播完停了）从头再来。
        if (_queue.isEmpty) return;
        if (_ended) _queue.playQueue(_queue.ids);
        _userAction();
        await _openCurrent();
      case PlayerStatus.loading:
        break; // loading 中不抢拍，等 open 落地。
    }
  }

  /// 只暂停不恢复（拔耳机、系统媒体控制这类「该停了」的场合）：没在播就
  /// 什么都不做——和 toggle 的区别就在这儿。
  Future<void> pause() async {
    if (_receivesBackendEvents && _status == PlayerStatus.playing) {
      await _runBackend(_openToken, _backend.pause);
    }
  }

  Future<void> _pauseWithFade() async {
    final token = _openToken;
    if (!_receivesBackendEvents || _pendingPauseToken == token) return;
    _pendingPauseToken = token;
    bool canPause() => _isCurrent(token) && _status == PlayerStatus.playing;
    try {
      await _runBackend(token, () async {
        await _fadeToSilence(canPause);
        if (canPause()) await _backend.pause();
      });
    } finally {
      if (_pendingPauseToken == token) _pendingPauseToken = null;
    }
  }

  /// 手动 ⏭：单曲循环也拦不住（§6.3 模式语义）。
  Future<void> next() {
    if (_stopped) return Future.value();
    _userAction();
    return _advance(auto: false);
  }

  Future<void> previous() async {
    if (_stopped || _queue.isEmpty) return;
    final save = _saveNow();
    final outcome = _queue.requestPrevious(_positionMs);
    _userAction();
    if (outcome == PreviousOutcome.restartedCurrent) {
      await seek(0, persist: false);
    } else {
      await _openCurrent();
    }
    await save;
  }

  /// [persist] 为 false 时只跳不落盘：拖进度条的过程中每一格都写库 +
  /// 写 config.json 没意义，拖完（onChangeEnd）再带 persist 调一次。
  Future<void> seek(int positionMs, {bool persist = true}) async {
    if (!_receivesBackendEvents) return;
    final token = _openToken;
    final id = currentId;
    _positionMs = positionMs;
    notifyListeners();
    await _runBackend(token, () => _backend.seek(positionMs));
    if (persist && id != null && _isCurrent(token)) {
      await _writePosition(id, positionMs);
    }
  }

  /// 用户设定的滑块位置，保持 0..1（§6.3）。
  Future<void> setVolume(double value) async {
    if (_stopped) return;
    _volume = value < 0 ? 0 : (value > 1 ? 1 : value);
    notifyListeners();
    await _applyVolume();
  }

  /// mpv 已有音量曲线，这里只叠加淡入淡出的倍率（§6.3）。
  Future<void> _applyVolume() => _backend.setVolume(_volume * _ramp);

  /// 淡入淡出开关（FR-5.7）。播放中开启时不重置当前音量。
  Future<void> setFade(bool value) async {
    if (_stopped || _fade == value) return;
    _fade = value;
    if (!_fade) {
      _fadeInPending = false;
      _fadeStartedAt = null;
      _stopRamp();
      _ramp = 1.0;
      await _applyVolume();
    } else if (_status == PlayerStatus.playing) {
      _startRamp();
    }
  }

  Future<void> _muteForFade() {
    _ramp = 0.0;
    return _applyVolume();
  }

  void _startFadeInWhenReady() {
    if (!_fadeInPending ||
        _status != PlayerStatus.playing ||
        (_durationMs <= 0 && _positionMs <= 0)) {
      return;
    }
    _fadeInPending = false;
    _fadeStartedAt = DateTime.now().millisecondsSinceEpoch;
    if (_ramp != 0.0) unawaited(_muteForFade());
    _startRamp();
  }

  Future<void> _fadeToSilence(bool Function() isActive) async {
    if (!_fade || _ramp == 0.0 || !isActive()) return;
    _stopRamp();
    _fadingToSilence = true;
    final initial = _ramp;
    final elapsed = Stopwatch()..start();
    try {
      while (true) {
        await Future<void>.delayed(_transportFadeStep);
        if (!_fade || !isActive()) return;
        final t =
            (elapsed.elapsedMilliseconds / _transportFadeMs).clamp(0.0, 1.0);
        _ramp = initial * (1 - t * t * (3 - 2 * t));
        await _applyVolume();
        if (t == 1.0) return;
      }
    } finally {
      _fadingToSilence = false;
    }
  }

  void _startRamp() {
    if (_fadingToSilence) return;
    _rampTimer ??=
        Timer.periodic(const Duration(milliseconds: 33), (_) => _rampTick());
    _rampTick();
  }

  void _stopRamp() {
    _rampTimer?.cancel();
    _rampTimer = null;
  }

  /// 每 33ms 算一次倍率：淡入看开始出声后过了多久，淡出看离结尾还剩多少
  /// （进度事件 ~100ms 一条，所以淡出是分段的，15 级左右，够平滑）。
  /// 两个都取最小。曲子太短（不够淡入 + 淡出）就不淡出，免得整首都在斜坡上。
  void _rampTick() {
    if (!_fade || _status != PlayerStatus.playing) {
      _stopRamp();
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final startedAt = _fadeStartedAt;
    var factor = startedAt == null
        ? 1.0
        : ((now - startedAt) / kFadeInMs).clamp(0.0, 1.0);
    var fadingOut = false;
    if (_durationMs > kFadeInMs + kFadeOutMs + 1000 && _positionMs > 0) {
      final remaining = _durationMs - _positionMs;
      if (remaining < kFadeOutMs) {
        fadingOut = true;
        factor = math.min(factor, (remaining / kFadeOutMs).clamp(0.0, 1.0));
      }
    }
    if (factor != _ramp &&
        (factor == 0.0 || factor == 1.0 || (factor - _ramp).abs() >= 0.01)) {
      _ramp = factor;
      unawaited(_applyVolume());
    }
    if (factor >= 1.0 && !fadingOut) {
      // 淡入完了：停表，进淡出区时进度事件会再把表起来。
      _stopRamp();
    }
  }

  /// 倍速，夹到 [kMinRate]–[kMaxRate]（FR-5.3）。
  Future<void> setRate(double value) async {
    if (_stopped) return;
    _rate = value.clamp(kMinRate, kMaxRate).toDouble();
    notifyListeners();
    await _backend.setRate(_rate);
  }

  /// 无缝播放（FR-5.7）与均衡器（FR-5.8）：状态在 config 里（§8.2 playback），
  /// 这里只是透传给后端；设置页改完调一次、启动时按 config 调一次。
  Future<bool> setGapless(bool enabled) =>
      _stopped ? Future.value(false) : _backend.setGapless(enabled);

  Future<bool> setEqualizer(List<double>? gainsDb) =>
      _stopped ? Future.value(false) : _backend.setEqualizer(gainsDb);

  /// 均衡器在这个构建上能不能用（见 AudioBackend.equalizerSupported）。
  Stream<bool> get equalizerSupported => _backend.equalizerSupported;

  /// Ctrl+Q（§7.5）退出前调用：断点/lastSession 落盘 + 后端关干净，
  /// 都 await 完了才轮到 exit(0) 杀进程。dispose() 里那套是 unawaited
  /// 的——fire-and-forget 赌不过 exit。
  Future<void> shutdown() => _shutdownFuture ??= _shutdown(fade: true);

  void setMode(PlayMode value) {
    if (_stopped || value == _queue.mode) return;
    _queue.mode = value; // 切模式不打断当前曲（playback_queue 的注释）。
    notifyListeners();
  }

  /// 启动恢复（§8.2 lastSession）：恢复原队列和断点，等待用户继续播放。
  Future<void> restoreSession(String trackId, int positionMs,
      {List<String> queueIds = const [], int queueIndex = -1}) async {
    if (_stopped || trackId.isEmpty) return;
    final index = queueIndex >= 0 &&
            queueIndex < queueIds.length &&
            queueIds[queueIndex] == trackId
        ? queueIndex
        : queueIds.indexOf(trackId);
    _queue.playQueue(index < 0 ? [trackId] : queueIds,
        startIndex: index < 0 ? 0 : index);
    _userAction();
    await _openCurrent(seekToMs: positionMs, autoPlay: false);
  }

  @override
  void dispose() {
    unawaited(_shutdownFuture ??= _shutdown(fade: false));
    unawaited(_notices.close());
    super.dispose();
  }

  // —— 内部 ——

  /// 用户主动换了曲/队列：之前的失败连跳作废，「播完停下」也不再成立。
  void _userAction() {
    _failStreak = 0;
    _ended = false;
  }

  Future<void> _advance({required bool auto}) async {
    final save = _saveNow();
    final hasNext = _queue.next(auto: auto);
    if (!hasNext) {
      // sequential 播完即停（§6.3）。位置清零：下一次 playQueue 之前
      // 进度条别还挂着上一首的尾巴。
      _ended = true;
      await _stopPlayback(pauseBackend: !auto);
    } else {
      await _openCurrent(fadePrevious: !auto);
    }
    await save;
  }

  /// 打开当前曲（解析路径 → open → 断点跳转）。失败（解析不到 / open
  /// 抛 / errors 流上报）统一进 [_reportFailure]：通知 + 自动跳下一首。
  Future<void> _openCurrent({
    int? seekToMs,
    bool autoPlay = true,
    bool fadePrevious = true,
  }) async {
    final id = _queue.currentId;
    if (id == null) {
      await _stopPlayback(pauseBackend: true);
      return;
    }
    final fadePlaying = fadePrevious && _status == PlayerStatus.playing;
    final token = _beginOpen(restorePositionMs: seekToMs ?? 0);
    final String? uri;
    try {
      uri = await _resolvePath(id);
    } on Object catch (e) {
      if (_isCurrent(token)) await _reportFailure(id, '$e', autoPlay: autoPlay);
      return;
    }
    if (!_isCurrent(token)) return;
    await _openUriResolved(uri,
        id: id,
        token: token,
        seekToMs: seekToMs,
        autoPlay: autoPlay,
        fadePrevious: fadePlaying);
  }

  int _beginOpen({int restorePositionMs = 0}) =>
      _resetPlayback(PlayerStatus.loading, positionMs: restorePositionMs);

  int _resetPlayback(PlayerStatus status, {int positionMs = 0}) {
    final token = ++_openToken;
    _stopRamp();
    _fadeInPending = false;
    _fadeStartedAt = null;
    _positionMs = positionMs;
    _waitingForRestoreSeek = positionMs > 0;
    _durationMs = 0;
    _lastSaveMs = 0;
    _recordedId = null;
    _pendingOpenError = null;
    _status = status;
    notifyListeners();
    return token;
  }

  Future<void> _stopPlayback({required bool pauseBackend}) async {
    final hadSource = _backendToken != null;
    final fadePlaying = _status == PlayerStatus.playing;
    final token = _resetPlayback(PlayerStatus.idle);
    if (pauseBackend && hadSource) {
      await _runBackend(token, () async {
        if (fadePlaying) await _fadeToSilence(() => _isCurrent(token));
        if (_isCurrent(token)) await _backend.pause();
      });
    }
  }

  Future<void> _runBackend(int token, Future<void> Function() work) {
    final result = _backendWork.then((_) async {
      if (_isCurrent(token)) await work();
    });
    // 调用方处理本次错误，后面的命令仍然可以继续。
    _backendWork = result.catchError((Object _) {});
    return result;
  }

  /// token 已在调用方取好，这里只管「拿到地址之后」的落地；open 落地后
  /// 再核对一次——试听连点时慢的那次 open 回来不能覆盖新状态。
  Future<void> _openUriResolved(
    String? uri, {
    required String? id,
    required int token,
    int? seekToMs,
    required bool autoPlay,
    required bool fadePrevious,
  }) async {
    if (uri == null || uri.isEmpty) {
      await _reportFailure(id, '曲目不在库里（可能刚被移出）', autoPlay: autoPlay);
      return;
    }
    try {
      await _runBackend(token, () async {
        if (fadePrevious) await _fadeToSilence(() => _isCurrent(token));
        if (!_isCurrent(token)) return;
        if (_fade) await _muteForFade();
        if (!_isCurrent(token)) return;
        _backendToken = token;
        // 恢复会话时保留断点值。等待 seek 时退出也不会写成 0。
        if (id != null) {
          unawaited(_writePosition(id, seekToMs ?? 0, saveToLibrary: false));
        }
        await _backend.open(uri, autoPlay: autoPlay);
        if (!_isCurrent(token) || _pendingOpenError != null) return;
        if (seekToMs != null && seekToMs > 0) {
          await _backend.seek(seekToMs);
          if (_isCurrent(token)) _waitingForRestoreSeek = false;
        }
      });
    } on Object catch (e) {
      if (_isCurrent(token)) await _reportFailure(id, '$e', autoPlay: autoPlay);
      return;
    }
    if (!_isCurrent(token)) return;
    // media_kit 把 open 失败发在 errors 流上：loading 期间 _onBackendError
    // 已经存好了，这里接手（见那条注释）。
    final openError = _pendingOpenError;
    if (openError != null) {
      _pendingOpenError = null;
      await _reportFailure(id, openError, autoPlay: autoPlay);
      return;
    }
    if (!autoPlay) {
      _status = PlayerStatus.paused;
      notifyListeners();
    }
  }

  /// 打开失败：通知 + 自动下一首（§6.3 错误分支）。下一首再失败会经
  /// _openCurrent 回到这里——await 链上的「递归」每一层都让出过事件
  /// 循环，不长原生栈；深度由 [_failStreak] 封顶：连败够一整队就停在
  /// error，否则循环模式下一队坏文件会无限跳下去。
  Future<void> _reportFailure(String? id, String reason,
      {required bool autoPlay}) async {
    final token = ++_openToken;
    _waitingForRestoreSeek = false;
    _stopRamp();
    // 一串连败只报第一条：一队坏文件不该刷出几百条 SnackBar。
    if (_failStreak == 0) {
      _notices.add('无法播放 ${id ?? '在线流'}（$reason），已跳到下一首');
    }
    _status = PlayerStatus.error;
    _failStreak++;
    notifyListeners();
    if (!_isCurrent(token)) return;
    if (_failStreak < _queue.length && _queue.next(auto: false)) {
      await _openCurrent(autoPlay: autoPlay);
      return;
    }
    // 队列跳空了（或本来就剩这一首、或整队都坏）：停在 error。
    _positionMs = 0;
    _durationMs = 0;
    notifyListeners();
    if (_backendToken != null) await _runBackend(token, _backend.pause);
  }

  void _onPlaying(bool playing) {
    if (!_receivesBackendEvents || _status == PlayerStatus.error) return;
    final token = _openToken;
    if (playing) {
      if (_status != PlayerStatus.playing) {
        _status = PlayerStatus.playing;
        _fadeInPending = _fade;
        _startFadeInWhenReady();
        notifyListeners();
      }
      if (_isCurrent(token)) _maybeRecordPlay();
    } else if (_status == PlayerStatus.playing) {
      // libmpv 的 pause。手动 pause 也走这里，状态归一。斜坡停在当前值，
      // 恢复时重新淡入。
      _status = PlayerStatus.paused;
      _stopRamp();
      _fadeInPending = false;
      unawaited(_saveNow());
      notifyListeners();
    }
  }

  /// 开始播了才记历史（§6.3 播放历史）：加载失败的不算播过。「开始播」
  /// 要 playing **且**拿到了时长——libmpv 在 open(play: true) 时会先把
  /// playing 翻成 true（那只是「没暂停」），文件坏的话时长永远不来。
  /// 两个事件谁先到不一定，两边都来问一次。
  void _maybeRecordPlay() {
    if (_status != PlayerStatus.playing || _durationMs <= 0) return;
    final id = _queue.currentId;
    if (id == null || _recordedId == id) return;
    _recordedId = id;
    _failStreak = 0; // 真播起来了，连败清零。
    unawaited(_recordPlay(id));
  }

  void _onCompleted(bool completed) {
    if (!completed || !_receivesBackendEvents) return;
    if (_pendingPauseToken == _openToken) return;
    // 打开失败 / 中途出错时 libmpv 也会报一次 end-file：那边已经在跳了，
    // 这里再跳就是一次失败跳两首。
    if (_status == PlayerStatus.loading || _status == PlayerStatus.error) {
      return;
    }
    unawaited(_advance(auto: true));
  }

  void _onPosition(int ms) {
    if (!_receivesBackendEvents ||
        _status == PlayerStatus.error ||
        _waitingForRestoreSeek) {
      return;
    }
    final token = _openToken;
    _positionMs = ms;
    notifyListeners();
    if (!_isCurrent(token)) return;
    _startFadeInWhenReady();
    // 快进到淡出区（或淡入完之后自然播到）：把斜坡表再起来。
    if (_fade &&
        _status == PlayerStatus.playing &&
        _rampTimer == null &&
        _durationMs > kFadeInMs + kFadeOutMs + 1000 &&
        _durationMs - ms < kFadeOutMs + 300) {
      _startRamp();
    }
    // 每 5s 落一次库（§6.3）。回绕（ms 比上次小）说明换了新曲：重置
    // 基准再判。只在播放中写——暂停后的尾巴事件不值得落库。
    if (_status != PlayerStatus.playing) return;
    if (ms < _lastSaveMs) _lastSaveMs = 0;
    if (ms - _lastSaveMs >= 5000) {
      _lastSaveMs = ms;
      final id = _queue.currentId;
      if (id != null) {
        unawaited(_writePosition(id, ms));
      }
    }
  }

  void _onBackendError(String message) {
    if (!_receivesBackendEvents) return;
    // loading 中收到的错误就是 open 的失败（media_kit 不抛、发流，
    // audio_backend 的约定注）——这时 open 链还没走完，不能在这里抢：
    // 存起来，等 _openUriResolved 的 await 返回后自己处置。
    if (_status == PlayerStatus.loading) {
      _pendingOpenError ??= message;
      return;
    }
    // libmpv 一次解码失败常连发好几条 error，再跟一个 end-file。
    if (_status == PlayerStatus.error) return;
    // 其余是**播放中途**的解码错误：同样「通知 + 自动下一首」。
    final token = _openToken;
    final id = _queue.currentId;
    _status = PlayerStatus.error;
    notifyListeners();
    if (!_isCurrent(token)) return;
    _notices.add('无法播放 ${id ?? '在线流'}（$message），已跳到下一首');
    // 先让已排队的这批事件送完，避免它们被下一首当成自己的打开错误。
    unawaited(Future<void>(() async {
      if (_isCurrent(token)) await _advance(auto: false);
    }));
  }

  /// 立即写断点 + lastSession（切歌/暂停/退出时，§6.3）。
  Future<void> _saveNow() {
    final id = _queue.currentId;
    if (!_receivesBackendEvents || id == null || id.isEmpty) {
      return Future.value();
    }
    return _writePosition(id, _positionMs);
  }

  Future<void> _writePosition(String id, int ms, {bool saveToLibrary = true}) {
    // 调用时固定曲目、位置和队列；慢写入期间用户可能已经切换队列。
    final session = (
      trackId: id,
      positionMs: ms,
      queueIds: _queue.ids,
      queueIndex: _queue.currentIndex ?? -1,
    );
    _positionWrites = _positionWrites.then((_) async {
      try {
        if (saveToLibrary) await _savePosition(id, ms);
      } on Object catch (e) {
        debugPrint('保存曲目进度失败：$e');
      }
      try {
        await _persistSession(session);
      } on Object catch (e) {
        debugPrint('保存播放会话失败：$e');
      }
    });
    return _positionWrites;
  }

  void _onDuration(int ms) {
    if (!_receivesBackendEvents || _status == PlayerStatus.error) return;
    final token = _openToken;
    _durationMs = ms;
    notifyListeners();
    if (_isCurrent(token)) {
      _startFadeInWhenReady();
      _maybeRecordPlay();
    }
  }

  Future<void> _shutdown({required bool fade}) async {
    final fadePlaying = fade && _status == PlayerStatus.playing;
    _saveNow();
    _stopped = true;
    _stopRamp();
    try {
      await Future.wait([
        for (final subscription in _subscriptions) subscription.cancel(),
        _backendWork,
        _positionWrites,
      ]);
      if (fadePlaying) await _fadeToSilence(() => true);
    } finally {
      await _backend.dispose();
    }
  }
}
