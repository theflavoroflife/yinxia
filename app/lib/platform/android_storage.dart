// 手机上（Android / iOS）选音乐目录（design.md §18.8、§20.5）。类名是「Android」
// 是因为它先为 Android 写的；iOS 那一半走同一个通道、同一套调用。原生端在
// android/app/src/main/kotlin/.../StorageBridge.kt 和 ios/Runner/StorageBridge.swift，
// 通道 `yinxia/storage`：
//   requestAudioPermission  → bool（Android 的音频读取权限；iOS 恒 true——没有这项
//                             权限，用户在「文件」App 里选了哪个文件夹哪个就读得到）
//   pickMusicFolder         → null（取消）| {uri, path, …}
//                             Android：path 是 SAF 树 URI 还原出的真实路径，还原不了
//                             （U 盘、云盘等非本机存储的提供者）时为 null。
//                             iOS：弹的是「文件」App 的文件夹选择器，原生把里面的歌
//                             **复制**进 App（Documents/Music/<文件夹名>），path 是
//                             复制出来的那个目录；另带这次导入的账 {copied, skipped,
//                             failed, encrypted, total}。
//   importProgress          原生 → Dart：{done, total}。iOS 复制期间每拷完一个文件
//                             发一次（Android 不发）。
//   shareFiles              → bool（导出日志走系统分享面板；Android、iOS 都有）
//   requestExportPermission → bool（FR-3.8 导出；10+ 恒 true）
//   exportToMusic           → bool（拷进公共 Music/Yinxia，§18.12；false = 已存在）
//   isMeteredNetwork        → bool（计费网络，仅 Wi-Fi 下载用；Android、iOS 都有）
// Android 拿到真实路径 + 音频读取权限后，核心按桌面那一套 walk / 读标签，mpv 按
// 路径播——不需要 content:// 那条 fd 路线。iOS 的沙盒里读不到别的 App 的文件夹，
// 所以只能复制一份进来。
library;

import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'yx_platform.dart';

/// 选目录的结局。
sealed class FolderPick {
  const FolderPick();
}

/// 用户在选择器里点了返回。
class FolderPickCancelled extends FolderPick {
  const FolderPickCancelled();
}

/// 选到了能按路径读的目录。iOS 上是「从『文件』App 复制进 App 的那个目录」，带
/// 这次导入的账；Android 的选择器不带账（都是 null）。
class FolderPicked extends FolderPick {
  const FolderPicked(
    this.path, {
    this.imported,
    this.skipped,
    this.failed,
    this.encrypted,
  });

  final String path;

  /// iOS：这次新拷进来的曲目数。
  final int? imported;

  /// iOS：App 里已经有同名同大小的文件、没重拷的曲目数。
  final int? skipped;

  /// iOS：拷失败的文件数（含歌词、封面）。
  final int? failed;

  /// iOS：导入不了的加密文件（.ncm / .mflac 这类）个数。
  final int? encrypted;

  /// 是不是 iOS 那种「复制导入」的结果。
  bool get isImport => imported != null;
}

/// 选了，但用不了：[message] 直接给用户看。
class FolderPickRejected extends FolderPick {
  const FolderPickRejected(this.message);
  final String message;
}

/// Android / iOS 共用的手机存储桥（类名见文件头）。
class AndroidStorage {
  AndroidStorage({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('yinxia/storage') {
    _channel.setMethodCallHandler(_onNativeCall);
  }

  final MethodChannel _channel;
  final _importProgress = StreamController<(int, int)>.broadcast();

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method != 'importProgress') return;
    final args = call.arguments;
    if (args is! Map) return;
    _importProgress
        .add((args['done'] as int? ?? 0, args['total'] as int? ?? 0));
  }

