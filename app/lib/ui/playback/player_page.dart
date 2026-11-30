// §7.1 播放页：独立全屏（大封面 320 档 + 歌名/歌手 + 进度 + 控制 +
// 歌词占位）。从播放栏点封面/标题进来——播放栏本身就是常驻 MiniPlayer，
// 这一页盖在上面补全屏体验。桌面也能进（点栏上封面），布局自适应。
import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/library/providers.dart';
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart';
import '../theme/theme.dart';
import 'player_bar.dart';

class PlayerPage extends ConsumerWidget {
  const PlayerPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(playerServiceProvider);
    final track = ref.watch(nowPlayingProvider).valueOrNull;
    final theme = Theme.of(context);

    final duration = service.durationMs > 0 ? service.durationMs : 1;
    final position = service.positionMs.clamp(0, duration).toDouble();

    // 封面方形：窄屏占满宽度留边（上限 360，超宽屏不无限放大）。
    final coverSize =
        (MediaQuery.of(context).size.shortestSide - 48).clamp(160.0, 360.0);

    return Scaffold(
      appBar: AppBar(title: const Text('正在播放')),
      // Esc（§7.5 关弹层）：整页也是一层「弹层」，Esc 等价返回键。
      // 面里要有个 autofocus 的焦点节点——刚 push 完时焦点在路由自己的
      // FocusScope 上（在 body 之上），没有这个节点的话 Esc 事件从 scope
      // 往上冒，永远到不了 body 里的 CallbackShortcuts（和壳层「包整个
      // Scaffold」那条同病：事件只从焦点节点向上走）。
      body: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape):
              () => Navigator.maybeOf(context)?.pop(),
        },
        child: Focus(
          autofocus: true,
          child: SafeArea(
            child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          child: Column(
            children: [
              const SizedBox(height: 16),
              Center(child: _Cover(coverId: track?.coverId, size: coverSize)),
              const SizedBox(height: 28),
              Text(
                track?.title ??
                    (service.currentId ?? '没有在播的曲目'),
                style: theme.textTheme.headlineSmall,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 6),
              Text(
                track?.displayArtist ?? '在线试听',
                style: theme.textTheme.bodyLarge
                    ?.copyWith(color: YxColors.textSecondary),
              ),
              const SizedBox(height: 24),
              Row(
                children: [
                  Text(_mmss(service.positionMs),
                      style: theme.textTheme.bodySmall),
                  const Expanded(child: SizedBox()),
                  Text(_mmss(service.durationMs),
                      style: theme.textTheme.bodySmall),
                ],
              ),
              Slider(
                value: position,
                max: duration.toDouble(),
                // duration 未知（loading / 流不稳定）时不给拖，和播放栏一致。
                // 拖动中只跳不落盘，松手再落（player_bar 同款）。
                onChanged: service.durationMs > 0
                    ? (v) => service.seek(v.round(), persist: false)
                    : null,
                onChangeEnd: service.durationMs > 0
                    ? (v) => service.seek(v.round())
                    : null,
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  PlayerModeButton(mode: service.mode),
                  IconButton(
                    tooltip: '上一首',
                    iconSize: 36,
                    icon: const Icon(Icons.skip_previous),
                    onPressed:
                        service.currentId == null ? null : service.previous,
                  ),
                  IconButton.filled(
                    tooltip: service.status == PlayerStatus.playing
                        ? '暂停'
                        : '播放',
                    iconSize: 36,
                    icon: Icon(service.status == PlayerStatus.playing
                        ? Icons.pause
                        : Icons.play_arrow),
                    onPressed:
                        service.currentId == null ? null : service.toggle,
                  ),
                  IconButton(
                    tooltip: '下一首',
                    iconSize: 36,
                    icon: const Icon(Icons.skip_next),
                    onPressed:
                        service.currentId == null ? null : service.next,
                  ),
                  IconButton(
                    tooltip: '播放队列',
                    icon: const Icon(Icons.queue_music),
                    onPressed: service.queueIds.isEmpty
                        ? null
                        : () => showPlayerQueue(context, ref),
                  ),
                ],
              ),
              const SizedBox(height: 40),
              // 歌词占位（§7.1）：读取/解析/滚动同步都是后续版本的事，
              // 先把这块地方圈出来。
              Text(
                '歌词（后续版本）',
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: YxColors.textSecondary),
              ),
            ],
          ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 封面 320 档（§7.2 详情档）；拿不到给音符占位。试听没有 Track（在线
/// 曲不进库），走占位。
class _Cover extends ConsumerWidget {
  const _Cover({required this.coverId, required this.size});

  final String? coverId;
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final path = coverId == null
        ? null
        : ref.watch(albumDetailCoverProvider(coverId!)).valueOrNull;
    if (path == null) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(Icons.music_note, size: size / 3),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Image.file(
        fit: BoxFit.cover,
        width: size,
        height: size,
        File(path),
      ),
    );
  }
}

/// 和播放栏同款的 mm:ss（补零），保持两处屏显一致。
String _mmss(int ms) {
  final s = (ms / 1000).floor();
  return '${(s ~/ 60).toString().padLeft(2, '0')}:'
      '${(s % 60).toString().padLeft(2, '0')}';
}
