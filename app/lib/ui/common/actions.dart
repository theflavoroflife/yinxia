// 跨页共用的用户动作。两件：添加音乐目录（§7.4 首启引导的入口、
// 设置页的「添加音乐文件夹」、壳的 Ctrl+O §7.5 是同一件事——选目录、
// 加根、开扫，错误上一条 SnackBar）和导出诊断文件（§7.2 设置页的日志
// 卡、§7.4 启动崩溃提示是同一件事——选目录、exportLogs、SnackBar 报数；
// Android 走系统分享面板，iOS 先拷进「文件」App 里看得见的 Documents/Logs、再弹
// 系统分享面板，design.md §20.5）。
//
// 「添加音乐目录」在三个平台上不是一回事：桌面弹目录选择器，登记一个路径；
// Android 走 SAF 选择器 + 音频权限（§18.8）；iOS 的沙盒读不到别的 App 的文件夹，
// 改成从「文件」App 选一个文件夹、把里面的歌复制进 App 再登记（design.md §20.5）
// ——复制要一阵子，中间有个进度框，完事报「导入了多少首」。
import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/ffi/core_methods.dart';
import '../../features/library/providers.dart';
import '../../features/settings/diagnostics.dart';
import '../../platform/android_storage.dart';
import '../../platform/ios_files.dart';
import '../../platform/yx_platform.dart';

/// 出一条 SnackBar。[messenger] 由调用方在 await 之前取好（ScaffoldMessenger.maybeOf）：
/// 这两个动作都是「等系统对话框 / 等复制」之后才报结果，那时发起动作的页面
/// 可能已经不在了，context 不能隔着 await 用；messenger 不在就什么都不说。
void _say(ScaffoldMessengerState? messenger, String text) {
  if (messenger != null && messenger.mounted) {
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }
}

/// 「添加音乐文件夹」在按钮上的说法。iOS 是从「文件」App 选文件夹、把歌复制
/// 进来（design.md §20.5），按钮上直说「导入」，别让用户去找「添加文件夹」。
String get addMusicFolderLabel =>
    YxPlatform.isIOS ? yxTr('从「文件」导入音乐') : yxTr('添加音乐文件夹');

/// 选一个目录加入音乐库并开扫。用户取消（没选目录）静默返回。
/// 桌面走 file_selector，手机走 [addMobileMusicFolder]。
Future<void> addMusicFolder(BuildContext context, WidgetRef ref) async {
  if (YxPlatform.isAndroid || YxPlatform.isIOS) {
    await addMobileMusicFolder(
      context,
      storage: ref.read(androidStorageProvider),
      // 只有 iOS 的复制导入要知道「哪些扩展名算歌」；Android 的选择器不看参数。
      scanExtensions: YxPlatform.isIOS
          ? () async {
              final result = await ref
                  .read(coreClientProvider)
                  .call(CoreMethods.libraryScanExtensions);
              return (result['extensions'] as List).cast<String>().toList();
            }
          : null,
      addRoot: (path) async {
        final library = ref.read(libraryRepositoryProvider);
        await library.addRoot(path);
        await library.startScan();
      },
    );
    return;
  }
  final messenger = ScaffoldMessenger.maybeOf(context);
  final path = await getDirectoryPath(confirmButtonText: context.tr('加入音乐库'));
  if (path == null) return;
  try {
    final library = ref.read(libraryRepositoryProvider);
    await library.addRoot(path);
    await library.startScan();
  } on Object catch (e) {
    _say(messenger, yxTr('加不进来：{error}', {'error': e}));
  }
}

