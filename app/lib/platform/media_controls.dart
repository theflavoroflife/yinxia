// §7.7 系统媒体控制的行为层：把 PlayerService 的状态 + 当前曲目翻成
// [MediaState] 推给原生（Windows 的 SystemMediaTransportControls——音量
// 浮窗上的那张媒体卡片，键盘媒体键也经它路由），再把那边按下的按钮翻回
// 播放器动作。和 [TrayController] 同一个分层：原生调用全经 [DesktopHost]，
// 这一层不碰 channel，用例拿假 host 全测。
//
// 推送节流：播放器每个进度 tick 都 notifyListeners，跨 channel 只在
//  · 除进度外任何字段变了（状态/曲目/封面/能否切歌/时长）；
//  · 进度跳了（seek、换曲归零：相邻两个 tick 倒退或前进超过 [seekJumpMs]）；
//  · 播着播着离上次推送的进度超过 [timelineRefreshMs]——系统不替我们外推
//    进度条，隔几秒校一次（官方建议 ~5s）。
library;

import 'dart:async';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../core/models/track.dart';
import '../playback/player_service.dart';
import 'desktop_host.dart';

/// 相邻两个进度 tick 前进超过这个就当是 seek（正常 tick 远小于它）。
const seekJumpMs = 3000;

/// 播放中进度条多久校一次。
const timelineRefreshMs = 5000;

class MediaControlsController {
  MediaControlsController({
    required this.host,
    required this.player,
    required this.coverPath,
    this.lookupTrack,
    this.lookupFavorite,
    this.setFavorite,
    this.pauseOnDeviceChange,
  });

  final DesktopHost host;
  final PlayerService player;

  /// 曲目 → 封面文件绝对路径（null = 没有）。壳里接到
  /// LibraryRepository.coverPath，320 档。
  final Future<String?> Function(Track track) coverPath;

  /// 按曲目 id 直接查 Track：后台 / 锁屏自动切歌时，不依赖 Flutter UI 帧
  /// （WidgetRef.listenManual(nowPlayingProvider) 在锁屏期间可能被挂起），
  /// 监听到 player.currentId 变化立刻查新曲并推送到系统媒体卡片。
  final Future<Track?> Function(String trackId)? lookupTrack;

  /// 查当前曲目是否已收藏（供 Android / iOS 锁屏收藏按钮显示激活态）。
  final Future<bool> Function(String trackId)? lookupFavorite;

  /// 锁屏点收藏按钮时写回收藏状态，返回落盘后的最新值。
  final Future<bool> Function(String trackId, bool value)? setFavorite;

  /// 默认输出设备变了时要不要暂停（FR-5.6）。null / 返回 true = 暂停；
  /// 设置页「拔耳机时暂停」关着时壳传一个返回 false 的。只在播放中生效——
  /// 没在播时插拔耳机不该把播放状态弄乱。
  final bool Function()? pauseOnDeviceChange;

  StreamSubscription<MediaButton>? _buttonSub;
  StreamSubscription<void>? _deviceSub;
  StreamSubscription<int>? _seekSub;
  bool _started = false;

  Track? _track;
  String? _activeTrackId;
  String _cover = '';
  bool _isFavorite = false;

  /// 换曲令牌：曲目 / 封面是异步查的，查回来时曲目已经又换了就丢掉。
  int _trackToken = 0;

  /// 上次真推过去的状态（null = 还没推过）。
  MediaState? _last;

  /// 上一个进度 tick 的位置（判 seek 用）。
  int _lastTickMs = 0;

  /// 最近一次推送是否已经是 closed。
  bool get closed => _last?.status == MediaStatus.closed;

  Future<void> start() async {
    if (!host.mediaSupported || _started) return;
    _started = true;
    _buttonSub = host.mediaButtons.listen(_onButton);
    _seekSub = host.mediaSeeks.listen(_onSeek);
    // FR-5.6：默认输出设备变了（拔耳机）就暂停。没在播时插拔不动状态。
    _deviceSub = host.audioDeviceChanges.listen((_) {
      if (player.status != PlayerStatus.playing) return;
      if (pauseOnDeviceChange != null && !pauseOnDeviceChange!()) return;
      unawaited(player.pause());
    });
    player.addListener(_onPlayer);
    final currentId = player.currentId;
    if (lookupTrack != null && currentId != null && currentId.isNotEmpty) {
      _activeTrackId = currentId;
      await _loadById(currentId, force: true);
      return;
    }
    await _push(force: true);
  }

