// design.md §20.5：iOS 重装之后，把 App 记着的绝对路径搬到新的 App 容器下。
//
// iOS 的 App 容器每次重装都换目录名（/var/mobile/Containers/Data/Application/
// <UUID>，用免费 Apple ID 重签也是重装）。库里存的是绝对路径的有三处：本地根的
// roots.path 和下载记录的 file_path（核心 library.rebasePaths 搬）、唱盘页下载
// 的账本 saved-downloads.json（SavedDownloadStore.rebasePaths 搬）、config.json 里
// 用户自己改过的下载 / 缓存目录（AppConfig.rebaseAbsolutePaths 搬）。
//
// 启动时每次都比对一次「上次记着的容器」和「这次的容器」：不一样就搬，然后记下
// 新的。第一次（没记过）只记不搬——没记过说明这个版本之前库里不可能有路径。
//
// 搬的三个动作由调用方注入（main.dart 接上核心和账本）：这个文件不碰 FFI，
// 用例在 Windows 上就能跑（lib/ 里 Platform.isIOS 掰不了，逻辑就得和平台判断分开）。
library;

import 'app_config.dart';
import '../core/paths.dart' show iosContainerHome;

/// 做一次启动期的比对和搬家，返回这次有没有搬过（false = 容器没变、第一次
/// 启动、或者目录布局认不出来）。
///
/// [dataDir] 是核心的数据目录，[documentsDir] 是 Documents 目录，两个合起来
/// 算出容器在哪（[iosContainerHome]）。[rebaseCore] / [rebaseLedger] 分别搬
/// 核心库和账本，收到的是 (旧容器, 新容器)；抛出来的异常原样往上走，由调用方
/// 决定要不要因此挡住启动（main：不挡，记一行日志）。
Future<bool> rebaseIosPaths({
  required AppConfig config,
  required String dataDir,
  required String documentsDir,
  required Future<void> Function(String from, String to) rebaseCore,
  required Future<void> Function(String from, String to) rebaseLedger,
}) async {
  final container = iosContainerHome(dataDir, documentsDir);
  if (container == null) return false;
  final previous = config.iosContainerHome;
  if (previous == container) return false;

  final moved = previous.isNotEmpty;
  if (moved) {
    await rebaseCore(previous, container);
    await rebaseLedger(previous, container);
    config.rebaseAbsolutePaths(previous, container);
  }
  config.iosContainerHome = container;
  await config.save();
  return moved;
}
