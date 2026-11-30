// §7.1 底部播放栏（窄屏即常驻 MiniPlayer）：封面 + 歌名/歌手 + ⏮ ▶ ⏭ +
// 🔁/🔀 + 进度 + 🔊 + 队列。窄屏把音量藏掉（系统音量键管用），进度占满
// 剩余宽度；手机竖屏（<600）换成 _CompactPlayerBar 那种两行式。点封面/
// 标题进全屏播放页（player_page.dart，§7.1 播放页）。
//
// 进度条 100ms 一跳的 position tick 会带着整栏重绘——栏上就十几个 widget，
// 不值当再拆局部 select；真卡了再拆。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../config/providers.dart';
import '../../core/models/track.dart';
import '../../features/library/providers.dart';
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart';
import '../../playback/playback_queue.dart';
import 'player_page.dart';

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
    final wide = width >= 900;
    final theme = Theme.of(context);

    final duration = service.durationMs > 0 ? service.durationMs : 1;
    final position = service.positionMs.clamp(0, duration).toDouble();

    return Material(
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: wide ? 72 : 84,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const SizedBox(width: 8),
              // 封面：试听没有 Track（在线曲不进库），给占位图标。
              // 点封面/标题进全屏播放页（§7.1 播放页，MiniPlayer 的展开）。
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: service.currentId == null
                    ? null
                    : () => _openPlayerPage(context),
                child: _Cover(coverId: track?.coverId),
              ),
              const SizedBox(width: 12),
              // 歌名/歌手 + 进度。进度占满剩余宽度（§7.1「──进度──」）。
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    InkWell(
                      onTap: service.currentId == null
                          ? null
                          : () => _openPlayerPage(context),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              track?.title ??
                                  (service.currentId == null
                                      ? '没有在播的曲目'
                                      : service.currentId!),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(_mmss(service.positionMs),
                              style: theme.textTheme.bodySmall),
                          const SizedBox(width: 8),
                          Text(_mmss(service.durationMs),
                              style: theme.textTheme.bodySmall),
                        ],
                      ),
                    ),
                    // duration 未知（还在 loading / 流不稳定）时不给拖。
                    // 拖动中只跳不落盘（每格都写库 + config.json），松手
                    // （onChangeEnd）再落一次。
                    SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 4,
                        thumbShape:
                            const RoundSliderThumbShape(enabledThumbRadius: 6),
                        overlayShape:
                            const RoundSliderOverlayShape(overlayRadius: 12),
                      ),
                      child: Slider(
                        value: position,
                        max: duration.toDouble(),
                        onChanged: service.durationMs > 0
                            ? (v) => service.seek(v.round(), persist: false)
                            : null,
                        onChangeEnd: service.durationMs > 0
                            ? (v) => service.seek(v.round())
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PlayerModeButton(mode: service.mode),
              const SizedBox(width: 4),
              IconButton(
                tooltip: '上一首',
                icon: const Icon(Icons.skip_previous),
                onPressed: service.currentId == null ? null : service.previous,
              ),
              IconButton(
                tooltip: service.status == PlayerStatus.playing ? '暂停' : '播放',
                iconSize: 32,
                icon: Icon(service.status == PlayerStatus.playing
                    ? Icons.pause
                    : Icons.play_arrow),
                onPressed: service.currentId == null ? null : service.toggle,
              ),
              IconButton(
                tooltip: '下一首',
                icon: const Icon(Icons.skip_next),
                onPressed: service.currentId == null ? null : service.next,
              ),
              if (wide) ...[
                const SizedBox(width: 8),
                _VolumeControl(volume: service.volume),
                PlayerRateButton(rate: service.rate),
              ],
              IconButton(
                tooltip: '播放队列',
                icon: const Icon(Icons.queue_music),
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

  /// 全屏播放页（§7.1 播放页）：MiniPlayer 的展开。
  void _openPlayerPage(BuildContext context) => openPlayerPage(context);
}

/// 比这窄（手机竖屏）播放栏换成 [_CompactPlayerBar]。
const compactPlayerBarWidth = 600.0;

void openPlayerPage(BuildContext context) {
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => const PlayerPage(),
  ));
}

/// 手机竖屏的 MiniPlayer：顶边一条细进度 + 封面 + 歌名/歌手 + ▶ ⏭ + 队列。
/// 一屏 ~400dp 塞不下桌面那排按钮和可拖的进度条——拖进度、切模式、上一首
/// 都在全屏播放页里（点栏任意空白处进去）。
class _CompactPlayerBar extends ConsumerWidget {
  const _CompactPlayerBar({required this.service, required this.track});

