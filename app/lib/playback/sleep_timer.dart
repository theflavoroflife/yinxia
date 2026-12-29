// 定时关闭（睡眠定时 + 智能防打断 + 播完整首歌再停止 + 10 秒渐弱淡出）
// 与「长时间无手动操作自动暂停」（PC / Web 默认 2 小时，手机默认关）。
//
// 纯 Dart，不碰 dart:io 或 package:web，PC / Android / iOS / Web 全端共用。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:yinxia/l10n/yx_l10n.dart';

import 'player_service.dart';

/// 定时关闭预设档位（分钟），对应面板的 6 颗快捷按钮。
const kSleepTimerPresets = <int>[10, 20, 30, 45, 60, 90];

/// 无操作自动暂停可选档位（分钟；0 = 关闭）。
const kIdlePausePresets = <int>[0, 30, 60, 120, 180, 240];

/// 定时关闭/无操作自动暂停触发前音量平滑淡出的时长（秒）。
const kSleepFadeOutSeconds = 10;

/// 智能防打断：剩余 ≤ 5 分钟时若检测到用户主动操作播放器，自动顺延 10 分钟。
const kSmartExtendWindowSeconds = 5 * 60;
const kSmartExtendAddSeconds = 10 * 60;
const kSmartExtendCooldownSeconds = 60;

class SleepTimerController extends ChangeNotifier {
  SleepTimerController(
    this._player, {
    int idlePauseMinutes = 0,
    bool smartExtend = false,
    bool finishCurrentTrack = false,
    this.onPreferencesChanged,
    Duration tickInterval = const Duration(seconds: 1),
  })  : _idlePauseMinutes = idlePauseMinutes.clamp(0, 480),
        _smartExtend = smartExtend,
        _finishCurrentTrack = finishCurrentTrack,
        _tickInterval = tickInterval,
        _lastInteractionTick = _player.userInteractionTick {
    _player.addListener(_onPlayerChanged);
    _player.onStoppedAfterCurrentTrack = _onTrackEndStopped;
    _syncTicker();
  }

  final PlayerService _player;
  final Duration _tickInterval;

  /// 当用户在面板里切换「智能防打断」或「播完整首歌再停止」时通知持久化。
  final void Function({bool? smartExtend, bool? finishCurrentTrack})?
      onPreferencesChanged;

  final _notices = StreamController<String>.broadcast();
  Stream<String> get notices => _notices.stream;

  Timer? _ticker;
  bool _disposed = false;

  // —— 定时关闭状态 ——
  int _selectedMinutes = 30;
  int _remainingSeconds = 0;
  bool _sleepActive = false;
  bool _waitingForTrackEnd = false;
  bool _smartExtend;
  bool _finishCurrentTrack;
  int _smartCooldownSeconds = 0;

  // —— 无操作自动暂停状态 ——
  int _idlePauseMinutes;
  int _idlePlayingSeconds = 0;
  int _lastInteractionTick;

  bool get isActive => _sleepActive || _waitingForTrackEnd;
  bool get isWaitingForTrackEnd => _waitingForTrackEnd;
  int get selectedMinutes => _selectedMinutes;
  Duration get remaining => Duration(seconds: _remainingSeconds);
  int get remainingSeconds => _remainingSeconds;
  bool get smartExtend => _smartExtend;
  bool get finishCurrentTrack => _finishCurrentTrack;
  int get idlePauseMinutes => _idlePauseMinutes;
  int get idlePlayingSeconds => _idlePlayingSeconds;

  /// 剩余无操作自动暂停秒数（0 = 关闭）。
  int get idleRemainingSeconds {
    if (_idlePauseMinutes <= 0) return 0;
    final left = _idlePauseMinutes * 60 - _idlePlayingSeconds;
    return left < 0 ? 0 : left;
  }

  /// 给播放栏/播放页按钮用的紧凑文案（未激活时返回空串）。
  String get shortLabel {
    if (_waitingForTrackEnd) return yxTr('播完停');
    if (!_sleepActive) return '';
    return formatCountdown(_remainingSeconds);
  }

  /// 启动或重设定时关闭（分钟，范围 1..480）。
  void start(int minutes) {
    if (_disposed) return;
    final clamped = minutes.clamp(1, 480);
    _selectedMinutes = clamped;
    _remainingSeconds = clamped * 60;
    _sleepActive = true;
    _waitingForTrackEnd = false;
    _smartCooldownSeconds = 0;
    _player.stopAfterCurrentTrack = false;
    _lastInteractionTick = _player.userInteractionTick;
    unawaited(_player.setSleepFadeFactor(1.0));
    _syncTicker();
    notifyListeners();
  }