/// 手机上的「添加音乐文件夹」。Android：选目录 → 登记那个路径。iOS：选文件夹 →
/// 原生把歌复制进 App → 登记复制出来的目录，期间 [AndroidStorage.pickMusicFolder]
/// 的进度回调每来一次就更新进度框（第一次来了才弹——Android 不发进度，也就不弹）。
/// [scanExtensions] 给原生「哪些扩展名算歌」（iOS 用；null = 不传），[addRoot]
/// 加根并开扫。
Future<void> addMobileMusicFolder(
  BuildContext context, {
  required AndroidStorage storage,
  required Future<List<String>> Function()? scanExtensions,
  required Future<void> Function(String path) addRoot,
}) async {
  // 进度框和提示都是等一阵（选择器、复制）之后才用得上。navigator / messenger
  // 在这里同步取好——之后不再隔着 await 去用 context；页面要是已经没了，
  // 提示从根 messenger 照样出得来，进度框也不会卡在屏幕上。
  final navigator = Navigator.of(context, rootNavigator: true);
  final messenger = ScaffoldMessenger.maybeOf(context);

  final progress = ValueNotifier<(int, int)>((0, 0));
  DialogRoute<void>? dialog;

  void showProgress() {
    if (dialog != null) return;
    // 对话框的主题要从一个活着的 context 里取；发起导入的那一页已经不在了
    // 就不弹进度框，导入照常走完。
    if (!context.mounted) return;
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ImportProgressDialog(progress: progress),
    );
    dialog = route;
    navigator.push(route);
  }

  Future<void> hideProgress() async {
    final route = dialog;
    dialog = null;
    if (route == null) return;
    navigator.removeRoute(route);
    // 等对话框退场（它的 widget 不再听这个 notifier）再释放。
    unawaited(route.completed.whenComplete(progress.dispose));
  }

  final FolderPick pick;
  try {
    pick = await storage.pickMusicFolder(
      extensions: scanExtensions == null ? null : await scanExtensions(),
      onProgress: (done, total) {
        progress.value = (done, total);
        showProgress();
      },
    );
  } on PlatformException catch (e) {
    await hideProgress();
    // iOS 复制到一半失败是 import_failed（StorageBridge.swift）；别的都是选择器本身打不开。
    _say(
        messenger,
        e.code == 'import_failed'
            ? yxTr('导入不了：{error}', {'error': e.message ?? e.code})
            : yxTr('打不开文件夹选择器：{error}', {'error': e.message ?? e.code}));
    return;
  }
  await hideProgress();

  switch (pick) {
    case FolderPicked(:final path):
      try {
        await addRoot(path);
        // iOS 是复制导入，报一下账；Android 只是登记了用户选的目录，没什么可报的。
        if (pick.isImport) _say(messenger, importSummaryMessage(pick));
      } on Object catch (e) {
        _say(messenger, yxTr('加不进来：{error}', {'error': e}));
      }
    case FolderPickRejected(:final message):
      _say(messenger, message);
    case FolderPickCancelled():
      break;
  }
}

/// iOS 导入完的提示语。
String importSummaryMessage(FolderPicked pick) {
  final imported = pick.imported ?? 0;
  final skipped = pick.skipped ?? 0;
  final failed = pick.failed ?? 0;
  final encrypted = pick.encrypted ?? 0;
  final text = StringBuffer();
  if (imported > 0 && skipped > 0) {
    text.write(yxTr(
      '已导入 {imported} 首（另有 {skipped} 首之前已经在音匣里），正在扫描。',
      {'imported': imported, 'skipped': skipped},
    ));
  } else if (imported > 0) {
    text.write(yxTr('已导入 {imported} 首，正在扫描。', {'imported': imported}));
  } else if (skipped > 0) {
    text.write(yxTr('这 {skipped} 首之前已经在音匣里了，没有新导入的歌。', {'skipped': skipped}));
  } else {
    text.write(yxTr('没有导入任何歌曲。'));
  }
  if (failed > 0) {
    text.write(yxTr('有 {failed} 个文件没拷成功，可以再导一次。', {'failed': failed}));
  }
  if (encrypted > 0) {
    text.write(yxTr(
      '另有 {encrypted} 个加密文件（.ncm / .mflac 这类）导入不了。',
      {'encrypted': encrypted},
    ));
  }
  return text.toString();
}

/// iOS 导入时的进度框。没有关闭按钮：导入只有一次机会拿到读取权，中途关掉的话
/// 已经拷了一半。
class _ImportProgressDialog extends StatelessWidget {
  const _ImportProgressDialog({required this.progress});

