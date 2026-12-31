// §7.1 播放页的歌词区（§6.2「歌词」+「在线歌词」）。
//
// 同步歌词：当前句高亮并滚到视口正中；用户手动拖过之后暂停跟随几秒，
// 免得一边翻一边被拽回去；点某一句跳到那个时刻。不同步的纯文本歌词静态展示。
//  · 一组 = 原文行 + 它的译文 / 音译行（同一时刻，核心分的，lyrics.dart）：
//    一起点亮；译文 / 音译字号小一档、不加粗。
//  · 带逐字时间（增强型 LRC 的 `<mm:ss.xx>`）的原文行按字扫过去，卡拉 OK 式。
//    播放中用墙钟在两次进度更新之间往前推，所以 60fps 都是匀的。
//
// 歌词本地优先（同名 .lrc / 内嵌）；本地没有带时间轴的才去网上找（在线歌词，
// features/lyrics，开关在设置页）。网上找来的在底部标出处，可以「重新搜索」，
// 桌面端还能「保存到歌曲旁边」——存成 .lrc 之后就变成本地歌词了。自动匹配
// 找错了（或者没找到）可以从搜到的候选里手选一条（「换一条」，
// lyrics_pick_dialog.dart）：选中的记进在线歌词的缓存，一直用到「重新搜索」。
//
// 行用 Column + GlobalKey 而不是 ListView.builder：要把「第 i 行」滚到
// 正中得拿到它的 RenderObject，懒构建的列表里离得远的行根本不存在；
// 一首歌的歌词也就几十上百行，全建出来没有负担。
//
// 在线歌词、改歌词、保存到歌曲旁边只有原生才有（design.md §23.4）：经开关
// 文件 lyrics_native.dart 拿，这个文件自己在网页上也编得过。
import 'dart:async';

import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/lyrics.dart';
import '../../features/library/providers.dart';
import '../../features/lyrics/lyric_match.dart' show LyricsQuery;
import '../../playback/lyrics_timing.dart';
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart' show StreamPreviewMeta;
import '../theme/theme.dart';
import 'lyrics_native.dart';
import 'lyrics_pick_dialog.dart';

class LyricsView extends ConsumerStatefulWidget {
  const LyricsView({
    super.key,
    required this.trackId,
    this.streamMeta,
    required this.positionMs,
    required this.onSeek,
    this.onTapToClose,
    this.isPreview = false,
    this.playing = false,
    this.rate = 1.0,
  });

  /// null = 没有库内曲目（没在播，或者在线试听）。
  final String? trackId;

  /// 在线试听（playStream）的元信息；有值时会按歌名/歌手/专辑在线匹配歌词。
  final StreamPreviewMeta? streamMeta;
  final int positionMs;

  /// 点同步歌词的某一句：跳到它的 timeMs。
  final ValueChanged<int> onSeek;

  /// 可选（手机竖屏播放页用）：点歌词区域（含同步行、纯文本、空白）切回唱片。
  /// 不传时（桌面双栏布局），点同步歌词行仍然跳到对应时间。
  final VoidCallback? onTapToClose;

  /// 在线试听（不进库，没有可找 .lrc 的文件）。只影响空状态的文案。
  final bool isPreview;

  /// 正在播放：逐字高亮按墙钟在两次 [positionMs] 更新之间往前推。
  final bool playing;

  /// 倍速（逐字高亮往前推的速度）。
  final double rate;

