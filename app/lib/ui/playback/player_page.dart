// design.md §7.1：从播放栏展开的唱盘和歌词页。宽屏并排并保留底部控制；
// 窄屏采用网易云音乐风格的沉浸式黑胶全屏布局（氛围渐变底、居中唱盘与顶部唱臂、
// 5 键对称控制栏与底排工具），点唱片或歌词按钮丝滑切换。
// 控制行上的下载按钮只有原生上有，经开关文件 player_download_button.dart 拿
// （网页上不下载，design.md §23.4）。
import 'dart:math' as math;

import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, LogicalKeyboardKey, SystemUiOverlayStyle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/track.dart';
import '../../features/library/providers.dart';
import '../../platform/desktop_host.dart'
    show FloatingLyricsOptions, desktopHostProvider;
import '../../playback/floating_lyrics.dart'
    show floatingLyricsControllerProvider, setFloatingLyricsLocked;
import '../../features/downloads/aggregator_models.dart';
import '../../features/library/data/library_repository.dart' show TrackFilter;
import '../../features/library/providers.dart' show libraryRepositoryProvider;
import '../../features/playlist/online_favorites.dart';
import '../../features/playlist/providers.dart'
    show
        favoriteIdsProvider,
        favoriteTracksProvider,
        playlistRepositoryProvider;
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart';
import '../../playback/smart_playback_router.dart'
    show activePlaybackSourceProvider;
