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
// 交叉淡化（FR-5.7）要两首同时出声，所以有**两个**后端：构造时给的那个，
// 加上打开交叉淡化后才建的第二个（[createStandby]）。两个轮流当「当前」：
// 快播完时把下一首打开在另一个上（不出声、停在开头），到了交叉淡化窗口
// 两个换位、各走一条音量斜坡，旧曲那一边播完尾巴就停。
//
// 通知（SnackBar 的内容）走 [notices] 广播流，由当前挂载的 UI 接收。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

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

/// 交叉淡化最长多少秒（设置页滑块的上限）。0 = 关。
const kMaxCrossfadeSeconds = 12;

/// 离结尾还有「交叉淡化时长 + 这么多」时就把下一首打开在另一个后端上
/// （给解析路径、载入文件留时间；本地文件用不了这么久，在线曲源要）。
const kCrossfadePreloadMs = 3000;

/// 当前曲目进入结尾前这个窗口内（短歌则过半且至少播满 5 秒）时，后台静默预缓存下一首，
/// 让自然切歌到下一首时尽量 0 停顿秒播。
const kNextTrackPrefetchRemainingMs = 30000;

/// 交叉淡化至少叠这么久：拖进度条直接跳进最后一瞬间时，剩下的时间比
/// 设置的短，也不留一个几毫秒的斜坡。
const kCrossfadeMinMs = 300;

/// 旧曲在斜坡走完之前就播完了（libmpv 报「播完」比时长早两三百毫秒，
/// 随包的 Windows 版量过）：新曲不再等满，在这么久之内补到满音量。
const kCrossfadeTailMs = 150;

const _crossfadeStep = Duration(milliseconds: 33);

/// 解析播放地址时发现用户尚未登录云端曲源（或登录令牌已失效 / 取消登录弹窗）。
///
/// - 用户主动点播单曲时（`interactiveAuth == true`）：停在 idle 并提示登录，
///   不自动跳下一首（避免对整队云端曲目连续弹登录框）。
/// - 队列自动切歌 / 下一首 / 上一首 / 「播放全部」时（`skipUnplayable == true`）：
///   不弹窗、静默跳过未缓存的云端曲目，直接播下一首已缓存或本机可播放的歌曲；
///   若整份队列都无歌可播，停在 idle 并给出一次总提示。
class PlaybackAuthRequiredException implements Exception {
  const PlaybackAuthRequiredException(
    this.message, {
    this.skippable = false,
  });

  final String message;

  /// 为 true 表示因登录失效/未登录而无法拉取未缓存云端音频，在队列巡航时可静默跳过。
  final bool skippable;

  @override
  String toString() => message;
}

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

/// 交叉淡化进行到哪一步了（PlayerService 的内部状态）。
enum _Handover {
  /// 没有交叉淡化的事在进行。
  none,

  /// 下一首正在（或已经）打开在另一个后端上，没出声。
  preloading,

  /// 已经换位：新曲在当前后端上出声，旧曲在另一个上走尾巴。
  blending,
}

typedef PlaybackSession = ({
  String trackId,
  int positionMs,
  List<String> queueIds,
  int queueIndex,
});

/// 在线试听（playStream）时展示在播放栏上的曲目信息（不入曲库、不进队列）。
class StreamPreviewMeta {
  const StreamPreviewMeta({
    required this.title,
    this.artist = '',
    this.album = '',
    this.coverUrl = '',
    this.durationMs = 0,
  });

  final String title;
  final String artist;
  final String album;
  final String coverUrl;
  final int durationMs;
}

/// 在线搜歌播放队列的一条（不入本地曲库/历史，按需惰性解析直链）。
class StreamQueueItem {
  const StreamQueueItem({
    required this.id,
    required this.meta,
    required this.resolveUrl,
  });

  final String id;
  final StreamPreviewMeta meta;
  final Future<String> Function() resolveUrl;
}

/// 连续播放失败达到此阈值后，判定为网络异常：不再逐首尝试联网，
/// 改为纯本地在当前队列中寻找下一首已缓存/本地曲目播放。
const kFailStreakOfflineFallback = 5;

class PlayerService extends ChangeNotifier {
  PlayerService({
    required AudioBackend backend,
    AudioBackend Function()? createStandby,
    required Future<void> Function(String trackId) recordPlay,
    required Future<void> Function(String trackId, int positionMs) savePosition,
    required Future<void> Function(PlaybackSession session) persistSession,
    required Future<String?> Function(String trackId) resolvePath,
    Future<String?> Function(String trackId, {required bool interactive})?
        resolvePathInteractive,
    Future<String?> Function(String trackId)? resolveTitle,
    Future<void> Function(String trackId)? prefetchNext,
    void Function()? cancelPrefetch,
    Future<bool> Function(String trackId)? isPlayableOffline,
    bool Function(String trackId)? bypassVariantOnFailure,
  })  : _primary = backend,
        _backend = backend,
        _createStandby = createStandby,
        _recordPlay = recordPlay,
        _savePosition = savePosition,
        _persistSession = persistSession,
        _resolvePath = resolvePath,
        _resolvePathInteractive = resolvePathInteractive,
        _resolveTitle = resolveTitle,
        _prefetchNext = prefetchNext,
        _cancelPrefetch = cancelPrefetch,
        _isPlayableOffline = isPlayableOffline,
        _bypassVariantOnFailure = bypassVariantOnFailure {
    _attach(backend);
  }

  /// 构造时给的那个后端。交叉淡化关着时只有它一个。
  final AudioBackend _primary;

  /// 当前出声的后端：交叉淡化换位之后就不是 [_primary] 了。
  AudioBackend _backend;

  /// 第二个后端，交叉淡化第一次打开时才建——关着的人不该多养一个解码器。
  AudioBackend? _standby;
  final AudioBackend Function()? _createStandby;

  /// 另一个后端（不是当前出声的那个）；第二个还没建时是 null。
  AudioBackend? get _other {
    final standby = _standby;
    return standby == null ? null : (standby == _backend ? _primary : standby);
  }

  final Future<void> Function(String trackId) _recordPlay;
  final Future<void> Function(String trackId, int positionMs) _savePosition;
  final Future<void> Function(PlaybackSession session) _persistSession;
  final Future<String?> Function(String trackId) _resolvePath;
  final Future<String?> Function(String trackId, {required bool interactive})?
      _resolvePathInteractive;
  final Future<String?> Function(String trackId)? _resolveTitle;
  final Future<void> Function(String trackId)? _prefetchNext;
  final void Function()? _cancelPrefetch;
  final Future<bool> Function(String trackId)? _isPlayableOffline;
  final bool Function(String trackId)? _bypassVariantOnFailure;

  Future<String?> _resolveForPlayback(
    String trackId, {
    required bool interactive,
  }) {
    final withCtx = _resolvePathInteractive;
    if (withCtx != null) {
      return withCtx(trackId, interactive: interactive);
    }
    return _resolvePath(trackId);
  }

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

  StreamPreviewMeta? _streamMeta;

  /// 当前在线试听（playStream / playStreamQueue）的元信息；播本地/云端曲目时为 null。
  StreamPreviewMeta? get streamMeta => _streamMeta;

  List<StreamQueueItem> _streamQueue = const [];
  int _streamIndex = -1;
  int _streamGen = 0;

  List<StreamQueueItem> get streamQueue => List.unmodifiable(_streamQueue);
  int get streamIndex => _streamIndex;
  bool get hasStreamQueue => _streamQueue.isNotEmpty;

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

  /// 淡入淡出（FR-5.7）。用音量斜坡做——mpv 的 afade 滤镜要 libavfilter 里有
  /// `afade`，随包的 libmpv 没编（FFmpeg 只编了 `overlay` 和 `equalizer` 两个
  /// 滤镜）。斜坡只动后端音量，[volume]（用户设的）
  /// 不变。两首叠着放的交叉淡化另算，见 [_crossfadeMs]。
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

