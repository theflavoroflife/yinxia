// 跨设备播放接力的状态（design.md §21.4）：别的设备此刻在播什么、哪些可以接力、
// 点了「在这台设备上继续」怎么落到本机播放器。
//
// 数据来源只有一处：每轮投递箱同步之后重新读一次 now_playing（[RelayStore]，
// 核心按设备存的行，别的设备的行由 MailboxEngine 读卡片时落进来）。同步的间隙里
// 表不会变，所以每分钟只是拿缓存着的行重新算一遍「还在不在播」——时间窗过了，
// 「正在播放」要自己降成「上次播放到」。
//
// 本机自己的那一行由 [RelayPublisher] 写（它在这里的唯一原因是退出收尾要用到）。
library;

import 'dart:async';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, Listenable, debugPrint, listEquals;
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/now_playing.dart';
import '../../playback/player_service.dart';
import 'data/relay_store.dart';
import 'relay_publisher.dart';
import 'relay_rules.dart';

/// 给界面的一条提示（SnackBar 的内容）。
class RelayNotice {
  const RelayNotice({
    required this.deviceId,
    required this.message,
    this.canTakeover = false,
  });

  /// 和这条提示有关的设备。
  final String deviceId;
  final String message;

  /// 提示上带不带「接力」按钮（「正在播放」的提示带；失败之类的只告知）。
  final bool canTakeover;
}

/// 退出前把没发出去的播放状态推出去，最多等这么久（design.md §21.4）：等不到
/// 也照常退出，别的设备那边时间窗过了会自动降成「上次播放到」。
const kRelayQuitSyncTimeout = Duration(seconds: 2);

class RelayController extends ChangeNotifier {
  RelayController({
    required RelayStore store,
    required PlayerService player,
    required int Function() autoSyncMinutes,
    required bool Function() sharing,
    required void Function() syncSoon,
    Future<void> Function()? syncNow,
    int Function()? relayPublishedAt,
    int Function()? now,
    this.recheck = const Duration(minutes: 1),
  })  : _store = store,
        _player = player,
        _autoSyncMinutes = autoSyncMinutes,
        _sharing = sharing,
        _syncNow = syncNow,
        _relayPublishedAt = relayPublishedAt ?? _zero,
        _now = now ?? _wallClockNow {
    publisher = RelayPublisher(
      player: player,
      write: (sample) => _store.setNowPlaying(
        trackId: sample.trackId,
        positionMs: sample.positionMs,
        playing: sample.playing,
        ratePermille: sample.ratePermille,
        durationMs: sample.durationMs,
        queueIds: sample.queueIds,
      ),
      syncSoon: syncSoon,
      sharing: sharing,
      now: _now,
    );
  }

  static int _wallClockNow() => DateTime.now().millisecondsSinceEpoch;
  static int _zero() => 0;

  final RelayStore _store;
  final PlayerService _player;
  final int Function() _autoSyncMinutes;

  /// 本机的播放状态发不发（「播放记录不上传」反过来）。别人的记录照收、照列。
  final bool Function() _sharing;

  /// 退出时推一轮用的（投递箱引擎的 syncOnce）；null = 没有引擎，退出时不推。
  final Future<void> Function()? _syncNow;

  /// 同步引擎最近一次把本机播放状态封进卡片的时刻。
  final int Function() _relayPublishedAt;
  final int Function() _now;
  final Duration recheck;

  late final RelayPublisher publisher;

  List<NowPlaying> _items = const [];
  List<RelayOffer> _offers = const [];

  /// 可以接力的设备：正在播放的排前面。
  List<RelayOffer> get offers => _offers;

  bool _busy = false;

  /// 正在把别的设备上的播放接到本机。
  bool get busy => _busy;

  final _notices = StreamController<RelayNotice>.broadcast();
  Stream<RelayNotice> get notices => _notices.stream;

  Timer? _timer;
  Listenable? _rounds;
  bool _disposed = false;

  /// 提过「正在播放」的设备：同一段播放只提一次（它停下来之后清掉，下次再播再提）。
  final _announced = <String>{};

  bool _quitWasPlaying = false;

  /// 开始工作：写本机那一行、每轮同步之后重读、每分钟重算一遍。
  /// [rounds] 是同步引擎「跑完一轮了」的通知；null = 没有引擎（没加入同步库）。
  void attach(Listenable? rounds) {
    _rounds = rounds;
    rounds?.addListener(_onRound);
    publisher.attach();
    _timer = Timer.periodic(recheck, (_) => _recompute());
    unawaited(refresh());
  }

  void _onRound() => unawaited(refresh());

  /// 重新读一遍各设备的行，并重算可以接力的那些。同步跑完一轮之后调。
  Future<void> refresh() async {
    try {
      final listed = await _store.listNowPlaying();
      _items = listed.items;
      _clockOffset = listed.now - _now();
    } on Object catch (e) {
      debugPrint('接力：读各设备的播放状态失败：$e');
      return;
    }
    if (_disposed) return;
    _recompute(announce: true);
  }