import '../common/cover_image.dart';
import '../common/track_cells.dart' show FavoriteButton;
import '../shell/window_frame.dart';
import '../theme/theme.dart';
import 'floating_lyrics_actions.dart';
import 'lyrics_native.dart' show lyricsEditorSupported, showLyricsEditor;
import 'lyrics_view.dart';
import 'player_bar.dart';
import 'player_download_button.dart';
import 'progress_slider.dart';
import 'sleep_timer_sheet.dart';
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

  /// 切歌时 `nowPlayingProvider` 查库需要 1–2 帧；在此期间保留上一首曲目信息，
  /// 避免界面短暂闪现原始曲目 UUID 或按钮跳动。
  Track? _lastTrack;

  /// 拖动进度条时的实时预览毫秒数，用于与滑块同步刷新左侧时间。
  int? _scrubMs;
  String? _lastCurrentId;

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(playerServiceProvider);
    if (service.currentId != _lastCurrentId) {
      _lastCurrentId = service.currentId;
      _scrubMs = null;
    }
    final nowPlaying = ref.watch(nowPlayingProvider);
    final loaded = nowPlaying.valueOrNull;
    final Track? track;
    if (service.currentId == null) {
      _lastTrack = null;
      track = null;
    } else if (loaded != null && loaded.id == service.currentId) {
      _lastTrack = loaded;
      track = loaded;
    } else if (nowPlaying.isLoading && _lastTrack != null) {
      track = _lastTrack;
    } else {
      track = null;
    }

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

    final hasActive = track != null || service.streamMeta != null;
    // 不按 track.id 重建整个 VinylDeck：切歌时唱臂不抽搐，封面在 _DiscLabel 内淡入淡出。
    Widget deck() => VinylDeck(
          playing: hasActive && playing,
          label: _DiscLabel(
            trackId: track?.id,
            coverUrl: track == null ? service.streamMeta?.coverUrl : null,
          ),
        );

    LyricsView buildLyrics({VoidCallback? onTapToClose}) => LyricsView(
          trackId: service.currentId,
          streamMeta: track == null ? service.streamMeta : null,
          positionMs: service.positionMs,
          onSeek: (ms) => service.seek(ms),
          onTapToClose: onTapToClose,
          // 试听不走队列，currentId 是 null 但播放器并不闲着。
          isPreview:
              service.currentId == null && service.status != PlayerStatus.idle,
          // 逐字高亮在两次进度更新之间按墙钟往前推，要知道在不在播、多快。
          playing: playing,
          rate: service.rate,
        );

    if (!wide) {
      final mobileLyrics = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => setState(() => _showLyrics = false),
        child: buildLyrics(
          onTapToClose: () => setState(() => _showLyrics = false),
        ),
      );
      return _buildMobileImmersive(
        context,
        service: service,
        track: track,
        loadingTrack: nowPlaying.isLoading,
        deck: deck,
        lyrics: mobileLyrics,
        controlsInCaption: controlsInCaption,
      );
    }

    final darkTheme = buildYxDarkTheme();
    final qualityBadge = _qualityBadge(track);
    final body = DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: [0.0, 0.54, 1.0],
          colors: [
            YxPlayerAtmosphere.bgTop,
            YxPlayerAtmosphere.bgMid,
            YxPlayerAtmosphere.bgBottom,
          ],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 左侧唱盘后方的柔和氛围光晕，让黑胶盘面与背景自然拉开层次。
          const IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: Alignment(-0.42, -0.14),
                  radius: 0.72,
                  colors: [
                    YxPlayerAtmosphere.radialGlow,
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1280),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(48, 8, 48, 12),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // 左侧开放式黑胶舞台（去掉硬边框卡片，融入整窗氛围）。
                            Expanded(
                              flex: 5,
                              child: LayoutBuilder(builder: (context, bounds) {
                                final room = math.min(
                                  bounds.maxWidth - 24,
                                  bounds.maxHeight - 132,
                                );
                                final dimension = room.clamp(160.0, 396.0);
                                return Center(
                                  child: SingleChildScrollView(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 8,
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        SizedBox(
                                          width: dimension,
                                          child: deck(),
                                        ),
                                        const SizedBox(height: 18),
                                        _trackDetails(
                                          context,
                                          service,
                                          track,
                                          loadingTrack: nowPlaying.isLoading,
                                          qualityBadge: qualityBadge,
                                          immersive: true,
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              }),
                            ),
                            const SizedBox(width: 48),
                            // 右侧沉浸歌词舞台：上下边缘柔化渐隐，无生硬分割线。
                            Expanded(
                              flex: 6,
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 560),
                                  child: ShaderMask(
                                    blendMode: BlendMode.dstIn,
                                    shaderCallback: (rect) =>
                                        const LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      stops: [0.0, 0.10, 0.88, 1.0],
                                      colors: [
                                        Colors.transparent,
                                        Colors.white,
                                        Colors.white,
                                        Colors.transparent,
                                      ],
                                    ).createShader(rect),
                                    child: Theme(
                                      data: buildPlayerLyricsTheme(darkTheme),
                                      child: buildLyrics(),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                // 底部无边框渐隐控制栏，直接融入氛围底色。
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0.0, 0.35, 1.0],
                      colors: [
                        Colors.transparent,
                        YxPlayerAtmosphere.bgBottom.withValues(alpha: 0.72),
                        YxPlayerAtmosphere.bgBottom,
                      ],
                    ),
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 880),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(32, 12, 32, 18),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: _wideControls(context, service, track),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    return Theme(
      data: darkTheme,
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: YxPlayerAtmosphere.bgBottom,
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            surfaceTintColor: Colors.transparent,
            toolbarHeight: YxShell.topBarHeight,
            foregroundColor: YxPlayerAtmosphere.textPrimary,
            title: Text(
              context.tr('正在播放'),
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: YxPlayerAtmosphere.textSecondary,
                letterSpacing: 0.4,
              ),
            ),
            leading: Navigator.canPop(context)
                ? controlsInCaption(
                    IconButton(
                      tooltip: context.tr('收起播放页'),
                      color: YxPlayerAtmosphere.textPrimary,
                      icon: const Icon(Icons.keyboard_arrow_down_rounded,
                          size: 26),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  )
                : null,
            actions: [
              controlsInCaption(Row(mainAxisSize: MainAxisSize.min, children: [
                if (track case final t? when lyricsEditorSupported)
                  IconButton(
                    tooltip: context.tr('编辑歌词'),
                    color: YxPlayerAtmosphere.textSecondary,
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    onPressed: () => showLyricsEditor(context, ref, t.id),
                  ),
                if (ref.watch(desktopHostProvider).supported) ...[
                  _desktopFloatingLyricsActions(ref),
                  const SizedBox(width: 4),
                ],
                PlayerRateButton(rate: service.rate),
                const SizedBox(width: 8),
                if (customFrame) const WindowButtons(),
              ]))
            ],
          ),
          body: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () =>
                  Navigator.maybeOf(context)?.pop(),
            },
            child: Focus(
              autofocus: true,
              child: body,
            ),
          ),
        ),
      ),
    );
  }

  /// 手机窄屏沉浸式黑胶播放页（参照网易云移动端布局）：
  /// 深色酒红氛围渐变背景 + 居中黑胶唱盘与顶部唱臂 + 左对齐曲名与红心 +
  /// 纤细进度条与音质徽章 + 5 键绝对居中对称主控栏 + 底排轻量化工具栏。
  Widget _buildMobileImmersive(
    BuildContext context, {
    required PlayerService service,
    required Track? track,
    required bool loadingTrack,
    required Widget Function() deck,
    required Widget lyrics,
    required Widget Function(Widget child) controlsInCaption,
  }) {
    final darkTheme = buildYxDarkTheme();
    final titleText = _displayTitle(context, service, track, loadingTrack);
    final subtitle = _displaySubtitle(service, track);
    final qualityBadge = _qualityBadge(track);
    final streamItem = (track == null &&
            service.hasStreamQueue &&
            service.streamIndex >= 0 &&
            service.streamIndex < service.streamQueue.length)
        ? service.streamQueue[service.streamIndex]
        : null;
    final activeSrc = ref.watch(activePlaybackSourceProvider);
    final sourceLabel =
        (track != null && activeSrc != null && activeSrc.trackId == track.id)
            ? activeSrc.label
            : _streamSourceLabel(context, streamItem);
    final metaCenter = [
      if (qualityBadge != null) qualityBadge,
      if (sourceLabel != null) sourceLabel,
    ].join(' · ');
    final playing = service.status == PlayerStatus.playing;
    final shownPositionMs = _scrubMs ?? service.positionMs;

    return Theme(
      data: darkTheme,
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: YxPlayerAtmosphere.bgBottom,
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            centerTitle: true,
            toolbarHeight: YxShell.topBarHeight,
            foregroundColor: YxPlayerAtmosphere.textPrimary,
            title: Text(
              context.tr('正在播放'),
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w500,
                color: YxPlayerAtmosphere.textSecondary,
              ),
            ),
            leading: Navigator.canPop(context)
                ? controlsInCaption(
                    IconButton(
                      tooltip: context.tr('收起播放页'),
                      color: YxPlayerAtmosphere.textPrimary,
                      icon: const Icon(Icons.keyboard_arrow_down, size: 28),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  )
                : null,
            actions: [
              controlsInCaption(Row(mainAxisSize: MainAxisSize.min, children: [
                if (ref.watch(desktopHostProvider).supported)
                  _desktopFloatingLyricsActions(ref),
                PlayerRateButton(rate: service.rate),
                const SizedBox(width: 6),
              ])),
            ],
          ),
          body: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: [0.0, 0.52, 1.0],
                colors: [
                  YxPlayerAtmosphere.bgTop,
                  YxPlayerAtmosphere.bgMid,
                  YxPlayerAtmosphere.bgBottom,
                ],
              ),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // 顶部柔和光晕，衬托黑胶唱盘的立体层次。
                const IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: RadialGradient(
                        center: Alignment(0, -0.25),
                        radius: 0.78,
                        colors: [
                          YxPlayerAtmosphere.radialGlow,
                          Colors.transparent,
                        ],
                      ),
                    ),
                  ),
                ),
                CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.escape): () =>
                        Navigator.maybeOf(context)?.pop(),
                  },
                  child: Focus(
                    autofocus: true,
                    child: SafeArea(
                      child: Column(
                        children: [
                          // 1. 中央视觉区：居中黑胶唱盘 / 全屏歌词（轻点切换）。
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 240),
                                child: _showLyrics
                                    ? KeyedSubtree(
                                        key: const ValueKey('lyrics'),
                                        child: Theme(
                                          data:
                                              buildPlayerLyricsTheme(darkTheme),
                                          child: lyrics,
                                        ),
                                      )
                                    : KeyedSubtree(
                                        key: const ValueKey('disc'),
                                        child: LayoutBuilder(
                                          builder: (context, bounds) {
                                            final dim = math
                                                .min(bounds.maxWidth,
                                                    bounds.maxHeight)
                                                .clamp(160.0, 340.0);
                                            return Center(
                                              child: Semantics(
                                                button: true,
                                                label: context.tr('点按唱片显示歌词'),
                                                child: GestureDetector(
                                                  behavior:
                                                      HitTestBehavior.opaque,
                                                  onTap: () => setState(
                                                      () => _showLyrics = true),
                                                  child: SizedBox.square(
                                                    dimension: dim,
                                                    child: deck(),
                                                  ),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                              ),
                            ),
                          ),
                          // 2. 曲目信息行（左对齐曲名与副标题，右侧红心收藏）。
                          Padding(
                            padding: const EdgeInsets.fromLTRB(26, 4, 18, 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      _copyableTitle(
                                        context,
                                        titleText,
                                        enabled: service.currentId != null ||
                                            streamItem != null,
                                        style: const TextStyle(
                                          fontSize: 21,
                                          fontWeight: FontWeight.w600,
                                          color: YxPlayerAtmosphere.textPrimary,
                                          height: 1.25,
                                        ),
                                        maxLines: 1,
                                        textAlign: TextAlign.start,
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        subtitle.isNotEmpty ? subtitle : ' ',
                                        style: const TextStyle(
                                          fontSize: 13,
                                          color:
                                              YxPlayerAtmosphere.textSecondary,
                                          height: 1.25,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (track != null ||
                                    _streamAsAggregator(streamItem) != null)
                                  _favoriteAction(
                                    context,
                                    track,
                                    streamItem,
                                    size: 26,
                                  ),
                              ],
                            ),
                          ),
                          // 3. 纤细胶囊进度条（与下方时间严格左右齐平）+ 时间与音质标签。
                          Padding(
                            padding: const EdgeInsets.fromLTRB(26, 2, 26, 2),
                            child: YxProgressSlider(
                              positionMs: service.positionMs,
                              durationMs: service.durationMs,
                              style: YxProgressStyle.atmosphere,
                              showThumbAtRest: true,
                              showDragTooltip: true,
                              height: 28,
                              restingTrackHeight: 2.5,
                              activeTrackHeight: 4.5,
                              restingThumbRadius: 4.5,
                              activeThumbRadius: 7.5,
                              onScrubbingChanged: (ms) =>
                                  setState(() => _scrubMs = ms),
                              onSeek: (ms) => service.seek(ms),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(26, 0, 26, 12),
                            child: Row(
                              children: [
                                Text(
                                  formatTrackTime(shownPositionMs),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: _scrubMs != null
                                        ? YxPlayerAtmosphere.textPrimary
                                        : YxPlayerAtmosphere.textTertiary,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ],
                                  ),
                                ),
                                Expanded(
                                  child: metaCenter.isEmpty
                                      ? const SizedBox.shrink()
                                      : Center(
                                          child: Text(
                                            metaCenter,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 11,
                                              letterSpacing: 0.4,
                                              color: YxPlayerAtmosphere
                                                  .textSecondary,
                                            ),
                                          ),
                                        ),
                                ),
                                Text(
                                  formatTrackTime(service.durationMs),
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: YxPlayerAtmosphere.textTertiary,
                                    fontFeatures: [
                                      FontFeature.tabularFigures()
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          // 4. 5 键严格水平居中对称的主播控栏：模式 · 上一首 · 播放/暂停 · 下一首 · 队列。
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 18),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                PlayerModeButton(
                                  mode: service.mode,
                                  iconSize: 22,
                                  color: YxPlayerAtmosphere.textSecondary,
                                ),
                                IconButton(
                                  tooltip: context.tr('上一首'),
                                  iconSize: 34,
                                  color: YxPlayerAtmosphere.textPrimary,
                                  icon: const Icon(Icons.skip_previous_rounded),
                                  onPressed: (service.currentId == null &&
                                          !service.hasStreamQueue)
                                      ? null
                                      : service.previous,
                                ),
                                SizedBox(
                                  width: 64,
                                  height: 64,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: YxPlayerAtmosphere.playRingFill,
                                      border: Border.all(
                                        color:
                                            YxPlayerAtmosphere.playRingBorder,
                                        width: 1.5,
                                      ),
                                    ),
                                    child: IconButton(
                                      tooltip: playing
                                          ? context.tr('暂停')
                                          : context.tr('播放'),
                                      iconSize: 36,
                                      color: YxPlayerAtmosphere.textPrimary,
                                      icon: Icon(playing
                                          ? Icons.pause_rounded
                                          : Icons.play_arrow_rounded),
                                      onPressed: (service.currentId == null &&
                                              service.streamMeta == null)
                                          ? null
                                          : service.toggle,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: context.tr('下一首'),
                                  iconSize: 34,
                                  color: YxPlayerAtmosphere.textPrimary,
                                  icon: const Icon(Icons.skip_next_rounded),
                                  onPressed: (service.currentId == null &&
                                          !service.hasStreamQueue)
                                      ? null
                                      : service.next,
                                ),
                                IconButton(
                                  tooltip: context.tr('播放队列'),
                                  iconSize: 24,
                                  color: YxPlayerAtmosphere.textSecondary,
                                  icon: const Icon(Icons.queue_music_rounded),
                                  onPressed: (service.queueIds.isEmpty &&
                                          !service.hasStreamQueue)
                                      ? null
                                      : () => showPlayerQueue(context, ref),
                                ),
                              ],
                            ),
                          ),
                          // 5. 底部轻量化辅助工具栏（歌词切换 · 下载 · 编辑歌词）。
                          Padding(
                            padding: const EdgeInsets.fromLTRB(28, 8, 28, 12),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                              children: [
                                IconButton(
                                  tooltip: _showLyrics
                                      ? context.tr('显示封面')
                                      : context.tr('显示歌词'),
                                  color: _showLyrics
                                      ? darkTheme.colorScheme.primary
                                      : YxPlayerAtmosphere.textSecondary,
                                  icon: Icon(
                                    _showLyrics
                                        ? Icons.album_outlined
                                        : Icons.lyrics_outlined,
                                    size: 22,
                                  ),
                                  onPressed: () => setState(
                                      () => _showLyrics = !_showLyrics),
                                ),
                                SleepTimerButton(
                                  iconColor: YxPlayerAtmosphere.textSecondary,
                                  activeColor: darkTheme.colorScheme.primary,
                                  iconSize: 21,
                                ),
                                if (track != null)
                                  PlayerDownloadButton(track: track),
                                if (track != null && lyricsEditorSupported)
                                  IconButton(
                                    tooltip: context.tr('编辑歌词'),
                                    color: YxPlayerAtmosphere.textSecondary,
                                    icon: const Icon(Icons.edit_outlined,
                                        size: 21),
                                    onPressed: () => showLyricsEditor(
                                        context, ref, track.id),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _desktopFloatingLyricsActions(WidgetRef ref) =>
      ValueListenableBuilder<bool>(
        valueListenable: ref.watch(floatingLyricsControllerProvider).enabled,
        builder: (context, on, _) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: context.tr('桌面歌词'),
              icon: Icon(on ? Icons.subtitles : Icons.subtitles_outlined),
              onPressed: () => toggleFloatingLyrics(context, ref),
            ),
            if (on)
              ValueListenableBuilder<FloatingLyricsOptions>(
                valueListenable: ref
                    .watch(floatingLyricsControllerProvider)
                    .optionsListenable,
                builder: (context, options, _) => IconButton(
                  tooltip: options.locked
                      ? context.tr('解锁桌面歌词')
                      : context.tr('锁定桌面歌词'),
                  icon: Icon(options.locked ? Icons.lock : Icons.lock_open),
                  onPressed: () =>
                      setFloatingLyricsLocked(ref, !options.locked),
                ),
              ),
          ],
        ),
      );

  Widget _copyableTitle(
    BuildContext context,
    String title, {
    required bool enabled,
    required TextStyle? style,
    required int maxLines,
    required TextAlign textAlign,
  }) {
    final text = Text(
      title,
      style: style,
      textAlign: textAlign,
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
    );
    if (!enabled || title.isEmpty) return text;
    return Tooltip(
      message: context.tr('点击复制歌名'),
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () async {
            await Clipboard.setData(ClipboardData(text: title));
            if (!context.mounted) return;
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(SnackBar(
                content: Text(context.tr('已复制「{title}」', {'title': title})),
                duration: const Duration(milliseconds: 1400),
              ));
          },
          child: text,
        ),
      ),
    );
  }

  String _displayTitle(
    BuildContext context,
    PlayerService service,
    Track? track,
    bool loadingTrack,
  ) {
    if (track != null && track.title.isNotEmpty) return track.title;
    if (service.streamMeta case final meta? when meta.title.isNotEmpty) {
      return meta.title;
    }
    if (service.currentId == null) return context.tr('没有在播的曲目');
    // 加载中不裸露原始 UUID；仅当真正查不到元数据时回退到 id。
    return loadingTrack ? '' : service.currentId!;
  }

  String _displaySubtitle(PlayerService service, Track? track) {
    final stream = track == null ? service.streamMeta : null;
    return [
      if (track?.displayArtist case final name? when name.isNotEmpty) name,
      if (track?.album case final album? when album.isNotEmpty) album,
      if (stream != null && stream.artist.isNotEmpty) stream.artist,
      if (stream != null && stream.album.isNotEmpty) stream.album,
    ].join(' · ');
  }

  String? _qualityBadge(Track? track) {
    final fmt = track?.format?.trim().toUpperCase();
    if (fmt == null || fmt.isEmpty) return null;
    if (fmt == 'FLAC' || fmt == 'WAV' || fmt == 'ALAC' || fmt == 'APE') {
      return '$fmt · SQ';
    }
    final kbps = track?.bitrate;
    if (kbps != null && kbps > 0) return '$fmt · ${kbps}k';
    return fmt;
  }

  String? _streamSourceLabel(BuildContext context, StreamQueueItem? item) {
    if (item == null) return null;
    final colon = item.id.indexOf(':');
    if (colon <= 0) return null;
    final code = item.id.substring(0, colon);
    return switch (code) {
      'qq' => 'QQ',
      'netease' => context.tr('网易云'),
      'kugou' => context.tr('酷狗'),
      'kuwo' => context.tr('酷我'),
      'bilibili' => context.tr('B站'),
      'youtube' => 'YouTube',
      'yinyueku' => context.tr('音乐库'),
      _ => null,
    };
  }

  AggregatorTrack? _streamAsAggregator(StreamQueueItem? item) {
    if (item == null) return null;
    final colon = item.id.indexOf(':');
    if (colon <= 0 || colon + 1 >= item.id.length) return null;
    final code = item.id.substring(0, colon);
    final rawId = item.id.substring(colon + 1);
    final source = switch (code) {
      'qq' => AggregatorSource.qq,
      'netease' => AggregatorSource.netease,
      'kugou' => AggregatorSource.kugou,
      'kuwo' => AggregatorSource.kuwo,
      'bilibili' => AggregatorSource.bilibili,
      'youtube' => AggregatorSource.youtube,
      'yinyueku' => AggregatorSource.yinyueku,
      _ => null,
    };
    if (source == null) return null;
    return AggregatorTrack(
      source: source,
      id: rawId,
      title: item.meta.title,
      artist: item.meta.artist,
      album: item.meta.album,
      coverUrl: item.meta.coverUrl,
      durationSec: item.meta.durationMs > 0 ? item.meta.durationMs ~/ 1000 : 0,
    );
  }

  Widget _favoriteAction(
    BuildContext context,
    Track? track,
    StreamQueueItem? streamItem, {
    double size = 20,
  }) {
    if (track != null) {
      final favIds = ref.watch(favoriteIdsProvider).valueOrNull;
      final isFav = favIds?.contains(track.id) ?? false;
      return IconButton(
        tooltip: isFav ? context.tr('取消收藏') : context.tr('收藏'),
        visualDensity: VisualDensity.compact,
        icon: Icon(
          isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
          size: size,
          color: isFav
              ? YxColors.of(context).primary
              : YxPlayerAtmosphere.textSecondary,
        ),
        onPressed: () async {
          await ref
              .read(playlistRepositoryProvider)
              .setFavorite(track.id, !isFav);
          ref.invalidate(favoriteIdsProvider);
          ref.invalidate(favoriteTracksProvider);
        },
      );
    }
    final agg = _streamAsAggregator(streamItem);
    if (agg == null) return const SizedBox.shrink();
    final onlineFavs = ref.watch(onlineFavoritesProvider);
    final isFav = onlineFavs.any((f) => f.uniqueKey == agg.uniqueKey);
    return IconButton(
      tooltip: isFav ? context.tr('取消收藏') : context.tr('收藏'),
      visualDensity: VisualDensity.compact,
      icon: Icon(
        isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        size: size,
        color: isFav
            ? YxColors.of(context).primary
            : YxPlayerAtmosphere.textSecondary,
      ),
      onPressed: () async {
        final notifier = ref.read(onlineFavoritesProvider.notifier);
        if (notifier.containsTrack(agg)) {
          await notifier.toggle(agg);
          return;
        }
        try {
          final res = await ref
              .read(libraryRepositoryProvider)
              .queryTracks(filter: TrackFilter(search: agg.title), limit: 30);
          final match = findMatchingLibraryTrack(agg, res.items);
          if (match != null) {
            await ref
                .read(playlistRepositoryProvider)
                .setFavorite(match.id, true);
            ref.invalidate(favoriteIdsProvider);
            ref.invalidate(favoriteTracksProvider);
            if (context.mounted) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(
                  content: Text(context.tr('已在音乐库中，已为你收藏')),
                  duration: const Duration(milliseconds: 1800),
                ));
            }
            return;
          }
        } on Object {
          // 查库失败退回写入在线收藏。
        }
        final added = await notifier.toggle(agg);
        if (context.mounted) {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(
              content:
                  Text(added ? context.tr('已加入我喜欢的') : context.tr('已取消收藏')),
              duration: const Duration(milliseconds: 1400),
            ));
        }
      },
    );
  }

  Widget _trackDetails(
    BuildContext context,
    PlayerService service,
    Track? track, {
    required bool loadingTrack,
    String? qualityBadge,
    bool immersive = false,
  }) {
    final theme = Theme.of(context);
    final subtitle = _displaySubtitle(service, track);
    final titleColor = immersive ? YxPlayerAtmosphere.textPrimary : null;
    final subColor = immersive
        ? YxPlayerAtmosphere.textSecondary
        : YxColors.of(context).textSecondary;
    final streamItem = (track == null &&
            service.hasStreamQueue &&
            service.streamIndex >= 0 &&
            service.streamIndex < service.streamQueue.length)
        ? service.streamQueue[service.streamIndex]
        : null;
    final activeSrc = ref.watch(activePlaybackSourceProvider);
    final sourceLabel =
        (track != null && activeSrc != null && activeSrc.trackId == track.id)
            ? activeSrc.label
            : _streamSourceLabel(context, streamItem);
    final hasFav = track != null || _streamAsAggregator(streamItem) != null;
    return Column(
      children: [
        _copyableTitle(
          context,
          _displayTitle(context, service, track, loadingTrack),
          enabled: service.currentId != null || streamItem != null,
          style: theme.textTheme.headlineSmall?.copyWith(
            fontSize: immersive ? 24 : null,
            fontWeight: immersive ? FontWeight.w600 : null,
            letterSpacing: immersive ? -0.3 : null,
            color: titleColor,
          ),
          textAlign: TextAlign.center,
          maxLines: 2,
        ),
        if (subtitle.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(color: subColor),
          ),
        ],
        if (qualityBadge != null || sourceLabel != null || hasFav) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (qualityBadge != null)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    color: YxPlayerAtmosphere.playRingFill,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: YxPlayerAtmosphere.playRingBorder,
                      width: 0.8,
                    ),
                  ),
                  child: Text(
                    qualityBadge,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      letterSpacing: 0.4,
                      color: YxPlayerAtmosphere.textSecondary,
                    ),
                  ),
                ),
              if (sourceLabel != null)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    color: YxPlayerAtmosphere.playRingFill,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: YxPlayerAtmosphere.playRingBorder,
                      width: 0.8,
                    ),
                  ),
                  child: Text(
                    sourceLabel,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: YxPlayerAtmosphere.textSecondary,
                    ),
                  ),
                ),
              if (hasFav) _favoriteAction(context, track, streamItem),
            ],
          ),
        ],
      ],
    );
  }

  /// 宽屏底部进度条与控制栏。
  List<Widget> _wideControls(
    BuildContext context,
    PlayerService service,
    Track? track,
  ) {
    final playing = service.status == PlayerStatus.playing;
    final shownPositionMs = _scrubMs ?? service.positionMs;
    const timeStyle = TextStyle(
      fontSize: 12,
      color: YxPlayerAtmosphere.textTertiary,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    return [
      Row(
        children: [
          Text(
            formatTrackTime(shownPositionMs),
            style: _scrubMs != null
                ? timeStyle.copyWith(color: YxPlayerAtmosphere.textPrimary)
                : timeStyle,
          ),
          const Expanded(child: SizedBox()),
          Text(formatTrackTime(service.durationMs), style: timeStyle),
        ],
      ),
      const SizedBox(height: 2),
      YxProgressSlider(
        positionMs: service.positionMs,
        durationMs: service.durationMs,
        style: YxProgressStyle.atmosphere,
        showThumbAtRest: true,
        height: 24,
        restingTrackHeight: 2.8,
        activeTrackHeight: 4.5,
        restingThumbRadius: 4.5,
        activeThumbRadius: 6.5,
        onScrubbingChanged: (ms) => setState(() => _scrubMs = ms),
        onSeek: (ms) => service.seek(ms),
      ),
      const SizedBox(height: 10),
      Row(
        children: [
          // 左侧占位，与右侧工具对称，确保主控 5 键视觉绝对居中。
          Expanded(
            child: Row(
              children: [
                if (track != null) ...[
                  FavoriteButton(trackId: track.id, size: 22),
                  const SizedBox(width: 8),
                  PlayerDownloadButton(track: track),
                ],
              ],
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              PlayerModeButton(
                mode: service.mode,
              ),
              const SizedBox(width: 18),
              IconButton(
                tooltip: context.tr('上一首'),
                iconSize: 32,
                color: YxPlayerAtmosphere.textPrimary,
                icon: const Icon(Icons.skip_previous_rounded),
                onPressed:
                    (service.currentId == null && !service.hasStreamQueue)
                        ? null
                        : service.previous,
              ),
              const SizedBox(width: 18),
              SizedBox.square(
                dimension: 56,
                child: Material(
                  color: YxPlayerAtmosphere.playRingFill,
                  shape: const CircleBorder(
                    side: BorderSide(
                      color: YxPlayerAtmosphere.playRingBorder,
                      width: 1.2,
                    ),
                  ),
                  child: IconButton(
                    tooltip: playing ? context.tr('暂停') : context.tr('播放'),
                    iconSize: 34,
                    color: YxPlayerAtmosphere.textPrimary,
                    icon: Icon(playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded),
                    onPressed: (service.currentId == null &&
                            service.streamMeta == null)
                        ? null
                        : service.toggle,
                  ),
                ),
              ),
              const SizedBox(width: 18),
              IconButton(
                tooltip: context.tr('下一首'),
                iconSize: 32,
                color: YxPlayerAtmosphere.textPrimary,
                icon: const Icon(Icons.skip_next_rounded),
                onPressed:
                    (service.currentId == null && !service.hasStreamQueue)
                        ? null
                        : service.next,
              ),
              const SizedBox(width: 18),
              IconButton(
                tooltip: context.tr('播放队列'),
                iconSize: 22,
                color: YxPlayerAtmosphere.textSecondary,
                icon: const Icon(Icons.queue_music_rounded),
                onPressed: (service.queueIds.isEmpty && !service.hasStreamQueue)
                    ? null
                    : () => showPlayerQueue(context, ref),
              ),
            ],
          ),
          const Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: SleepTimerButton(iconSize: 21),
            ),
          ),
        ],
      ),
    ];
  }
}