  // —— 交叉淡化（FR-5.7）——

  /// 叠多少毫秒；0 = 关（config `playback.crossfade`）。
  int _crossfadeMs = 0;

  /// 设置页用的秒数。
  int get crossfadeSeconds => _crossfadeMs ~/ 1000;

  /// 两个后端此刻的关系：
  ///  · [none] — 没有交叉淡化的事在进行；
  ///  · [preloading] — 下一首正在（或已经）打开在另一个后端上，没出声；
  ///  · [blending] — 已经换位：新曲在当前后端上出声，旧曲在另一个上走尾巴。
  _Handover _handover = _Handover.none;

  /// 预载的曲目；编号一变，之前那次预载的后续（路径回来得晚之类）都作废。
  String? _loadedId;
  int _loadedToken = 0;
  int _loadedDurationMs = 0;

  /// 这一首预载失败过：当前这首播完之前不再试（换曲时清）。
  String? _preloadFailedId;

  /// 当前这首歌已经触发过后台预缓存的下一首 trackId（同一首不重复触发）。
  String? _prefetchedTrackId;

  /// 另一个后端此刻的音量倍率：预载时是 0，交接中是旧曲的斜坡。
  double _otherGain = 0.0;

  /// 交接开始那一刻旧曲的倍率（淡入淡出可能已经把它降下去一截）。
  double _outgoingRamp = 1.0;
  Timer? _crossfadeTimer;
  int _crossfadeElapsedMs = 0;
  int _crossfadeDurationMs = kCrossfadeMinMs;

  /// 非 null 表示旧曲已经在斜坡走完之前播完了：记着新曲当时的倍率，
  /// 新曲从它直线补到满，不再等剩下的斜坡。
  double? _tailFrom;

  /// 倍速 / 无缝 / 均衡器最近一次设置的值：第二个后端建出来时照着打一遍。
  bool _gapless = true;
  bool _audioExclusive = false;
  bool _eqConfigured = false;
  List<double>? _eqGains;

  /// 队列切换立即生效；解析、打开和 seek 只为仍然有效的曲目更新状态。
  int _openToken = 0;
  int? _backendToken;
  Future<void> _backendWork = Future.value();
  Future<void> _positionWrites = Future.value();
  final List<StreamSubscription<Object?>> _subscriptions = [];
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

  /// 正在 `_openUriResolved` / `_startCrossfade` 里等待 `_backend.open` / `play`
  /// 返回的那个 token；离开后置空。后端如果像浏览器 `<audio>` 那样 `open()` 立即
  /// 返回、网络/解码错误稍后异步到达（此时仍在 `loading` 态），靠它区分「等会儿
  /// open 链会来收」还是「open 链已经退出了，得在这里立刻走失败分支」。
  int? _openInFlightToken;
  bool _openAutoPlay = true;
  bool _waitingForRestoreSeek = false;

  /// 恢复远程 HTTP 会话（或暂停态旧连接失效）时先不向后端建连接，等用户点 ▶
  /// 再用新鲜连接打开并跳回 [_positionMs]，避免冷启动并发抢令牌/超时或静默误跳下一首。
  bool _deferredResumeOpen = false;

  /// 连续打开失败的次数。真开始播了（或用户手动换曲）清零；够到队列
  /// 长度说明整队都坏——repeatAll/shuffle 下 next 永远有下一首，不设
  /// 这个上限就是一个无穷跳转的死循环。
  int _failStreak = 0;

  /// 登录失效时连续静默跳过未缓存云端曲目的次数，上限为队列长度（防循环模式死循环）。
  int _authSkipStreak = 0;

  /// sequential 自然播完停下了（cursor 还在最后一首）。这时按 ▶ 应该
  /// 从队首重来，而不是把最后一首再放一遍。
  bool _ended = false;

  /// 睡眠定时 / 无操作自动暂停淡出倍率（0..1，缺省 1.0），与淡入淡出正交。
  double _sleepFade = 1.0;

  /// 设为 true 时，当前这首歌自然播完后立刻暂停（不切下一首、不单曲循环），
  /// 供「定时关闭 → 播完整首歌再停止播放」使用。
  bool stopAfterCurrentTrack = false;

  /// [stopAfterCurrentTrack] 触发暂停后的回调。
  void Function()? onStoppedAfterCurrentTrack;

  /// 用户最近一次主动操作播放器（点歌/切歌/暂停恢复/拖进度/调音量/换倍速/切模式）的
  /// 单调递增计数，供定时关闭「智能防打断」与「无操作自动暂停」重置计时。
  int _userInteractionTick = 0;
  int get userInteractionTick => _userInteractionTick;

  void _markUserInteraction() {
    _userInteractionTick++;
  }

  /// 设置睡眠定时 / 无操作保护的淡出音量倍率（0..1）。
  Future<void> setSleepFadeFactor(double factor) async {
    final clamped = factor.clamp(0.0, 1.0).toDouble();
    if (_sleepFade == clamped) return;
    _sleepFade = clamped;
    if (!_stopped) await _applyVolume();
  }

  /// 公开的直接暂停入口（不计入用户手动操作，供定时关闭与无操作自动暂停调用）。
  Future<void> pauseByTimer() async {
    if (_stopped) return;
    if (_status == PlayerStatus.playing || _status == PlayerStatus.loading) {
      await _pauseWithFade();
    }
  }

  /// 队列（入队顺序的 id 拷贝）。播放栏的「队列」面板用。
  List<String> get queueIds => _queue.ids;

  // —— 对外 API（§6.3 的清单） ——

  /// 点列表某行：整个视图顺序入队，从该行开始（§6.3 队列规则）。
  /// [skipUnavailable] 为 true（如点「播放全部」）时，若登录已失效则静默跳过未缓存
  /// 云端曲目，直接播队列中第一首已缓存或本机可播放的歌曲。
  Future<void> playQueue(
    List<String> ids, {
    int startIndex = 0,
    bool skipUnavailable = false,
  }) async {
    if (_stopped) return;
    final save = _saveNow();
    _streamMeta = null;
    _streamQueue = const [];
    _streamIndex = -1;
    _streamGen++;
    _queue.playQueue(ids, startIndex: startIndex);
    _userAction();
    await _openCurrent(
      interactiveAuth: !skipUnavailable,
      skipUnplayable: skipUnavailable,
      stepForward: true,
    );
    await save;
  }

  /// 试听（§6.4）：直接把流地址交给后端，不走队列/历史/断点——那是
  /// 「本地库的曲」才有的待遇；队列清空，免得「下一首」跳回本地库。
  /// 传入 [meta] 后，底部播放栏会显示歌名、歌手、封面并解锁播放/暂停键。
  Future<void> playStream(String url, {StreamPreviewMeta? meta}) async {
    if (_stopped) return;
    final save = _saveNow();
    _queue.playQueue(const []);
    _streamQueue = const [];
    _streamIndex = -1;
    _streamGen++;
    _streamMeta = meta;
    if (meta != null && meta.durationMs > 0) {
      _durationMs = meta.durationMs;
    }
    _userAction();
    final fadePrevious = _status == PlayerStatus.playing;
    final token = _beginOpen();
    await _openUriResolved(url,
        id: null, token: token, autoPlay: true, fadePrevious: fadePrevious);
    await save;
  }

