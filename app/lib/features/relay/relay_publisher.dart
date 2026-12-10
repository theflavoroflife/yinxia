// 把「本机此刻在播什么」写进核心的本机那一行（design.md §21.3）。
//
// PlayerService 每个进度 tick、淡入淡出的每一格都会 notifyListeners，所以这里
// 分两种节奏：
//  · 换曲、播放 / 暂停翻转：立刻写一次，并安排一轮同步（有防抖）——这两件事
//    别的设备最该早点知道；
//  · 播放当中：每 [interval] 写一次进度（和 PlayerService 落断点同一个 5 秒
//    节奏）；暂停的时候不写，除非在暂停状态下拖了进度条。
// 别的设备看到的是某一刻的快照，按上报时刻外推（relay_rules.dart）。
//
// 只写本地那一行；发不发出去是 MailboxEngine 每轮发布时的事（device.yxs）。
// 「播放记录不上传」开着的时候这里根本不写（[sharing]）——写了也没有人读得到。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;

import '../../playback/player_service.dart';
import 'relay_rules.dart';

/// 一次上报的内容。
class RelaySample {
  const RelaySample({
    required this.trackId,
    required this.positionMs,
    required this.playing,
    required this.ratePermille,
    required this.durationMs,
    required this.queueIds,
  });

  /// null = 本机没在播库里的曲（试听在线曲、队列清空），这时 [playing] 一定是
  /// false，核心只把原来那一行标成「没在播」。
  final String? trackId;
  final int positionMs;
  final bool playing;
  final int ratePermille;
  final int durationMs;
  final List<String> queueIds;
}

class RelayPublisher {
  RelayPublisher({
    required PlayerService player,
    required Future<bool> Function(RelaySample sample) write,
    required void Function() syncSoon,
    required bool Function() sharing,
    int Function()? now,
    this.interval = const Duration(seconds: 5),
  })  : _player = player,
        _write = write,
        _syncSoon = syncSoon,
        _sharing = sharing,
        _now = now ?? _wallClockNow;

  static int _wallClockNow() => DateTime.now().millisecondsSinceEpoch;

  final PlayerService _player;

  /// 写本机那一行；返回有没有写进去（曲目已经不在库里时 false）。
  final Future<bool> Function(RelaySample sample) _write;

  /// 换曲 / 播放暂停翻转之后调：安排一轮同步。
  final void Function() _syncSoon;

  /// 本机的播放状态发不发得出去（「播放记录不上传」关着才发，design.md §13.1）。
  /// 不发的时候这一行根本不写——写了也没有人会读。
  final bool Function() _sharing;
  final Duration interval;

  /// 暂停时拖进度条，位置至少变了这么多才值得再写一次。
  static const seekThresholdMs = 5000;

  Timer? _timer;
  String? _lastTrackId;
  bool _lastPlaying = false;
  int _lastPositionMs = 0;
  bool _listening = false;
  bool _disposed = false;

  /// 最近一次写成功的时刻（[now] 的毫秒；0 = 还没写过）。退出前拿它和同步引擎
  /// 「封进卡片的时刻」比，就知道还有没有没发出去的状态。
  int lastWrittenAt = 0;

  final int Function() _now;

  /// 写入排成一队，后面的等前面的完（计时器和换曲可能前后脚到）。
  Future<void> _chain = Future.value();

  /// 开始听播放器。之前监听过就不重复听。
  void attach() {
    if (_listening) return;
    _listening = true;
    _player.addListener(_onChange);
  }

  /// 不再听播放器（计时器一并停掉）；之后还可以再 [attach]。
  void detach() {
    _stopTimer();
    if (_listening) {
      _listening = false;
      _player.removeListener(_onChange);
    }
  }

  void _onChange() {
    if (_disposed) return;
    if (!_sharing()) {
      _stopTimer();
      return;
    }
    // loading 是换曲中间的一瞬（后面紧跟着 playing / paused / error 的通知）：
    // 等它落定再写，换一次曲只写一行。
    if (_player.status == PlayerStatus.loading) return;
    final trackId = _player.currentId ?? '';
    final playing = _player.status == PlayerStatus.playing;
    final restored = _lastTrackId == null && !playing;
    final trackChanged = trackId != _lastTrackId;
    final flipped = playing != _lastPlaying;
    _lastTrackId = trackId;
    _lastPlaying = playing;
    if (playing) {
      _timer ??= Timer.periodic(interval, (_) => _publish());
    } else if (_timer != null) {
      _stopTimer();
    }
    final seeked = !playing &&
        (_player.positionMs - _lastPositionMs).abs() >= seekThresholdMs;
    if (trackChanged || flipped || seeked) _publish();
    // 换曲 / 播放暂停翻转值得让别的设备早点知道。启动时恢复上次会话的那一次
    // 不算——调度器启动后本来就有一轮。
    if ((trackChanged || flipped) && !restored) _syncSoon();
  }

  void _publish() {
    _chain = _chain.then((_) async {
      if (_disposed) return;
      await _writeNow();
    });
  }

  Future<void> _writeNow({bool forcePaused = false}) async {
    if (_disposed && !forcePaused) return;
    // 计时器可能正好落在换曲的 loading 里：这一刻的状态不写（落定后有通知）。
    if (!_sharing() || _player.status == PlayerStatus.loading) return;
    final trackId = _player.currentId;
    _lastPositionMs = _player.positionMs;
    await _send(RelaySample(
      trackId: trackId,
      positionMs: _player.positionMs,
      playing: !forcePaused &&
          trackId != null &&
          _player.status == PlayerStatus.playing,
      ratePermille: (_player.rate * 1000).round(),
      durationMs: _player.durationMs,
      queueIds: relayQueueFrom(_player.queueIds, trackId),
    ));
  }

  Future<void> _send(RelaySample sample) async {
    try {
      final written = await _write(sample);
      if (written) lastWrittenAt = _now();
    } on Object catch (e) {
      // 只是这一刻的状态没记下来；下一个 tick 会再写。
      debugPrint('接力：写本机的播放状态失败：$e');
    }
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  /// 退出前的第一步（design.md §21.4）：不再听播放器；本机还在播的话，把「本机
  /// 没在播了」写进本机那一行。暂停着的行本来就是这个状态，不用再写——那样
  /// 退出时也不会为了它多推一轮同步。只碰本地库，很快就回来；调用方接着去关
  /// 播放器。
  Future<void> prepareQuit() async {
    _disposed = true;
    detach();
    await _chain;
    if (!_sharing()) return;
    final status = _player.status;
    if (status == PlayerStatus.playing) {
      await _writeNow(forcePaused: true);
    } else if (status == PlayerStatus.loading) {
      // 正在换到下一首：那一行还是上一首的「在播」。不给曲目 = 只把它标成没在播。
      await _send(const RelaySample(
        trackId: null,
        positionMs: 0,
        playing: false,
        ratePermille: 1000,
        durationMs: 0,
        queueIds: [],
      ));
    }
  }

  /// 释放。之后不再写任何东西。
  void dispose() {
    _disposed = true;
    detach();
  }
}
