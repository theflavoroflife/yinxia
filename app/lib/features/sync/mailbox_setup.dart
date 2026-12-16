// 创建 / 加入 / 退出同步库（design.md §19.10.3）。向导（设置页）点「完成」时
// 调这里的三个方法；密钥和 library.json 的落点见 data/mailbox_key_store.dart。
//
// 创建：核心造库 → library.json 写到每个勾选的位置（有一个写不成就把刚写的
// 撤掉、报错）→ 密钥进安全存储并交给核心 → 切到网盘模式。
// 加入：从任一位置读 library.json → 口令解开 → 同上。口令错返回 false。
// 新增同步位置：那里没有 library.json 就把本机存的那份铺过去；有另一个库的
// 就不动（设置页据 libraryId 提示）。
import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../app_version.dart';
import '../../config/app_config.dart';
import 'data/mailbox_key_store.dart';
import 'data/mailbox_repository.dart';
import 'mailbox_files.dart';
import 'mailbox_layout.dart';
import 'mailbox_locations.dart';

class MailboxSetupException implements Exception {
  const MailboxSetupException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 设置向导和设置卡用到的几个操作。抽成接口只为用例能换成不碰网的。
abstract interface class MailboxSetupApi {
  /// 本机存的那份 library.json（往新位置铺用）；没加入过为 null。
  Future<String?> currentLibraryJson();

  /// 看一个位置上有没有 library.json；没有为 null，连不上抛 StorageException。
  Future<String?> libraryJsonAt(SyncLocation location);

  Future<String> create(String passphrase, List<SyncLocation> locations);

  /// 返回 false = 口令不对。
  Future<bool> join(String passphrase, List<SyncLocation> locations);

  /// 往还没有 library.json 的位置铺本机这份，返回没铺成的。
  Future<List<SyncLocation>> propagateLibraryJson(List<SyncLocation> locations);

  Future<void> leave();
}

class MailboxSetup implements MailboxSetupApi {
  MailboxSetup({
    required MailboxRepository repo,
    required MailboxKeyStore keys,
    required AppConfig config,
  })  : _repo = repo,
        _keys = keys,
        _config = config;

  final MailboxRepository _repo;
  final MailboxKeyStore _keys;
  final AppConfig _config;

  /// 位置上的 library.json；没有为 null。连不上抛 StorageException。
  static Future<String?> readLibraryJson(SyncLocation location) async {
    final bytes = await readRemoteFileIfExists(
        location.provider!, MailboxLayout.libraryJson(location.home));
    return bytes == null ? null : String.fromCharCodes(bytes);
  }

  static Future<void> writeLibraryJson(
      SyncLocation location, String libraryJson) async {
    await writeRemoteText(location.provider!,
        dir: '${location.home}/v1', name: 'library.json', text: libraryJson);
  }

  /// library.json 里的 `libraryId`（明文，不用口令）；不是合法的库描述为 null。
  static String? libraryIdOf(String libraryJson) {
    try {
      final obj = jsonDecode(libraryJson);
      return obj is Map<String, dynamic> ? obj['libraryId'] as String? : null;
    } on FormatException {
      return null;
    }
  }

  /// 新建同步库，返回 libraryId。口令至少 8 位（核心也会查）。
  @override
  Future<String> create(String passphrase, List<SyncLocation> locations) async {
    if (locations.isEmpty) {
      throw MailboxSetupException(yxTr('至少选择一个同步位置'));
    }
    final created = await _repo.createLibrary(passphrase);
    final written = <SyncLocation>[];
    try {
      for (final loc in locations) {
        await writeLibraryJson(loc, created.libraryJson);
        written.add(loc);
      }
    } on Object catch (e) {
      // 有一处写不成就别留半套：撤掉已经铺出去的，密钥不存，核心不切。
      for (final loc in written) {
        try {
          await loc.provider!.delete(MailboxLayout.libraryJson(loc.home));
        } on Object {
          // 尽力而为。
        }
      }
      throw MailboxSetupException(yxTr(
        '同步库描述写不到「{name}」：{error}',
        {'name': _failedName(written, locations), 'error': e},
      ));
    }
    await _install(StoredMailboxKey(
      libraryId: created.libraryId,
      key: created.key,
      libraryJson: created.libraryJson,
    ));
    return created.libraryId;
  }