  final PlayerService service;
  final Track? track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final idle = service.currentId == null;
    final progress = service.durationMs > 0
        ? (service.positionMs / service.durationMs).clamp(0.0, 1.0)
        : 0.0;
    final title = track?.title ?? (idle ? '没有在播的曲目' : service.currentId!);
    final artist = track?.displayArtist ?? '';
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: InkWell(
        onTap: idle ? null : () => openPlayerPage(context),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            LinearProgressIndicator(
              value: progress,
              minHeight: 2,
              backgroundColor: Colors.transparent,
            ),
            SizedBox(
              height: 62,
              child: Row(
                children: [
                  const SizedBox(width: 12),
                  _Cover(coverId: track?.coverId),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall),
                        if (artist.isNotEmpty)
                          Text(artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip:
                        service.status == PlayerStatus.playing ? '暂停' : '播放',
                    iconSize: 32,
                    icon: Icon(service.status == PlayerStatus.playing
                        ? Icons.pause
                        : Icons.play_arrow),
                    onPressed: idle ? null : service.toggle,
                  ),
                  IconButton(
                    tooltip: '下一首',
                    icon: const Icon(Icons.skip_next),
                    onPressed: idle ? null : service.next,
                  ),
                  IconButton(
                    tooltip: '播放队列',
                    icon: const Icon(Icons.queue_music),
                    onPressed: service.queueIds.isEmpty
                        ? null
                        : () => showPlayerQueue(context, ref),
                  ),
                  const SizedBox(width: 4),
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
          leading: Icon(
            current ? Icons.volume_up : Icons.music_note,
            color: current ? Theme.of(sheetContext).colorScheme.primary : null,
          ),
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

/// 封面 160 档（播放栏小图，§7.1）；拿不到给音符占位。
class _Cover extends ConsumerWidget {
  const _Cover({this.coverId});

  final String? coverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final path = coverId == null
        ? null
        : ref.watch(albumCoverProvider(coverId!)).valueOrNull;
    if (path == null) {
      return Container(
        width: 48,
        height: 48,
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(6),
        ),
        child: const Icon(Icons.music_note, size: 24),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Image.file(
        fit: BoxFit.cover,
        width: 48,
        height: 48,
        File(path),
      ),
    );
  }
}

/// 🔁/🔀 循环切换：顺序 → 列表循环 → 单曲循环 → 洗牌 → 顺序。
/// 播放栏和全屏播放页（player_page.dart）共用。
class PlayerModeButton extends ConsumerWidget {
  const PlayerModeButton({super.key, required this.mode});

  final PlayMode mode;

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

  static const _label = {
    PlayMode.sequential: '顺序播放',
    PlayMode.repeatAll: '列表循环',
    PlayMode.repeatOne: '单曲循环',
    PlayMode.shuffle: '随机播放',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return IconButton(
      tooltip: _label[mode],
      isSelected: mode != PlayMode.sequential,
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
    final scheme = Theme.of(context).colorScheme;
    return PopupMenuButton<double>(
      tooltip: '播放速度',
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
            fontWeight: FontWeight.w600,
            color: rate == 1.0 ? scheme.onSurfaceVariant : scheme.primary,
          ),
        ),
      ),
    );
  }
}

/// 桌面端音量（§7.1 的 🔊）。拖完（onChangeEnd）才写 config——拖的过程
/// 里每格都落盘没意义。
class _VolumeControl extends ConsumerWidget {
  const _VolumeControl({required this.volume});

  final double volume;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          volume <= 0 ? Icons.volume_off : Icons.volume_up,
          size: 20,
        ),
        SizedBox(
          width: 96,
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
            ),
            child: Slider(
              value: volume,
              max: 1,
              onChanged: (v) => ref.read(playerServiceProvider).setVolume(v),
              onChangeEnd: (v) async {
                final config = ref.read(appConfigProvider);
                config.volume = v;
                await config.save();
              },
            ),
          ),
        ),
      ],
    );
  }
}

String _mmss(int ms) {
  final s = (ms / 1000).floor();
  return '${(s ~/ 60).toString().padLeft(2, '0')}:'
      '${(s % 60).toString().padLeft(2, '0')}';
}
