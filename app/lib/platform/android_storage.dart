// Android 选音乐目录（design.md §18.8）。原生一半在
// android/app/src/main/kotlin/.../StorageBridge.kt，通道 `yinxia/storage`：
//   pickMusicFolder         → null（取消）| {uri, path}
//                             path 是 SAF 树 URI 还原出的真实路径，还原不了
//                             （U 盘、云盘等非本机存储的提供者）时为 null
//   requestAudioPermission  → bool
//   shareFiles              → bool（导出日志走系统分享面板）
//   requestExportPermission → bool（FR-3.8 导出；10+ 恒 true）
//   exportToMusic           → bool（拷进公共 Music/Yinxia，§18.12；false = 已存在）
//   isMeteredNetwork        → bool（计费网络，仅 Wi-Fi 下载用）
// 拿到真实路径 + 音频读取权限后，核心按桌面那一套 walk / 读标签，mpv 按路径
// 播——不需要 content:// 那条 fd 路线。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 选目录的结局。
sealed class FolderPick {
  const FolderPick();
}

/// 用户在选择器里点了返回。
class FolderPickCancelled extends FolderPick {
  const FolderPickCancelled();
}

/// 选到了能按路径读的目录。
class FolderPicked extends FolderPick {
  const FolderPicked(this.path);
  final String path;
}

/// 选了，但用不了：[message] 直接给用户看。
class FolderPickRejected extends FolderPick {
  const FolderPickRejected(this.message);
  final String message;
}

class AndroidStorage {
  AndroidStorage({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('yinxia/storage');

  final MethodChannel _channel;

  /// 先要音频读取权限（没有它真实路径下 walk 出来是空的），再弹 SAF 选择器。
  Future<FolderPick> pickMusicFolder() async {
    final granted =
        await _channel.invokeMethod<bool>('requestAudioPermission') ?? false;
    if (!granted) {
      return const FolderPickRejected('没有读取音频的权限，音匣读不到这个文件夹里的歌。'
          '可以到系统设置 → 应用 → 音匣 → 权限里打开「音乐和音频」。');
    }
    final picked =
        await _channel.invokeMapMethod<String, Object?>('pickMusicFolder');
    if (picked == null) return const FolderPickCancelled();
    final path = picked['path'];
    if (path is! String || path.isEmpty) {
      return const FolderPickRejected('暂时只支持手机自带存储和 SD 卡上的文件夹。');
    }
    return FolderPicked(path);
  }

  /// 把 [paths]（必须在 `<filesDir>/log-export/` 下，share_paths.xml）交给
  /// 系统分享面板。面板弹出来就算成功——用户最后发没发出去 App 不知道。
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
}

final androidStorageProvider =
    Provider<AndroidStorage>((_) => AndroidStorage());

/// 「现在是不是计费网络」（§18.9 仅 Wi-Fi 下载）。只有 Android 去问，别的平台
/// 恒 false。函数而不是值：每次点下载现问，网络随时在变。用例 override。
final meteredNetworkProvider = Provider<Future<bool> Function()>((ref) {
  if (!Platform.isAndroid) return () async => false;
  return ref.read(androidStorageProvider).isMeteredNetwork;
});
