// design.md §19.10.1：同步位置上的目录布局和文件名。
//
// 这一层只做字符串——拼路径、认文件名。不碰 provider，不碰核心：两边说的
// 都得是同一种「话」，所以单独放在一个没有任何依赖的文件里，用例也只用
// 字符串就能覆盖。
//
//   <syncHome>/v1/library.json                      明文的同步库描述（§19.10.3）
//   <syncHome>/v1/lib-<libraryId>/devices/<deviceId>/seg-<from>-<to>.yxs
//                                                     snap-<upTo>.yxs
//                                                     device.yxs / cursors.yxs
//
// 路径一律是**相对账号根**的正斜杠路径（StorageProvider 的约定）。序号补零到
// 12 位，字典序 = 数值序；列目录时既不认识、也不是临时文件（`*.tmp-*`）的名字
// 一律当不存在——别的版本写的东西、别人放的东西都不该挡住同步。
library;

class MailboxLayout {
  MailboxLayout._();

  /// WebDAV 账号没配 `syncHome` 时的缺省值（相对 baseUrl）。
  static const defaultSyncHome = '.yinxia-sync';

  /// Google Drive 的同步位置：应用专用隐藏目录 appDataFolder 下的这一层。第一段
  /// `appDataFolder` 是 GoogleDriveProvider 认的「应用数据目录」标记（那边的
  /// 路径第一段本来是文件夹 id），不是用户能改的。
  static const googleSyncHome = 'appDataFolder/yinxia-sync';

  /// 百度网盘的同步位置：应用目录 `/apps/<应用名>` 下的这一层（§19.5.3）。
  /// 不带点——网盘客户端里看不见隐藏目录的约定，带了点反而像系统文件。
  static const baiduSyncHome = 'yinxia-sync';

  static const deviceMeta = 'device.yxs';
  static const cursorsMeta = 'cursors.yxs';

  /// 静态网页端（design.md §24.2）用的远程曲库快照：原生端同步到 Google Drive
  /// 时顺手把该账号下的 Drive 根和曲目加密写进来，老版本列目录自动忽略它。
  static const catalogMeta = 'catalog.yxs';

  /// `library.json` 所在的目录（相对账号根）。[accountConfig] 是 `accounts.config`
  /// 里的非机密部分：WebDAV 可以用 `syncHome` 改位置，别的种类不认这个键。
  static String syncHome(Map<String, dynamic> accountConfig, String kind) {
    if (kind == 'gdrive') return googleSyncHome;
    if (kind == 'baidu') return baiduSyncHome;
    final custom = accountConfig['syncHome'];
    if (custom is String && custom.isNotEmpty) return _trimSlashes(custom);
    return defaultSyncHome;
  }

  /// 同步数据所在的目录（相对账号根）：里面是 library.json 和各个 `lib-<id>/`。
  static String v1Dir(String syncHome) => '$syncHome/v1';

  static String libraryJson(String syncHome) =>
      '${v1Dir(syncHome)}/library.json';

  static String libraryDir(String syncHome, String libraryId) =>
      '${v1Dir(syncHome)}/lib-$libraryId';

  static String devicesDir(String libraryDir) => '$libraryDir/devices';

  static String deviceDir(String libraryDir, String deviceId) =>
      '$libraryDir/devices/$deviceId';

  static final _segment = RegExp(r'^seg-(\d{12,})-(\d{12,})\.yxs$');
  static final _snapshot = RegExp(r'^snap-(\d{12,})\.yxs$');

  /// `seg-<from>-<to>.yxs` → `{from, to}`；不是分段（含临时文件、别的文件）为 null。
  static ({int from, int to})? parseSegment(String name) {
    final m = _segment.firstMatch(name);
    if (m == null) return null;
    final from = int.tryParse(m.group(1)!);
    final to = int.tryParse(m.group(2)!);
    if (from == null || to == null || from > to) return null;
    return (from: from, to: to);
  }

  /// `snap-<upTo>.yxs` → upTo；不是快照为 null。
  static int? parseSnapshot(String name) {
    final m = _snapshot.firstMatch(name);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  static final _libraryDir = RegExp(r'^lib-(.+)$');

  /// `lib-<libraryId>` → libraryId；不是同步库的目录为 null。
  static String? libraryIdOfDir(String name) {
    return _libraryDir.firstMatch(name)?.group(1);
  }

  /// 列目录拿到的条目路径是 `<dir>/<name>`；去掉目录前缀，剩下文件名。
  /// 条目不在 [dir] 下（不该发生）或名字为空时返回 null，调用方当作不认识。
  static String? nameOf(String dir, String entryPath) {
    if (!entryPath.startsWith('$dir/')) return null;
    final name = entryPath.substring(dir.length + 1);
    return name.isEmpty || name.contains('/') ? null : name;
  }

  static String _trimSlashes(String value) =>
      value.replaceAll(RegExp(r'^/+|/+$'), '').replaceAll(RegExp(r'/+'), '/');
}