  /// 先要音频读取权限（没有它真实路径下 walk 出来是空的），再弹选择器。
  ///
  /// iOS 上选完之后原生要把歌复制进 App，要一阵子：[onProgress] 每拷完一个文件
  /// 回一次（done, total）。[extensions] 是核心认的音频扩展名
  /// （library.scan.extensions），原生照它决定哪些文件要拷——iOS 上一定要传，
  /// 不传的话只会拷歌词和封面。这两样 Android 用不到，传了也没关系。
  Future<FolderPick> pickMusicFolder({
    List<String>? extensions,
    void Function(int done, int total)? onProgress,
  }) async {
    final granted =
        await _channel.invokeMethod<bool>('requestAudioPermission') ?? false;
    if (!granted) {
      return FolderPickRejected(yxTr('没有读取音频的权限，音匣读不到这个文件夹里的歌。'
          '可以到系统设置 → 应用 → 音匣 → 权限里打开「音乐和音频」。'));
    }
    final subscription = onProgress == null
        ? null
        : _importProgress.stream.listen((p) => onProgress(p.$1, p.$2));
    final Map<String, Object?>? picked;
    try {
      picked =
          await _channel.invokeMapMethod<String, Object?>('pickMusicFolder', {
        if (extensions != null) 'extensions': extensions,
      });
    } finally {
      await subscription?.cancel();
    }
    if (picked == null) return const FolderPickCancelled();
    final path = picked['path'];
    if (path is! String || path.isEmpty) {
      return FolderPickRejected(yxTr('暂时只支持手机自带存储和 SD 卡上的文件夹。'));
    }
    // iOS：源文件夹里一首歌都没有就不算导入（原生已经把它顺手建出来的空目录收掉）。
    if (picked['total'] == 0) {
      final encrypted = picked['encrypted'] as int? ?? 0;
      return FolderPickRejected(encrypted > 0
          ? yxTr(
              '这个文件夹里有 {n} 个加密文件（.ncm / .mflac 这类），音匣导入不了。', {'n': encrypted})
          : yxTr('这个文件夹里没有能导入的歌。'));
    }
    // picked 是可空的局部变量，闭包里不保留提升，所以把表当参数传进去。
    int? count(Map<String, Object?> table, String key) {
      final value = table[key];
      return value is int ? value : null;
    }

    return FolderPicked(
      path,
      imported: count(picked, 'copied'),
      skipped: count(picked, 'skipped'),
      failed: count(picked, 'failed'),
      encrypted: count(picked, 'encrypted'),
    );
  }

  /// 把 [paths] 交给系统分享面板。Android：必须在 `<filesDir>/log-export/` 下
  /// （share_paths.xml），面板弹出来就算成功——用户最后发没发出去 App 不知道。
  /// iOS：必须在 App 的 Documents 或临时目录下（StorageState.swift 的 ShareRequest），
  /// **面板关掉之后**才回话，所以调用方等它回来再出提示，提示不会被面板盖住
  /// （design.md §20.5）。两端的错误码相同：`bad_args`（一个文件都没给）、`bad_path`
  /// （路径不在允许的目录里）。
  Future<void> shareFiles(List<String> paths, {required String title}) =>
      _channel
          .invokeMethod<bool>('shareFiles', {'paths': paths, 'title': title});

  /// FR-3.8 导出要的写权限：10+ 走 MediaStore 恒 true，9 及以下弹
  /// WRITE_EXTERNAL_STORAGE。
  Future<bool> requestExportPermission() async =>
      await _channel.invokeMethod<bool>('requestExportPermission') ?? false;

  /// 把 [source] 拷进公共 `Music/Yinxia/<relativeDir>/<fileName>`（§18.12）。
  /// false = 那儿已有同名同大小的文件；失败抛 [PlatformException]。
  Future<bool> exportToMusic(
          String source, String relativeDir, String fileName) async =>
      await _channel.invokeMethod<bool>('exportToMusic', {
        'source': source,
        'relativeDir': relativeDir,
        'fileName': fileName,
      }) ??
      false;

  /// 当前网络是不是计费的（移动数据、手机热点；§18.9 仅 Wi-Fi 下载）。
  /// 问不出来（没有原生端、没网）一律当不计费——拦错了比漏拦更烦人，
  /// 没网时下载本身也会以 network 失败。
  Future<bool> isMeteredNetwork() async {
    try {
      return await _channel.invokeMethod<bool>('isMeteredNetwork') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 调用系统自带硬件/原生编解码器（Android MediaCodec / iOS AVFoundation）
  /// 将音频文件转码为 AAC-LC `.m4a`，无需随包携带 FFmpeg。
  Future<void> transcodeToAac({
    required String inputPath,
    required String outputPath,
    int bitrate = 192000,
  }) async {
    final ok = await _channel.invokeMethod<bool>('transcodeToAac', {
      'input': inputPath,
      'output': outputPath,
      'bitrate': bitrate,
    });
    if (ok != true) {
      throw StateError(yxTr('系统音频转码未完成'));
    }
  }
}

final androidStorageProvider =
    Provider<AndroidStorage>((_) => AndroidStorage());

/// 「现在是不是计费网络」（§18.9 仅 Wi-Fi 下载）。Android 和 iOS 去问原生（各有
/// 实现），别的平台恒 false。函数而不是值：每次点下载现问，网络随时在变。用例 override。
final meteredNetworkProvider = Provider<Future<bool> Function()>((ref) {
  if (!YxPlatform.isAndroid && !YxPlatform.isIOS) return () async => false;
  return ref.read(androidStorageProvider).isMeteredNetwork;
});