  /// 取消当前定时关闭，恢复正常音量倍率。
  void cancel() {
    if (_disposed) return;
    if (!_sleepActive && !_waitingForTrackEnd) return;
    _sleepActive = false;
    _waitingForTrackEnd = false;
    _remainingSeconds = 0;
    _smartCooldownSeconds = 0;
    _player.stopAfterCurrentTrack = false;
    unawaited(_player.setSleepFadeFactor(1.0));
    _syncTicker();
    notifyListeners();
  }

  void setSmartExtend(bool value) {
    if (_disposed || _smartExtend == value) return;
    _smartExtend = value;
    onPreferencesChanged?.call(smartExtend: value);
    notifyListeners();
  }

  void setFinishCurrentTrack(bool value) {
    if (_disposed || _finishCurrentTrack == value) return;
    _finishCurrentTrack = value;
    if (!value && _waitingForTrackEnd) {
      // 用户在等待本首播完时关掉了「播完整首歌再停止」：立刻暂停收尾。
      _waitingForTrackEnd = false;
      _player.stopAfterCurrentTrack = false;
      unawaited(_pauseAndNotify(yxTr('定时关闭时间已到，播放已暂停')));
    }
    onPreferencesChanged?.call(finishCurrentTrack: value);
    notifyListeners();
  }

  /// 设置「无手动操作自动暂停」时长（分钟；0 = 关闭）。
  void setIdlePauseMinutes(int minutes) {
    if (_disposed) return;
    final clamped = minutes.clamp(0, 480);
    if (_idlePauseMinutes == clamped) return;
    _idlePauseMinutes = clamped;
    _idlePlayingSeconds = 0;
    if (!_sleepActive) {
      unawaited(_player.setSleepFadeFactor(1.0));
    }
    _syncTicker();
    notifyListeners();
  }

  /// 外部手动触发一次用户交互（例如在播放页/切歌之外的显式操作）。
  void recordInteraction() {
    if (_disposed) return;
    _handleUserInteraction();
  }

  void _onPlayerChanged() {
    if (_disposed) return;
    final tick = _player.userInteractionTick;
    if (tick != _lastInteractionTick) {
      _lastInteractionTick = tick;
      _handleUserInteraction();
    }
    // 玩家暂停/停止时，无操作计数清零（下次主动继续播放重新开始算满 2 小时）。
    // 注意：自动切下一首时会短暂经过 PlayerStatus.loading，不能在切歌加载时清零，
    // 否则无操作自动暂停在每首 3–4 分钟切歌时都会被反复重置而永远不会触发。
    final stoppedOrPaused = _player.status == PlayerStatus.paused ||
        _player.status == PlayerStatus.idle ||
        _player.status == PlayerStatus.error;
    if (stoppedOrPaused && _idlePlayingSeconds > 0) {
      _idlePlayingSeconds = 0;
      if (!_sleepActive) {
        unawaited(_player.setSleepFadeFactor(1.0));
      }
    }
    _syncTicker();
  }

  void _handleUserInteraction() {
    // 1. 任何手动操作播放器都清零「无操作自动暂停」计时并恢复音量倍率。
    if (_idlePlayingSeconds > 0) {
      _idlePlayingSeconds = 0;
      if (!_sleepActive) {
        unawaited(_player.setSleepFadeFactor(1.0));
      }
    }
    // 2. 智能防打断：定时关闭开启且剩余 ≤ 5 分钟时，检测到用户刚切歌/调音量/点歌，
    //    自动顺延 10 分钟（冷却 60 秒防连续拖音量条无限叠加）。
    if (_sleepActive &&
        _smartExtend &&
        _remainingSeconds > 0 &&
        _remainingSeconds <= kSmartExtendWindowSeconds &&
        _smartCooldownSeconds <= 0) {
      _remainingSeconds += kSmartExtendAddSeconds;
      _smartCooldownSeconds = kSmartExtendCooldownSeconds;
      unawaited(_player.setSleepFadeFactor(1.0));
      _emitNotice(yxTr('检测到你仍在听歌，定时关闭已自动顺延 10 分钟'));
      notifyListeners();
    }
  }

  void _onTrackEndStopped() {
    if (_disposed || !_waitingForTrackEnd) return;
    _waitingForTrackEnd = false;
    _sleepActive = false;
    _remainingSeconds = 0;
    _idlePlayingSeconds = 0;
    unawaited(_player.setSleepFadeFactor(1.0));
    _emitNotice(yxTr('定时关闭：本首已播完，播放已暂停'));
    _syncTicker();
    notifyListeners();
  }

