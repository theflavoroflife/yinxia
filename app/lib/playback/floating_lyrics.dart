// 桌面悬浮歌词的 Dart 一半（design.md §7.8）：决定「现在唱哪一句、唱到哪个
// 字」，推给原生那个置顶透明的小窗（windows/runner/floating_lyrics.cpp，
// 通道见 platform/desktop_host.dart 文件头）。网易云的桌面歌词是同一个路数。
//
// 分工：
//   · 哪一句在唱、第二行放什么（这一句的译文，没有译文就是下一句）由这里算，
//     用的还是播放页那两个纯函数（lyrics_timing.dart），所以悬浮窗和播放页里
//     的字是在同一时刻变色的；
//   · 逐字上色要平滑，而 PlayerService 的位置每两百毫秒左右才更新一次，所以
//     播放中起一个 40ms 的定时器，以最近一次位置为锚点按墙钟往前推（和
//     `_KaraokeLine` 同一个办法）。没有逐字时间的句子、暂停的时候不起；
//   · 开关和几个选项（锁定 / 双行 / 字号）、窗口被拖到哪，真值在 config.json
//     里（AppConfig 的 lyrics.floating*）。用户在那个窗口上改了什么，原生会
//     回调过来，这里再经回调交给壳去写盘。
//
// 这一层不碰 Widget：输入是 PlayerService 和「当前这首歌的歌词」流，输出是
// DesktopHost 的调用，用例用假的宿主对着看（test/playback/floating_lyrics_test.dart）。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/providers.dart';
import '../core/models/lyrics.dart';
import '../platform/desktop_host.dart';
import 'lyrics_timing.dart';
import 'player_providers.dart';
import 'player_service.dart';

/// 逐字上色每隔这么久往前推一格（只在有逐字时间的句子、播放中才跑）。
const kFloatingLyricsTick = Duration(milliseconds: 40);

/// 上色位置变化不到这么多码元就不重画（看不出来）。
const kFloatingLyricsSweepStep = 0.02;

class FloatingLyricsController {
  FloatingLyricsController({
    required DesktopHost host,
    required PlayerService player,
    void Function(FloatingLyricsOptions options)? onOptionsChanged,
    void Function()? onClosed,
    void Function(int x, int y)? onMoved,
    int Function()? monotonicMs,
  })  : _host = host,
        _player = player,
        _onOptionsChanged = onOptionsChanged,
        _onClosed = onClosed,
        _onMoved = onMoved,
        _now = monotonicMs ?? _systemClock {
    _subscriptions = [
      host.floatingLyricsClosed.listen((_) => _onClosedByUser()),
      host.floatingLyricsOptions.listen(_onNativeOptions),
      host.floatingLyricsMoved.listen((p) => _onMoved?.call(p.x, p.y)),
    ];
    _player.addListener(_onPlayer);
  }

  final DesktopHost _host;
  final PlayerService _player;
  final void Function(FloatingLyricsOptions options)? _onOptionsChanged;
  final void Function()? _onClosed;
  final void Function(int x, int y)? _onMoved;
  final int Function() _now;

  /// 界面上跟着变的那个开关（设置页、播放页的按钮）。原生端不支持时永远是
  /// false。
  final enabled = ValueNotifier(false);

  /// 此刻的几个选项。设置页 / 播放页改了从这里写（会推给原生），原生那边改了
  ///（菜单、双击）会更新这里——界面跟着变用 [optionsListenable]。
  FloatingLyricsOptions get options => _options.value;
  set options(FloatingLyricsOptions value) {
    if (value == _options.value) return;
    final reflow = _options.value.dualLine != value.dualLine;
    _options.value = value;
    if (!enabled.value) return;
    unawaited(_host.setFloatingLyricsOptions(value));
    if (reflow) _sync();
  }

  final _options = ValueNotifier(const FloatingLyricsOptions());

  /// 同 [options]，可以监听：原生窗口上双击锁定之后，界面上的锁要跟着变。
  ValueListenable<FloatingLyricsOptions> get optionsListenable => _options;

  late final List<StreamSubscription<Object?>> _subscriptions;

  Lyrics? _lyrics;

  /// 最近一次收到的播放位置和收到它的时刻（逐字上色按墙钟从这儿往前推）。
  int _anchorMs = 0;
  int _anchorAt = 0;

  /// 上一次推给原生的内容：没变就不重发。
  String _sentText = '';
  String _sentSub = '';
  bool _sentLine = false;
  double _sentProgress = -2;