  @override
  ConsumerState<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends ConsumerState<LyricsView> {
  /// 用户拖过之后多久不自动跟随。
  static const _followPause = Duration(seconds: 3);

  final _scroll = ScrollController();
  List<GlobalKey> _keys = const [];
  Lyrics? _keyedFor;

  /// 上一次滚到正中的那一行；null = 这份歌词还没滚过（第一次直接跳，不动画）。
  int? _followed;
  DateTime? _userScrolledAt;

  /// 「重新搜索」/「保存」进行中：按钮先灰掉。
  bool _busy = false;

  @override
  void didUpdateWidget(LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.trackId != widget.trackId ||
        oldWidget.streamMeta?.title != widget.streamMeta?.title ||
        oldWidget.streamMeta?.artist != widget.streamMeta?.artist) {
      _followed = null;
      _userScrolledAt = null;
      _busy = false;
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool get _userBrowsing =>
      _userScrolledAt != null &&
      DateTime.now().difference(_userScrolledAt!) < _followPause;

  @override
  Widget build(BuildContext context) {
    final id = widget.trackId;
    if (id == null) {
      final meta = widget.streamMeta;
      if (meta == null || meta.title.trim().isEmpty) {
        return _Message(
            widget.isPreview ? context.tr('在线试听没有歌词') : context.tr('暂无歌词'));
      }
      final key = (
        title: meta.title,
        artist: meta.artist,
        album: meta.album,
        durationMs: meta.durationMs,
      );
      return ref.watch(streamLyricsProvider(key)).when(
            loading: () => _DelayedMessage(context.tr('正在找歌词…')),
            error: (_, __) => _Message(context.tr('暂无歌词')),
            data: (lyrics) {
              if (lyrics.isEmpty) {
                return _Message(context.tr('暂无歌词'));
              }
              return lyrics.synced ? _buildSynced(lyrics) : _buildPlain(lyrics);
            },
          );
    }
    final online = ref.watch(lyricsOnlineProvider);
    final track = ref.watch(queueTrackProvider(id)).valueOrNull;
    final isRemote = ref
            .watch(libraryRootsProvider)
            .valueOrNull
            ?.any((root) => root.id == track?.rootId && root.isRemote) ??
        false;
    return ref.watch(lyricsProvider(id)).when(
          // 读一个本地小文件，几毫秒的事；要是在线去找（几秒）才出「正在找」。
          loading: () => _DelayedMessage(context.tr('正在找歌词…')),
          // 读失败（曲目刚被移出库之类）和「没有歌词」对用户是一回事。
          error: (_, __) => _Message(
            context.tr('暂无歌词'),
            hints: [context.tr('把同名的 .lrc 文件放在歌曲旁边即可显示')],
          ),
          data: (lyrics) {
            if (lyrics.isEmpty) {
              return _Message(
                context.tr('暂无歌词'),
                // 手机上往歌曲旁边放文件不现实：那里提「添加歌词」。
                hints: [
                  if (online) context.tr('网上也没找到'),
                  // 网页上没有改歌词（§23.4）：那两句提示也就不提。
                  if (lyricsEditorSupported)
                    canSaveLyricsBeside
                        ? context.tr('把同名的 .lrc 文件放在歌曲旁边即可显示')
                        : context.tr('也可以自己写一份'),
                ],
                // 自动匹配没认哪一条，不等于没搜到：让用户自己从候选里挑。
                // 都没有就自己写：打开编辑器（§6.2「改歌词」）。
                action: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (online) ...[
                      TextButton(
                        onPressed: _busy ? null : _refresh,
                        child: Text(context.tr('重新搜索')),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _pick,
                        child: Text(context.tr('选择歌词')),
                      ),
                    ],
                    if (lyricsEditorSupported)
                      TextButton(
                        onPressed: () => showLyricsEditor(context, ref, id),
                        child: Text(context.tr('添加歌词')),
                      ),
                  ],
                ),
              );
            }
            final body =
                lyrics.synced ? _buildSynced(lyrics) : _buildPlain(lyrics);
            if (!lyrics.isOnline) return body;
            return Stack(
              children: [
                body,
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: _OnlineFooter(
                    providerName: lyrics.providerName ?? lyrics.provider ?? '',
                    manual: lyrics.manual,
                    busy: _busy,
                    onRefresh: _refresh,
                    onPick: _pick,
                    onSave: canSaveLyricsBeside && !isRemote
                        ? () => _save(lyrics)
                        : null,
                  ),
                ),
              ],
            );
          },
        );
  }

  /// 丢掉这首歌的在线缓存（正负都算）再重读：歌词Provider 重新走一遍
  /// 「本地 → 在线」。本地本来就有的歌词不受影响。手选的那一份也是缓存的
  /// 一部分——所以这一下同时是「回到自动匹配」。
  Future<void> _refresh() async {
    final id = widget.trackId;
    if (id == null || _busy) return;
    setState(() => _busy = true);
    try {
      final repo = ref.read(libraryRepositoryProvider);
      final track = await repo.getTrack(id);
      // ref 只能在还挂着的时候用：autoDispose 不归这儿管，但曲目等 IO 的
      // 这一会儿页面可能已经关了。
      if (!mounted) return;
      final service = await ref.read(lyricsServiceProvider.future);
      await service.forget(LyricsQuery.of(track));
      if (!mounted) return;
      ref.invalidate(lyricsProvider(id));
    } on Object {
      if (mounted) _toast(context.tr('没能重新搜索，稍后再试'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 「换一条」/「选择歌词」：列出各家搜到的候选让用户挑一条；挑中的取词、
  /// 记进缓存（标成手选），再重读一遍。取消什么都不动。
  Future<void> _pick() async {
    final id = widget.trackId;
    if (id == null || _busy) return;
    // 现在显示的那一条（在线的话）：列表里给它标「当前」。趁还没 await 先读。
    final current = ref.read(lyricsProvider(id)).valueOrNull;
    setState(() => _busy = true);
    try {
      final repo = ref.read(libraryRepositoryProvider);
      final track = await repo.getTrack(id);
      final query = LyricsQuery.of(track);
      final service = await ref.read(lyricsServiceProvider.future);
      if (!mounted) return;
      final hit = await showLyricsCandidateDialog(
        context,
        search: () => service.candidates(query),
        currentRef: current != null && current.isOnline ? current.refKey : null,
      );
      if (hit == null || !mounted) return;
      final lyrics = await service.choose(query, hit);
      if (!mounted) return;
      if (lyrics == null) {
        _toast(context.tr('这条歌词没取到，换一条试试'));
        return;
      }
      ref.invalidate(lyricsProvider(id));
    } on Object {
      if (mounted) _toast(context.tr('没能搜索歌词，稍后再试'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 把在线歌词写回同名 .lrc（features/lyrics/lyrics_sidecar.dart）。已经有
  /// 一份的话先问一声——那是用户的东西。碰文件的那一段在 lyrics_native 里。
  Future<void> _save(Lyrics lyrics) async {
    final id = widget.trackId;
    if (id == null || _busy) return;
    setState(() => _busy = true);
    try {
      final repo = ref.read(libraryRepositoryProvider);
      final track = await repo.getTrack(id);
      final roots = await repo.roots();
      if (roots.any((root) => root.id == track.rootId && root.isRemote)) return;
      final saved = await saveLyricsBeside(
        track: track,
        roots: roots,
        lyrics: lyrics,
        // 页面已经关了就不弹「覆盖？」：当作不替换。
        confirmOverwrite: (target) async =>
            mounted ? _confirmOverwrite(target) : null,
      );
      if (!saved || !mounted) return;
      _toast(context.tr('已保存到歌曲旁边'));
      // 现在它是本地歌词了：重读一遍，之后离线也能看。
      ref.invalidate(lyricsProvider(id));
    } on Object {
      if (mounted) _toast(context.tr('没保存成功：那个目录可能没有写入权限'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool?> _confirmOverwrite(String path) => showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(dialogContext.tr('覆盖已有的歌词？')),
          content: Text(dialogContext.tr(
            '歌曲旁边已经有一份 .lrc 了。要用网上找来的这份替换它吗？\n\n{path}',
            {'path': path},
          )),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(dialogContext.tr('不替换')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(dialogContext.tr('替换')),
            ),
          ],
        ),
      );

  void _toast(String text) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(text)));
  }

  Widget _buildSynced(Lyrics lyrics) {
    if (!identical(lyrics, _keyedFor)) {
      _keyedFor = lyrics;
      _keys = List.generate(lyrics.lines.length, (_) => GlobalKey());
      _followed = null;
    }
    final range = activeLyricRange(lyrics.lines, widget.positionMs);
    // 前奏阶段（还没到第一句）停在第一行。用户在翻的时候不改 _followed：
    // 暂停期一过，下一次 tick 的重建就会发现对不上，自动滚回当前句。
    final target = range?.start ?? 0;
    if (target != _followed && !_userBrowsing) {
      final animate = _followed != null;
      _followed = target;
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _reveal(target, animate: animate));
    }

    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final text = theme.textTheme;
    final accent = theme.colorScheme.primary;
    final original =
        text.bodyLarge!.copyWith(color: colors.textSecondary, height: 1.4);
    final translation =
        text.bodyMedium!.copyWith(color: colors.textSecondary, height: 1.3);
    final transliteration =
        text.bodySmall!.copyWith(color: colors.textSecondary, height: 1.3);
    final styles = (
      original: original,
      translation: translation,
      transliteration: transliteration,
      // 一组点亮时：原文加粗，译文只换色不加粗，音译再淡一点。
      activeOriginal:
          original.copyWith(color: accent, fontWeight: FontWeight.w600),
      activeTranslation: translation.copyWith(color: accent),
      activeTransliteration:
          transliteration.copyWith(color: accent.withValues(alpha: 0.72)),
    );
    final lines = lyrics.lines;

    return LayoutBuilder(builder: (context, constraints) {
      // 上下各留半屏，第一句和最后一句也能滚到正中。
      final pad = (constraints.maxHeight / 2 - 24).clamp(0.0, double.infinity);
      final scroll = NotificationListener<ScrollNotification>(
        onNotification: (n) {
          final dragged =
              (n is ScrollStartNotification && n.dragDetails != null) ||
                  (n is ScrollUpdateNotification && n.dragDetails != null);
          if (dragged && n.depth == 0) _userScrolledAt = DateTime.now();
          return false;
        },
        child: SingleChildScrollView(
          controller: _scroll,
          padding: EdgeInsets.symmetric(vertical: pad, horizontal: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < lines.length; i++)
                _line(
                  context,
                  lines,
                  i,
                  inGroup: range != null && i >= range.start && i < range.end,
                  styles: styles,
                ),
            ],
          ),
        ),
      );
      return scroll;
    });
  }

  Widget _line(
    BuildContext context,
    List<LyricLine> lines,
    int i, {
    required bool inGroup,
    required ({
      TextStyle original,
      TextStyle translation,
      TextStyle transliteration,
      TextStyle activeOriginal,
      TextStyle activeTranslation,
      TextStyle activeTransliteration,
    }) styles,
  }) {
    final line = lines[i];
    final isOriginal = line.isOriginal;
    final style = !inGroup
        ? isOriginal
            ? styles.original
            : line.kind == LyricKind.translation
                ? styles.translation
                : styles.transliteration
        : isOriginal
            ? styles.activeOriginal
            : line.kind == LyricKind.translation
                ? styles.activeTranslation
                : styles.activeTransliteration;
    // 逐字高亮只给正在唱的那一句；没轮到它时和普通行一样。
    final Widget child =
        (inGroup && isOriginal && line.hasWords && line.timeMs != null)
            ? _KaraokeLine(
                line: line,
                lineEndMs: _nextOriginalTime(lines, i),
                positionMs: widget.positionMs,
                playing: widget.playing,
                rate: widget.rate,
                sungStyle: style,
                pendingStyle: style.copyWith(
                    color: Theme.of(context)
                        .colorScheme
                        .primary
                        .withValues(alpha: 0.38)),
              )
            : Text(line.text);
    return _SyncedLine(
      key: _keys[i],
      // 译文 / 音译贴着它的原文行；原文行之间留开。
      padding:
          EdgeInsets.fromLTRB(8, isOriginal ? 6 : 1, 8, isOriginal ? 6 : 5),
      style: style,
      onTap: () {
        final close = widget.onTapToClose;
        if (close != null) {
          close();
          return;
        }
        _userScrolledAt = null; // 点了就是要跟着走
        widget.onSeek(line.timeMs ?? 0);
      },
      child: child,
    );
  }

  /// 第 i 行之后下一行原文的时刻（逐字高亮推到最后一个词用的「句尾」）。
  static int? _nextOriginalTime(List<LyricLine> lines, int i) {
    for (var j = i + 1; j < lines.length; j++) {
      if (lines[j].isOriginal) return lines[j].timeMs;
    }
    return null;
  }

  Widget _buildPlain(Lyrics lyrics) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyLarge!.copyWith(height: 1.6);
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            context.tr('歌词未带时间轴，不随播放滚动'),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
          const SizedBox(height: 12),
          for (final line in lyrics.lines)
            Text(line.text, textAlign: TextAlign.center, style: style),
        ],
      ),
    );
  }

  void _reveal(int index, {required bool animate}) {
    if (!mounted || index >= _keys.length || !_scroll.hasClients) return;
    final box = _keys[index].currentContext?.findRenderObject();
    if (box == null) return;
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport == null) return;
    final position = _scroll.position;
    final offset = viewport
        .getOffsetToReveal(box, 0.5)
        .offset
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if (animate) {
      _scroll.animateTo(offset,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic);
    } else {
      _scroll.jumpTo(offset);
    }
  }
}

