// §7.1 底部播放栏。三档（按窗口宽度分，见 [compactPlayerBarWidth] /
// [widePlayerBarWidth]）：
//   · 宽屏（≥1100，2026-12-02 按网易云的三段式重排，见 [_WidePlayerBar]）：
//     左「封面 + 歌名 / 歌手 + 红心」｜中「模式 ⏮ ▶ ⏭ 歌词」+ 进度｜右「倍速
//     音量 队列」，高 80；
//   · 中间档（600–1100）：一行式——封面 + 歌名 + 进度占满 + 控制 + 音量；
//   · 手机竖屏（<600）：[_CompactPlayerBar] 两行式，音量藏掉（系统音量键管用）。
//   三档都带「接力」按钮（[RelayButton]，design.md §21.4），有别的设备可以接力
//   时才出现。
// 点封面 / 标题进全屏播放页（player_page.dart，§7.1 播放页）。
//
// 进度条 100ms 一跳的 position tick 会带着整栏重绘——栏上就十几个 widget，
// 不值当再拆局部 select；真卡了再拆。
import 'dart:async';

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../core/models/track.dart';
import '../../platform/desktop_host.dart' show desktopHostProvider;
import '../../features/relay/relay_controller_provider.dart'
    show relayControllerProvider;
import '../../playback/floating_lyrics.dart'
    show floatingLyricsControllerProvider;
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart';
import '../../playback/playback_queue.dart';
import '../common/isolated_semantics.dart';
import '../common/track_cells.dart';
import '../common/track_cover.dart';
import '../shell/window_frame.dart' show playerCaptionRouteName;
import '../theme/theme.dart';
import 'floating_lyrics_actions.dart' show toggleFloatingLyrics;
import 'player_page.dart';
import 'progress_slider.dart';
import 'sleep_timer_sheet.dart';
import 'relay_button.dart';
import 'vinyl_deck.dart';

class PlayerBar extends ConsumerWidget {
  const PlayerBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(playerServiceProvider);
    final track = ref.watch(nowPlayingProvider).valueOrNull;
    final width = MediaQuery.of(context).size.width;
    if (width < compactPlayerBarWidth) {
      return _CompactPlayerBar(service: service, track: track);
    }
    if (width >= widePlayerBarWidth) {
      return _WidePlayerBar(service: service, track: track);
    }
    final theme = Theme.of(context);
    final colors = YxColors.of(context);

    final relayOffered =
        (ref.watch(relayControllerProvider)?.offers.isNotEmpty ?? false);

    return _BarSurface(
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 72,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const SizedBox(width: 8),
              // 封面：试听没有 Track（在线曲不进库），有 coverUrl 就画网络封面，否则给占位图标。
              // 点封面/标题进全屏播放页（§7.1 播放页，MiniPlayer 的展开）。
              _PlayerCoverButton(
                enabled:
                    service.currentId != null || service.streamMeta != null,
                trackId: track?.id,
                coverUrl: track == null ? service.streamMeta?.coverUrl : null,
                size: 48,
                radius: YxRadii.coverSmall,
              ),
              const SizedBox(width: 12),
              // 歌名/歌手 + 进度。进度占满剩余宽度（§7.1「──进度──」）。
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    InkWell(
                      onTap: (service.currentId == null &&
                              service.streamMeta == null)
                          ? null
                          : () => openPlayerPage(context),
                      child: Text(
                        track?.title ??
                            service.streamMeta?.title ??
                            (service.currentId == null
                                ? context.tr('没有在播的曲目')
                                : service.currentId!),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                            color: (service.currentId == null &&
                                    service.streamMeta == null)
                                ? colors.textSecondary
                                : colors.primary),
                      ),
                    ),
                    _PlaybackProgressRow(
                      service: service,
                      showThumbAtRest: false,
                    ),
                  ],
                ),
              ),
              // 这一档（600–1099 宽）单行排得紧：有接力按钮时收紧空隙并缩短音量轨，
              // 保证 900 宽下进度条不被挤到溢出。
              SizedBox(width: relayOffered ? 4 : 8),
              PlayerModeButton(mode: service.mode),
              SizedBox(width: relayOffered ? 0 : 4),
              IconButton(
                tooltip: context.tr('上一首'),
                icon: const Icon(Icons.skip_previous, size: 22),
                visualDensity: VisualDensity.compact,
                onPressed:
                    (service.currentId == null && !service.hasStreamQueue)
                        ? null
                        : service.previous,
              ),
              SizedBox(width: relayOffered ? 0 : 4),
              IconButton(
                tooltip: service.status == PlayerStatus.playing
                    ? context.tr('暂停')
                    : context.tr('播放'),
                iconSize: 32,
                icon: Icon(service.status == PlayerStatus.playing
                    ? Icons.pause
                    : Icons.play_arrow),
                onPressed:
                    (service.currentId == null && service.streamMeta == null)
                        ? null
                        : service.toggle,
              ),
              SizedBox(width: relayOffered ? 0 : 4),
              IconButton(
                tooltip: context.tr('下一首'),
                icon: const Icon(Icons.skip_next, size: 22),
                visualDensity: VisualDensity.compact,
                onPressed:
                    (service.currentId == null && !service.hasStreamQueue)
                        ? null
                        : service.next,
              ),
              SizedBox(width: relayOffered ? 0 : 8),
              _VolumeControl(
                volume: service.volume,
                sliderWidth: relayOffered ? 60 : 76,
              ),
              SizedBox(width: relayOffered ? 0 : 4),
              PlayerRateButton(rate: service.rate),
              const RelayButton(),
              SizedBox(width: relayOffered ? 0 : 4),
              IconButton(
                tooltip: context.tr('播放队列'),
                icon: const Icon(Icons.queue_music),
                visualDensity: VisualDensity.compact,
                onPressed: service.queueIds.isEmpty
                    ? null
                    : () => showPlayerQueue(context, ref),
              ),
              const SizedBox(width: 8),
            ],
          ),
        ),
      ),
    );
  }
}

