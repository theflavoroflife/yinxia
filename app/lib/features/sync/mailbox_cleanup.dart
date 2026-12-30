// 清理同步位置上的旧同步数据（design.md §19.10.3「重新创建」/ §19.14「清理旧同步
// 数据」）。
//
// 两类东西可以删，别的都不碰（library.json、v1/ 本身、不认识的目录）：
//   · **以前的同步库**整个目录 `v1/lib-<旧id>/`：重新创建同步库之后留下的，旧库的
//     口令已经不要了。只在「这个位置上的 library.json 不再指向它」时整个删——
//     library.json 还指着它，说明那里仍是那个库的地盘，别的设备可能还在用。
//   · **本机自己的设备目录** `v1/lib-<id>/devices/<本机的 id>`：退出同步之后留下的
//     （不删的话，其他设备的列表里会一直列着本机）。别人的目录不动。
// 先扫出来给用户看（[scanMailboxCleanup]），确认后再删（[runMailboxCleanup]）。
// 三个真网盘的 `delete` 都是给一个目录整棵删；删完再查一遍，没删干净就从里往外
// 逐个删。
import 'package:yinxia/l10n/yx_l10n.dart';

import '../sources/storage_provider.dart';
import 'data/mailbox_repository.dart';
import 'mailbox_files.dart';
import 'mailbox_layout.dart';
import 'mailbox_locations.dart';
import 'mailbox_setup.dart';

enum CleanupTargetKind { oldLibrary, ownDeviceDirs }

/// 一个要删的东西。
class CleanupTarget {
  const CleanupTarget({
    required this.kind,
    required this.accountId,
    required this.displayName,
    required this.libraryId,
    required this.paths,
    required this.provider,
    this.deviceCount = 0,
  });

  final CleanupTargetKind kind;

  /// 同步位置（账号）的 id 和名字。
  final String accountId;
  final String displayName;

  /// 这些目录属于哪个同步库。
  final String libraryId;

  /// 要删掉的目录（相对账号根）：以前的同步库是它的 lib 目录，本机的是每个设备目录。
  final List<String> paths;

  final StorageProvider provider;

  /// 以前的同步库：里面有几台设备的数据。本机的就是 [paths] 的条数。
  final int deviceCount;
}

/// 一个同步位置这次没检查成 / 没删干净。[reason] 是接在「<位置>」后面说的那半句
/// （「这次没法检查：网盘离线」「没删掉：…」）。
class CleanupSkip {
  const CleanupSkip({required this.displayName, required this.reason});

  final String displayName;
  final String reason;

  /// 「「客厅NAS」这次没法检查：网盘离线」。
  String get text =>
      yxTr('「{name}」{reason}', {'name': displayName, 'reason': reason});
}

class CleanupPlan {
  const CleanupPlan({
    required this.targets,
    required this.skipped,
    this.clearsPublishCursors = false,
  });

  final List<CleanupTarget> targets;
  final List<CleanupSkip> skipped;

  /// 删的里面有本机在「最后加入的那个库」里的目录（退出同步之后清理）。这时要把
  /// 本机的发布进度一起清零：不清的话，以后重新加入同一个库，核心以为自己已经
  /// 发过的那一段还在，其实已经删掉了。
  final bool clearsPublishCursors;

  bool get isEmpty => targets.isEmpty;
}

class CleanupReport {
  const CleanupReport({required this.deleted, required this.failed});

  /// 删掉的目录数。
  final int deleted;

  /// 没删干净的。
  final List<CleanupSkip> failed;

  bool get clean => failed.isEmpty;
}