  static String _failedName(
      List<SyncLocation> written, List<SyncLocation> all) {
    for (final loc in all) {
      if (!written.contains(loc)) return loc.displayName;
    }
    return all.last.displayName;
  }

  /// 加入位置上已有的同步库。返回 false = 口令不对。
  @override
  Future<bool> join(String passphrase, List<SyncLocation> locations) async {
    if (locations.isEmpty) {
      throw MailboxSetupException(yxTr('至少选择一个同步位置'));
    }
    String? libraryJson;
    Object? firstError;
    for (final loc in locations) {
      try {
        libraryJson ??= await readLibraryJson(loc);
      } on Object catch (e) {
        firstError ??= e;
      }
    }
    if (libraryJson == null) {
      throw MailboxSetupException(
        firstError == null
            ? yxTr('所选位置上没有找到同步库')
            : yxTr('所选位置上没有找到同步库（{error}）', {'error': firstError}),
      );
    }
    final unlocked = await _repo.unlockLibrary(libraryJson, passphrase);
    if (!unlocked.ok || unlocked.key == null) return false;
    await _install(StoredMailboxKey(
      libraryId: unlocked.libraryId,
      key: unlocked.key!,
      libraryJson: libraryJson,
    ));
    return true;
  }

  Future<void> _install(StoredMailboxKey key) async {
    await _keys.write(key);
    await _repo.setKey(
        key: key.key, libraryId: key.libraryId, appVersion: appVersion);
    if (_config.syncMode != SyncMode.mailbox) {
      _config.syncMode = SyncMode.mailbox;
    }
    _config.syncLastSyncAt = 0;
    await _config.save();
  }

  /// 退出同步库：密钥从核心和安全存储里清掉，切回「不同步」。位置上的文件不动
  /// （别的设备还在用）；本机自己的目录由设置页的「清理本机留下的同步数据」
  /// 来删（mailbox_cleanup.dart），所以这里把「清理过」的标记清回去。
  @override
  Future<void> leave() async {
    await _repo.clearKey();
    await _keys.clear();
    if (_config.syncMode == SyncMode.mailbox) _config.syncMode = SyncMode.off;
    _config.syncLastSyncAt = 0;
    _config.syncLeftoverCleaned = false;
    await _config.save();
  }

  /// 本机存的那份 library.json（往新位置铺用）；没加入过为 null。
  @override
  Future<String?> currentLibraryJson() async =>
      (await _keys.read())?.libraryJson;

  /// 看一个位置上有没有 library.json。向导用它决定「创建」还是「加入」；
  /// 做成实例方法是为了用例能换成不碰网的。
  @override
  Future<String?> libraryJsonAt(SyncLocation location) =>
      readLibraryJson(location);

  /// 往还没有 library.json 的位置铺本机这份（新增同步位置、或加入之后把
  /// 剩下的位置补齐）。位置上已经是**另一个**库的不动，原样返回给调用方
  /// 提示；连不上的也返回（不动它，之后每轮同步会再报）。返回没铺成的。
  @override
  Future<List<SyncLocation>> propagateLibraryJson(
      List<SyncLocation> locations) async {
    final mine = await currentLibraryJson();
    final myId = mine == null ? null : libraryIdOf(mine);
    final failed = <SyncLocation>[];
    for (final loc in locations) {
      try {
        final existing = await libraryJsonAt(loc);
        if (existing != null) {
          if (libraryIdOf(existing) != myId) failed.add(loc);
          continue;
        }
        if (mine == null) {
          failed.add(loc);
          continue;
        }
        await writeLibraryJson(loc, mine);
      } on Object {
        failed.add(loc);
      }
    }
    return failed;
  }
}
