// §7.1 播放页：独立全屏（大封面 320 档 + 歌名/歌手 + 进度 + 控制 +
// 歌词）。从播放栏点封面/标题进来——播放栏本身就是常驻 MiniPlayer，
// 这一页盖在上面补全屏体验。桌面也能进（点栏上封面），布局自适应：
//  · 宽屏（≥ 720，和歌曲页/专辑详情同一条线）：左边封面 + 控制，右边歌词；
//  · 窄屏：封面和歌词共用一块方形区域，点封面（或控制行的歌词按钮）切换。
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/library/providers.dart';
import '../../platform/desktop_host.dart'
    show FloatingLyricsOptions, desktopHostProvider;
import '../../playback/floating_lyrics.dart'
    show floatingLyricsControllerProvider, setFloatingLyricsLocked;
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart';
import '../common/isolated_semantics.dart';
import '../theme/theme.dart';
import 'floating_lyrics_actions.dart';
import 'lyrics_view.dart';
import 'player_bar.dart';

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
    final track = ref.watch(nowPlayingProvider).valueOrNull;
    final size = MediaQuery.of(context).size;
    final wide = size.width >= 720;

    final lyrics = LyricsView(
      trackId: service.currentId,
      positionMs: service.positionMs,
      onSeek: (ms) => service.seek(ms),
      // 试听不走队列，currentId 是 null 但播放器并不闲着。
      isPreview:
          service.currentId == null && service.status != PlayerStatus.idle,
      // 逐字高亮在两次进度更新之间按墙钟往前推，要知道在不在播、多快。
      playing: service.status == PlayerStatus.playing,
      rate: service.rate,
    );

    final Widget body;
    if (wide) {
      // 封面方形：受左栏宽度和窗口高度（还要放下面那一摞控制）两头约束。
      final coverSize =
          math.min(size.width / 2 - 72, size.height - 320).clamp(160.0, 360.0);
      body = Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
              child: Column(children: [
                const SizedBox(height: 16),
                Center(child: _Cover(coverId: track?.coverId, size: coverSize)),
                ..._details(
                    context, service, track?.title, track?.displayArtist,
                    lyricsToggle: false),
              ]),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 24, 0),
              child: lyrics,
            ),
          ),
        ],
      );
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
                    child: GestureDetector(
                      onTap: () => setState(() => _showLyrics = true),
                      child: _Cover(coverId: track?.coverId, size: coverSize),
                    ),
                  ),
          ),
          ..._details(context, service, track?.title, track?.displayArtist,
              lyricsToggle: true),
        ]),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('正在播放'),
        // 倍速放标题栏：控制行在手机竖屏上已经排满了。
        actions: [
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
                    tooltip: '桌面歌词',
                    icon: Icon(on ? Icons.subtitles : Icons.subtitles_outlined),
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
                        tooltip: options.locked ? '解锁桌面歌词' : '锁定桌面歌词',
                        icon:
                            Icon(options.locked ? Icons.lock : Icons.lock_open),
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

  /// 封面下面那一摞：歌名/歌手、进度、控制行。两种布局共用。
  List<Widget> _details(
    BuildContext context,
    PlayerService service,
    String? title,
    String? artist, {
    required bool lyricsToggle,
  }) {
    final theme = Theme.of(context);
    final duration = service.durationMs > 0 ? service.durationMs : 1;
    final position = service.positionMs.clamp(0, duration).toDouble();
    return [
      const SizedBox(height: 28),
      Text(
        title ?? (service.currentId ?? '没有在播的曲目'),
        style: theme.textTheme.headlineSmall,
        textAlign: TextAlign.center,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      const SizedBox(height: 6),
      Text(
        artist ?? '在线试听',
        style: theme.textTheme.bodyLarge
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      const SizedBox(height: 24),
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
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          PlayerModeButton(mode: service.mode),
          IconButton(
            tooltip: '上一首',
            iconSize: 36,
            icon: const Icon(Icons.skip_previous),
            onPressed: service.currentId == null ? null : service.previous,
          ),
          IconButton.filled(
            tooltip: service.status == PlayerStatus.playing ? '暂停' : '播放',
            iconSize: 36,
            icon: Icon(service.status == PlayerStatus.playing
                ? Icons.pause
                : Icons.play_arrow),
            onPressed: service.currentId == null ? null : service.toggle,
          ),
          IconButton(
            tooltip: '下一首',
            iconSize: 36,
            icon: const Icon(Icons.skip_next),
            onPressed: service.currentId == null ? null : service.next,
          ),
          IconButton(
            tooltip: '播放队列',
            icon: const Icon(Icons.queue_music),
            onPressed: service.queueIds.isEmpty
                ? null
                : () => showPlayerQueue(context, ref),
          ),
          if (lyricsToggle)
            IconButton(
              tooltip: _showLyrics ? '显示封面' : '显示歌词',
              icon: Icon(_showLyrics ? Icons.album : Icons.lyrics),
              onPressed: () => setState(() => _showLyrics = !_showLyrics),
            ),
        ],
      ),
      const SizedBox(height: 24),
    ];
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
