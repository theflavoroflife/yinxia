// 壳的分区枚举（§7.1）。单独一个文件，侧栏 / 顶栏 / 壳本身都要引用它，
// 不想让它们反过来 import 壳。
import 'package:flutter/widgets.dart' show BuildContext, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart'
    show appConfigProvider, localeModeProvider, themeModeProvider;
import 'package:yinxia/l10n/yx_l10n.dart';

/// 当前显示的分区。
enum YxSection {
  discover,
  songs,
  onlineSearch,
  albums,
  artists,
  folders,
  favorites,
  recent,
  playlists,
  downloads,
  settings,
}

/// 各分区的名字。宽屏侧栏、「我的」落地列表、二级页的 AppBar 共用。
const kSectionTitles = {
  YxSection.discover: '发现音乐',
  YxSection.songs: '音乐库',
  YxSection.onlineSearch: '在线搜歌',
  YxSection.albums: '专辑',
  YxSection.artists: '艺术家',
  YxSection.folders: '文件夹',
  YxSection.favorites: '我喜欢的',
  YxSection.recent: '最近播放',
  YxSection.playlists: '播放列表',
  YxSection.downloads: '下载',
  YxSection.settings: '设置',
};

/// 「音乐库」下面的四个子分区（宽屏是页内标签，窄屏是 chips）。
const kLocalTabs = [
  YxSection.songs,
  YxSection.albums,
  YxSection.artists,
  YxSection.folders,
];

/// 顶栏的主题切换：深 / 浅 / 跟随系统三选一，写回 config（§8.2 theme）。
Future<void> applyThemeMode(WidgetRef ref, AppThemeMode mode) async {
  ref.read(themeModeProvider.notifier).state = mode;
  final config = ref.read(appConfigProvider);
  config.theme = mode;
  await config.save();
}

/// 全局界面语言切换：更新 StateProvider + 同步非上下文快照 + 写回 config。
Future<void> applyLocaleMode(WidgetRef ref, AppLocaleMode mode) async {
  ref.read(localeModeProvider.notifier).state = mode;
  YxL10n.syncMode(
    mode,
    platformLocale: WidgetsBinding.instance.platformDispatcher.locale,
  );
  final config = ref.read(appConfigProvider);
  config.locale = mode;
  await config.save();
}

/// 分区的本地化标题。
String sectionTitle(BuildContext context, YxSection section) =>
    switch (section) {
      YxSection.discover => context.tr('发现音乐'),
      YxSection.songs => context.tr('音乐库'),
      YxSection.onlineSearch => context.tr('在线搜歌'),
      YxSection.albums => context.tr('专辑'),
      YxSection.artists => context.tr('艺术家'),
      YxSection.folders => context.tr('文件夹'),
      YxSection.favorites => context.tr('我喜欢的'),
      YxSection.recent => context.tr('最近播放'),
      YxSection.playlists => context.tr('播放列表'),
      YxSection.downloads => context.tr('下载'),
      YxSection.settings => context.tr('设置'),
    };