  /// 记录里的上报时刻（capturedAt）是核心的同步时钟打的，可能比本机的钟快（别的
  /// 设备的钟超前时，同步时钟跟着抬）。算「多久以前」要用同一个钟：拿最近一次
  /// 读回来的那个「现在」和本机时钟的差折算过去。
  int _clockOffset = 0;

  int _syncNowMs() => _now() + _clockOffset;

  /// 界面上算「几分钟前播放到」用的「现在」（同步时钟，理由同上）。
  int get nowMs => _syncNowMs();

  void _recompute({bool announce = false}) {
    final nowMs = _syncNowMs();
    final offers = relayOffers(_items,
        nowMs: nowMs, freshWindow: relayFreshWindow(_autoSyncMinutes()));
    // 不再在播的（停了、过了时间窗、行被删了）从「提过」里拿掉：下次再播算新的一段。
    _announced
        .removeWhere((id) => !offers.any((o) => o.active && o.deviceId == id));
    if (announce) _announce(offers);
    final same = listEquals(
      [for (final o in _offers) '${o.deviceId}:${o.active}'],
      [for (final o in offers) '${o.deviceId}:${o.active}'],
    );
    if (same) return;
    _offers = offers;
    notifyListeners();
  }

  /// 别的设备开始播了、而本机没在播：提一句，告诉他可以接力。只在每轮同步之后
  /// 读到新记录的时候提（[RelayController.refresh]）。
  void _announce(List<RelayOffer> offers) {
    if (_player.status == PlayerStatus.playing ||
        _player.status == PlayerStatus.loading) {
      return;
    }
    for (final offer in offers) {
      if (offer.active && _announced.add(offer.deviceId)) {
        _notices.add(RelayNotice(
            deviceId: offer.deviceId,
            message: relayNotice(offer.device),
            canTakeover: true));
      }
    }
  }

  /// 在这台设备上接着播 [deviceId] 上那一首：从对方此刻（外推）的位置起，带上
  /// 对方的队列；对方那一首已经放到结尾就从下一首开头播。接力过来之后照常播
  /// ——对面不会因此停下。对方的倍速不带过来。
  Future<void> takeover(String deviceId) async {
    final offer = _offers.where((o) => o.deviceId == deviceId).firstOrNull;
    if (offer == null || _busy) return;
    _busy = true;
    notifyListeners();
    try {
      final resolved = await _store.resolveNowPlaying(deviceId);
      final trackId = resolved.trackId;
      if (trackId == null) {
        _notices.add(RelayNotice(
          deviceId: deviceId,
          message: yxTr(
            '「{device}」上播放的曲目本机已经没有了，接力不了',
            {'device': relayDeviceName(offer.device)},
          ),
        ));
        return;
      }
      final start = relayStartPositionMs(offer.device,
          nowMs: _syncNowMs(), active: offer.active);
      final target = relayTakeoverTarget(
        trackId: trackId,
        startPositionMs: start,
        durationMs: offer.device.durationMs,
        queueIds: resolved.queueIds,
      );
      // restoreSession 停在断点上、不自动播（§8.2）；接力要的是接着放。
      await _player.restoreSession(target.trackId, target.positionMs,
          queueIds: resolved.queueIds);
      await _player.toggle();
    } on Object catch (e) {
      debugPrint('接力：接到本机失败：$e');
      _notices
          .add(RelayNotice(deviceId: deviceId, message: yxTr('接力没有成功，可以稍后再试')));
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 退出收尾的第一步（design.md §21.4）：停掉计时器、不再听同步，本机还在播的
  /// 话把「本机没在播了」写进本机那一行。要在播放器关掉**之前**调——关掉之后
  /// 就问不到「刚才在不在播」了。
  Future<void> prepareQuit() async {
    _quitWasPlaying = _player.status == PlayerStatus.playing;
    _timer?.cancel();
    _timer = null;
    _rounds?.removeListener(_onRound);
    await publisher.prepareQuit();
  }

  /// 退出收尾的第二步（播放器关掉之后再调）：退出前本机在播、或者还有没发出去
  /// 的播放状态，就推一轮，最多等 [kRelayQuitSyncTimeout]。没什么可推就直接
  /// 回来，不拖慢退出。
  Future<void> syncOnQuit() async {
    final sync = _syncNow;
    if (sync == null || !_sharing()) return;
    final unpublished = publisher.lastWrittenAt > _relayPublishedAt();
    if (!_quitWasPlaying && !unpublished) return;
    try {
      await sync().timeout(kRelayQuitSyncTimeout);
    } on Object catch (e) {
      debugPrint('接力：退出前的同步没跑完：$e');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _rounds?.removeListener(_onRound);
    publisher.dispose();
    _notices.close();
    super.dispose();
  }
}
