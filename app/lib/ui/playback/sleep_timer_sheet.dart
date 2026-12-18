// 定时关闭面板（仿网易云简洁卡片布局：固定/自定义倒计时 + 智能防打断 + 播完整首歌再停止
// + 无人值守无操作自动暂停快捷状态）与底栏/播放页复用按钮。
// 纯 Dart / Flutter，不碰 dart:io，PC / Android / iOS / Web 全端共用。
library;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../playback/player_providers.dart';
import '../theme/theme.dart';

/// 打开定时关闭面板：宽屏居中弹圆角对话框，窄屏从底部弹圆角抽屉（走根 Navigator
/// 保证在播放页之上也能正常弹出）。
Future<void> showSleepTimerSheet(BuildContext context) {
  final wide = MediaQuery.of(context).size.width >= 600;
  if (wide) {
    return showDialog<void>(
      context: context,
      builder: (_) => const Dialog(
        insetPadding: EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: SizedBox(
          width: 420,
          child: _SleepTimerPanel(asDialog: true),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    showDragHandle: false,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => const SafeArea(
      top: false,
      child: _SleepTimerPanel(asDialog: false),
    ),
  );
}

/// 播放栏 / 播放页复用的定时关闭入口按钮。未激活显示月亮图标；激活后高亮并带紧凑倒计时。
class SleepTimerButton extends ConsumerWidget {
  const SleepTimerButton({
    super.key,
    this.iconColor,
    this.activeColor,
    this.iconSize = 19,
    this.compact = false,
  });

  final Color? iconColor;
  final Color? activeColor;
  final double iconSize;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final timer = ref.watch(sleepTimerProvider);
    final colors = YxColors.of(context);
    final active = timer.isActive;
    final tint = active
        ? (activeColor ?? colors.primary)
        : (iconColor ?? colors.textSecondary);
    final tooltip = active
        ? context.tr('定时关闭（{label}）', {'label': timer.shortLabel})
        : context.tr('定时关闭');

    if (!active || compact) {
      return IconButton(
        tooltip: tooltip,
        onPressed: () => showSleepTimerSheet(context),
        icon: Icon(
          active ? Icons.bedtime : Icons.bedtime_outlined,
          size: iconSize,
          color: tint,
        ),
        visualDensity: VisualDensity.compact,
      );
    }

    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => showSleepTimerSheet(context),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: tint.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.bedtime, size: 15, color: tint),
              const SizedBox(width: 4),
              Text(
                timer.shortLabel,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: tint,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SleepTimerPanel extends ConsumerWidget {
  const _SleepTimerPanel({required this.asDialog});

  final bool asDialog;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final timer = ref.watch(sleepTimerProvider);
    final config = ref.read(appConfigProvider);
    final colors = YxColors.of(context);
    final theme = Theme.of(context);
    final cardBg = colors.card;
    final panelBg = colors.background;

    Future<void> pickCustom() async {
      final controller = TextEditingController(
        text: '${timer.selectedMinutes}',
      );
      final minutes = await showDialog<int>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(dialogContext.tr('自定义定时关闭')),
          content: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: dialogContext.tr('分钟（1–480）'),
              hintText: '30',
            ),
            onSubmitted: (_) {
              final v = int.tryParse(controller.text.trim());
              if (v != null && v >= 1 && v <= 480) {
                Navigator.pop(dialogContext, v);
              }
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(dialogContext.tr('取消')),
            ),
            FilledButton(
              onPressed: () {
                final v = int.tryParse(controller.text.trim());
                if (v != null && v >= 1 && v <= 480) {
                  Navigator.pop(dialogContext, v);
                }
              },
              child: Text(dialogContext.tr('开始')),
            ),
          ],
        ),
      );
      controller.dispose();
      if (minutes != null) {
        ref.read(sleepTimerProvider).start(minutes);
      }
    }

    Future<void> setIdleMinutes(int minutes) async {
      config.playbackIdlePauseMinutes = minutes;
      ref.read(sleepTimerProvider).setIdlePauseMinutes(minutes);
      await config.save();
    }

    final statusText = timer.isWaitingForTrackEnd
        ? context.tr('本首播完后停止播放')
        : timer.isActive
            ? context.tr('剩余 {time}', {'time': timer.shortLabel})
            : null;

    final idleItems = {
      ...kIdlePausePresets,
      timer.idlePauseMinutes,
    }.toList()
      ..sort();

    return Container(
      decoration: BoxDecoration(
        color: panelBg,
        borderRadius: asDialog
            ? BorderRadius.circular(18)
            : const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶部标题栏
            Row(
              children: [
                Text(
                  context.tr('定时关闭'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: colors.textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(width: 10),
                if (statusText != null)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: colors.primary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                const Spacer(),
                if (asDialog)
                  IconButton(
                    tooltip: context.tr('关闭'),
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close, size: 18),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
            const SizedBox(height: 12),

            // 卡片 1：选择时间（6 颗圆形预设 + 自定义）
            Container(
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: colors.divider),
              ),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          context.tr('选择时间'),
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Switch(
                        value: timer.isActive,
                        onChanged: (on) {
                          final ctrl = ref.read(sleepTimerProvider);
                          if (on) {
                            ctrl.start(ctrl.selectedMinutes);
                          } else {
                            ctrl.cancel();
                          }
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      for (final m in kSleepTimerPresets)
                        _PresetCircle(
                          minutes: m,
                          selected:
                              timer.isActive && timer.selectedMinutes == m,
                          onTap: () => ref.read(sleepTimerProvider).start(m),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Divider(height: 1, color: colors.divider),
                  InkWell(
                    borderRadius: const BorderRadius.vertical(
                      bottom: Radius.circular(12),
                    ),
                    onTap: pickCustom,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Center(
                        child: Text(
                          context.tr('自定义'),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.textSecondary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 卡片 2：智能防打断
            Container(
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: colors.divider),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          context.tr('智能防打断'),
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          context.tr('倒计时结束前有切歌等操作时，自动顺延 10 分钟'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: timer.smartExtend,
                    onChanged: (v) =>
                        ref.read(sleepTimerProvider).setSmartExtend(v),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 卡片 3：无手动操作自动暂停（PC / Web 默认 2 小时，手机默认关闭）
            Container(
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: colors.divider),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          context.tr('无操作自动暂停'),
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          context.tr('播放期间无切歌、调音量等操作满时长后暂停（防摘下耳机忘关）'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  DropdownButton<int>(
                    value: timer.idlePauseMinutes,
                    underline: const SizedBox.shrink(),
                    onChanged: (v) {
                      if (v != null) setIdleMinutes(v);
                    },
                    items: [
                      for (final m in idleItems)
                        DropdownMenuItem(
                          value: m,
                          child: Text(
                            SleepTimerController.formatDurationMinutes(m),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 底部勾选：播完整首歌再停止播放
            InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => ref
                  .read(sleepTimerProvider)
                  .setFinishCurrentTrack(!timer.finishCurrentTrack),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      timer.finishCurrentTrack
                          ? Icons.check_circle
                          : Icons.radio_button_unchecked,
                      size: 19,
                      color: timer.finishCurrentTrack
                          ? colors.primary
                          : colors.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      context.tr('播完整首歌再停止播放'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.textSecondary,
                      ),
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

class _PresetCircle extends StatelessWidget {
  const _PresetCircle({
    required this.minutes,
    required this.selected,
    required this.onTap,
  });

  final int minutes;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return InkWell(
      customBorder: const CircleBorder(),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        width: 44,
        height: 44,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? colors.primary : colors.fill,
        ),
        child: Text(
          '$minutes',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: selected ? colors.onPrimary : colors.textPrimary,
          ),
        ),
      ),
    );
  }
}
