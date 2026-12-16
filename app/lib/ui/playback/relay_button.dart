// 播放栏的「接力」按钮和它的面板（design.md §21.4）。
//
// 有别的设备可以接力（本机库里有它正在播 / 7 天内播过的那首）时按钮才出现；有
// 设备正在播放时图标亮起、右上角带一个小圆点。点开是设备列表，点一台设备就把
// 它此刻的位置接到本机播放器——对面不会停。
// 三档播放栏都放它（player_bar.dart）：宽屏在中段「模式 ⏮ ▶ ⏭ 歌词」的后面
// （右段的倍速 / 音量 / 队列在 1100 宽时已经排满，再加会溢出），另外两档在队列
// 按钮前面。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/relay/relay_controller_provider.dart';
import '../../features/relay/relay_controller.dart';
import '../../features/relay/relay_rules.dart';
import '../../playback/player_providers.dart' show queueTrackProvider;
import '../common/track_cells.dart' show PlayingBars;
import '../theme/theme.dart';

class RelayButton extends ConsumerWidget {
  const RelayButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.watch(relayControllerProvider);
    final offers = controller?.offers ?? const [];
    if (offers.isEmpty) return const SizedBox.shrink();
    final active = offers.any((o) => o.active);
    return IconButton(
      tooltip: active ? context.tr('别的设备正在播放，可以接力') : context.tr('接力'),
      icon: _RelayGlyph(active: active),
      onPressed: () => showRelaySheet(context, ref),
    );
  }
}

/// 「设备」图标；有设备正在播放时亮成主色，右上角一个小圆点。
class _RelayGlyph extends StatelessWidget {
  const _RelayGlyph({required this.active});

  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return SizedBox(
      width: 24,
      height: 24,
      child: Stack(
        children: [
          Icon(Icons.devices,
              size: 22, color: active ? colors.primary : colors.textSecondary),
          if (active)
            Positioned(
              right: -1,
              top: -1,
              child: Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: colors.primary,
                  shape: BoxShape.circle,
                  // 和图标之间留一圈播放栏底色的边。
                  border: Border.all(color: colors.card, width: 1.5),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

void showRelaySheet(BuildContext context, WidgetRef ref) {
  final controller = ref.read(relayControllerProvider);
  if (controller == null) return;
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (_) => RelaySheet(controller: controller),
  );
}

/// 接力的设备列表：每台设备一行——设备名，「正在播放」或「上次播放到」，
/// 曲目。点一行就接到本机。
class RelaySheet extends StatelessWidget {
  const RelaySheet({super.key, required this.controller});

  final RelayController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          Text(context.tr('接力'), style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            context.tr('点一台设备，它正在听的歌就在这台设备上接着放；对面不会停。'),
            style: theme.textTheme.bodySmall
                ?.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: 8),
          for (final offer in controller.offers)
            _RelayTile(
                offer: offer, busy: controller.busy, nowMs: controller.nowMs),
        ],
      ),
    );
  }
}

class _RelayTile extends ConsumerWidget {
  const _RelayTile({
    required this.offer,
    required this.busy,
    required this.nowMs,
  });

  final RelayOffer offer;
  final bool busy;

  /// 同步时钟的「现在」（[RelayController.nowMs]）：和上报时刻同一个钟。
  final int nowMs;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final device = offer.device;
    // 接得上的那一首用本机库里的标签（对方库里的可能写法不同）；本机没有这首的
    // 不会出现在这里（relayOffers 已经滤掉）。
    final track = ref.watch(queueTrackProvider(device.trackId!)).valueOrNull;
    final title = track == null
        ? device.trackLabel
        : (track.artist.isEmpty
            ? track.title
            : '${track.title} · ${track.artist}');
    final status = relayStatusLine(device, nowMs: nowMs, active: offer.active);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: SizedBox(
        width: 24,
        child: Center(
          child: offer.active
              ? const PlayingBars(size: 16)
              : Icon(Icons.pause_circle_outline,
                  color: colors.textTertiary, size: 20),
        ),
      ),
      title: Text(relayDeviceName(device),
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '$status · $title',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: offer.active
            ? TextStyle(color: colors.primary)
            : theme.textTheme.bodySmall?.copyWith(color: colors.textSecondary),
      ),
      trailing: busy
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(Icons.play_circle_outline, color: colors.primary),
      onTap: busy
          ? null
          : () {
              final controller = ref.read(relayControllerProvider);
              Navigator.of(context).pop();
              controller?.takeover(device.deviceId);
            },
    );
  }
}
