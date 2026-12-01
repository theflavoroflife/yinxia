// §7.1 播放页的歌词区（§6.2「歌词」/ §13.1：只做本地 .lrc + 内嵌）。
//
// 同步歌词：当前句高亮并滚到视口正中；用户手动拖过之后暂停跟随几秒，
// 免得一边翻一边被拽回去；点某一句跳到那个时刻。不同步的纯文本歌词静态展示。
//
// 行用 Column + GlobalKey 而不是 ListView.builder：要把「第 i 行」滚到
// 正中得拿到它的 RenderObject，懒构建的列表里离得远的行根本不存在；
// 一首歌的歌词也就几十上百行，全建出来没有负担。
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/lyrics.dart';
import '../../playback/player_providers.dart';
import '../theme/theme.dart';

class LyricsView extends ConsumerStatefulWidget {
  const LyricsView({
    super.key,
    required this.trackId,
    required this.positionMs,
    required this.onSeek,
    this.isPreview = false,
  });

  /// null = 没有库内曲目（没在播，或者在线试听）。
  final String? trackId;
  final int positionMs;

  /// 点同步歌词的某一句：跳到它的 timeMs。
  final ValueChanged<int> onSeek;

  /// 在线试听（不进库，没有可找 .lrc 的文件）。只影响空状态的文案。
  final bool isPreview;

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

  @override
  void didUpdateWidget(LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.trackId != widget.trackId) {
      _followed = null;
      _userScrolledAt = null;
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
      return _Message(widget.isPreview ? '在线试听没有歌词' : '暂无歌词');
    }
    return ref.watch(lyricsProvider(id)).when(
          // 读一个本地小文件，几毫秒的事；给转圈只会闪一下。
          loading: () => const SizedBox.shrink(),
          // 读失败（曲目刚被移出库之类）和「没有歌词」对用户是一回事。
          error: (_, __) => const _Message('暂无歌词'),
          data: (lyrics) {
            if (lyrics.isEmpty) {
              return const _Message('暂无歌词', hint: '把同名的 .lrc 文件放在歌曲旁边即可显示');
            }
            return lyrics.synced ? _buildSynced(lyrics) : _buildPlain(lyrics);
          },
        );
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
    final normal = theme.textTheme.bodyLarge!
        .copyWith(color: YxColors.of(context).textSecondary, height: 1.4);
    final active = normal.copyWith(
      color: theme.colorScheme.primary,
      fontWeight: FontWeight.w600,
    );

    return LayoutBuilder(builder: (context, constraints) {
      // 上下各留半屏，第一句和最后一句也能滚到正中。
      final pad = (constraints.maxHeight / 2 - 24).clamp(0.0, double.infinity);
      return NotificationListener<ScrollNotification>(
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
              for (var i = 0; i < lyrics.lines.length; i++)
                _SyncedLine(
                  key: _keys[i],
                  line: lyrics.lines[i],
                  style: range != null && i >= range.start && i < range.end
                      ? active
                      : normal,
                  onTap: () {
                    _userScrolledAt = null; // 点了就是要跟着走
                    widget.onSeek(lyrics.lines[i].timeMs ?? 0);
                  },
                ),
            ],
          ),
        ),
      );
    });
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
            '歌词未带时间轴，不随播放滚动',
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
    required this.line,
    required this.style,
    required this.onTap,
  });

  final LyricLine line;
  final TextStyle style;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
        child: AnimatedDefaultTextStyle(
          duration: const Duration(milliseconds: 200),
          style: style,
          textAlign: TextAlign.center,
          // 空行是间奏：留一行高度，高亮落在这儿时上一句就灭了。
          child: Text(line.text),
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text, {this.hint});

  final String text;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text,
              style: theme.textTheme.bodyLarge
                  ?.copyWith(color: YxColors.of(context).textSecondary)),
          if (hint != null) ...[
            const SizedBox(height: 6),
            Text(hint!,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: YxColors.of(context).textSecondary)),
          ],
        ],
      ),
    );
  }
}
