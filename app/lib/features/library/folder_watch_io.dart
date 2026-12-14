// 监视文件夹（design.md §13.1）的原生那一支。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../config/providers.dart' show appConfigProvider;
import 'folder_watcher.dart';
import 'providers.dart' show libraryRepositoryProvider;

/// 监视文件夹（design.md §13.1）：config 关着 = null。设置页改开关后 invalidate，
/// 旧的 dispose 时停表，新的起来时重新对 roots。
final folderWatcherProvider = Provider<FolderWatcher?>((ref) {
  if (!ref.watch(appConfigProvider).watchFoldersEffective) return null;
  final watcher = FolderWatcher(ref.watch(libraryRepositoryProvider));
  ref.onDispose(watcher.stop);
  unawaited(watcher.start());
  return watcher;
});
