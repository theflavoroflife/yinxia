// 原生那一支：四页都是原生那些，一个分区都不藏。
export '../discover/discover_page.dart' show DiscoverPage;
export '../downloads/aggregator_search_page.dart'
    show AggregatorSearchPage, pickAggregatorDestination;
export '../downloads/downloads_page.dart' show DownloadsPage;
export '../library/folders_page.dart' show FoldersPage;
export '../settings/settings_page.dart' show SettingsPage;

import 'section.dart';

/// 这个平台上没有的分区（只有网页那一支才非空，见 pages_stub.dart）。
const List<YxSection> kHiddenSections = <YxSection>[];

/// 是否支持在「在线搜歌」页选择下载保存目录（网页端无下载文件功能）。
const bool kAggregatorHasDestinationPicker = true;