  final ValueListenable<(int, int)> progress;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(context.tr('导入音乐')),
      content: ValueListenableBuilder<(int, int)>(
        valueListenable: progress,
        builder: (context, value, _) {
          final (done, total) = value;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(context.tr('正在把歌复制进音匣，请稍等。')),
              const SizedBox(height: 12),
              LinearProgressIndicator(value: total == 0 ? null : done / total),
              if (total > 0) ...[
                const SizedBox(height: 8),
                Text('$done / $total'),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// 选个目录把诊断文件导出去（logs\ + crash\，见 diagnostics.dart）。
/// 用户取消静默返回。返回实际拷出的文件数——调用方想引导后续动作
/// （比如「还没日志可导」换个说法）时用得上，不想用就忽略。
Future<int> exportDiagnostics(BuildContext context, String dataDir) async {
  if (YxPlatform.isAndroid) return _shareDiagnostics(context, dataDir);
  if (YxPlatform.isIOS) {
    // 先把 messenger 拿在手里：下面要 await path_provider，之后不再用 context。
    final messenger = ScaffoldMessenger.maybeOf(context);
    final documents = await getApplicationDocumentsDirectory();
    return exportDiagnosticsToFiles(
      messenger,
      dataDir,
      '${documents.path}/Logs',
      share: AndroidStorage().shareFiles,
    );
  }
  final dest = await getDirectoryPath(confirmButtonText: context.tr('导出到这里'));
  if (dest == null) return 0; // 用户取消。
  final sep = YxPlatform.pathSeparator;
  final files = await exportLogs(
    logsDir: '$dataDir${sep}logs',
    crashDir: '$dataDir${sep}crash',
    destDir: dest,
  );
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(files.isEmpty
          ? context.tr('还没有可导出的日志文件。')
          : context.tr('已导出 {count} 个文件到「{dest}」。',
              {'count': files.length, 'dest': dest})),
    ));
  }
  return files.length;
}

/// iOS 版的导出（design.md §20.5）：file_selector 在 iOS 上没有目录选择器，
/// 数据目录又在 App 容器深处、「文件」App 里看不见。分两步：
/// ① 拷进 `Documents/Logs`（[destDir]，调用方给——要问 path_provider，用例给一个临时
/// 目录）——开了 UIFileSharingEnabled 之后它在「文件」App（我的 iPhone → 音匣）里看得见；
/// ② 把拷出来的文件交给系统分享面板（[share]，线上是 `AndroidStorage.shareFiles`，
/// 用例传假的）——发微信、发邮件、存网盘都由用户挑，面板关掉之后才回话。
///
/// ① 在 ② 之前做，所以分享面板打不开（抛 [PlatformException]）也不算白做：文件已经在
/// 「文件」App 里了，提示里带位置。覆盖上一次导出的文件，不清目录：用户可能还没来得及
/// 把上一份发走。[messenger] 用来报数；null（或者已经不在了）就只拷文件、只分享，不出
/// 提示。返回拷出来的文件数（和分享成没成无关）。
Future<int> exportDiagnosticsToFiles(
  ScaffoldMessengerState? messenger,
  String dataDir,
  String destDir, {
  required Future<void> Function(List<String> paths, {required String title})
      share,
}) async {
  final files = await exportLogs(
    logsDir: '$dataDir/logs',
    crashDir: '$dataDir/crash',
    destDir: destDir,
  );
  var shared = false;
  if (files.isNotEmpty) {
    try {
      // exportLogs 给的名字在 Windows 上是 crash\名字，拼路径时统一成 `/`。
      await share(
          [for (final f in files) '$destDir/${f.replaceAll('\\', '/')}'],
          title: yxTr('音匣日志'));
      shared = true;
    } on PlatformException {
      // 面板没弹出来：文件还在「文件」App 里，下面照这个说。
    }
  }
  if (messenger != null && messenger.mounted) {
    messenger.showSnackBar(SnackBar(
        content: Text(files.isEmpty
            ? yxTr('还没有可导出的日志文件。')
            : shared
                ? yxTr('日志也存了一份在{location}。', {'location': iosLogsInFiles})
                : yxTr(
                    '分享不出去，日志已经存在{location}。', {'location': iosLogsInFiles}))));
  }
  return files.length;
}

/// Android 版的导出：手机上没有「选个目录拷过去」，日志在 App 私有目录里
/// 用户也够不着。先拷进 `<dataDir>/log-export`（每次清空重来，FileProvider
/// 只开放这一个目录，见 res/xml/share_paths.xml），再弹系统分享面板——
/// 发微信、发邮件、存网盘都由用户挑。
Future<int> _shareDiagnostics(BuildContext context, String dataDir) async {
  final staging = Directory('$dataDir/log-export');
  if (staging.existsSync()) staging.deleteSync(recursive: true);
  final files = await exportLogs(
    logsDir: '$dataDir/logs',
    crashDir: '$dataDir/crash',
    destDir: staging.path,
  );
  if (files.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(context.tr('还没有可导出的日志文件。'))));
    }
    return 0;
  }
  try {
    await AndroidStorage().shareFiles(
      [for (final f in files) '${staging.path}/$f'],
      title: yxTr('音匣日志'),
    );
  } on PlatformException catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
              context.tr('分享不出去：{error}', {'error': e.message ?? e.code}))));
    }
    return 0;
  }
  return files.length;
}