/// 320 档封面可沿用核心的同专辑回退；无图时显示深色精致唱片中心标，切歌淡入淡出。
class _DiscLabel extends ConsumerWidget {
  const _DiscLabel({required this.trackId, this.coverUrl});

  final String? trackId;
  final String? coverUrl;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final path = trackId == null
        ? null
        : ref.watch(_playerCoverPathProvider(trackId!)).valueOrNull;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fallback = ColoredBox(
      color: dark
          ? YxVinyl.labelFallback
          : Color.alphaBlend(
              YxColors.of(context).primary.withValues(alpha: .12),
              YxColors.of(context).card,
            ),
      child: Center(
        child: Icon(
          Icons.music_note_rounded,
          size: 42,
          color: dark
              ? YxPlayerAtmosphere.textTertiary
              : YxColors.of(context).textSecondary,
        ),
      ),
    );
    final url = coverUrl;
    final child = path != null
        ? KeyedSubtree(
            key: ValueKey(path),
            child: coverImage(
              path,
              errorBuilder: (_, __, ___) => fallback,
            ),
          )
        : (url != null && url.isNotEmpty)
            ? KeyedSubtree(
                key: ValueKey(url),
                child: Image.network(
                  url,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => fallback,
                ),
              )
            : KeyedSubtree(key: const ValueKey('fallback'), child: fallback);
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      child: child,
    );
  }
}
