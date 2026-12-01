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
// 通知（SnackBar 的内容）走 [notices] 广播流而不是回调字段：UI 挂不挂
// 都不丢事件，和转码对话框的 _RunTracker 同一个取舍。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'audio_backend.dart';
import 'playback_queue.dart';

/// 倍速范围（FR-5.3：0.5×–2×）。
const kMinRate = 0.5;
const kMaxRate = 2.0;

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

class PlayerService extends ChangeNotifier {
  PlayerService({
    required AudioBackend backend,
    required Future<void> Function(String trackId) recordPlay,
    required Future<void> Function(String trackId, int positionMs) savePosition,
    required Future<void> Function(String trackId, int positionMs)
        persistSession,
    required Future<String?> Function(String trackId) resolvePath,
  })  : _backend = backend,
        _recordPlay = recordPlay,
        _savePosition = savePosition,
        _persistSession = persistSession,
        _resolvePath = resolvePath {
    _backend.playing.listen(_onPlaying);
    _backend.completed.listen(_onCompleted);
    _backend.positionMs.listen(_onPosition);
    _backend.durationMs.listen((ms) {
      _durationMs = ms;
      notifyListeners();
      _maybeRecordPlay();
    });
    _backend.errors.listen(_onBackendError);
  }

  final AudioBackend _backend;
  final Future<void> Function(String trackId) _recordPlay;
  final Future<void> Function(String trackId, int positionMs) _savePosition;
  final Future<void> Function(String trackId, int positionMs) _persistSession;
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

  /// 线性 0..1（§6.3：存储线性，播放器侧做 v²）。初始 1.0 是「还没从
  /// config 读进来」的占位——provider 构造时立刻 setVolume。
  double _volume = 1.0;
  double get volume => _volume;

  /// 倍速（FR-5.3，[kMinRate]–[kMaxRate]）。和音量一样由 provider 从
  /// config 接上。
  double _rate = 1.0;
  double get rate => _rate;

  /// 每次打开的令牌：open 是 await 链，用户在 loading 期间连点下一首时，
  /// 慢的那条链回来必须能认出自己已过期（TrackQueryController 的同款思路）。
  int _openToken = 0;

  /// 进度落库节流（§6.3：每 5s）。上次写库的位置。
  int _lastSaveMs = 0;

  /// 本曲是否已记过 history（开始播才记，seek 不重复记）。
  String? _recordedId;