/// 扫一遍所有账号（包括没勾「用作同步位置」的——旧数据可能留在后来不用的账号上）。
/// 连不上、没授权的位置进 [CleanupPlan.skipped]，不影响别的位置。
Future<CleanupPlan> scanMailboxCleanup({
  required List<SyncLocation> locations,
  required String myLibraryId,
  required Set<String> myDeviceIds,
  required bool hasKey,
}) async {
  final targets = <CleanupTarget>[];
  final skipped = <CleanupSkip>[];
  for (final loc in locations) {
    final unusable = _unusableReason(loc);
    if (unusable != null) {
      skipped.add(CleanupSkip(
          displayName: loc.displayName,
          reason: yxTr('这次没法检查：{reason}', {'reason': unusable})));
      continue;
    }
    final provider = loc.provider!;
    final v1 = MailboxLayout.v1Dir(loc.home);
    final List<RemoteEntry> entries;
    String? manifestId;
    try {
      entries = await listMailboxDir(provider, v1);
      final manifest = await MailboxSetup.readLibraryJson(loc);
      manifestId = manifest == null ? null : MailboxSetup.libraryIdOf(manifest);
    } on Object catch (e) {
      skipped.add(CleanupSkip(
          displayName: loc.displayName,
          reason: yxTr('这次没法检查：{reason}', {'reason': _describe(e)})));
      continue;
    }
    for (final entry in entries) {
      if (!entry.isDir) continue;
      final name = MailboxLayout.nameOf(v1, entry.path);
      final libraryId =
          name == null ? null : MailboxLayout.libraryIdOfDir(name);
      // 不认识的目录（不是 lib- 开头、别人放的东西）不碰。
      if (libraryId == null) continue;
      final isMine = libraryId == myLibraryId;
      // 本机正在用的库。
      if (isMine && hasKey) continue;

      final libDir = MailboxLayout.libraryDir(loc.home, libraryId);
      if (!isMine && manifestId != libraryId) {
        // 以前的同步库：这里已经不是它的地盘了，整个删。
        var devices = 0;
        try {
          devices =
              (await listMailboxDir(provider, MailboxLayout.devicesDir(libDir)))
                  .where((d) => d.isDir)
                  .length;
        } on Object {
          // 数不出来不影响删，只是清单里少一个数。
        }
        targets.add(CleanupTarget(
          kind: CleanupTargetKind.oldLibrary,
          accountId: loc.id,
          displayName: loc.displayName,
          libraryId: libraryId,
          paths: [libDir],
          provider: provider,
          deviceCount: devices,
        ));
        continue;
      }

      // 位置上还属于这个库（library.json 指着它），或者是本机最后加入的那个库：
      // 别的设备可能还在用，只删本机自己的目录。
      final devicesDir = MailboxLayout.devicesDir(libDir);
      final List<RemoteEntry> devices;
      try {
        devices = await listMailboxDir(provider, devicesDir);
      } on Object catch (e) {
        skipped.add(CleanupSkip(
            displayName: loc.displayName,
            reason:
                yxTr('这次没法检查：读设备目录失败（{reason}）', {'reason': _describe(e)})));
        continue;
      }
      final mine = <String>[];
      for (final d in devices) {
        if (!d.isDir) continue;
        final id = MailboxLayout.nameOf(devicesDir, d.path);
        if (id != null && myDeviceIds.contains(id)) {
          mine.add(MailboxLayout.deviceDir(libDir, id));
        }
      }
      if (mine.isEmpty) continue;
      targets.add(CleanupTarget(
        kind: CleanupTargetKind.ownDeviceDirs,
        accountId: loc.id,
        displayName: loc.displayName,
        libraryId: libraryId,
        paths: mine,
        provider: provider,
        deviceCount: mine.length,
      ));
    }
  }
  return CleanupPlan(
    targets: targets,
    skipped: skipped,
    clearsPublishCursors: !hasKey &&
        targets.any((t) =>
            t.kind == CleanupTargetKind.ownDeviceDirs &&
            t.libraryId == myLibraryId),
  );
}

/// 按 [plan] 删。每个目录各自试，一个失败不挡后面的；没删干净的进
/// [CleanupReport.failed]。
Future<CleanupReport> runMailboxCleanup(CleanupPlan plan) async {
  var deleted = 0;
  final failed = <CleanupSkip>[];
  for (final target in plan.targets) {
    for (final path in target.paths) {
      try {
        if (await _removeTree(target.provider, path)) {
          deleted++;
        } else {
          failed.add(CleanupSkip(
              displayName: target.displayName, reason: yxTr('没删掉：删了之后还在')));
        }
      } on Object catch (e) {
        failed.add(CleanupSkip(
            displayName: target.displayName,
            reason: yxTr('没删掉：{reason}', {'reason': _describe(e)})));
      }
    }
  }
  return CleanupReport(deleted: deleted, failed: failed);
}

/// 设置卡用的清理动作。抽成接口只为用例能换成不碰网的。
abstract interface class MailboxCleanupApi {
  Future<CleanupPlan> scan();
  Future<CleanupReport> run(CleanupPlan plan);

  /// 从所有可用同步位置删除某台不再使用的旧设备目录，并在本机隐藏它。
  Future<CleanupReport> removePeer(String peerDeviceId);
}

class MailboxCleanup implements MailboxCleanupApi {
  MailboxCleanup({
    required MailboxRepository repo,
    required MailboxSetupApi setup,
    required SyncLocationSource locations,
  })  : _repo = repo,
        _setup = setup,
        _locations = locations;

  final MailboxRepository _repo;
  final MailboxSetupApi _setup;
  final SyncLocationSource _locations;

