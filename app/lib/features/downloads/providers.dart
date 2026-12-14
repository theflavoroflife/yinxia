// 下载页（§7.2）的 Riverpod 层。
//
// 队列真相在核心的 `downloads` 表里（download_repository 文件头），这边只
// 做两件事：仓库 provider，和「事件到了 → 列表重查」的失效触发。
//
// 失效触发不是 provider 内置的：download.progress / done / error 三个事件
// 是 NativeCallable 端口消息（§15.7 陷阱 3），订阅挂在 provider 里意味着
// 「没页面看着的下载」没人刷新——反正下载页要的就是过程中的进度，订阅
// 放页面层（DownloadsPage 的 initState），页开着重查、页关了重开时 list()
// 一次拿全量，两头都覆盖。
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart';
import '../../core/models/download.dart';
import '../../core/models/json.dart' show asString;
import '../../platform/android_storage.dart' show meteredNetworkProvider;
import '../../platform/yx_platform.dart';
import '../library/providers.dart';
import '../settings/providers.dart' show appInfoProvider;
import '../sources/providers.dart';
import 'data/download_repository.dart';
import 'library_track_download.dart';
import 'saved_downloads.dart';

final downloadRepositoryProvider = Provider<DownloadRepository>(
  (ref) => DownloadRepository(ref.watch(coreClientProvider)),
);

/// 任务列表，最近入队在前。invalidate 就重查：下载页对事件做的全部反应
/// 就是这一个动作（progress 事件核心侧已节流 250ms，不会刷出风暴）。
///
/// autoDispose 的存活跟着「有没有页面在 watch」走；重进页面重建时顺带
/// 把退出期间的落库状态收进来。limit 500 是核心允许的上限。
final downloadsProvider = FutureProvider.autoDispose<List<DownloadTask>>(
  (ref) => ref.watch(downloadRepositoryProvider).list(limit: 500),
);

/// 启动配置（§6.5 的 start 栅栏）的结果。main 里那一次 configure 之后
/// 顺带写进来，设置页据此读「实际生效」的那一份（并发度会被核心夹断，
/// 回显可能和发出的不一样——DownloadSettings.concurrency 的注释）。
///
/// 启动失败/核心没起来时是 AsyncError，设置页把它显示出来而不是装作
/// 默认值都在。
final downloadSettingsProvider = FutureProvider<DownloadSettings>(
  (ref) => throw StateError(
    'downloadSettingsProvider 没有 override：main 启动时 configure 完注入。',
  ),
);

/// 唱盘页下载的账本（saved_downloads.dart）。文件在数据目录下——数据目录问
/// 核心的 app.info，和日志 / 歌词缓存同一个来路，所以是异步解析、第一次
/// 用到才算。
final savedDownloadStoreProvider = Provider<SavedDownloadStore>((ref) {
  return SavedDownloadStore(() async {
    final info = await ref.read(appInfoProvider.future);
    final dataDir = asString(info['dataDir']);
    return File('$dataDir${YxPlatform.pathSeparator}saved-downloads.json');
  });
});

/// 账上的条目。store 在 provider 之外被写（唱盘页下载、下载页删除），写完
/// 自己 invalidate——和 favorite.* / playlist.* 那些 FFI 同一个规矩。
final savedDownloadsProvider = FutureProvider.autoDispose<List<SavedDownload>>(
  (ref) => ref.watch(savedDownloadStoreProvider).all(),
);

/// 曲库远程文件通过各自的存储授权下载，落到同一个普通下载目录。
final libraryTrackDownloadProvider = Provider<LibraryTrackDownload>((ref) {
  return LibraryTrackDownload(
    store: ref.watch(savedDownloadStoreProvider),
    directory: () async =>
        (await ref.read(downloadSettingsProvider.future)).dir,
    cachedFile: (track) async {
      try {
        return await (await ref.read(offlineCacheProvider.future))
            .cachedFile(track);
      } on Object {
        // 缓存不可用时直接走远程源，下载目录可能在另一个磁盘上。
        return null;
      }
    },
    remoteFile: ref.read(trackResolverProvider).remoteFile,
    // 只在手机上拦：[meteredNetworkProvider] 在别的平台恒回「不计费」。
    wifiOnlyBlocked: () async =>
        ref.read(appConfigProvider).downloadWifiOnly &&
        await ref.read(meteredNetworkProvider)(),
  );
});