/// 比这窄（手机竖屏）播放栏换成 [_CompactPlayerBar]。
const compactPlayerBarWidth = 600.0;

/// 窗口宽度到这个数才用三段式的 [_WidePlayerBar]，比这窄用一行式。
///
/// 分档看的是窗口宽度，而播放栏本身在桌面上比窗口窄 201（左侧导航 200 +
/// 分隔线 1）。三段式的中段固定 400、左右两段平分剩下的宽度，右段的
/// 倍速 / 音量 / 队列加起来约 250 宽：窗口 1100 时每段刚好有 250，再窄右段
/// 就会向右溢出（1000 宽时溢出几像素，900 宽时队列按钮被挤出边缘）。
const widePlayerBarWidth = 1100.0;

void openPlayerPage(BuildContext context) {
  final reduceMotion = MediaQuery.disableAnimationsOf(context);
  Navigator.of(context).push(PageRouteBuilder<void>(
    settings: const RouteSettings(name: playerCaptionRouteName),
    transitionDuration:
        reduceMotion ? Duration.zero : const Duration(milliseconds: 280),
    reverseTransitionDuration:
        reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
    pageBuilder: (_, __, ___) => const PlayerPage(),
    transitionsBuilder: (_, animation, __, child) => SlideTransition(
      position: animation.drive(Tween(
        begin: const Offset(0, 1),
        end: Offset.zero,
      ).chain(CurveTween(curve: Curves.easeOutCubic))),
      child: child,
    ),
  ));
}

class _PlayerCoverButton extends StatelessWidget {
  const _PlayerCoverButton({
    required this.enabled,
    required this.trackId,
    this.coverUrl,
    required this.size,
    required this.radius,
  });

  final bool enabled;
  final String? trackId;
  final String? coverUrl;
  final double size;
  final Radius radius;

  @override
  Widget build(BuildContext context) {
    final fallback = TrackCover(trackId: trackId, size: size, radius: radius);
    final url = coverUrl;
    final cover = (trackId == null && url != null && url.isNotEmpty)
        ? ClipRRect(
            borderRadius: BorderRadius.all(radius),
            child: Image.network(
              url,
              width: size,
              height: size,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => fallback,
            ),
          )
        : fallback;
    if (!enabled) return cover;
    return Tooltip(
      message: context.tr('展开播放页'),
      child: InkWell(
        borderRadius: BorderRadius.all(radius),
        onTap: () => openPlayerPage(context),
        child: cover,
      ),
    );
  }
}