  /// 当前这一句逐字上色的起点表，按行缓存。
  LyricLine? _startsFor;
  List<int> _starts = const [];

  Timer? _timer;

  static int _systemClock() => DateTime.now().millisecondsSinceEpoch;

  /// 开 / 关悬浮歌词。[x]、[y] 小于 0 = 上次拖到的位置还没记下来，原生放在
  /// 默认位置。返回原生端支持不支持；不支持时什么都不做。
  Future<bool> setEnabled(bool value, {int x = -1, int y = -1}) async {
    if (!value) {
      _timer?.cancel();
      enabled.value = false;
      await _host.hideFloatingLyrics();
      return true;
    }
    final supported =
        await _host.showFloatingLyrics(x: x, y: y, options: options);
    if (!supported) return false;
    enabled.value = true;
    // 把当前这一句整份重推一遍（上一次关闭之前推过的已经不算数了）。
    _sentText = '';
    _sentSub = '';
    _sentLine = false;
    _sentProgress = -2;
    _anchorMs = _player.positionMs;
    _anchorAt = _now();
    _sync();
    return true;
  }

  void dispose() {
    _timer?.cancel();
    _player.removeListener(_onPlayer);
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    enabled.dispose();
    _options.dispose();
  }

  void _onPlayer() {
    _anchorMs = _player.positionMs;
    _anchorAt = _now();
    _sync();
  }

  /// 当前这首歌的歌词换了（加载中 / 没有歌词是 null）。
  void setLyrics(Lyrics? value) {
    _lyrics = value;
    _sync();
  }

  void _onClosedByUser() {
    _timer?.cancel();
    enabled.value = false;
    _onClosed?.call();
  }

  void _onNativeOptions(FloatingLyricsOptions value) {
    // 那边已经是这个状态了，不用再推回去。
    final reflow = _options.value.dualLine != value.dualLine;
    _options.value = value;
    if (enabled.value && reflow) _sync();
    _onOptionsChanged?.call(value);
  }

  /// 这一帧该显示什么。
  ({String text, String sub, LyricLine? line, int? lineEndMs}) _frame() {
    final lyrics = _lyrics;
    if (_player.currentId == null || lyrics == null || !lyrics.synced) {
      return (text: '', sub: '', line: null, lineEndMs: null);
    }
    final lines = lyrics.lines;
    final range = activeLyricRange(lines, _positionNow());
    if (range == null) return (text: '', sub: '', line: null, lineEndMs: null);

    // 同一时刻的几行：原文 + 译文（+ 音译）。原文拿第一行，译文也拿第一行。
    LyricLine? original;
    LyricLine? translation;
    for (var i = range.start; i < range.end; i++) {
      final line = lines[i];
      if (line.isOriginal) {
        original ??= line;
      } else if (line.kind == LyricKind.translation) {
        translation ??= line;
      }
    }
    final line = original ?? lines[range.start];
    // 这一句唱到下一句原文开始为止；最后一个词的时间靠它推出。
    int? next;
    for (var i = range.end; i < lines.length; i++) {
      if (lines[i].isOriginal && lines[i].timeMs != null) {
        next = lines[i].timeMs;
        break;
      }
    }
    var sub = '';
    // 间奏（空行）什么都不显示：光秃秃一行小字比没有更怪。
    if (options.dualLine && line.text.isNotEmpty) {
      if (translation != null && translation.text.isNotEmpty) {
        sub = translation.text;
      } else if (next != null) {
        for (var i = range.end; i < lines.length; i++) {
          if (lines[i].isOriginal && lines[i].timeMs == next) {
            sub = lines[i].text;
            break;
          }
        }
      }
    }
    return (text: line.text, sub: sub, line: line, lineEndMs: next);
  }

  bool get _playing => _player.status == PlayerStatus.playing;

  /// 此刻的播放位置：播放中按墙钟从锚点往前推（暂停时锚点会过时，所以只
  /// 在播放中用）。
  int _positionNow() => _playing
      ? _anchorMs + ((_now() - _anchorAt) * _player.rate).round()
      : _player.positionMs;

  void _tick(_) => _sync(progressOnly: true);