  void _syncTicker() {
    final activePlayback = _player.status == PlayerStatus.playing ||
        _player.status == PlayerStatus.loading;
    final needTick = !_disposed &&
        (_sleepActive || (_idlePauseMinutes > 0 && activePlayback));
    if (needTick && _ticker == null) {
      _ticker = Timer.periodic(_tickInterval, (_) => _onTick());
    } else if (!needTick && _ticker != null) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  void _onTick() {
    if (_disposed) return;
    var changed = false;

    if (_smartCooldownSeconds > 0) {
      _smartCooldownSeconds--;
    }

    // 1. 定时关闭倒计时
    if (_sleepActive) {
      if (_remainingSeconds > 0) {
        _remainingSeconds--;
        changed = true;
      }
      if (_remainingSeconds <= 0) {
        _sleepActive = false;
        if (_finishCurrentTrack && _player.status == PlayerStatus.playing) {
          _waitingForTrackEnd = true;
          _player.stopAfterCurrentTrack = true;
          unawaited(_player.setSleepFadeFactor(1.0));
          _emitNotice(yxTr('定时关闭时间已到，将在本首播完后停止播放'));
        } else {
          unawaited(_pauseAndNotify(yxTr('定时关闭时间已到，播放已暂停')));
        }
        _syncTicker();
        notifyListeners();
        return;
      }
    }

    // 2. 长时间无手动操作自动暂停（仅在播放中累计）
    if (_idlePauseMinutes > 0 &&
        _player.status == PlayerStatus.playing &&
        !_waitingForTrackEnd) {
      _idlePlayingSeconds++;
      final limitSeconds = _idlePauseMinutes * 60;
      if (_idlePlayingSeconds >= limitSeconds) {
        _idlePlayingSeconds = 0;
        final label = formatDurationMinutes(_idlePauseMinutes);
        unawaited(_pauseAndNotify(
          yxTr('已连续播放 {duration} 未操作，已自动暂停', {'duration': label}),
        ));
        _syncTicker();
        notifyListeners();
        return;
      }
    }

    // 3. 临近暂停前最后 10 秒平滑渐弱淡出（播完整首再停时不提前压音量）
    double fade = 1.0;
    if (_sleepActive &&
        !_finishCurrentTrack &&
        _remainingSeconds > 0 &&
        _remainingSeconds <= kSleepFadeOutSeconds) {
      fade = _remainingSeconds / kSleepFadeOutSeconds;
    }
    if (_idlePauseMinutes > 0 &&
        _player.status == PlayerStatus.playing &&
        !_waitingForTrackEnd) {
      final idleLeft = _idlePauseMinutes * 60 - _idlePlayingSeconds;
      if (idleLeft > 0 && idleLeft <= kSleepFadeOutSeconds) {
        final idleFade = idleLeft / kSleepFadeOutSeconds;
        if (idleFade < fade) fade = idleFade;
      }
    }
    unawaited(_player.setSleepFadeFactor(fade));

    if (changed) notifyListeners();
  }

  Future<void> _pauseAndNotify(String message) async {
    _idlePlayingSeconds = 0;
    try {
      await _player.pauseByTimer();
    } finally {
      if (!_disposed) {
        await _player.setSleepFadeFactor(1.0);
      }
    }
    _emitNotice(message);
  }

  void _emitNotice(String message) {
    if (!_disposed && !_notices.isClosed) {
      _notices.add(message);
    }
  }

  static String formatCountdown(int totalSeconds) {
    final s = totalSeconds < 0 ? 0 : totalSeconds;
    final hours = s ~/ 3600;
    final mins = (s % 3600) ~/ 60;
    final secs = s % 60;
    final mm = mins.toString().padLeft(2, '0');
    final ss = secs.toString().padLeft(2, '0');
    if (hours > 0) return '$hours:$mm:$ss';
    return '$mm:$ss';
  }

  static String formatDurationMinutes(int minutes) {
    if (minutes <= 0) return yxTr('关闭');
    if (minutes >= 60 && minutes % 60 == 0) {
      return yxTr('{hours} 小时', {'hours': minutes ~/ 60});
    }
    return yxTr('{minutes} 分钟', {'minutes': minutes});
  }

  @override
  void dispose() {
    _disposed = true;
    _ticker?.cancel();
    _ticker = null;
    _player.removeListener(_onPlayerChanged);
    if (_player.onStoppedAfterCurrentTrack == _onTrackEndStopped) {
      _player.onStoppedAfterCurrentTrack = null;
    }
    _player.stopAfterCurrentTrack = false;
    unawaited(_notices.close());
    super.dispose();
  }
}