/// 播放栏的底：卡片色 + 顶上一条分隔线。三档共用。
class _BarSurface extends StatelessWidget {
  const _BarSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Material(
      elevation: 0,
      color: colors.card,
      child: Container(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: colors.divider)),
        ),
        child: child,
      ),
    );
  }
}

/// 宽屏的三段式播放栏（网易云的路数，§7.1 落地注）。左段封面 80×80 贴着
/// 栏的左下角、和栏等高，右边歌名（主色）/ 歌手 + 红心；中段固定宽度居中：
/// 上面一行「模式 ⏮ ▶ ⏭ 歌词」（播放键是描边的圆圈），下面进度条 + 两侧
/// 时间；右段倍速 / 音量 / 队列靠右。左右两段等分剩余宽度，中段才真正居中。
class _WidePlayerBar extends ConsumerWidget {
  const _WidePlayerBar({required this.service, required this.track});

  final PlayerService service;
  final Track? track;

  static const _middleWidth = 424.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final stream = service.streamMeta;
    final idle = service.currentId == null;
    final hasActive = !idle || stream != null;
    final playing = service.status == PlayerStatus.playing;

    final trackId = track?.id;
    final artist = track?.displayArtist ?? stream?.artist ?? '';
    final relayOffered =
        (ref.watch(relayControllerProvider)?.offers.isNotEmpty ?? false);

