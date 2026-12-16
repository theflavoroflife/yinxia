// UI 里到处要用的小件：格式化函数 + 三个通用视图（加载/错误/空）。
// 逻辑很薄但必须只有一份——「时长到底显示成 3:05 还是 185 秒」这种事
// 散到五个页面里必然长出五种写法。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/library/providers.dart';

/// 185000 → "3:05"；超一小时带小时位 "1:02:03"。
String formatDuration(int ms) {
  final total = ms ~/ 1000;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  if (h > 0) {
    return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
  return '$m:${s.toString().padLeft(2, '0')}';
}

/// 字节数 → "3.5 MB" / "1.2 GB"。界面上没人要精确字节数。
String formatSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return value >= 100 || unit == 0
      ? '${value.round()} ${units[unit]}'
      : '${value.toStringAsFixed(1)} ${units[unit]}';
}

/// 居中转圈。列表页首次加载时用。
class LoadingView extends StatelessWidget {
  const LoadingView({super.key, this.label});

  final String? label;

  @override
  Widget build(BuildContext context) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 12),
            Text(label ?? context.tr('加载中…'),
                style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      );
}

/// 加载失败的兜底视图。`error` 原样展开（§15.5 的立场：验收期把错误
/// 藏起来等于把 bug 藏起来），带重试。
class ErrorView extends StatelessWidget {
  const ErrorView({super.key, required this.error, this.onRetry});

  final Object error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 40, color: theme.colorScheme.error),
            const SizedBox(height: 12),
            Text(context.tr('加载失败'), style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text('$error',
                textAlign: TextAlign.center, style: theme.textTheme.bodySmall),
            if (onRetry != null) ...[
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: Text(context.tr('重试')),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// provider 的 AsyncValue → 三态视图的糖。M2 各列表页的骨架都长这样，
/// 抽出来省掉每个页面抄一遍 when()。
class AsyncSectionView extends StatelessWidget {
  const AsyncSectionView({
    super.key,
    required this.async,
    required this.data,
    this.onRetry,
  });

  final AsyncValue<void> async;
  final WidgetBuilder data;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => async.when(
        loading: () => const LoadingView(),
        error: (e, _) => ErrorView(error: e, onRetry: onRetry),
        // 泛型是 void：值没东西可给，data 回调拿的是 builder 自己的
        // context（各个页面都要用 Theme/ref）。
        data: (_) => data(context),
      );
}

/// 扫描进度（§7.4）：计数 + 进度条 + 取消按钮。宽屏挂在侧边栏底部（壳没有
/// 侧边栏的窄屏则挂在内容区最上面，app_shell.dart），都不挡浏览。
/// 没在扫的时候返回 SizedBox.shrink——布局不能忽有忽无地跳。
class ScanProgressStrip extends ConsumerWidget {
  const ScanProgressStrip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(scanStatusProvider).value;
    if (status == null || !status.running) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  status.total > 0
                      ? context.tr('扫描中 {scanned}/{total}',
                          {'scanned': status.scanned, 'total': status.total})
                      : context.tr('正在清点文件…'),
                  style: theme.textTheme.bodySmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              // 取消和扫描自然结束有竞态：cancel 返回 false 不是错误（§15.6），
              // 悄悄吞掉就好。
              IconButton(
                icon: const Icon(Icons.close, size: 18),
                tooltip: context.tr('取消扫描'),
                onPressed: () =>
                    ref.read(libraryRepositoryProvider).cancelScan(),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // total 还没数出来时 progress 是 null：上不确定进度条，别显示
          // 跳动的假 0%（ScanStatus.progress 的注释）。
          LinearProgressIndicator(
            value: status.progress,
            minHeight: 3,
          ),
        ],
      ),
    );
  }
}