class _SyncedLine extends StatelessWidget {
  const _SyncedLine({
    super.key,
    required this.style,
    required this.padding,
    required this.onTap,
    required this.child,
  });

  final TextStyle style;
  final EdgeInsets padding;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: padding,
        // 空行是间奏：留一行高度，高亮落在这儿时上一句就灭了。
        child: AnimatedDefaultTextStyle(
          duration: const Duration(milliseconds: 200),
          style: style,
          textAlign: TextAlign.center,
          child: child,
        ),
      ),
    );
  }
}

/// 带逐字时间的一行：按「此刻唱到第几个字」上色。已唱的用 [sungStyle]，
/// 没唱的用 [pendingStyle]，正在唱的那个字在两种颜色之间过渡。
///
/// 父级给的 [positionMs] 每隔一两百毫秒才更新一次，光靠它逐字会一顿一顿的；
/// 所以播放中自己起一个 Ticker，以最近一次位置为锚点按墙钟往前推（乘倍速）。
/// 暂停 / 不在播时不起 Ticker，只按 [positionMs] 画。
class _KaraokeLine extends StatefulWidget {
  const _KaraokeLine({
    required this.line,
    required this.lineEndMs,
    required this.positionMs,
    required this.playing,
    required this.rate,
    required this.sungStyle,
    required this.pendingStyle,
  });