    return _BarSurface(
      child: SizedBox(
        height: YxShell.playerBarHeight,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Row(
                children: [
                  // 封面贴边、和栏等高：点它进全屏播放页。
                  _PlayerCoverButton(
                    enabled: hasActive,
                    trackId: trackId,
                    coverUrl: track == null ? stream?.coverUrl : null,
                    size: YxShell.playerBarHeight,
                    radius: Radius.zero,
                  ),
                  Expanded(
                    child: InkWell(
                      onTap: hasActive ? () => openPlayerPage(context) : null,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    track?.title ??
                                        stream?.title ??
                                        (idle
                                            ? context.tr('没有在播的曲目')
                                            : service.currentId!),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyLarge?.copyWith(
                                        color: hasActive
                                            ? colors.primary
                                            : colors.textSecondary,
                                        fontWeight: FontWeight.w500),
                                  ),
                                  if (artist.isNotEmpty)
                                    Text(
                                      artist,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                              color: colors.textSecondary),
                                    ),
                                ],
                              ),
                            ),
                            if (trackId != null) ...[
                              const SizedBox(width: 8),
                              FavoriteButton(trackId: trackId),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              width: _middleWidth,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 参照网易云桌面端：中段 5 键之间保留 16px 清晰间距，不粘连。
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // 接力按钮出现 / 消失时左边补一块同样宽的空白，播放键不被
                      // 挤得左右跳。
                      if (relayOffered) const SizedBox(width: 56),
                      PlayerModeButton(mode: service.mode),
                      const SizedBox(width: 16),
                      IconButton(
                        tooltip: context.tr('上一首'),
                        iconSize: 24,
                        icon: const Icon(Icons.skip_previous),
                        onPressed: (idle && !service.hasStreamQueue)
                            ? null
                            : service.previous,
                      ),
                      const SizedBox(width: 16),
                      _PlayButton(
                        playing: playing,
                        enabled: hasActive,
                        onPressed: service.toggle,
                      ),
                      const SizedBox(width: 16),
                      IconButton(
                        tooltip: context.tr('下一首'),
                        iconSize: 24,
                        icon: const Icon(Icons.skip_next),
                        onPressed: (idle && !service.hasStreamQueue)
                            ? null
                            : service.next,
                      ),
                      const SizedBox(width: 16),
                      // 「词」：和网易云一样，开关桌面悬浮歌词（design.md §7.8）。
                      // 没有原生端的平台（手机）退回原来的行为——进全屏播放页
                      // 看歌词。
                      if (ref.watch(desktopHostProvider).supported)
                        ValueListenableBuilder<bool>(
                          valueListenable: ref
                              .watch(floatingLyricsControllerProvider)
                              .enabled,
                          builder: (context, desktopLyrics, _) => IconButton(
                            tooltip: desktopLyrics
                                ? context.tr('关闭桌面歌词')
                                : context.tr('桌面歌词'),
                            onPressed: () => toggleFloatingLyrics(context, ref),
                            icon: _LyricsGlyph(active: desktopLyrics),
                          ),
                        )
                      else
                        IconButton(
                          tooltip: context.tr('歌词'),
                          onPressed:
                              idle ? null : () => openPlayerPage(context),
                          icon: const _LyricsGlyph(),
                        ),
                      // 跨设备播放接力（design.md §21.4）：有别的设备可以接力时才出现。
                      if (relayOffered) const SizedBox(width: 8),
                      const RelayButton(),
                    ],
                  ),
                  const SizedBox(height: 2),
                  // 进度这一行钉在 24 高：精致胶囊轨 + 悬停/拖动浮现手柄。
                  SizedBox(
                    height: 24,
                    child: _PlaybackProgressRow(
                      service: service,
                      showThumbAtRest: false,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                // 右段的倍速 / 音量 / 队列之间留出舒适间隔，且不挤到窗口边。
                padding: const EdgeInsets.only(right: 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    const SleepTimerButton(),
                    const SizedBox(width: 6),
                    PlayerRateButton(rate: service.rate),
                    const SizedBox(width: 8),
                    _VolumeControl(volume: service.volume),
                    const SizedBox(width: 10),
                    IconButton(
                      tooltip: context.tr('播放队列'),
                      icon: const Icon(Icons.queue_music),
                      onPressed:
                          (service.queueIds.isEmpty && !service.hasStreamQueue)
                              ? null
                              : () => showPlayerQueue(context, ref),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 播放 / 暂停：38px 的描边圆圈（网易云的样式），不填色。
class _PlayButton extends StatelessWidget {
  const _PlayButton({
    required this.playing,
    required this.enabled,
    required this.onPressed,
  });

  final bool playing;
  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return IconButton(
      tooltip: playing ? context.tr('暂停') : context.tr('播放'),
      iconSize: 22,
      style: ButtonStyle(
        foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.disabled)
                ? colors.textTertiary
                : s.contains(WidgetState.hovered)
                    ? colors.primary
                    : colors.textPrimary),
        side: WidgetStatePropertyAll(
            BorderSide(color: colors.textSecondary, width: 1.4)),
        shape: const WidgetStatePropertyAll(CircleBorder()),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        minimumSize: const WidgetStatePropertyAll(Size(38, 38)),
        fixedSize: const WidgetStatePropertyAll(Size(38, 38)),
      ),
      icon: Icon(playing ? Icons.pause : Icons.play_arrow),
      onPressed: enabled ? onPressed : null,
    );
  }
}

/// 手机竖屏的 MiniPlayer：顶边一条细进度 + 唱片 + 歌名/歌手 + ▶ ⏭ + 队列。
/// 左边是一张转着的唱片（网易云手机端的样子，design.md §7.1 落地注「手机端
/// 重排」）：封面嵌在唱片中间，播放时转、暂停停住，和播放页的唱盘同一个规矩
/// （试听没有曲目资料，中间是音符、不转）。
/// 一屏 ~400dp 塞不下桌面那排按钮和可拖的进度条——拖进度、切模式、上一首
/// 都在全屏播放页里（点栏任意空白处进去）。
class _CompactPlayerBar extends ConsumerWidget {
  const _CompactPlayerBar({required this.service, required this.track});

  final PlayerService service;
  final Track? track;

  /// 迷你播放栏那张唱片的直径。
  static const discSize = 48.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final stream = service.streamMeta;
    final idle = service.currentId == null;
    final hasActive = !idle || stream != null;
    final progress = service.durationMs > 0
        ? (service.positionMs / service.durationMs).clamp(0.0, 1.0)
        : 0.0;
    final title = track?.title ??
        stream?.title ??
        (idle ? context.tr('没有在播的曲目') : service.currentId!);
    final artist = track?.displayArtist ?? stream?.artist ?? '';
    final labelSize = VinylDisc.labelSizeOf(discSize);
    final fallbackLabel = TrackCover(
        trackId: track?.id,
        size: labelSize,
        radius: Radius.circular(labelSize / 2));
    final discLabel =
        (track == null && stream != null && stream.coverUrl.isNotEmpty)
            ? ClipOval(
                child: Image.network(
                  stream.coverUrl,
                  width: labelSize,
                  height: labelSize,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => fallbackLabel,
                ),
              )
            : fallbackLabel;
    return _BarSurface(
      child: InkWell(
        onTap: hasActive ? () => openPlayerPage(context) : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            LinearProgressIndicator(
              value: progress,
              minHeight: 2.5,
              borderRadius:
                  const BorderRadius.horizontal(right: Radius.circular(2)),
              backgroundColor: colors.divider.withValues(alpha: 0.45),
              valueColor: AlwaysStoppedAnimation<Color>(colors.primary),
            ),
            SizedBox(
              height: 62,
              child: Row(
                children: [
                  const SizedBox(width: 12),
                  SizedBox.square(
                    dimension: discSize,
                    child: VinylDisc(
                      playing:
                          hasActive && service.status == PlayerStatus.playing,
                      label: discLabel,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                                color: hasActive
                                    ? colors.primary
                                    : colors.textSecondary)),
                        if (artist.isNotEmpty)
                          Text(artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall
                                  ?.copyWith(color: colors.textSecondary)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: service.status == PlayerStatus.playing
                        ? context.tr('暂停')
                        : context.tr('播放'),
                    iconSize: 32,
                    icon: Icon(service.status == PlayerStatus.playing
                        ? Icons.pause
                        : Icons.play_arrow),
                    onPressed: hasActive ? service.toggle : null,
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: context.tr('下一首'),
                    iconSize: 24,
                    icon: const Icon(Icons.skip_next),
                    onPressed:
                        (idle && !service.hasStreamQueue) ? null : service.next,
                  ),
                  const RelayButton(),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: context.tr('播放队列'),
                    icon: const Icon(Icons.queue_music),
                    onPressed:
                        (service.queueIds.isEmpty && !service.hasStreamQueue)
                            ? null
                            : () => showPlayerQueue(context, ref),
                  ),
                  const SizedBox(width: 8),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 队列面板（§7.1 的「队列」按钮，播放栏/播放页共用）。点某行跳到那
/// 首：用同一份 ids 重新 playQueue——shuffle 下会以点的那首为首重洗
/// （切模式语义一致），顺序模式下就是原地跳转。
void showPlayerQueue(BuildContext context, WidgetRef ref) {
  final service = ref.read(playerServiceProvider);
  if (service.hasStreamQueue) {
    final items = service.streamQueue;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => ListView.builder(
        itemCount: items.length,
        itemBuilder: (_, i) {
          final item = items[i];
          final current = i == service.streamIndex;
          return ListTile(
            dense: true,
            leading: current
                ? Icon(Icons.volume_up,
                    size: 18, color: YxColors.of(sheetContext).primary)
                : Text('${i + 1}',
                    style: Theme.of(sheetContext).textTheme.bodySmall),
            title: Text(
              item.meta.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: current
                  ? TextStyle(
                      color: YxColors.of(sheetContext).primary,
                      fontWeight: FontWeight.w600,
                    )
                  : null,
            ),
            subtitle: item.meta.artist.isEmpty
                ? null
                : Text(
                    item.meta.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
            onTap: () {
              Navigator.of(sheetContext).pop();
              service.playStreamQueue(items, startIndex: i);
            },
          );
        },
      ),
    );
    return;
  }
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) => ListView.builder(
      itemCount: service.queueIds.length,
      itemBuilder: (_, i) {
        final id = service.queueIds[i];
        final current = id == service.currentId;
        return ListTile(
          dense: true,
          leading: current
              ? const PlayingBars(size: 14)
              : Icon(Icons.music_note,
                  color: YxColors.of(sheetContext).textTertiary, size: 18),
          title: _QueueTitle(id: id),
          onTap: () {
            Navigator.of(sheetContext).pop();
            service.playQueue(service.queueIds, startIndex: i);
          },
        );
      },
    ),
  );
}

/// 队列行的标题：「歌名 · 歌手」，还没查到 / 已移出库时退回 id。
class _QueueTitle extends ConsumerWidget {
  const _QueueTitle({required this.id});

  final String id;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final track = ref.watch(queueTrackProvider(id)).valueOrNull;
    final text = track == null
        ? id
        : (track.artist.isEmpty
            ? track.title
            : '${track.title} · ${track.artist}');
    return Text(text, maxLines: 1, overflow: TextOverflow.ellipsis);
  }
}

/// 🔁/🔀 循环切换：顺序 → 列表循环 → 单曲循环 → 洗牌 → 顺序。
/// 播放栏和全屏播放页（player_page.dart）共用。
class PlayerModeButton extends ConsumerWidget {
  const PlayerModeButton({
    super.key,
    required this.mode,
    this.iconSize = 18,
    this.color,
  });

  final PlayMode mode;
  final double iconSize;
  final Color? color;

  static const _next = {
    PlayMode.sequential: PlayMode.repeatAll,
    PlayMode.repeatAll: PlayMode.repeatOne,
    PlayMode.repeatOne: PlayMode.shuffle,
    PlayMode.shuffle: PlayMode.sequential,
  };

  static const _icon = {
    PlayMode.sequential: Icons.playlist_play,
    PlayMode.repeatAll: Icons.repeat,
    PlayMode.repeatOne: Icons.repeat_one,
    PlayMode.shuffle: Icons.shuffle,
  };

  String _label(BuildContext context) => switch (mode) {
        PlayMode.sequential => context.tr('顺序播放'),
        PlayMode.repeatAll => context.tr('列表循环'),
        PlayMode.repeatOne => context.tr('单曲循环'),
        PlayMode.shuffle => context.tr('随机播放'),
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return IconButton(
      tooltip: _label(context),
      isSelected: mode != PlayMode.sequential,
      iconSize: iconSize,
      color: color,
      icon: Icon(_icon[mode]),
      onPressed: () => ref.read(playerServiceProvider).setMode(_next[mode]!),
    );
  }
}

/// 倍速（FR-5.3）：点开选 0.5×–2×，选完立刻生效并写 config。播放栏
/// （宽屏）和全屏播放页的标题栏共用。原速时字是次要色，变速了高亮，
/// 一眼看得出「现在不是原速」。
class PlayerRateButton extends ConsumerWidget {
  const PlayerRateButton({super.key, required this.rate});

  final double rate;

  static const rates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];

  /// 1.0 → 「1.0×」，1.25 → 「1.25×」。
  static String label(double r) {
    final s = r.toStringAsFixed(2);
    return '${s.endsWith('0') ? s.substring(0, s.length - 1) : s}×';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = YxColors.of(context);
    return PopupMenuButton<double>(
      tooltip: context.tr('播放速度'),
      initialValue: rate,
      onSelected: (r) async {
        await ref.read(playerServiceProvider).setRate(r);
        final config = ref.read(appConfigProvider);
        config.playbackRate = r;
        await config.save();
      },
      itemBuilder: (context) => [
        for (final r in rates)
          CheckedPopupMenuItem(
            value: r,
            checked: r == rate,
            child: Text(label(r)),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        child: Text(
          label(rate),
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: rate == 1.0 ? colors.textSecondary : colors.primary,
          ),
        ),
      ),
    );
  }
}

/// 桌面端音量（§7.1 的 🔊，交互参照网易云桌面端）：
///  · 点喇叭静音前记住原来的非零音量，再点恢复原值（而非固定回 50%）；
///  · 鼠标悬停在喇叭或滑块上滚动滚轮按 5% 微调音量；
///  · 按音量档位切换图标（静音 / 低音量 / 高音量）并在 tooltip 标出百分比；
///  · 拖完（onChangeEnd）才写 config，避免拖动过程每帧落盘。
class _VolumeControl extends ConsumerStatefulWidget {
  const _VolumeControl({required this.volume, this.sliderWidth = 84});

  final double volume;
  final double sliderWidth;

  @override
  ConsumerState<_VolumeControl> createState() => _VolumeControlState();
}

class _VolumeControlState extends ConsumerState<_VolumeControl> {
  double _lastNonZero = 0.5;

  @override
  void initState() {
    super.initState();
    if (widget.volume > 0) _lastNonZero = widget.volume;
  }

  @override
  void didUpdateWidget(covariant _VolumeControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.volume > 0) _lastNonZero = widget.volume;
  }

  Future<void> _setAndSave(double value) async {
    final clamped = value.clamp(0.0, 1.0).toDouble();
    if (clamped > 0) _lastNonZero = clamped;
    await ref.read(playerServiceProvider).setVolume(clamped);
    final config = ref.read(appConfigProvider);
    config.volume = clamped;
    await config.save();
  }

  IconData _iconFor(double v) {
    if (v <= 0) return Icons.volume_off;
    if (v < 0.5) return Icons.volume_down;
    return Icons.volume_up;
  }

  @override
  Widget build(BuildContext context) {
    final volume = widget.volume;
    final pct = (volume * 100).round();
    return Listener(
      onPointerSignal: (event) {
        if (event is! PointerScrollEvent) return;
        final dy = event.scrollDelta.dy;
        if (dy == 0) return;
        final delta = dy < 0 ? 0.05 : -0.05;
        unawaited(_setAndSave(volume + delta));
      },
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: volume <= 0
                ? context.tr('取消静音')
                : context.tr('静音（{pct}%）', {'pct': pct}),
            iconSize: 18,
            icon: Icon(_iconFor(volume), size: 18),
            onPressed: () => _setAndSave(volume <= 0 ? _lastNonZero : 0.0),
          ),
          Tooltip(
            message: context.tr('音量 {pct}%', {'pct': pct}),
            child: SizedBox(
              width: widget.sliderWidth,
              height: 24,
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  overlayShape: SliderComponentShape.noOverlay,
                  thumbShape: YxGlowThumbShape(
                    radius: 5.5,
                    fillColor: YxColors.of(context).onPrimary,
                    ringColor: YxColors.of(context).primary,
                    ringWidth: 1.6,
                    shadowColor: Colors.black.withValues(alpha: 0.18),
                  ),
                  trackShape: YxPillSliderTrackShape(
                    horizontalInset: 4,
                    activeGradient: LinearGradient(
                      colors: [
                        YxColors.of(context).primary,
                        YxColors.of(context).primaryGradientEnd,
                      ],
                    ),
                  ),
                ),
                child: IsolatedSemantics(
                  child: Slider(
                    value: volume,
                    max: 1,
                    padding: EdgeInsets.zero,
                    onChanged: (v) {
                      if (v > 0) _lastNonZero = v;
                      ref.read(playerServiceProvider).setVolume(v);
                    },
                    onChangeEnd: (v) async {
                      final config = ref.read(appConfigProvider);
                      config.volume = v;
                      await config.save();
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 桌面播放栏里的进度行：左右等宽数字时间 + 中间 [YxProgressSlider]。
/// 拖动时同步预览左侧时间，松手再向播放器提交一次 seek。
class _PlaybackProgressRow extends StatefulWidget {
  const _PlaybackProgressRow({
    required this.service,
    this.showThumbAtRest = false,
  });

  final PlayerService service;
  final bool showThumbAtRest;

  @override
  State<_PlaybackProgressRow> createState() => _PlaybackProgressRowState();
}

class _PlaybackProgressRowState extends State<_PlaybackProgressRow> {
  int? _scrubMs;
  String? _lastTrackId;

  @override
  Widget build(BuildContext context) {
    final service = widget.service;
    if (service.currentId != _lastTrackId) {
      _lastTrackId = service.currentId;
      _scrubMs = null;
    }
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final timeStyle = theme.textTheme.bodySmall?.copyWith(
      color: colors.textTertiary,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final shownMs = _scrubMs ?? service.positionMs;
    return Row(
      children: [
        Text(
          formatTrackTime(shownMs),
          style: _scrubMs != null
              ? timeStyle?.copyWith(color: colors.textPrimary)
              : timeStyle,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: YxProgressSlider(
            positionMs: service.positionMs,
            durationMs: service.durationMs,
            style: YxProgressStyle.brand,
            showThumbAtRest: widget.showThumbAtRest,
            height: 24,
            restingTrackHeight: 3.0,
            activeTrackHeight: 5.0,
            restingThumbRadius: 0.0,
            activeThumbRadius: 6.0,
            onScrubbingChanged: (ms) => setState(() => _scrubMs = ms),
            onSeek: (ms) => service.seek(ms),
          ),
        ),
        const SizedBox(width: 10),
        Text(formatTrackTime(service.durationMs), style: timeStyle),
      ],
    );
  }
}

/// 播放栏「词」按钮上的小方框字。[active]（桌面歌词开着）时用主色。
class _LyricsGlyph extends StatelessWidget {
  const _LyricsGlyph({this.active = false});

  final bool active;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = active
        ? YxColors.of(context).primary
        : YxColors.of(context).textSecondary;
    return Container(
      width: 20,
      height: 20,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        border: Border.all(color: color, width: active ? 1.6 : 1.2),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(context.tr('词'),
          style:
              theme.textTheme.labelSmall?.copyWith(color: color, fontSize: 11)),
    );
  }
}