  /// 换曲时由壳调（nowPlayingProvider 的监听，和托盘提示同一个源）。
  /// 若后台自动切歌已经通过 [lookupTrack] 加载了同一首曲目且元数据未变，跳过重复查。
  Future<void> setNowPlaying(Track? track) async {
    if (!_started) return;
    if (track != null &&
        _track != null &&
        _track!.id == track.id &&
        _activeTrackId == track.id &&
        _sameTrackDisplay(_track!, track)) {
      return;
    }
    _activeTrackId = track?.id;
    final token = ++_trackToken;
    await _applyTrack(track, token: token);
  }

  /// App 内点红心改动收藏集合时由壳同步，保持锁屏卡片星星/红心一致。
  void syncFavoriteIds(Set<String> favoriteIds) {
    if (!_started) return;
    final id = _track?.id ?? _activeTrackId;
    if (id == null || id.isEmpty) return;
    final favored = favoriteIds.contains(id);
    if (favored == _isFavorite) return;
    _isFavorite = favored;
    unawaited(_push());
  }

  static bool _sameTrackDisplay(Track a, Track b) =>
      a.title == b.title &&
      a.artist == b.artist &&
      a.album == b.album &&
      a.coverId == b.coverId &&
      a.durationMs == b.durationMs;

  Future<void> _loadById(String trackId, {bool force = false}) async {
    final lookup = lookupTrack;
    if (lookup == null || !_started) return;
    final token = ++_trackToken;
    Track? track;
    try {
      track = await lookup(trackId);
    } on Object {
      track = null;
    }
    if (!_started || token != _trackToken) return;
    await _applyTrack(track, token: token, force: force, timeline: true);
  }

  Future<void> _applyTrack(
    Track? track, {
    required int token,
    bool force = false,
    bool timeline = false,
  }) async {
    var cover = '';
    var favored = false;
    if (track != null) {
      final coverFuture = () async {
        try {
          return await coverPath(track) ?? '';
        } on Object {
          return ''; // 封面查不到不影响标题照常上浮窗。
        }
      }();
      final favFuture = () async {
        final lookupFav = lookupFavorite;
        if (lookupFav == null) return false;
        try {
          return await lookupFav(track.id);
        } on Object {
          return false;
        }
      }();
      final results = await Future.wait<Object>([coverFuture, favFuture]);
      cover = results[0] as String;
      favored = results[1] as bool;
    }
    if (!_started || token != _trackToken) return; // 查封面期间又换曲了。
    _track = track;
    _cover = cover;
    _isFavorite = favored;
    await _push(force: force, timeline: timeline);
  }

  /// 撤下会话并断开监听。退出（Ctrl+Q / 托盘退出）前调：不撤的话进程
  /// 没了浮窗还会挂一会儿那张卡片。
  Future<void> dispose() async {
    if (!_started) return;
    _started = false;
    player.removeListener(_onPlayer);
    await _buttonSub?.cancel();
    await _seekSub?.cancel();
    await _deviceSub?.cancel();
    _buttonSub = null;
    _seekSub = null;
    if (!closed) {
      _last = MediaState.closed;
      await host.setMedia(MediaState.closed);
    }
  }