  void _sync({bool progressOnly = false}) {
    if (!enabled.value) return;
    final frame = _frame();
    final line = frame.line;
    final bool karaoke = line != null && line.hasWords && line.text.isNotEmpty;

    if (!progressOnly) {
      if (!_sentLine || frame.text != _sentText || frame.sub != _sentSub) {
        _sentText = frame.text;
        _sentSub = frame.sub;
        _sentLine = true;
        _sentProgress = -2;
        unawaited(
            _host.setFloatingLyricsLine(text: frame.text, sub: frame.sub));
      }
      // 只在「有逐字时间的句子 + 正在播」的时候才需要定时往前推。
      if (karaoke && _playing) {
        _timer ??= Timer.periodic(kFloatingLyricsTick, _tick);
      } else {
        _timer?.cancel();
        _timer = null;
      }
    }

    double progress = -1;
    if (karaoke) {
      if (!identical(line, _startsFor)) {
        _starts = lyricCharStarts(line, frame.lineEndMs);
        _startsFor = line;
      }
      progress = lyricProgressInCodeUnits(
          frame.text, lyricCharProgress(_starts, _positionNow()));
    }
    if (progress < 0
        ? _sentProgress != -1
        : (progress - _sentProgress).abs() >= kFloatingLyricsSweepStep) {
      _sentProgress = progress;
      unawaited(_host.setFloatingLyricsProgress(progress));
    }
  }
}

/// 当前这首歌的歌词：换曲就换一份，加载中 / 失败是 null。复用播放页的
/// [lyricsProvider]，所以缓存、在线查找都是同一套。
final currentLyricsProvider = Provider<Lyrics?>((ref) {
  final id = ref.watch(playerServiceProvider.select((s) => s.currentId));
  if (id == null) return null;
  return ref.watch(lyricsProvider(id)).valueOrNull;
});

/// 悬浮歌词的控制器。非 autoDispose：壳读一次就活到 App 退出（和托盘、系统
/// 媒体控制一样）。config 里写着开着的话，建出来就把它打开。
final floatingLyricsControllerProvider =
    Provider<FloatingLyricsController>((ref) {
  final host = ref.watch(desktopHostProvider);
  final config = ref.watch(appConfigProvider);
  // 播放器只 read 不 watch：它每秒通知好几次，watch 的话这个 provider 会被
  // 反复重建（等于反复把窗口关了再开）。位置和状态控制器自己监听。
  final controller = FloatingLyricsController(
    host: host,
    player: ref.read(playerServiceProvider),
    // 用户在悬浮歌词窗口上做的改动：落盘。
    onOptionsChanged: (options) {
      config
        ..lyricsFloatingLocked = options.locked
        ..lyricsFloatingDualLine = options.dualLine
        ..lyricsFloatingFontSize = options.fontSize;
      unawaited(config.save());
    },
    onClosed: () {
      config.lyricsFloating = false;
      unawaited(config.save());
    },
    onMoved: (x, y) {
      config
        ..lyricsFloatingX = x
        ..lyricsFloatingY = y;
      unawaited(config.save());
    },
  );
  ref.onDispose(controller.dispose);
  // 歌词跟着当前曲目走（currentLyricsProvider）。
  ref.listen<Lyrics?>(
      currentLyricsProvider, (_, next) => controller.setLyrics(next),
      fireImmediately: true);
  if (host.supported && config.lyricsFloating) {
    controller.options = FloatingLyricsOptions(
      locked: config.lyricsFloatingLocked,
      dualLine: config.lyricsFloatingDualLine,
      fontSize: config.lyricsFloatingFontSize,
    );
    unawaited(controller.setEnabled(true,
        x: config.lyricsFloatingX, y: config.lyricsFloatingY));
  }
  return controller;
});

/// 设置页「歌词」卡和播放页的按钮共用：写 config，再让控制器跟着变。
/// 返回原生端支持不支持（不支持时开关等于没打开）。
Future<bool> setFloatingLyrics(WidgetRef ref, bool value) async {
  final config = ref.read(appConfigProvider);
  final controller = ref.read(floatingLyricsControllerProvider);
  controller.options = FloatingLyricsOptions(
    locked: config.lyricsFloatingLocked,
    dualLine: config.lyricsFloatingDualLine,
    fontSize: config.lyricsFloatingFontSize,
  );
  config.lyricsFloating = value;
  await config.save();
  return controller.setEnabled(value,
      x: config.lyricsFloatingX, y: config.lyricsFloatingY);
}

/// 锁定 / 解锁悬浮歌词（播放页的锁按钮、设置页的开关共用）。锁定后鼠标点不到
/// 那个窗口，所以解锁只能从这里来。
Future<void> setFloatingLyricsLocked(WidgetRef ref, bool locked) async {
  final controller = ref.read(floatingLyricsControllerProvider);
  controller.options = controller.options.copyWith(locked: locked);
  final config = ref.read(appConfigProvider);
  config.lyricsFloatingLocked = locked;
  await config.save();
}