  final LyricLine line;

  /// 下一行原文的时刻；最后一个词一直唱到这时。null = 这是最后一句。
  final int? lineEndMs;
  final int positionMs;
  final bool playing;
  final double rate;
  final TextStyle sungStyle;
  final TextStyle pendingStyle;

  @override
  State<_KaraokeLine> createState() => _KaraokeLineState();
}

class _KaraokeLineState extends State<_KaraokeLine>
    with SingleTickerProviderStateMixin {
  final _clock = Stopwatch();
  late final Ticker _ticker;

  /// 每个字开始的时刻，和 `line.text.characters` 一一对应。
  List<int> _starts = const [];
  LyricLine? _startsFor;
  late int _anchorMs;
  Duration _anchorAt = Duration.zero;

  /// 唱到第几个字了（小数：0.5 = 第一个字唱了一半）。
  late double _progress;

  @override
  void initState() {
    super.initState();
    _clock.start();
    _ticker = createTicker(_tick);
    _anchorMs = widget.positionMs;
    _progress = _progressAt(widget.positionMs);
    if (widget.playing) _ticker.start();
  }

  @override
  void didUpdateWidget(_KaraokeLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    _anchorMs = widget.positionMs;
    _anchorAt = _clock.elapsed;
    _progress = _progressAt(widget.positionMs);
    if (widget.playing) {
      if (!_ticker.isActive) _ticker.start();
    } else if (_ticker.isActive) {
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _clock.stop();
    super.dispose();
  }

  /// 每个字开始的时刻。算法在 lyrics_timing.dart，和桌面悬浮歌词共用。
  List<int> get _startsOf {
    final line = widget.line;
    if (identical(line, _startsFor)) return _starts;
    _starts = lyricCharStarts(line, widget.lineEndMs);
    _startsFor = line;
    return _starts;
  }

  double _progressAt(int positionMs) =>
      lyricCharProgress(_startsOf, positionMs);

  void _tick(Duration _) {
    if (!widget.playing) return;
    final elapsed = (_clock.elapsed - _anchorAt).inMilliseconds;
    final positionMs = _anchorMs + (elapsed * widget.rate).round();
    final progress = _progressAt(positionMs);
    // 不到半个字的差别看不出来，不值得为它重建。
    if ((progress - _progress).abs() < 0.03) return;
    setState(() => _progress = progress);
  }

  @override
  Widget build(BuildContext context) {
    final chars = widget.line.text.characters.toList();
    // _starts 和 chars 应该一样长（词拼起来就是 text）；真对不上就整行上色。
    if (_startsOf.length != chars.length) {
      return Text(widget.line.text);
    }
    final sungColor = widget.sungStyle.color;
    final pendingColor = widget.pendingStyle.color;
    final spans = <InlineSpan>[];
    final buffer = StringBuffer();
    Color? bufferColor;

    void flush() {
      if (buffer.isEmpty) return;
      spans.add(TextSpan(
        text: buffer.toString(),
        style: widget.sungStyle.copyWith(color: bufferColor),
      ));
      buffer.clear();
    }

    for (var i = 0; i < chars.length; i++) {
      // 这个字唱了几成：i < progress < i + 1 时是小数。
      final double f =
          i + 1 <= _progress ? 1 : (i < _progress ? _progress - i : 0);
      final color = f >= 1
          ? sungColor
          : f <= 0
              ? pendingColor
              : Color.lerp(pendingColor, sungColor, f);
      if (color != bufferColor) {
        flush();
        bufferColor = color;
      }
      buffer.write(chars[i]);
    }
    flush();
    return Text.rich(
      TextSpan(children: spans),
      textAlign: TextAlign.center,
    );
  }
}

/// 网上找来的歌词：底部标出处，带「换一条」「重新搜索」和（桌面端）「保存到
/// 歌曲旁边」。压在滚动区的最下面，底下垫一层渐变，免得歌词从字缝里透出来。
class _OnlineFooter extends StatelessWidget {
  const _OnlineFooter({
    required this.providerName,
    required this.manual,
    required this.busy,
    required this.onRefresh,
    required this.onPick,
    required this.onSave,
  });

  final String providerName;

  /// 这一份是用户手选的（不是自动匹配）：出处后面标「手动选择」。
  final bool manual;
  final bool busy;
  final VoidCallback onRefresh;
  final VoidCallback onPick;
  final VoidCallback? onSave;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final background = YxColors.of(context).background;
    final secondary = YxColors.of(context).textSecondary;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 18, 4, 2),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [background.withValues(alpha: 0), background],
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            child: Text(
              providerName.isEmpty
                  ? context.tr('在线歌词')
                  : manual
                      ? context.tr(
                          '歌词来自 {provider}（手动选择）', {'provider': providerName})
                      : context
                          .tr('歌词来自 {provider}', {'provider': providerName}),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: secondary),
            ),
          ),
          IconButton(
            tooltip: context.tr('换一条'),
            visualDensity: VisualDensity.compact,
            iconSize: 18,
            icon: const Icon(Icons.swap_horiz),
            onPressed: busy ? null : onPick,
          ),
          IconButton(
            tooltip: context.tr('重新搜索'),
            visualDensity: VisualDensity.compact,
            iconSize: 18,
            icon: const Icon(Icons.refresh),
            onPressed: busy ? null : onRefresh,
          ),
          if (onSave != null)
            IconButton(
              tooltip: context.tr('保存到歌曲旁边'),
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              icon: const Icon(Icons.save_alt),
              onPressed: busy ? null : onSave,
            ),
        ],
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text, {this.hints = const [], this.action});

  final String text;
  final List<String> hints;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = YxColors.of(context).textSecondary;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text,
              style: theme.textTheme.bodyLarge?.copyWith(color: secondary)),
          for (final hint in hints) ...[
            const SizedBox(height: 6),
            Text(hint,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: secondary)),
          ],
          if (action != null) ...[
            const SizedBox(height: 8),
            action!,
          ],
        ],
      ),
    );
  }
}

/// 转圈之类会闪：读本地歌词几毫秒就回来了。所以等到 [delay] 之后还在加载
/// 才出字——只有真的去网上找了（几秒）才看得见它。
class _DelayedMessage extends StatefulWidget {
  const _DelayedMessage(this.text);

  final String text;

  @override
  State<_DelayedMessage> createState() => _DelayedMessageState();
}

class _DelayedMessageState extends State<_DelayedMessage> {
  Timer? _timer;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 400), () {
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _visible ? _Message(widget.text) : const SizedBox.shrink();
}
