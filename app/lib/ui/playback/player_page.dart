// design.md §7.1：从播放栏展开的唱盘和歌词页。宽屏并排并保留底部控制；
// 窄屏共用一个视口，点唱片或歌词按钮切换。
// 控制行上的下载按钮只有原生上有，经开关文件 player_download_button.dart 拿
// （网页上不下载，design.md §23.4）。
import 'dart:math' as math;

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/track.dart';
import '../../features/library/providers.dart';
import '../../platform/desktop_host.dart'
    show FloatingLyricsOptions, desktopHostProvider;
import '../../playback/floating_lyrics.dart'
    show floatingLyricsControllerProvider, setFloatingLyricsLocked;
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart';
import '../common/cover_image.dart';
import '../common/isolated_semantics.dart';
import '../common/track_cells.dart' show FavoriteButton;
import '../shell/window_frame.dart';
import '../theme/theme.dart';
import 'floating_lyrics_actions.dart';
import 'lyrics_native.dart' show lyricsEditorSupported, showLyricsEditor;
import 'lyrics_view.dart';
import 'player_bar.dart';
import 'player_download_button.dart';
import 'vinyl_deck.dart';

final _playerCoverPathProvider =
    FutureProvider.autoDispose.family<String?, String>((ref, trackId) async {
  try {
    return await ref
        .watch(libraryRepositoryProvider)
        .coverPath(trackId, px: 320);
  } on Object {
    return null;
  }
});

class PlayerPage extends ConsumerStatefulWidget {
  const PlayerPage({super.key});

