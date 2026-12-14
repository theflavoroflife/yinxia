// 网页那一支的设置页（design.md §23.4「网页上有什么」）：只有外观、解除配对、
// 关于三块。桌面那一支（settings_page.dart）一路 import 到 dart:io、下载器、
// 转码对话框，网页（WASM）编不过；那些事也不在网页的范围内（D15：网页只管
// 浏览和播放，下载 / 转码在电脑上做）。
//
// 这个文件不 import package:web，用例才在原生端跑得起来（test/ui/settings/
// web_settings_page_test.dart）。「解除配对」要做的事（向电脑上的音匣作废这台
// 浏览器的会话、重新进一次页面）由网页入口接进 [unpairProvider]。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app_version.dart';
import '../../config/app_config.dart' show AppThemeMode;
import '../../config/providers.dart';
import '../../features/settings/providers.dart' show appInfoProvider;
import '../shell/section.dart' show applyThemeMode;
import '../theme/theme.dart';

/// 设置页「解除配对」按钮做的事：向电脑上的音匣作废这台浏览器的会话，然后重新
/// 进一次页面（回到配对页）。网页入口（web_main.dart）换上真的；这个页面只有
/// 网页入口画得出来，漏接了点了就抛，用例里当场能看见。
final unpairProvider = Provider<Future<void> Function()>(
    (ref) => () async => throw StateError('unpairProvider 没有接上：应在网页入口里换掉'));

/// 网页上的设置页。构造函数和原生那一支一致（宽屏从侧栏进来时带标题）。
class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key, this.showHeading = false});

  final bool showHeading;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final content = ListView(
      key: const PageStorageKey('web-settings-overview'),
      padding: const EdgeInsets.all(24),
      children: const [
        _SectionTitle('外观'),
        Card(child: _AppearanceTile()),
        SizedBox(height: 24),
        _SectionTitle('网页访问'),
        _UnpairCard(),
        SizedBox(height: 24),
        _SectionTitle('关于'),
        Card(child: _AboutTile()),
      ],
    );
    if (!showHeading) return content;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 16, 20, 4),
          child: Text('设置', style: Theme.of(context).textTheme.titleLarge),
        ),
        Expanded(child: content),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleMedium),
      );
}

/// 「外观」：深色 / 浅色 / 跟随系统，和桌面设置页、顶栏的那一份是同一个动作
/// （[applyThemeMode]）。配置存在这台浏览器里。
class _AppearanceTile extends ConsumerWidget {
  const _AppearanceTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(themeModeProvider);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          const Text('主题'),
          const SizedBox(width: 16),
          SegmentedButton<AppThemeMode>(
            segments: const [
              ButtonSegment(
                  value: AppThemeMode.dark,
                  label: Text('深色'),
                  icon: Icon(Icons.dark_mode_outlined, size: 18)),
              ButtonSegment(
                  value: AppThemeMode.light,
                  label: Text('浅色'),
                  icon: Icon(Icons.light_mode_outlined, size: 18)),
              ButtonSegment(value: AppThemeMode.system, label: Text('跟随系统')),
            ],
            selected: {mode},
            onSelectionChanged: (selection) =>
                applyThemeMode(ref, selection.first),
          ),
        ],
      ),
    );
  }
}

/// 解除配对：先问一句，再交给 [unpairProvider]。收藏、歌单、播放记录都在电脑上，
/// 解除配对不动它们。
class _UnpairCard extends ConsumerWidget {
  const _UnpairCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('这台浏览器已和电脑上的音匣配对',
                style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              '解除配对之后，要重新输入配对码才能再连上电脑。'
              '收藏、歌单和播放记录都存在电脑上，不受影响。',
              style: TextStyle(color: YxColors.of(context).textSecondary),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => _confirmUnpair(context, ref),
              icon: const Icon(Icons.link_off_outlined, size: 18),
              label: const Text('解除配对…'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmUnpair(BuildContext context, WidgetRef ref) async {
    // 过了 await 再用 context 之前先把 messenger 拿好。
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('解除配对？'),
        content: const Text('这台浏览器要重新输入配对码才能再连上电脑上的音匣。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('解除配对')),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ref.read(unpairProvider)();
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('解除配对失败：$e')));
    }
  }
}

/// 关于：应用、电脑上那个核心的名字和 ABI 版本。数据目录、数据库在电脑上，
/// 网页上不列。
class _AboutTile extends ConsumerWidget {
  const _AboutTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(appInfoProvider);
    final theme = Theme.of(context);
    return info.when(
      loading: () => Padding(
        padding: const EdgeInsets.all(16),
        child: Text('…',
            style: TextStyle(color: YxColors.of(context).textSecondary)),
      ),
      error: (e, _) => Padding(
        padding: const EdgeInsets.all(16),
        child: Text('app.info 失败：$e',
            style: TextStyle(color: YxColors.of(context).danger)),
      ),
      data: (data) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (label, value) in [
              ('应用', '音匣 $appVersion'),
              ('核心', data['name']?.toString() ?? '—'),
              ('ABI', data['abiVersion']?.toString() ?? '—'),
            ])
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 72,
                      child: Text(label, style: theme.textTheme.bodySmall),
                    ),
                    Expanded(
                      child: Text(value, style: theme.textTheme.bodySmall),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('音乐、收藏和歌单都在电脑上的音匣里。',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary)),
            ),
          ],
        ),
      ),
    );
  }
}
