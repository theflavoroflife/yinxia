// 网页那一支（design.md §23.4）：发现 / 文件夹 / 下载 / 设置四页不进网页。
// 各给一个同名的空壳顶位——壳的 _page 是穷尽 switch，每个分区都得有个东西
// 可返回；这几个分区都被 [kHiddenSections] 挡在导航外面，空壳照理画不出来。
import 'package:flutter/widgets.dart';

import 'section.dart';

/// 这个平台上没有的分区：侧栏、窄屏的底部 Tab、「我的」的入口都据它不出。
/// 第 6 步给网页补一个只有主题切换和「解除配对」的小设置页时，把 settings
/// 从这里拿掉、给 [SettingsPage] 换一个网页那一支。
const List<YxSection> kHiddenSections = [
  YxSection.discover,
  YxSection.folders,
  YxSection.downloads,
  YxSection.settings,
];

class DiscoverPage extends StatelessWidget {
  const DiscoverPage({super.key});

  @override
  Widget build(BuildContext context) => const _MissingPage();
}

class DownloadsPage extends StatelessWidget {
  const DownloadsPage({super.key});

  @override
  Widget build(BuildContext context) => const _MissingPage();
}

class FoldersPage extends StatelessWidget {
  const FoldersPage({super.key});

  @override
  Widget build(BuildContext context) => const _MissingPage();
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, this.showHeading = false});

  /// 和原生那一支的构造函数一致（宽屏从侧栏进来时带标题）；空壳不看它。
  final bool showHeading;

  @override
  Widget build(BuildContext context) => const _MissingPage();
}

class _MissingPage extends StatelessWidget {
  const _MissingPage();

  @override
  Widget build(BuildContext context) => const Center(child: Text('网页上没有这一页'));
}