  /// 按播放列表顺序播放一组在线搜索结果：支持自动下一首、上下曲切歌与失败跳过。
  /// 不写本地曲库、不记本地历史，也不覆盖本地队列的持久化断点。
  Future<void> playStreamQueue(
    List<StreamQueueItem> items, {
    int startIndex = 0,
  }) async {
    if (_stopped || items.isEmpty) return;
    final save = _saveNow();
    _queue.playQueue(const []);
    _streamQueue = List.of(items);
    final idx = startIndex.clamp(0, _streamQueue.length - 1);
    _userAction();
    await _openStreamIndex(idx,
        stepForward: true, fadePrevious: _status == PlayerStatus.playing);
    await save;
  }

  Future<void> _openStreamIndex(
    int startIndex, {
    required bool stepForward,
    bool fadePrevious = true,
  }) async {
    if (_stopped || _streamQueue.isEmpty) return;
    final hadSource = _backendToken != null;
    final wasPlaying = _status == PlayerStatus.playing;
    final wasLoading = _status == PlayerStatus.loading;
    final gen = ++_streamGen;
    final token = _beginOpen();
    final len = _streamQueue.length;
    var index = startIndex.clamp(0, len - 1);

    // 与「音乐库」_openCurrent 完全一致：切歌瞬间立刻淡出（若开启淡入淡出）并暂停
    // 旧曲，不等新歌直链异步解析回来才停旧曲。
    var resolved = false;
    var fadedOut = false;
    if (hadSource && fadePrevious && (wasPlaying || wasLoading)) {
      if (wasPlaying && _fade) {
        fadedOut = true;
        unawaited(_runBackend(token, () async {
          await _fadeToSilence(() => _isCurrent(token));
          if (_isCurrent(token) && !resolved) {
            await _backend.pause();
          }
        }));
      } else {
        unawaited(_runBackend(token, _backend.pause));
      }
    }

    for (var tried = 0; tried < len; tried++) {
      if (_stopped || gen != _streamGen || !_isCurrent(token)) return;
      final item = _streamQueue[index];
      _streamIndex = index;
      _streamMeta = item.meta;
      _positionMs = 0;
      _durationMs = item.meta.durationMs > 0 ? item.meta.durationMs : 0;
      _status = PlayerStatus.loading;
      notifyListeners();

      final String url;
      try {
        url = await item.resolveUrl();
      } on Object catch (e) {
        if (_stopped || gen != _streamGen || !_isCurrent(token)) return;
        if (_failStreak == 0) {
          _notices.add('${item.meta.title}：$e');
        }
        _failStreak++;
        if (_failStreak >= len || tried + 1 >= len) {
          _status = PlayerStatus.error;
          notifyListeners();
          return;
        }
        index = stepForward ? (index + 1) % len : (index - 1 + len) % len;
        continue;
      }

      resolved = true;
      if (_stopped || gen != _streamGen || !_isCurrent(token)) return;
      await _openUriResolved(
        url,
        id: null,
        token: token,
        autoPlay: true,
        fadePrevious: fadePrevious && !fadedOut && tried == 0,
      );
      return;
    }
  }

