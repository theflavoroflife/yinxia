// 网页那一支（design.md §23.4）：发现 / 文件夹 / 下载三页不进网页，各给一个同名
// 的空壳顶位——壳的 _page 是穷尽 switch，每个分区都得有个东西可返回；这三个
// 分区都被 [kHiddenSections] 挡在导航外面，空壳照理画不出来。
//
// 设置页网页上有一份小的（web_settings_page.dart：外观、解除配对、关于），所以
// settings 不在 [kHiddenSections] 里。
import 'package:flutter/widgets.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../web/web_online_search_page.dart' show WebOnlineSearchPage;
import 'section.dart';

export '../settings/web_settings_page.dart' show SettingsPage;
export '../web/web_online_search_page.dart' show WebOnlineSearchPage;

/// 这个平台上没有的分区：侧栏、窄屏的底部 Tab、「我的」的入口都据它不出。
const List<YxSection> kHiddenSections = [
  YxSection.discover,
  YxSection.folders,
  YxSection.downloads,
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

/// 网页端不支持选择下载保存目录，留空占位保持条件导出签名一致。
const bool kAggregatorHasDestinationPicker = false;

Future<bool> pickAggregatorDestination(
  BuildContext context,
  Object ref,
) async =>
    false;

/// 网页端把「在线搜歌」接到 Cloudflare Worker 代理页上（不含下载文件）。
class AggregatorSearchPage extends StatelessWidget {
  const AggregatorSearchPage({
    super.key,
    this.embedded = false,
    this.compactHeader = false,
  });

  final bool embedded;
  final bool compactHeader;

  @override
  Widget build(BuildContext context) => WebOnlineSearchPage(embedded: embedded);
}

class FoldersPage extends StatelessWidget {
  const FoldersPage({super.key});

  @override
  Widget build(BuildContext context) => const _MissingPage();
}

class _MissingPage extends StatelessWidget {
  const _MissingPage();

  @override
  Widget build(BuildContext context) =>
      Center(child: Text(context.tr('网页上没有这一页')));
}