  @override
  Future<CleanupPlan> scan() async {
    final status = await _repo.status();
    final hasKey = await _setup.currentLibraryJson() != null;
    return scanMailboxCleanup(
      locations: await _locations.locations(includeUnused: true),
      myLibraryId: status.libraryId,
      myDeviceIds: {status.deviceId, ...status.retiredDeviceIds},
      hasKey: hasKey,
    );
  }

  @override
  Future<CleanupReport> run(CleanupPlan plan) async {
    final report = await runMailboxCleanup(plan);
    // 清进度不管删没删干净都是安全的：大不了以后从快照重新发布一遍。
    if (plan.clearsPublishCursors) await _repo.clearPubCursors();
    return report;
  }

  @override
  Future<CleanupReport> removePeer(String peerDeviceId) async {
    if (peerDeviceId.isEmpty) {
      return const CleanupReport(deleted: 0, failed: []);
    }
    // 已隐藏且在任何同步位置上都已经看不到的本地残留记录（locations 为空），
    // 直接从本机台账移除——既不需要等网盘，也不需要等本轮同步解锁 libraryId。
    final target = (await _repo.peers())
        .where((p) => p.deviceId == peerDeviceId)
        .firstOrNull;
    if (target != null && target.hidden && target.locations.isEmpty) {
      await _repo.removePeer(peerDeviceId);
      return const CleanupReport(deleted: 0, failed: []);
    }
    final status = await _repo.status();
    if (status.libraryId.isEmpty) {
      return CleanupReport(
        deleted: 0,
        failed: [
          CleanupSkip(
            displayName: yxTr('同步库'),
            reason: yxTr('尚未解锁同步库，请稍候或先点一次「立即同步」后再删除'),
          ),
        ],
      );
    }
    final locs = await _locations.locations();
    var deleted = 0;
    final failed = <CleanupSkip>[];
    for (final loc in locs) {
      final unusable = _unusableReason(loc);
      if (unusable != null) {
        failed.add(CleanupSkip(
          displayName: loc.displayName,
          reason: yxTr('没删掉：{reason}', {'reason': unusable}),
        ));
        continue;
      }
      final provider = loc.provider!;
      final dir = MailboxLayout.deviceDir(
        MailboxLayout.libraryDir(loc.home, status.libraryId),
        peerDeviceId,
      );
      try {
        final exists = await provider.stat(dir) != null ||
            (await listMailboxDir(provider, dir)).isNotEmpty;
        if (!exists) continue;
        if (await _removeTree(provider, dir)) {
          deleted++;
        } else {
          failed.add(CleanupSkip(
            displayName: loc.displayName,
            reason: yxTr('没删掉：删了之后还在'),
          ));
        }
      } on Object catch (e) {
        failed.add(CleanupSkip(
          displayName: loc.displayName,
          reason: yxTr('没删掉：{reason}', {'reason': _describe(e)}),
        ));
      }
    }
    if (failed.isEmpty) {
      await _repo.removePeer(peerDeviceId);
    } else {
      await _repo.hidePeer(peerDeviceId, true);
    }
    return CleanupReport(deleted: deleted, failed: failed);
  }
}

/// 这个位置现在用不了的原因（和引擎 `_publish` 的判断一致）；能用返回 null。
String? _unusableReason(SyncLocation loc) {
  final provider = loc.provider;
  if (provider == null) return yxTr('需要先在本机授权');
  if (!provider.caps.canWrite) {
    final reason = provider.writeBlocked?.message ?? '';
    return reason.isEmpty ? yxTr('这个网盘现在不能写入') : reason;
  }
  return null;
}

String _describe(Object e) => switch (e) {
      StorageException(:final message) => message,
      _ => '$e',
    };

/// 删一个目录（连里面的东西）。返回 true = 现在已经不在了。
Future<bool> _removeTree(StorageProvider provider, String path) async {
  await _delete(provider, path);
  if (await provider.stat(path) == null) return true;
  // 整棵删没删干净（个别服务器只肯删空目录）：从里往外逐个删。
  final entries = await provider.walk(path).toList();
  for (final entry in entries.where((e) => !e.isDir)) {
    await _delete(provider, entry.path);
  }
  final dirs = entries.where((e) => e.isDir).toList()
    ..sort((a, b) => _depth(b.path).compareTo(_depth(a.path)));
  for (final dir in dirs) {
    await _delete(provider, dir.path);
  }
  await _delete(provider, path);
  return await provider.stat(path) == null;
}

Future<void> _delete(StorageProvider provider, String path) async {
  try {
    await provider.delete(path);
  } on StorageException catch (e) {
    // 扫描之后被别的设备删掉了：也算删掉。
    if (e.code != StorageErrorCode.notFound) rethrow;
  }
}

int _depth(String path) => '/'.allMatches(path).length;
