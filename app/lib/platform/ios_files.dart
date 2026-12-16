// iOS 上 App 的文件在「文件」App 里的位置（design.md §20.2）。
//
// Info.plist 开了 UIFileSharingEnabled 和 LSSupportsOpeningDocumentsInPlace 之后，
// App 的 Documents 目录会出现在「文件」App 的「我的 iPhone → 音匣」下面：导入的
// 音乐和下载的歌在 `Music/` 里，导出的诊断日志在 `Logs/` 里。iPhone 上没有
// 「公共音乐目录」这一回事，界面上凡是桌面写路径、Android 写「系统音乐目录」的
// 地方，iOS 都改成这句话——写在一处，免得各页说法不一样。
library;

import 'package:yinxia/l10n/yx_l10n.dart';

/// 下载的歌和从「文件」导入的音乐在「文件」App 里的位置。
String get iosMusicInFiles => yxTr('「文件」App → 我的 iPhone → 音匣 → Music');

/// 「导出日志」拷出来的文件在「文件」App 里的位置。
String get iosLogsInFiles => yxTr('「文件」App → 我的 iPhone → 音匣 → Logs');