  @override
  ConsumerState<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends ConsumerState<PlayerPage> {
  /// 窄屏：封面那块地方此刻显示歌词。宽屏两样都在，不看它。
  bool _showLyrics = false;

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(playerServiceProvider);
    final playingTrack = ref.watch(nowPlayingProvider).valueOrNull;
    final track = playingTrack?.id == service.currentId ? playingTrack : null;
    final size = MediaQuery.of(context).size;
    final wide = size.width >= 720;
    final playing = service.status == PlayerStatus.playing;
    final customFrame = ref.watch(windowFrameProvider);
    final route = ModalRoute.of(context);
    final registerCaption =
        customFrame && route?.settings.name == playerCaptionRouteName;
    Widget controlsInCaption(Widget child) => registerCaption
        ? ListenableBuilder(
            listenable: route!.animation!,
            child: child,
            builder: (context, child) => ExcludeFromCaption(
              regions: ref.read(captionRegionsProvider),
              scope: CaptionScope.player,
              child: child!,
            ),
          )
        : child;

    Widget deck() => VinylDeck(
          key: ValueKey(track?.id),
          playing: track != null && playing,
          label: _DiscLabel(trackId: track?.id),
        );

    final lyrics = LyricsView(
      trackId: service.currentId,
      positionMs: service.positionMs,
      onSeek: (ms) => service.seek(ms),
      // 试听不走队列，currentId 是 null 但播放器并不闲着。
      isPreview:
          service.currentId == null && service.status != PlayerStatus.idle,
      // 逐字高亮在两次进度更新之间按墙钟往前推，要知道在不在播、多快。
      playing: playing,
      rate: service.rate,
    );

    final Widget body;
    if (wide) {
      final colors = YxColors.of(context);
      body = Column(children: [
        Expanded(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1400),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 12, 28, 16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: colors.divider),
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              Color.alphaBlend(
                                  colors.primary.withValues(alpha: .075),
                                  colors.card),
                              colors.card,
                            ],
                          ),
                        ),
                        child: LayoutBuilder(builder: (context, bounds) {
                          final room = math.min(
                              bounds.maxWidth - 48, bounds.maxHeight - 92);
                          final dimension = room.clamp(120.0, 420.0);
                          return Center(
                            child: SingleChildScrollView(
                              padding:
                                  const EdgeInsets.fromLTRB(20, 12, 20, 14),
                              child: Column(
                                children: [
                                  SizedBox(width: dimension, child: deck()),
                                  _trackDetails(context, service, track),
                                ],
                              ),
                            ),
                          );
                        }),
                      ),
                    ),
                    const SizedBox(width: 24),
                    Expanded(
                      flex: 1,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                            child: Text(context.tr('歌词'),
                                style: Theme.of(context).textTheme.titleMedium),
                          ),
                          const Divider(height: 1),
                          Expanded(
                            child: Theme(
                              data: buildPlayerLyricsTheme(Theme.of(context)),
                              child: lyrics,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.card,
            border: Border(top: BorderSide(color: colors.divider)),
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(22, 8, 22, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children:
                      _controls(context, service, track, lyricsToggle: false),
                ),
              ),
            ),
          ),
        ),
      ]);
    } else {
      // 窄屏占满宽度留边（上限 360，超宽屏不无限放大）。
      final coverSize = (size.shortestSide - 48).clamp(160.0, 360.0);
      body = SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
        child: Column(children: [
          const SizedBox(height: 16),
          SizedBox(
            height: coverSize,
            child: _showLyrics
                ? lyrics
                : Center(
                    child: Semantics(
                      button: true,
                      label: context.tr('点按唱片显示歌词'),
                      child: GestureDetector(
                        onTap: () => setState(() => _showLyrics = true),
                        child: SizedBox(width: coverSize, child: deck()),
                      ),
                    ),
                  ),
          ),
          _trackDetails(context, service, track),
          const SizedBox(height: 20),
          ..._controls(context, service, track, lyricsToggle: true),
          const SizedBox(height: 24),
        ]),
      );
    }

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: YxShell.topBarHeight,
        title: Text(context.tr('正在播放')),
        leading: Navigator.canPop(context)
            ? controlsInCaption(
                IconButton(
                  tooltip: context.tr('收起播放页'),
                  icon: const Icon(Icons.keyboard_arrow_down),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              )
            : null,
        // 倍速放标题栏：控制行在手机竖屏上已经排满了。
        actions: [
          controlsInCaption(Row(mainAxisSize: MainAxisSize.min, children: [
            // 改歌词（design.md §6.2「改歌词」）：库里没有在播的曲目（在线
            // 试听、没在播）时没有可改的对象；网页上没有改歌词（§23.4）。
            if (track != null && lyricsEditorSupported)
              IconButton(
                tooltip: context.tr('编辑歌词'),
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => showLyricsEditor(context, ref, track.id),
              ),
            // 桌面悬浮歌词（design.md §7.8）：和网易云一样放在播放页上。开关
            // 状态取控制器的那份——用户也可能是在那个窗口自己的菜单里关掉的。
            if (ref.watch(desktopHostProvider).supported) ...[
              ValueListenableBuilder<bool>(
                valueListenable:
                    ref.watch(floatingLyricsControllerProvider).enabled,
                builder: (context, on, _) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: context.tr('桌面歌词'),
                      icon:
                          Icon(on ? Icons.subtitles : Icons.subtitles_outlined),
                      onPressed: () => toggleFloatingLyrics(context, ref),
                    ),
                    // 开着的时候才有锁：锁上之后那个窗口点不到了，解锁只能
                    // 从这里（或设置页）来。
                    if (on)
                      ValueListenableBuilder<FloatingLyricsOptions>(
                        valueListenable: ref
                            .watch(floatingLyricsControllerProvider)
                            .optionsListenable,
                        builder: (context, options, _) => IconButton(
                          tooltip: options.locked
                              ? context.tr('解锁桌面歌词')
                              : context.tr('锁定桌面歌词'),
                          icon: Icon(
                              options.locked ? Icons.lock : Icons.lock_open),
                          onPressed: () =>
                              setFloatingLyricsLocked(ref, !options.locked),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
            ],
            PlayerRateButton(rate: service.rate),
            const SizedBox(width: 8),
            if (wide && customFrame) const WindowButtons(),
          ]))
        ],
      ),
      // Esc（§7.5 关弹层）：整页也是一层「弹层」，Esc 等价返回键。
      // 面里要有个 autofocus 的焦点节点——刚 push 完时焦点在路由自己的
      // FocusScope 上（在 body 之上），没有这个节点的话 Esc 事件从 scope
      // 往上冒，永远到不了 body 里的 CallbackShortcuts（和壳层「包整个
      // Scaffold」那条同病：事件只从焦点节点向上走）。
      body: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.maybeOf(context)?.pop(),
        },
        child: Focus(
          autofocus: true,
          child: SafeArea(child: body),
        ),
      ),
    );
  }

  Widget _trackDetails(
      BuildContext context, PlayerService service, Track? track) {
    final theme = Theme.of(context);
    final subtitle = [
      if (track?.displayArtist case final name? when name.isNotEmpty) name,
      if (track?.album case final album? when album.isNotEmpty) album,
    ].join(' · ');
    return Column(
      children: [
        Text(
          track?.title ?? service.currentId ?? context.tr('没有在播的曲目'),
          style: theme.textTheme.headlineSmall,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (subtitle.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(subtitle,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: YxColors.of(context).textSecondary)),
        ],
      ],
    );
  }

  /// 进度条和控制行。宽屏固定在底部，窄屏放在唱盘或歌词下方。
  List<Widget> _controls(
    BuildContext context,
    PlayerService service,
    Track? track, {
    required bool lyricsToggle,
  }) {
    final theme = Theme.of(context);
    final duration = service.durationMs > 0 ? service.durationMs : 1;
    final position = service.positionMs.clamp(0, duration).toDouble();
    return [
      Row(
        children: [
          Text(_mmss(service.positionMs), style: theme.textTheme.bodySmall),
          const Expanded(child: SizedBox()),
          Text(_mmss(service.durationMs), style: theme.textTheme.bodySmall),
        ],
      ),
      // IsolatedSemantics：见它的文件头（滑块不能和别的滑块落进同一个语义
      // 节点；窄屏时这一页底下还压着播放栏的滑块）。
      IsolatedSemantics(
        child: Slider(
          value: position,
          max: duration.toDouble(),
          // duration 未知（loading / 流不稳定）时不给拖，和播放栏一致。
          // 拖动中只跳不落盘，松手再落（player_bar 同款）。
          onChanged: service.durationMs > 0
              ? (v) => service.seek(v.round(), persist: false)
              : null,
          onChangeEnd:
              service.durationMs > 0 ? (v) => service.seek(v.round()) : null,
        ),
      ),
      const SizedBox(height: 8),
      // 窄屏可以整组换行，喜欢、下载和播放队列仍在一起。
      Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 4,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              PlayerModeButton(mode: service.mode),
              IconButton(
                tooltip: context.tr('上一首'),
                iconSize: 36,
                icon: const Icon(Icons.skip_previous),
                onPressed: service.currentId == null ? null : service.previous,
              ),
              IconButton.filled(
                tooltip: service.status == PlayerStatus.playing
                    ? context.tr('暂停')
                    : context.tr('播放'),
                iconSize: 36,
                icon: Icon(service.status == PlayerStatus.playing
                    ? Icons.pause
                    : Icons.play_arrow),
                onPressed: service.currentId == null ? null : service.toggle,
              ),
              IconButton(
                tooltip: context.tr('下一首'),
                iconSize: 36,
                icon: const Icon(Icons.skip_next),
                onPressed: service.currentId == null ? null : service.next,
              ),
            ],
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (track != null) ...[
                FavoriteButton(trackId: track.id, size: 22),
                PlayerDownloadButton(track: track),
              ],
              IconButton(
                tooltip: context.tr('播放队列'),
                icon: const Icon(Icons.queue_music),
                onPressed: service.queueIds.isEmpty
                    ? null
                    : () => showPlayerQueue(context, ref),
              ),
              if (lyricsToggle)
                IconButton(
                  tooltip:
                      _showLyrics ? context.tr('显示封面') : context.tr('显示歌词'),
                  icon: Icon(_showLyrics ? Icons.album : Icons.lyrics),
                  onPressed: () => setState(() => _showLyrics = !_showLyrics),
                ),
            ],
          ),
        ],
      ),
    ];
  }
}

/// 320 档封面可沿用核心的同专辑回退；无图时显示音符。
class _DiscLabel extends ConsumerWidget {
  const _DiscLabel({required this.trackId});

  final String? trackId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final path = trackId == null
        ? null
        : ref.watch(_playerCoverPathProvider(trackId!)).valueOrNull;
    final colors = YxColors.of(context);
    final fallback = ColoredBox(
      color:
          Color.alphaBlend(colors.primary.withValues(alpha: .2), colors.card),
      child: Center(
          child: Icon(Icons.music_note, size: 38, color: colors.textSecondary)),
    );
    return path == null
        ? fallback
        : coverImage(path, errorBuilder: (_, __, ___) => fallback);
  }
}

/// 和播放栏同款的 mm:ss（补零），保持两处屏显一致。
String _mmss(int ms) {
  final s = (ms / 1000).floor();
  return '${(s ~/ 60).toString().padLeft(2, '0')}:'
      '${(s % 60).toString().padLeft(2, '0')}';
}
