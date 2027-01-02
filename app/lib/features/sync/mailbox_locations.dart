// 投递箱的「同步位置」（design.md §19.2 #9 / §19.10.1）：哪个账号的哪个目录
// 放同步数据。引擎只认 [SyncLocationSource] 给出来的列表，不关心账号是怎么
// 来的——用例换成内存里的假网盘。
import 'package:flutter/foundation.dart' show debugPrint;

import '../../core/models/account.dart';
import '../sources/account_repository.dart';
import '../sources/storage_provider.dart';
import 'mailbox_layout.dart';

class SyncLocation {
  const SyncLocation({
    required this.id,
    required this.displayName,
    required this.kind,
    required this.config,
    this.provider,
    this.useForSync = true,
  });

  /// 账号 id。它同时是核心里发布进度的键（`sync.pubCursor {accountId}`）。
  final String id;

  final String displayName;

  /// `webdav` / `gdrive`。
  final String kind;

  /// `accounts.config` 里的非机密部分（WebDAV 的 `syncHome` 在这里）。
  final Map<String, dynamic> config;

  /// 这个账号的连接；没授权时为 null——位置照样列出来，这一轮记成失败。
  final StorageProvider? provider;

  /// 账号上「用作同步位置」的开关（向导列出全部账号时才有意义：引擎拿到的
  /// 列表里都是 true）。
  final bool useForSync;

  /// 同步数据所在的目录（相对账号根）。
  String get home => MailboxLayout.syncHome(config, kind);

  /// 现在能不能往这里写（没授权、或者网盘本身只读都不能）。
  bool get writable => provider?.caps.canWrite ?? false;
}

abstract interface class SyncLocationSource {
  /// [includeUnused] 为真时把没勾「用于同步」的账号也列出来（向导选位置用）。
  Future<List<SyncLocation>> locations({bool includeUnused = false});
}

/// 生产环境：所有勾了「用于同步」的账号（[includeUnused] 为真时全部账号都给），
/// 按账号列表的顺序——这个顺序就是拉取时「按账号优先级」的优先级：先加的
/// 账号先用。
class AccountSyncLocations implements SyncLocationSource {
  AccountSyncLocations(this._accounts);

  final AccountRepository _accounts;

  @override
  Future<List<SyncLocation>> locations({bool includeUnused = false}) async {
    final out = <SyncLocation>[];
    for (final account in await _accounts.list()) {
      // 群晖 QuickConnect 是只读音乐源；iCloud Drive 书签仅限本机 iOS，均不能作为跨平台同步位置。
      if (account.kind == 'synology' || account.kind == 'icloud') continue;
      if (!account.useForSync && !includeUnused) continue;
      out.add(await locationFor(account));
    }
    return out;
  }

  Future<SyncLocation> locationFor(StorageAccount account) async {
    StorageProvider? provider;
    try {
      provider = await _accounts.providerFor(account.id);
    } on StorageException catch (e) {
      debugPrint('同步位置「${account.displayName}」暂时连不上：${e.message}');
    }
    return SyncLocation(
      id: account.id,
      displayName: account.displayName,
      kind: account.kind,
      config: account.config,
      provider: provider,
      useForSync: account.useForSync,
    );
  }
}
