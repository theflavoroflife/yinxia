// 网页那一支（design.md §23.4）：音乐文件夹在电脑上的音匣里添加，网页只经
// 服务读曲库。按钮不出，这个函数照理不会被调到。
import 'package:flutter_riverpod/flutter_riverpod.dart' show WidgetRef;
import 'package:flutter/widgets.dart' show BuildContext;
import 'package:yinxia/l10n/yx_l10n.dart';

const musicFolderAddingSupported = false;

/// 和原生那一支一样是 getter（那边按平台给说法）：写成 const 的话分析器会
/// 要调用处写 `const Text(addMusicFolderLabel)`，原生那一支就编不过了。
String get addMusicFolderLabel => yxTr('添加音乐文件夹');

Future<void> addMusicFolder(BuildContext context, WidgetRef ref) async {
  throw UnsupportedError('网页上不添加音乐文件夹（design.md §23.4）');
}