  /// 当前应该显示的状态。
  MediaState _current() {
    final hasQueue = player.queueIds.isNotEmpty || player.hasStreamQueue;
    final status = switch (player.status) {
      // loading 算在播：浮窗按钮此时应该是「暂停」。
      PlayerStatus.playing || PlayerStatus.loading => MediaStatus.playing,
      PlayerStatus.paused || PlayerStatus.error => MediaStatus.paused,
      // 空队列的 idle = 什么都没有（刚启动、试听停了），撤下会话把媒体键
      // 还给别的应用；sequential 播完停在队尾还能 ▶ 从头来，留着。
      PlayerStatus.idle => hasQueue ? MediaStatus.stopped : MediaStatus.closed,
    };
    if (status == MediaStatus.closed) return MediaState.closed;
    final track = _track;
    final meta = track == null ? player.streamMeta : null;
    final durationMs = player.durationMs > 0
        ? player.durationMs
        : (track?.durationMs ?? meta?.durationMs ?? 0);
    return MediaState(
      status: status,
      trackId: track?.id ?? player.currentId ?? '',
      // 在线试听（playStream / playStreamQueue）没有库里的曲目时，使用 streamMeta。
      title: track?.title ??
          (meta != null && meta.title.isNotEmpty ? meta.title : yxTr('音匣')),
      artist: track?.artist ?? meta?.artist ?? '',
      album: track?.album ?? meta?.album ?? '',
      coverPath: track == null ? '' : _cover,
      canPrevious: hasQueue,
      canNext: hasQueue,
      isFavorite: track != null && _isFavorite,
      positionMs: player.positionMs,
      durationMs: durationMs,
      rate: player.rate,
    );
  }

  void _onPlayer() {
    final pos = player.positionMs;
    final delta = pos - _lastTickMs;
    _lastTickMs = pos;
    final jumped = delta < 0 || delta >= seekJumpMs;

    final currentId = player.currentId;
    if (lookupTrack != null && currentId != _activeTrackId) {
      _activeTrackId = currentId;
      if (currentId == null || currentId.isEmpty) {
        ++_trackToken;
        _track = null;
        _cover = '';
        _isFavorite = false;
        unawaited(_push(timeline: true));
      } else {
        // 立刻在后台查新曲并推送，不再把旧歌信息配着 0:00 推上去。
        unawaited(_loadById(currentId));
      }
      return;
    }
    // 若正在加载新曲（_track 还是上一首），等新曲查回来再一并推送。
    if (lookupTrack != null &&
        currentId != null &&
        currentId.isNotEmpty &&
        _track?.id != currentId) {
      return;
    }
    unawaited(_push(timeline: jumped));
  }

  Future<void> _push({bool force = false, bool timeline = false}) async {
    final next = _current();
    final last = _last;
    if (!force && last != null) {
      if (next == last) return;
      final sameButPosition = next.withPosition(0) == last.withPosition(0);
      if (sameButPosition) {
        final drift = (next.positionMs - last.positionMs).abs();
        final due =
            next.status == MediaStatus.playing && drift >= timelineRefreshMs;
        if (!timeline && !due) return;
      }
    }
    _last = next;
    await host.setMedia(next);
  }

  void _onButton(MediaButton button) {
    final playing = player.status == PlayerStatus.playing ||
        player.status == PlayerStatus.loading;
    switch (button) {
      // 键盘上的「播放/暂停」键按当前状态被系统翻成 play 或 pause；浮窗
      // 也一样。两个都按「要的状态和现在不同才 toggle」处理，连按不抖。
      case MediaButton.play:
        if (!playing) unawaited(player.toggle());
      case MediaButton.pause:
      case MediaButton.stop:
        if (playing) unawaited(player.toggle());
      case MediaButton.next:
        unawaited(player.next());
      case MediaButton.previous:
        unawaited(player.previous());
      case MediaButton.favorite:
        unawaited(_toggleFavorite());
    }
  }

  Future<void> _toggleFavorite() async {
    final setter = setFavorite;
    final trackId = _track?.id ?? _activeTrackId;
    if (setter == null || trackId == null || trackId.isEmpty) return;
    final previous = _isFavorite;
    final desired = !previous;
    _isFavorite = desired;
    await _push();
    try {
      final actual = await setter(trackId, desired);
      if (!_started || (_track?.id ?? _activeTrackId) != trackId) return;
      _isFavorite = actual;
      await _push();
    } on Object {
      if (!_started || (_track?.id ?? _activeTrackId) != trackId) return;
      _isFavorite = previous;
      await _push();
    }
  }

  void _onSeek(int positionMs) {
    final duration = player.durationMs;
    if (duration <= 0) return;
    final clamped =
        positionMs < 0 ? 0 : (positionMs > duration ? duration : positionMs);
    unawaited(player.seek(clamped));
  }
}