  Future<void> toggle() async {
    if (_stopped) return;
    _markUserInteraction();
    switch (_status) {
      case PlayerStatus.playing:
        await _pauseWithFade();
      case PlayerStatus.paused:
        if (_deferredResumeOpen && _queue.currentId != null) {
          _deferredResumeOpen = false;
          _userAction();
          await _openCurrent(
            seekToMs: _positionMs > 0 ? _positionMs : null,
            autoPlay: true,
            fadePrevious: false,
            interactiveAuth: true,
          );
          return;
        }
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
      await _runBackend(_openToken, () async {
        await _backend.pause();
        // 两首正叠着：旧曲也一起停，不再回来。
        if (_handover == _Handover.blending) _endBlend();
      });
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
        if (canPause()) {
          // 两首正叠着时暂停：两个后端一起淡出，旧曲停了就不再回来（继续
          // 播放只放新曲）。
          final blending = _handover == _Handover.blending;
          if (blending) _endBlend();
          await _backend.pause();
          // 淡入淡出关着时，这次淡出只是为了给旧曲收尾：新曲停着时的音量
          // 要放回满的，否则继续播放时没有声音。
          if (blending && !_fade) {
            _ramp = 1.0;
            await _applyVolume();
          }
        }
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
    if (_stopped) return;
    if (_streamQueue.isNotEmpty) {
      _userAction();
      if (_positionMs > 3000) {
        await seek(0, persist: false);
      } else {
        final len = _streamQueue.length;
        final prev = (_streamIndex - 1 + len) % len;
        await _openStreamIndex(prev, stepForward: false);
      }
      return;
    }
    if (_queue.isEmpty) return;
    final save = _saveNow();
    final outcome = _queue.requestPrevious(_positionMs);
    _userAction();
    if (outcome == PreviousOutcome.restartedCurrent) {
      await seek(0, persist: false);
    } else {
      await _openCurrent(
        interactiveAuth: false,
        skipUnplayable: true,
        stepForward: false,
      );
    }
    await save;
  }

  /// [persist] 为 false 时只跳不落盘：拖进度条的过程中每一格都写库 +
  /// 写 config.json 没意义，拖完（onChangeEnd）再带 persist 调一次。
  Future<void> seek(int positionMs, {bool persist = true}) async {
    _markUserInteraction();
    if (!_receivesBackendEvents) {
      if (_deferredResumeOpen && _status == PlayerStatus.paused) {
        final id = currentId;
        _positionMs = positionMs;
        notifyListeners();
        if (persist && id != null) {
          await _writePosition(id, positionMs);
        }
      }
      return;
    }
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
  Future<void> setVolume(double value, {bool userInitiated = true}) async {
    if (_stopped) return;
    if (userInitiated) _markUserInteraction();
    _volume = value < 0 ? 0 : (value > 1 ? 1 : value);
    notifyListeners();
    await _applyVolume();
  }

  /// mpv 已有音量曲线，这里只叠加淡入淡出 / 交叉淡化 / 睡眠淡出倍率（§6.3）。
  /// 两个后端正叠着时，另一个也按它自己的倍率走。
  Future<void> _applyVolume() async {
    await _backend.setVolume(_volume * _ramp * _sleepFade);
    final other = _other;
    if (other != null && _handover != _Handover.none) {
      await other.setVolume(_volume * _otherGain * _sleepFade);
    }
  }

  /// 交叉淡化（FR-5.7）：两首叠着放多少秒，0 = 关。打开时把第二个后端建出来
  /// （倍速 / 无缝 / 均衡器照当前设置打一遍）；关掉时正在叠的两首立刻分开
  /// （新曲回满音量，旧曲停）。预载要等下一个进度事件才发生。
  Future<void> setCrossfade(int seconds) async {
    if (_stopped) return;
    _crossfadeMs = seconds.clamp(0, kMaxCrossfadeSeconds) * 1000;
    if (_crossfadeMs == 0) {
      // 正叠着：新曲直接回满音量，旧曲停。只预载了：那份作废。
      if (_handover == _Handover.blending) {
        _finishCrossfade();
      } else {
        _cancelHandover();
      }
    } else {
      _ensureStandby();
    }
  }

  /// 第二个后端：没有就建。建不了（没给 [PlayerService.createStandby]，或
  /// 解码器起不来）就当交叉淡化用不了——预载时发现是 null，照常切歌。
  AudioBackend? _ensureStandby() {
    final existing = _standby;
    if (existing != null) return existing;
    final create = _createStandby;
    if (create == null) return null;
    try {
      final created = create();
      _standby = created;
      _attach(created);
      unawaited(_syncDeckSettings(created).catchError((Object _) {}));
      return created;
    } on Object catch (e) {
      debugPrint('交叉淡化的第二个播放器起不来：$e');
      return null;
    }
  }

  Future<void> _syncDeckSettings(AudioBackend deck) async {
    if (_rate != 1.0) await deck.setRate(_rate);
    await deck.setGapless(_gapless);
    if (_audioExclusive) await deck.setAudioExclusive(true);
    if (_eqConfigured) await deck.setEqualizer(_eqGains);
  }

  /// 淡入淡出开关（FR-5.7）。播放中开启时不重置当前音量。
  Future<void> setFade(bool value) async {
    if (_stopped || _fade == value) return;
    _fade = value;
    if (!_fade) {
      _fadeInPending = false;
      _fadeStartedAt = null;
      _stopRamp();
      // 两首正叠着：新曲的音量归交叉淡化的斜坡管，这里不动。
      if (_handover != _Handover.blending) {
        _ramp = 1.0;
        await _applyVolume();
      }
    } else if (_status == PlayerStatus.playing &&
        // 两首正叠着：新曲的音量归交叉淡化的斜坡管。
        _handover != _Handover.blending) {
      _startRamp();
    }
  }

  Future<void> _muteForFade() {
    _ramp = 0.0;
    return _applyVolume();
  }

  void _startFadeInWhenReady() {
    // 交叉淡化的新曲从 0 慢慢升上来，不再叠一层淡入。
    if (_handover == _Handover.blending) {
      _fadeInPending = false;
      return;
    }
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
    // 淡入淡出关着时唯一还要淡出的场合：两首正叠着就暂停，旧曲不能「啪」
    // 一下掐掉。
    final blending = _handover == _Handover.blending;
    if ((!_fade && !blending) ||
        (_ramp == 0.0 && _otherGain == 0.0) ||
        !isActive()) {
      return;
    }
    _stopRamp();
    _fadingToSilence = true;
    final initial = _ramp;
    final initialOther = _otherGain;
    final elapsed = Stopwatch()..start();
    try {
      while (true) {
        await Future<void>.delayed(_transportFadeStep);
        // 淡入淡出被关掉时交接还没结束的话照旧淡完（旧曲要收尾）。
        if ((!_fade && _handover != _Handover.blending) || !isActive()) return;
        final t =
            (elapsed.elapsedMilliseconds / _transportFadeMs).clamp(0.0, 1.0);
        final factor = 1 - t * t * (3 - 2 * t);
        _ramp = initial * factor;
        if (_handover == _Handover.blending) {
          _otherGain = initialOther * factor;
        }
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

  /// 倍速，夹到 [kMinRate]–[kMaxRate]（FR-5.3）。两个后端一起改：交叉淡化
  /// 的两首要按同一个速度放。
  Future<void> setRate(double value, {bool userInitiated = true}) async {
    if (_stopped) return;
    if (userInitiated) _markUserInteraction();
    _rate = value.clamp(kMinRate, kMaxRate).toDouble();
    notifyListeners();
    await _backend.setRate(_rate);
    final other = _other;
    if (other != null) await other.setRate(_rate);
  }

  /// 无缝播放（FR-5.7）与均衡器（FR-5.8）：状态在 config 里（§8.2 playback），
  /// 这里只是透传给后端；设置页改完调一次、启动时按 config 调一次。记下最近
  /// 一次的值，交叉淡化的第二个后端建出来时照着打一遍。
  Future<bool> setGapless(bool enabled) {
    if (_stopped) return Future.value(false);
    _gapless = enabled;
    return _backend.setGapless(enabled).then((ok) async {
      final other = _other;
      if (other != null) await other.setGapless(enabled);
      return ok;
    });
  }

  /// Windows WASAPI 独占直通开关（切歌后生效）。
  Future<bool> setAudioExclusive(bool enabled) {
    if (_stopped) return Future.value(false);
    _audioExclusive = enabled;
    return _backend.setAudioExclusive(enabled).then((ok) async {
      final other = _other;
      if (other != null) await other.setAudioExclusive(enabled);
      return ok;
    });
  }

  Future<bool> setEqualizer(List<double>? gainsDb) {
    if (_stopped) return Future.value(false);
    _eqConfigured = true;
    _eqGains = gainsDb == null ? null : List<double>.of(gainsDb);
    return _backend.setEqualizer(_eqGains).then((ok) async {
      final other = _other;
      if (other != null) await other.setEqualizer(_eqGains);
      return ok;
    });
  }

  /// 均衡器在这个构建上能不能用（见 AudioBackend.equalizerSupported）。两个
  /// 后端是同一份解码库，听第一个的就够。
  Stream<bool> get equalizerSupported => _primary.equalizerSupported;

  /// Ctrl+Q（§7.5）退出前调用：断点/lastSession 落盘 + 后端关干净，
  /// 都 await 完了才轮到 exit(0) 杀进程。dispose() 里那套是 unawaited
  /// 的——fire-and-forget 赌不过 exit。
  Future<void> shutdown() => _shutdownFuture ??= _shutdown(fade: true);

  void setMode(PlayMode value, {bool userInitiated = true}) {
    if (_stopped || value == _queue.mode) return;
    if (userInitiated) _markUserInteraction();
    _queue.mode = value; // 切模式不打断当前曲（playback_queue 的注释）。
    if (_prefetchedTrackId != null &&
        _queue.peekNext(auto: true) != _prefetchedTrackId) {
      _cancelPrefetch?.call();
      _prefetchedTrackId = null;
    }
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
    _userAction(countAsInteraction: false);
    await _openCurrent(
      seekToMs: positionMs,
      autoPlay: false,
      interactiveAuth: false,
      skipUnplayable: false,
    );
  }

  /// 批量剔除队列中已不在曲库里的曲目 id（扫描/多端同步删歌后自动调用），
  /// 并立刻将精简后的队列写回持久化，避免切歌或下次启动再次撞上已删歌曲。
  Future<int> pruneMissingTracks(Set<String> existingIds) async {
    if (_stopped || _queue.isEmpty) return 0;
    final wasPlaying =
        _status == PlayerStatus.playing || _status == PlayerStatus.loading;
    final res = _queue.retainWhere(existingIds.contains);
    if (res.removed == 0) return 0;
    if (_prefetchedTrackId != null &&
        !existingIds.contains(_prefetchedTrackId)) {
      _cancelPrefetch?.call();
      _prefetchedTrackId = null;
    }
    if (_queue.isEmpty) {
      await _stopPlayback(pauseBackend: true);
      await _persistQueueSnapshot();
      return res.removed;
    }
    if (res.currentRemoved) {
      await _persistQueueSnapshot();
      await _openCurrent(
        autoPlay: wasPlaying,
        fadePrevious: false,
        interactiveAuth: false,
        skipUnplayable: true,
      );
    } else {
      notifyListeners();
      await _persistQueueSnapshot();
    }
    return res.removed;
  }

  @override
  void dispose() {
    unawaited(_shutdownFuture ??= _shutdown(fade: false));
    unawaited(_notices.close());
    super.dispose();
  }

  // —— 内部 ——

  /// 用户主动切换/播放动作计数：仅用来作废旧曲目异步标题查询后的错误提示，
  /// 不受错误自动跳下一首的影响。
  int _userActionGen = 0;

  /// 用户主动换了曲/队列：之前的失败连跳作废，「播完停下」也不再成立。
  void _userAction({bool countAsInteraction = true}) {
    if (countAsInteraction) _markUserInteraction();
    _userActionGen++;
    _failStreak = 0;
    _authSkipStreak = 0;
    _ended = false;
  }

  Future<void> _advance({required bool auto}) async {
    if (_streamQueue.isNotEmpty) {
      final len = _streamQueue.length;
      final int? nextIdx;
      if (auto && _queue.mode == PlayMode.repeatOne) {
        nextIdx = _streamIndex.clamp(0, len - 1);
      } else if (_queue.mode == PlayMode.shuffle && len > 1) {
        nextIdx =
            (_streamIndex + 1 + DateTime.now().microsecond % (len - 1)) % len;
      } else if (_streamIndex + 1 < len) {
        nextIdx = _streamIndex + 1;
      } else if (_queue.mode == PlayMode.repeatAll) {
        nextIdx = 0;
      } else {
        nextIdx = null;
      }
      if (nextIdx == null) {
        _ended = true;
        await _stopPlayback(pauseBackend: !auto);
      } else {
        await _openStreamIndex(nextIdx, stepForward: true, fadePrevious: !auto);
      }
      return;
    }
    final save = _saveNow();
    final hasNext = _queue.next(auto: auto);
    if (!hasNext) {
      // sequential 播完即停（§6.3）。位置清零：下一次 playQueue 之前
      // 进度条别还挂着上一首的尾巴。
      _ended = true;
      await _stopPlayback(pauseBackend: !auto);
    } else {
      await _openCurrent(
        fadePrevious: !auto,
        interactiveAuth: false,
        skipUnplayable: true,
        stepForward: true,
      );
    }
    await save;
  }

  /// 打开当前曲（解析路径 → open → 断点跳转）。失败（解析不到 / open
  /// 抛 / errors 流上报）统一进 [_reportFailure]：通知 + 自动跳下一首。
  Future<void> _openCurrent({
    int? seekToMs,
    bool autoPlay = true,
    bool fadePrevious = true,
    bool interactiveAuth = true,
    bool skipUnplayable = false,
    bool stepForward = true,
  }) async {
    final id = _queue.currentId;
    if (id == null) {
      await _stopPlayback(pauseBackend: true);
      return;
    }
    final hadSource = _backendToken != null;
    final wasPlaying = _status == PlayerStatus.playing;
    final wasLoading = _status == PlayerStatus.loading;
    final fadePlaying = fadePrevious && wasPlaying;
    final token = _beginOpen(restorePositionMs: seekToMs ?? 0);
    // 切歌时旧曲若仍在播（或已打开待出声），不等异步解析新曲地址（如网页/云端
    // 查缓存、续期令牌或拉取 Blob）回来才停旧曲，避免界面已经切到下一首而后台
    // 仍在继续播放上一首。
    var resolved = false;
    var fadedOut = false;
    if (hadSource && fadePrevious && (wasPlaying || wasLoading)) {
      if (fadePlaying && _fade) {
        fadedOut = true;
        unawaited(_runBackend(token, () async {
          await _fadeToSilence(() => _isCurrent(token));
          // 若淡出完成时新曲地址还没解析回来，立刻暂停旧曲，避免静音空跑或漏音。
          if (_isCurrent(token) && !resolved) {
            await _backend.pause();
          }
        }));
      } else {
        unawaited(_runBackend(token, _backend.pause));
      }
    }
    final String? uri;
    try {
      uri = await _resolveForPlayback(id, interactive: interactiveAuth);
    } on PlaybackAuthRequiredException catch (e) {
      if (!_isCurrent(token)) return;
      if (skipUnplayable) {
        _authSkipStreak++;
        final hasMore = _authSkipStreak < _queue.length &&
            (stepForward
                ? _queue.next(auto: false)
                : _queue.previous() == PreviousOutcome.steppedToEarlier);
        if (hasMore) {
          await _openCurrent(
            autoPlay: autoPlay,
            fadePrevious: fadePlaying,
            interactiveAuth: false,
            skipUnplayable: true,
            stepForward: stepForward,
          );
          return;
        }
        _status = PlayerStatus.idle;
        _waitingForRestoreSeek = false;
        _stopRamp();
        _cancelHandover();
        _notices.add(
          yxTr('登录已失效，当前播放列表中没有已缓存或可播放的歌曲'),
        );
        notifyListeners();
        if (_backendToken != null) await _runBackend(token, _backend.pause);
        return;
      }
      _status = PlayerStatus.idle;
      _waitingForRestoreSeek = false;
      _stopRamp();
      _cancelHandover();
      if (interactiveAuth) {
        _notices.add(e.message);
      }
      notifyListeners();
      if (_backendToken != null) await _runBackend(token, _backend.pause);
      return;
    } on Object catch (e) {
      if (_isCurrent(token)) await _reportFailure(id, '$e', autoPlay: autoPlay);
      return;
    }
    resolved = true;
    if (!_isCurrent(token)) return;
    _authSkipStreak = 0;
    await _openUriResolved(uri,
        id: id,
        token: token,
        seekToMs: seekToMs,
        autoPlay: autoPlay,
        fadePrevious: fadePlaying && !fadedOut);
  }

  int _beginOpen({int restorePositionMs = 0}) =>
      _resetPlayback(PlayerStatus.loading, positionMs: restorePositionMs);

  int _resetPlayback(PlayerStatus status, {int positionMs = 0}) {
    final token = ++_openToken;
    _stopRamp();
    _cancelHandover();
    _fadeInPending = false;
    _fadeStartedAt = null;
    _positionMs = positionMs;
    _waitingForRestoreSeek = positionMs > 0;
    _deferredResumeOpen = false;
    _durationMs = 0;
    _lastSaveMs = 0;
    _recordedId = null;
    _preloadFailedId = null;
    if (_prefetchedTrackId != null && _prefetchedTrackId != currentId) {
      _cancelPrefetch?.call();
    }
    _prefetchedTrackId = null;
    _pendingOpenError = null;
    _status = status;
    notifyListeners();
    return token;
  }

  // —— 交叉淡化（FR-5.7）——

  /// 换曲、退出这类「重新来」的时候调用：预载和交接一并作废，另一个后端上
  /// 的声音立刻停。叠到一半被打断时新曲的倍率交还给淡入淡出的规则（开着
  /// 就是接着从 0 淡入，关着就是直接回满音量）。
  void _cancelHandover() {
    final blending = _handover == _Handover.blending;
    if (_handover != _Handover.none) _pauseOther();
    _handover = _Handover.none;
    _loadedToken++;
    _crossfadeTimer?.cancel();
    _crossfadeTimer = null;
    _otherGain = 0.0;
    _tailFrom = null;
    if (blending) {
      _ramp = _fade ? 0.0 : 1.0;
      // 退出时这一步紧跟着就是释放后端，赶不上的那次音量写入不用管。
      unawaited(_applyVolume().catchError((Object _) {}));
    }
  }

  /// 交接提前收场（暂停、关掉交叉淡化）：旧曲停下、不再回来。新曲的倍率
  /// 不动，由调用方决定。
  void _endBlend() {
    _crossfadeTimer?.cancel();
    _crossfadeTimer = null;
    _handover = _Handover.none;
    _otherGain = 0.0;
    _tailFrom = null;
    _pauseOther();
  }

  /// 交接走完：新曲满音量，旧曲停下。旧曲是**自己播完**的（[_tailFrom]
  /// 非 null）就不去动它：它已经停了，这时候再发暂停只会把它缓冲里的尾巴
  /// 掐掉。
  void _finishCrossfade() {
    _crossfadeTimer?.cancel();
    _crossfadeTimer = null;
    final endedByItself = _tailFrom != null;
    _tailFrom = null;
    _handover = _Handover.none;
    _otherGain = 0.0;
    _ramp = 1.0;
    unawaited(_applyVolume().catchError((Object _) {}));
    if (!endedByItself) _pauseOther();
  }

  /// 让另一个后端静音、停下。故意不经 [_runBackend]：旧曲该停就停，和用户
  /// 这会儿点了什么无关（令牌一变，排进队列的命令会被跳过）。
  void _pauseOther() {
    final other = _other;
    if (other == null) return;
    unawaited(other.setVolume(0).catchError((Object _) {}));
    unawaited(other.pause().catchError((Object _) {}));
  }

  /// 离结尾还有「交叉淡化时长 + 提前量」以内时，把下一首打开在另一个后端上
  /// （不出声、停在开头）。只在有确定的下一首、而且曲子够长时做。
  void _maybePreloadNext() {
    if (_crossfadeMs <= 0 ||
        _handover != _Handover.none ||
        _status != PlayerStatus.playing ||
        _durationMs < _crossfadeMs * 2 + 5000) {
      return;
    }
    final remaining = _durationMs - _positionMs;
    if (remaining > _crossfadeMs + kCrossfadePreloadMs || remaining <= 0) {
      return;
    }
    unawaited(_preloadNext());
  }

  /// 当前曲目稳定播放到后半段（剩余 ≤ 30 秒；短歌则过半且已播满 5 秒）时，
  /// 后台静默把下一首提前写入本地缓存，切歌时直接零延迟秒播。
  void _maybePrefetchNext() {
    final prefetch = _prefetchNext;
    if (prefetch == null ||
        _status != PlayerStatus.playing ||
        _durationMs <= 0 ||
        _positionMs < 5000) {
      return;
    }
    final remaining = _durationMs - _positionMs;
    final window = math.min(kNextTrackPrefetchRemainingMs, _durationMs ~/ 2);
    if (remaining <= 0 || remaining > window) return;
    final nextId = _queue.peekNext(auto: true);
    if (nextId == null || nextId == currentId || nextId == _prefetchedTrackId) {
      return;
    }
    _prefetchedTrackId = nextId;
    unawaited(prefetch(nextId).catchError((Object _) {}));
  }

  Future<void> _preloadNext() async {
    final nextId = _queue.peekNext(auto: true);
    if (nextId == null || _stopped || nextId == _preloadFailedId) return;
    final token = ++_loadedToken;
    _loadedId = nextId;
    _loadedDurationMs = 0;
    _handover = _Handover.preloading;
    final String? uri;
    try {
      uri = await _resolveForPlayback(nextId, interactive: false);
    } on Object {
      // 路径解析失败：不在这里报，等旧曲播完走正常的「通知 + 下一首」。
      _failPreload();
      return;
    }
    // 已经被放弃或交接掉了。
    if (token != _loadedToken) {
      return;
    }
    if (uri == null || uri.isEmpty) {
      _failPreload();
      return;
    }
    // 打开在「另一个」上：交接过一次之后两个后端换过位，第二个后端可能
    // 正是当前出声的那个。
    if (_ensureStandby() == null) {
      // 同一首不再重试（和打不开一样），否则每个进度事件都去建一次。
      _failPreload();
      return;
    }
    final deck = _other!;
    try {
      await deck.setVolume(0);
      if (token != _loadedToken) return;
      // 停在开头等着：一开始播就把开头丢掉一截可不行。
      await deck.open(uri, autoPlay: false);
    } on Object {
      // 打不开：同样等旧曲播完，由正常的切歌分支报告并跳过它。
      if (token == _loadedToken) _failPreload();
    }
  }

  /// 预载失败（路径解析不了、文件打不开）：记下这一首，这首旧曲播完之前
  /// 不再试——进度事件 100ms 一条，不记的话最后一秒里会反复去打开同一个
  /// 坏文件（在线曲源就是反复发请求）。
  void _failPreload() {
    _preloadFailedId = _loadedId;
    _cancelHandover();
  }

  /// 旧曲进了交叉淡化窗口、下一首也载入好了：换位。
  void _maybeStartCrossfade() {
    if (_handover != _Handover.preloading ||
        _status != PlayerStatus.playing ||
        _loadedDurationMs <= 0) {
      return;
    }
    final remaining = _durationMs - _positionMs;
    if (remaining > _crossfadeMs) return;
    unawaited(_startCrossfade(remaining));
  }

  Future<void> _startCrossfade(int remainingMs) async {
    final nextId = _loadedId;
    final other = _other;
    if (nextId == null || other == null) return;
    // 预载期间用户改了播放模式 / 动了队列：这一份不算数。
    if (_queue.peekNext(auto: true) != nextId) {
      _cancelHandover();
      return;
    }
    final save = _saveNow(); // 旧曲的断点和会话，先于换位记下。
    final outgoingRamp = _ramp;
    // 从这里起这份预载归交接管（_beginOpen 会把还在预载的作废）。
    _handover = _Handover.none;
    _loadedId = null;
    final token = _beginOpen();
    _queue.next(auto: true);
    _backend = other;
    _backendToken = token;
    _durationMs = _loadedDurationMs;
    _outgoingRamp = outgoingRamp;
    _otherGain = outgoingRamp;
    _ramp = 0.0;
    _handover = _Handover.blending;
    // 剩下的时间可能比设置的短（拖进度条跳进来、或载入慢了一拍）。
    final blendMs = math.max(
        math.min(_crossfadeMs, math.max(remainingMs, 0)), kCrossfadeMinMs);
    notifyListeners();
    unawaited(_writePosition(nextId, 0, saveToLibrary: false));
    _openInFlightToken = token;
    try {
      await _runBackend(token, () async {
        await _applyVolume(); // 新曲从 0 起，旧曲保持原来的倍率。
        await _backend.play();
        if (_isCurrent(token)) _startBlend(blendMs);
      });
    } on Object catch (e) {
      if (_openInFlightToken == token) _openInFlightToken = null;
      if (_isCurrent(token)) await _reportFailure(nextId, '$e', autoPlay: true);
      return;
    } finally {
      if (_openInFlightToken == token) _openInFlightToken = null;
    }
    await save;
    if (!_isCurrent(token)) return;
    // 播放中途（换位之后）出错的话上面已经跳走了；这里只剩「play 没让
    // 它出声」这一种：media_kit 把 open 的失败发在 errors 流上，换位前
    // 预载那一段收不到，所以再看一眼。
    final openError = _pendingOpenError;
    if (openError != null) {
      _pendingOpenError = null;
      await _reportFailure(nextId, openError, autoPlay: true);
    }
  }

  void _startBlend(int blendMs) {
    _crossfadeElapsedMs = 0;
    _tailFrom = null;
    // 斜坡按实际时间走：2× 倍速时剩下的 N 毫秒曲子只有一半的现实时间。
    _crossfadeDurationMs = math.max((blendMs / _rate).round(), 1);
    _crossfadeTimer ??= Timer.periodic(_crossfadeStep, (_) => _crossfadeTick());
  }

  /// 每 33ms 挪一格。两条曲线是**等功率**的（sin / cos）：两首不相关，
  /// 功率相加始终是 1，中间不会塌下去；线性交叉（一升一降相加为 1）
  /// 中段会轻 3 dB。算出来是振幅，再经 [amplitudeToVolumeControl] 换回
  /// 后端的音量控制值（§6.3 滑块音量的落地注）。
  void _crossfadeTick() {
    if (_crossfadeTimer == null ||
        _status != PlayerStatus.playing ||
        _fadingToSilence) {
      return;
    }
    _crossfadeElapsedMs += _crossfadeStep.inMilliseconds;
    final t = (_crossfadeElapsedMs / _crossfadeDurationMs).clamp(0.0, 1.0);
    final tailFrom = _tailFrom;
    if (tailFrom == null) {
      _ramp = _controlOf(math.sin(t * math.pi / 2));
      _otherGain = _outgoingRamp * _controlOf(math.cos(t * math.pi / 2));
    } else {
      // 旧曲已经播完：新曲从当时的值直线补到满，旧曲直线降到零。
      _ramp = tailFrom + (1 - tailFrom) * t;
      _otherGain *= 1 - t;
    }
    unawaited(_applyVolume().catchError((Object _) {}));
    if (t >= 1.0) _finishCrossfade();
  }

  static double _controlOf(double amplitude) =>
      amplitudeToVolumeControl(amplitude);

  /// 另一个后端上的时长：预载的文件载入完了。
  void _onOtherDuration(int ms) {
    if (_handover != _Handover.preloading || ms <= 0) return;
    _loadedDurationMs = ms;
    _maybeStartCrossfade();
  }

  /// 预载的文件打不开：放弃这一份。旧曲播完时走正常的切歌分支，到那时
  /// 才报「无法播放」并跳过它。
  void _onOtherError() {
    if (_handover == _Handover.preloading) _failPreload();
  }

  /// 交接之后旧曲播完了（或者自己停下）。libmpv 报「播完」时斜坡往往还
  /// 剩一段（随包的 Windows 版比曲子的标称时长早两三百毫秒，§6.3）：新曲
  /// 不等了，在 [kCrossfadeTailMs] 之内补到满音量。
  void _onOtherEnded() {
    if (_handover != _Handover.blending || _tailFrom != null) return;
    final left = _crossfadeDurationMs - _crossfadeElapsedMs;
    if (left <= _crossfadeStep.inMilliseconds * 2) {
      _finishCrossfade();
      return;
    }
    _tailFrom = _ramp;
    _crossfadeElapsedMs = 0;
    _crossfadeDurationMs = kCrossfadeTailMs;
  }

  /// 一个后端的五条流都接到这里，按「它现在是不是当前出声的那个」分派。
  void _attach(AudioBackend deck) {
    _subscriptions.addAll([
      deck.playing.listen((v) => _onPlaying(deck, v)),
      deck.completed.listen((v) {
        if (v) _onCompleted(deck);
      }),
      deck.positionMs.listen((ms) => _onPosition(deck, ms)),
      deck.durationMs.listen((ms) => _onDuration(deck, ms)),
      deck.errors.listen((m) => _onBackendError(deck, m)),
    ]);
  }

  void _onPlaying(AudioBackend from, bool playing) {
    if (from != _backend) {
      if (playing) return; // 预载的后端不会自己开始播；开始播了也不是它该管的事。
      _onOtherEnded();
      return;
    }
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

  static bool _isDeferredRestoreUri(String uri) =>
      uri.startsWith('http://') ||
      uri.startsWith('https://') ||
      uri.startsWith('/api/audio/') ||
      uri.startsWith('/drive-audio/');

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
      // 若配置了曲目名查询且查不到任何记录，说明该曲目已彻底从曲库删除（如云盘删歌后
      // 留在旧播放队列中的残留 ID）：就地从队列摘除、持久化最新队列并静默跳到下一首，
      // 不再反复弹出带原始 UUID 的「无法播放」提示。
      final titleResolver = _resolveTitle;
      if (id != null && id.isNotEmpty && titleResolver != null) {
        String? title;
        try {
          title = await titleResolver(id);
        } on Object {
          title = null;
        }
        if (!_isCurrent(token)) return;
        if (title == null || title.trim().isEmpty) {
          final hasNext = _queue.removeCurrent();
          unawaited(_persistQueueSnapshot());
          if (hasNext) {
            await _openCurrent(
              autoPlay: autoPlay,
              fadePrevious: false,
              interactiveAuth: false,
              skipUnplayable: true,
            );
          } else {
            await _stopPlayback(pauseBackend: true);
          }
          return;
        }
      }
      await _reportFailure(id, yxTr('曲目不在库里（可能刚被移出）'), autoPlay: autoPlay);
      return;
    }
    _openAutoPlay = autoPlay;
    // 远程流在启动恢复（autoPlay == false）时不提前向本机代理 / 网盘建连接：
    // 一来省流量，二来避免冷启动令牌/TLS/seek 竞态或闲置超时导致一开软件就报错跳下一首。
    if (!autoPlay && _isDeferredRestoreUri(uri)) {
      _waitingForRestoreSeek = false;
      _deferredResumeOpen = true;
      _status = PlayerStatus.paused;
      if (id != null) {
        unawaited(_writePosition(id, seekToMs ?? 0, saveToLibrary: false));
      }
      notifyListeners();
      return;
    }
    _openInFlightToken = token;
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
      if (_openInFlightToken == token) _openInFlightToken = null;
      if (_isCurrent(token)) await _reportFailure(id, '$e', autoPlay: autoPlay);
      return;
    } finally {
      if (_openInFlightToken == token) _openInFlightToken = null;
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
    // 换位之后新曲出错了：旧曲还叠在下面出声，先让它停。
    _cancelHandover();
    // 若刚才播的是云端省流 .m4a 副本且解码/拉流失败，先自动绕过省流并重试原始音质。
    if (id != null && (_bypassVariantOnFailure?.call(id) ?? false)) {
      _notices.add(yxTr('省流副本播放失败，已自动切换为原始音质播放'));
      await _openCurrent(
        autoPlay: autoPlay,
        fadePrevious: false,
        interactiveAuth: false,
        skipUnplayable: true,
        stepForward: true,
      );
      return;
    }
    // 一串连败只报第一条：一队坏文件不该刷出几百条 SnackBar。
    if (_failStreak == 0) {
      _emitFailureNotice(id, reason);
    }
    _status = PlayerStatus.error;
    _failStreak++;
    notifyListeners();
    if (!_isCurrent(token)) return;
    if (id == null && _streamQueue.isNotEmpty) {
      final len = _streamQueue.length;
      if (_failStreak < len) {
        final nextIdx = (_streamIndex + 1) % len;
        await _openStreamIndex(nextIdx, stepForward: true, fadePrevious: false);
        return;
      }
      _positionMs = 0;
      _durationMs = 0;
      notifyListeners();
      if (_backendToken != null) await _runBackend(token, _backend.pause);
      return;
    }
    final checkOffline = _isPlayableOffline;
    if (_failStreak >= kFailStreakOfflineFallback && checkOffline != null) {
      // 连续失败 5 首：不再逐首尝试联网，纯本地在当前队列里找下一首可离线播放的曲目。
      final maxSteps = _queue.length - 1;
      for (var step = 0; step < maxSteps; step++) {
        if (!_queue.next(auto: false)) break;
        final candidateId = _queue.currentId;
        if (candidateId == null) break;
        var offlineOk = false;
        try {
          offlineOk = await checkOffline(candidateId);
        } on Object {
          offlineOk = false;
        }
        if (!_isCurrent(token)) return;
        if (offlineOk) {
          _notices.add(yxTr('网络异常，已自动跳到下一首可离线播放的曲目'));
          await _openCurrent(
            autoPlay: autoPlay,
            interactiveAuth: false,
            skipUnplayable: true,
            stepForward: true,
          );
          return;
        }
      }
      _notices.add(yxTr('网络异常，当前列表暂无离线可播曲目'));
      _positionMs = 0;
      _durationMs = 0;
      notifyListeners();
      if (_backendToken != null) await _runBackend(token, _backend.pause);
      return;
    }
    if (_failStreak < _queue.length && _queue.next(auto: false)) {
      await _openCurrent(
        autoPlay: autoPlay,
        interactiveAuth: false,
        skipUnplayable: true,
        stepForward: true,
      );
      return;
    }
    // 队列跳空了（或本来就剩这一首、或整队都坏）：停在 error。
    _positionMs = 0;
    _durationMs = 0;
    notifyListeners();
    if (_backendToken != null) await _runBackend(token, _backend.pause);
  }

  /// 开始播了才记历史（§6.3 播放历史）：加载失败的不算播过。「开始播」
  /// 要 playing **且**拿到了时长——libmpv 在 open(play: true) 时会先把
  /// playing 翻成 true（那只是「没暂停」），文件坏的话时长永远不来。
  /// 两个事件谁先到不一定，两边都来问一次。
  void _maybeRecordPlay() {
    if (_status != PlayerStatus.playing || _durationMs <= 0) return;
    final id = _queue.currentId;
    if (id == null) {
      if (_streamQueue.isNotEmpty) _failStreak = 0;
      return;
    }
    if (_recordedId == id) return;
    _recordedId = id;
    _failStreak = 0; // 真播起来了，连败清零。
    unawaited(_recordPlay(id));
  }

  void _onCompleted(AudioBackend from) {
    if (from != _backend) {
      _onOtherEnded();
      return;
    }
    if (!_receivesBackendEvents) return;
    if (_pendingPauseToken == _openToken) return;
    // 打开失败 / 中途出错时 libmpv 也会报一次 end-file：那边已经在跳了，
    // 这里再跳就是一次失败跳两首。
    if (_status == PlayerStatus.loading || _status == PlayerStatus.error) {
      return;
    }
    if (stopAfterCurrentTrack) {
      stopAfterCurrentTrack = false;
      unawaited(_stopPlayback(pauseBackend: true).then((_) {
        onStoppedAfterCurrentTrack?.call();
      }));
      return;
    }
    unawaited(_advance(auto: true));
  }

  void _onPosition(AudioBackend from, int ms) {
    if (from != _backend) return; // 另一个后端的进度没人看。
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
    // 交叉淡化（FR-5.7）：快到结尾了先把下一首打开在另一个后端上；进了
    // 交叉淡化窗口就换位。往回拖出老远的话预载的这份先卸掉（在线曲源
    // 的连接一直挂着没意义）。
    final remaining = _durationMs - ms;
    if (_handover == _Handover.preloading &&
        remaining > _crossfadeMs + kCrossfadePreloadMs + 2000) {
      _cancelHandover();
    }
    if (!stopAfterCurrentTrack) {
      _maybePrefetchNext();
      _maybePreloadNext();
      _maybeStartCrossfade();
    }
    // 快进到淡出区（或淡入完之后自然播到）：把斜坡表再起来。
    if (_fade &&
        _status == PlayerStatus.playing &&
        _handover != _Handover.blending &&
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

  void _onBackendError(AudioBackend from, String message) {
    if (from != _backend) {
      _onOtherError();
      return;
    }
    if (!_receivesBackendEvents) return;
    // loading 中收到的错误就是 open 的失败（media_kit 不抛、发流，
    // audio_backend 的约定注）：如果 open 链还在跑，存起来等 await 返回后处置；
    // 如果后端（例如网页 <audio>）open() 早已返回、错误稍后才异步到达，这里
    // 立刻切到 error 并走 _reportFailure，避免播放栏永远卡在 loading 00:00。
    if (_status == PlayerStatus.loading) {
      if (_openInFlightToken == _openToken) {
        _pendingOpenError ??= message;
        return;
      }
      final token = _openToken;
      final id = _queue.currentId;
      final shouldAutoPlay = _openAutoPlay;
      _status = PlayerStatus.error;
      notifyListeners();
      unawaited(Future<void>(() async {
        if (_isCurrent(token)) {
          await _reportFailure(id, message, autoPlay: shouldAutoPlay);
        }
      }));
      return;
    }
    // 暂停态下后端旧连接过期/断开：绝不能弹报错并擅自开始播下一首，记下延迟重开，
    // 等用户再次点 ▶ 时用新鲜连接从原断点续播。
    if (_status == PlayerStatus.paused) {
      _deferredResumeOpen = true;
      _backendToken = null;
      return;
    }
    // libmpv 一次解码失败常连发好几条 error，再跟一个 end-file。
    if (_status == PlayerStatus.error) return;
    // 其余是**播放中途**的解码错误：若刚才播的是省流 .m4a 副本，先自动回退原始音质并提示。
    final token = _openToken;
    final id = _queue.currentId;
    if (id != null && (_bypassVariantOnFailure?.call(id) ?? false)) {
      _notices.add(yxTr('省流副本播放失败，已自动切换为原始音质播放'));
      _status = PlayerStatus.error;
      notifyListeners();
      unawaited(Future<void>(() async {
        if (!_isCurrent(token)) return;
        await _openCurrent(
          autoPlay: true,
          fadePrevious: false,
          interactiveAuth: false,
          skipUnplayable: true,
          stepForward: true,
        );
      }));
      return;
    }
    _status = PlayerStatus.error;
    final isStream = id == null && _streamQueue.isNotEmpty;
    if (isStream) {
      if (_failStreak == 0) {
        _emitFailureNotice(id, message);
      }
      _failStreak++;
      notifyListeners();
      if (!_isCurrent(token)) return;
      if (_failStreak >= _streamQueue.length) {
        _positionMs = 0;
        _durationMs = 0;
        notifyListeners();
        if (_backendToken != null) {
          unawaited(_runBackend(token, _backend.pause));
        }
        return;
      }
    } else {
      notifyListeners();
      if (!_isCurrent(token)) return;
      _emitFailureNotice(id, message);
    }
    // 先让已排队的这批事件送完，避免它们被下一首当成自己的打开错误。
    unawaited(Future<void>(() async {
      if (_isCurrent(token)) await _advance(auto: false);
    }));
  }

  /// 发出「无法播放」提示：优先展示歌名而不是内部 UUID，查不到时回退原 id。
  void _emitFailureNotice(String? id, String reason) {
    final userGen = _userActionGen;
    final resolver = _resolveTitle;
    if (resolver == null || id == null || id.isEmpty) {
      if (!_notices.isClosed) {
        _notices.add(yxTr(
          '无法播放 {target}（{reason}），已跳到下一首',
          {
            'target': id ?? (_streamMeta?.title ?? yxTr('在线流')),
            'reason': reason,
          },
        ));
      }
      return;
    }
    unawaited(() async {
      var target = id;
      try {
        final title =
            await resolver(id).timeout(const Duration(milliseconds: 300));
        if (title != null && title.trim().isNotEmpty) {
          target = title.trim();
        }
      } on Object {
        // 查不到歌名时静默回退到 id，不阻断错误提示。
      }
      if (_stopped || userGen != _userActionGen) return;
      if (!_notices.isClosed) {
        _notices.add(yxTr(
          '无法播放 {target}（{reason}），已跳到下一首',
          {'target': target, 'reason': reason},
        ));
      }
    }());
  }

  /// 仅把当前队列快照与当前曲目写回持久化（不触碰曲目播放断点表）。
  Future<void> _persistQueueSnapshot() {
    final id = _queue.currentId ?? '';
    final session = (
      trackId: id,
      positionMs: id.isEmpty ? 0 : _positionMs,
      queueIds: _queue.ids,
      queueIndex: _queue.currentIndex ?? -1,
    );
    _positionWrites = _positionWrites.then((_) async {
      try {
        await _persistSession(session);
      } on Object catch (e) {
        debugPrint('保存播放会话失败：$e');
      }
    });
    return _positionWrites;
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

  void _onDuration(AudioBackend from, int ms) {
    if (from != _backend) {
      _onOtherDuration(ms);
      return;
    }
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
    _cancelPrefetch?.call();
    _prefetchedTrackId = null;
    // 两个后端上还叠着的声音一起淡出（下面 _fadeToSilence 会带上另一个）；
    // 只预载了的话那份直接作废。
    if (_handover == _Handover.preloading) _cancelHandover();
    try {
      await Future.wait([
        for (final subscription in _subscriptions) subscription.cancel(),
        _backendWork,
        _positionWrites,
      ]);
      if (fadePlaying) await _fadeToSilence(() => true);
    } finally {
      _cancelHandover(); // 还在叠的话把斜坡表停掉。
      // 两个后端各释放一次：换过位之后 _backend 就是第二个后端本身，
      // 分开列会把同一个释放两遍、把最初那个漏掉。
      await Future.wait([
        for (final deck in {
          _primary,
          if (_standby case final standby?) standby,
        })
          deck.dispose(),
      ]);
    }
  }
}