  /// loading 期间 errors 流上收到的 open 失败，open 链返回后处置。
  String? _pendingOpenError;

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
    // 换队列之前先把正在播的那首的断点落了：队列一换 currentId 就变了。
    await _saveNow();
    _queue.playQueue(ids, startIndex: startIndex);
    _userAction();
    await _openCurrent();
  }

  /// 试听（§6.4）：直接把流地址交给后端，不走队列/历史/断点——那是
  /// 「本地库的曲」才有的待遇；队列清空，免得「下一首」跳回本地库。
  Future<void> playStream(String url) async {
    await _saveNow();
    _queue.playQueue(const []);
    _userAction();
    await _openUri(url, id: null);
  }

  Future<void> toggle() async {
    switch (_status) {
      case PlayerStatus.playing:
        await _backend.pause();
      case PlayerStatus.paused:
      case PlayerStatus.error:
        await _backend.play();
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

  /// 手动 ⏭：单曲循环也拦不住（§6.3 模式语义）。
  Future<void> next() {
    _userAction();
    return _advance(auto: false);
  }

  Future<void> previous() async {
    // 先落断点再动队列：requestPrevious 会挪 cursor，之后的 currentId
    // 已经是上一首了，存进去的会是「这一首的进度记在上一首头上」。
    await _saveNow();
    final outcome = _queue.requestPrevious(_positionMs);
    _userAction();
    if (outcome == PreviousOutcome.restartedCurrent) {
      _positionMs = 0;
      notifyListeners();
      await _backend.seek(0);
      return;
    }
    await _openCurrent();
  }

  /// [persist] 为 false 时只跳不落盘：拖进度条的过程中每一格都写库 +
  /// 写 config.json 没意义，拖完（onChangeEnd）再带 persist 调一次。
  Future<void> seek(int positionMs, {bool persist = true}) async {
    _positionMs = positionMs;
    notifyListeners();
    await _backend.seek(positionMs);
    if (persist) await _saveNow();
  }

  /// 线性音量，播放器侧做 v² 感知映射（§6.3）。
  Future<void> setVolume(double value) async {
    _volume = value < 0 ? 0 : (value > 1 ? 1 : value);
    notifyListeners();
    await _backend.setVolume(_volume * _volume);
  }

  /// 倍速，夹到 [kMinRate]–[kMaxRate]（FR-5.3）。
  Future<void> setRate(double value) async {
    _rate = value.clamp(kMinRate, kMaxRate).toDouble();
    notifyListeners();
    await _backend.setRate(_rate);
  }

  /// 无缝播放（FR-5.7）与均衡器（FR-5.8）：状态在 config 里（§8.2 playback），
  /// 这里只是透传给后端；设置页改完调一次、启动时按 config 调一次。
  Future<bool> setGapless(bool enabled) => _backend.setGapless(enabled);

  Future<bool> setEqualizer(List<double>? gainsDb) =>
      _backend.setEqualizer(gainsDb);

  /// 均衡器在这个构建上能不能用（见 AudioBackend.equalizerSupported）。
  Stream<bool> get equalizerSupported => _backend.equalizerSupported;

  /// Ctrl+Q（§7.5）退出前调用：断点/lastSession 落盘 + 后端关干净，
  /// 都 await 完了才轮到 exit(0) 杀进程。dispose() 里那套是 unawaited
  /// 的——fire-and-forget 赌不过 exit。
  Future<void> shutdown() async {
    await _saveNow();
    await _backend.dispose();
  }

  void setMode(PlayMode value) {
    if (value == _queue.mode) return;
    _queue.mode = value; // 切模式不打断当前曲（playback_queue 的注释）。
    notifyListeners();
  }

  /// 启动恢复（§8.2 lastSession）：单独把上次那首装进来、停在断点，
  /// 不自动播——恢复是「还在原地」，不是「突然出声」。
  Future<void> restoreSession(String trackId, int positionMs) async {
    if (trackId.isEmpty) return;
    _queue.playQueue([trackId]);
    _userAction();
    await _openCurrent(seekToMs: positionMs, autoPlay: false);
  }

  @override
  void dispose() {
    // 退出时立即写（§6.3）：断点和 lastSession 都落。
    unawaited(_saveNow());
    unawaited(_backend.dispose());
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
    await _saveNow();
    final hasNext = _queue.next(auto: auto);
    if (!hasNext) {
      // sequential 播完即停（§6.3）。位置清零：下一次 playQueue 之前
      // 进度条别还挂着上一首的尾巴。
      _positionMs = 0;
      _durationMs = 0;
      _status = PlayerStatus.idle;
      _ended = true;
      notifyListeners();
      return;
    }
    await _openCurrent();
  }

  /// 打开当前曲（解析路径 → open → 断点跳转）。失败（解析不到 / open
  /// 抛 / errors 流上报）统一进 [_reportFailure]：通知 + 自动跳下一首。
  Future<void> _openCurrent({int? seekToMs, bool autoPlay = true}) async {
    final id = _queue.currentId;
    if (id == null) {
      _status = PlayerStatus.idle;
      notifyListeners();
      return;
    }
    final token = ++_openToken;
    _status = PlayerStatus.loading;
    _recordedId = null;
    notifyListeners();

    final uri = await _resolvePath(id);
    if (token != _openToken) return; // 用户已经点了别的。
    await _openUriResolved(uri,
        id: id, token: token, seekToMs: seekToMs, autoPlay: autoPlay);
  }

  Future<void> _openUri(
    String uri, {
    required String? id,
    int? seekToMs,
    bool autoPlay = true,
  }) async {
    final token = ++_openToken;
    _status = PlayerStatus.loading;
    _positionMs = 0;
    _durationMs = 0;
    _recordedId = null;
    notifyListeners();
    await _openUriResolved(uri,
        id: id, token: token, seekToMs: seekToMs, autoPlay: autoPlay);
  }

  /// token 已在调用方取好，这里只管「拿到地址之后」的落地；open 落地后
  /// 再核对一次——试听连点时慢的那次 open 回来不能覆盖新状态。
  Future<void> _openUriResolved(
    String? uri, {
    required String? id,
    required int token,
    int? seekToMs,
    required bool autoPlay,
  }) async {
    _positionMs = 0;
    _durationMs = 0;
    _lastSaveMs = 0;
    _pendingOpenError = null;
    _status = PlayerStatus.loading;
    notifyListeners();
    // 恢复会话带着断点来：落 0 的话没播就退出（或被强杀）断点就丢了。
    if (id != null) unawaited(_persistSession(id, seekToMs ?? 0));

    if (uri == null || uri.isEmpty) {
      await _reportFailure(id, '曲目不在库里（可能刚被移出）');
      return;
    }
    try {
      await _backend.open(uri, autoPlay: autoPlay);
    } on Object catch (e) {
      if (token == _openToken) await _reportFailure(id, '$e');
      return;
    }
    if (token != _openToken) return;
    // media_kit 把 open 失败发在 errors 流上：loading 期间 _onBackendError
    // 已经存好了，这里接手（见那条注释）。
    final openError = _pendingOpenError;
    if (openError != null) {
      _pendingOpenError = null;
      await _reportFailure(id, openError);
      return;
    }
    if (seekToMs != null && seekToMs > 0) {
      // 和 [seek] 一样先记上：media_kit 在暂停态（启动恢复）seek 完不一定
      // 回报位置，不记的话进度条和系统媒体浮窗都停在 0。
      _positionMs = seekToMs;
      await _backend.seek(seekToMs);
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
  Future<void> _reportFailure(String? id, String reason) async {
    // 一串连败只报第一条：一队坏文件不该刷出几百条 SnackBar。
    if (_failStreak == 0) {
      _notices.add('无法播放 ${id ?? '在线流'}（$reason），已跳到下一首');
    }
    _status = PlayerStatus.error;
    _failStreak++;
    notifyListeners();
    if (_failStreak < _queue.ids.length && _queue.next(auto: false)) {
      await _openCurrent();
      return;
    }
    // 队列跳空了（或本来就剩这一首、或整队都坏）：停在 error。
    _positionMs = 0;
    _durationMs = 0;
    notifyListeners();
  }

  void _onPlaying(bool playing) {
    if (playing) {
      if (_status != PlayerStatus.playing) {
        _status = PlayerStatus.playing;
        notifyListeners();
      }
      _maybeRecordPlay();
    } else if (_status == PlayerStatus.playing) {
      // libmpv 的 pause。手动 pause 也走这里，状态归一。
      _status = PlayerStatus.paused;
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
    if (!completed) return;
    // 打开失败 / 中途出错时 libmpv 也会报一次 end-file：那边已经在跳了，
    // 这里再跳就是一次失败跳两首。
    if (_status == PlayerStatus.loading || _status == PlayerStatus.error) {
      return;
    }
    unawaited(_advance(auto: true));
  }

  void _onPosition(int ms) {
    _positionMs = ms;
    notifyListeners();
    // 每 5s 落一次库（§6.3）。回绕（ms 比上次小）说明换了新曲：重置
    // 基准再判。只在播放中写——暂停后的尾巴事件不值得落库。
    if (_status != PlayerStatus.playing) return;
    if (ms < _lastSaveMs) _lastSaveMs = 0;
    if (ms - _lastSaveMs >= 5000) {
      _lastSaveMs = ms;
      final id = _queue.currentId;
      if (id != null) {
        unawaited(_savePosition(id, ms));
        // lastSession 也跟着落：进程被强杀 / 关窗没走 Ctrl+Q 时，下次启动
        // 恢复的是 config 里这一份，只在切歌/暂停时写的话会退回曲首。
        unawaited(_persistSession(id, ms));
      }
    }
  }

  void _onBackendError(String message) {
    // loading 中收到的错误就是 open 的失败（media_kit 不抛、发流，
    // audio_backend 的约定注）——这时 open 链还没走完，不能在这里抢：
    // 存起来，等 _openUriResolved 的 await 返回后自己处置。
    if (_status == PlayerStatus.loading) {
      _pendingOpenError ??= message;
      return;
    }
    // libmpv 一次解码失败常常连发好几条 error：第一条已经在跳了（状态
    // 同步置成 error，跳转的 _openCurrent 再把它改成 loading），后面的
    // 不能再各跳一首。
    if (_status == PlayerStatus.error) return;
    // 其余是**播放中途**的解码错误：同样「通知 + 自动下一首」。
    final id = _queue.currentId;
    _status = PlayerStatus.error;
    notifyListeners();
    _notices.add('无法播放 ${id ?? '在线流'}（$message），已跳到下一首');
    unawaited(_advance(auto: false));
  }

  /// 立即写断点 + lastSession（切歌/暂停/退出时，§6.3）。
  Future<void> _saveNow() async {
    final id = _queue.currentId;
    if (id == null || id.isEmpty) return;
    await _savePosition(id, _positionMs);
    await _persistSession(id, _positionMs);
  }
}
