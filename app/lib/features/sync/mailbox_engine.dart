// 网盘投递箱的一轮同步（design.md §19.10.5 / §19.10.6 / §19.10.8 / §19.10.10）。
//
// 核心（sync/mailbox.cpp）只管「作者 + 文件名 + 字节」：加密、解密、合并。哪些
// 位置是同步位置、列目录、读写文件、删旧文件、每个位置的发布进度都在这里。
// 一个同步位置 = 一个勾了「用于同步」的账号；同一个库可以在多个位置各放一份，
// 每个位置独立记进度，一个连不上不影响别的。
//
// 一轮（syncOnce）：
//   1. 密钥：核心内存里没有就从系统安全存储取出来交进去（没加入过抛
//      MailboxNotSetUp，调度器只记一行）；
//   2. 发布（每个位置）：进度比本机最新 seq 还大、或进度为 0 但目录里已有更新的
//      分段 → 库被还原过，换设备 id（§19.10.5）；进度为 0 且（老用户行数超过
//      2000 或目录里已经有文件）→ 先发一份快照；分段太多 / 太大 → 先合快照、删
//      被覆盖的旧文件（§19.2 #14 / #15）；然后按 500 行一段写进 <devices>/<me>/，
//      写一段推进一格进度，写失败这个位置本轮到此为止；最后写 device.yxs（里面
//      带着本机此刻在播什么，design.md §21.3）；
//   3. 拉取：够得着的位置的 devices/ 目录求并集，去掉自己和旧身份；每个对端按
//      位置顺序找，有缺口先读快照（§19.10.6）；读 device.yxs / cursors.yxs 记进
//      对端台账，同时记下「在哪些位置上见过它」（§19.14，mergePeerLocations）；
//      它卡片里的播放记录落进 now_playing（接力，§21.3）；
//      一份文件解不开只记一行、跳过；
//   4. retryPending；每个够得着的位置写 cursors.yxs（对端进度有变化时）；
//   5. 至少一个位置成功才记 lastSyncAt；所有位置都连不上连续 3 轮 → 黄色状态。
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, ValueNotifier, debugPrint, listEquals;
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../app_version.dart';
import '../../config/app_config.dart';
import '../../core/core_client.dart';
import '../../core/models/sync.dart';
import '../../platform/yx_platform.dart';
import '../sources/storage_provider.dart';
import 'data/mailbox_key_store.dart';
import 'data/mailbox_repository.dart';
import 'mailbox_catalog.dart';
import 'mailbox_files.dart';
import 'mailbox_layout.dart';
import 'mailbox_locations.dart';
import 'sync_engine.dart' show SyncLocationStatus, SyncReport, SyncRunner;

/// §19.2 #14：自己目录里的分段超过这个数、或总字节数超过 [kCompactBytes]，
/// 就先合一份快照。
const kCompactSegments = 64;
const kCompactBytes = 2 * 1024 * 1024;

/// §19.2 #15：被快照覆盖的分段，要等所有这段时间里出现过的对端都读到它、或
/// 它自己已经放了这么久，才删。
const kCompactionAckWindow = Duration(days: 30);

/// 所有位置都连不上的连续轮数到了这个数，设置页同步卡显示黄色（§19.10.10）。
const kUnreachableRounds = 3;

const kSegmentRows = 500;

/// §19.10.5：老用户第一次启用时，change_log 里同步实体的行数超过这个数就先发
/// 一份快照（别的设备不用从第一段追起）。
const kFirstPublishSnapshotRows = 2000;

/// 拉取对端目录列表与分段文件时的最大并发路数（同时受具体网盘 caps.maxConcurrent 限制）。
const kPullConcurrency = 4;

/// 还没创建 / 加入同步库（或密钥没存下来）。调度器、设置页按「同步没开」处理。
class MailboxNotSetUp implements Exception {
  MailboxNotSetUp([String? message]) : message = message ?? yxTr('还没有创建或加入同步库');

  final String message;

  @override
  String toString() => message;
}

/// 「跑完一轮了」的信号。单独一个类是为了让引擎能在类外触发通知
/// （`notifyListeners` 是受保护的）。
class _RoundNotifier extends ChangeNotifier {
  void tick() => notifyListeners();
}

/// 一轮里合并结果的累加。
class _Tally {
  int pulled = 0,
      applied = 0,
      stale = 0,
      duplicate = 0,
      unresolved = 0,
      failed = 0;

  void add(SyncApplyReport r) {
    applied += r.applied;
    stale += r.stale;
    duplicate += r.duplicate;
    unresolved += r.unresolved;
    failed += r.failed;
    pulled += r.applied + r.stale + r.duplicate + r.unresolved + r.failed;
  }
}

class MailboxEngine implements SyncRunner {
  MailboxEngine({
    required MailboxRepository repo,
    required SyncLocationSource locations,
    required MailboxKeyStore keys,
    required AppConfig config,
    Future<DriveCatalogPayload?> Function(String accountId, int nowMs)?
        buildCatalog,
    void Function(String line)? onLog,
    String? platform,
    DateTime Function()? now,
  })  : _repo = repo,
        _locations = locations,
        _keys = keys,
        _config = config,
        _buildCatalog = buildCatalog,
        _onLog = onLog,
        _platform = platform ?? YxPlatform.operatingSystem,
        _now = now ?? DateTime.now;

  final MailboxRepository _repo;
  final SyncLocationSource _locations;
  final MailboxKeyStore _keys;
  final AppConfig _config;
  final Future<DriveCatalogPayload?> Function(String accountId, int nowMs)?
      _buildCatalog;
  final void Function(String line)? _onLog;
  final String _platform;
  final DateTime Function() _now;

  /// 每跑完一轮通知一次（设置卡的「上次同步 / 各位置状态」据此刷新；定时
  /// 跑的那几轮 widget 本来不会重建）。[lastReport] 是最近一轮的账。
  final rounds = _RoundNotifier();

  /// 当前正在跑的同步阶段提示（null = 空闲）。切页回来也能看到实时阶段。
  final progress = ValueNotifier<String?>(null);
  SyncReport? lastReport;

  /// 建过目录的 `<位置, 目录>`，同一个目录只 mkdirs 一次。
  final _madeDirs = <String>{};

  /// 每个位置上一轮写出去的 cursors.yxs 内容（对端 → 读到哪），有变化才重写。
  final _cursorsWritten = <String, Map<String, int>>{};

  /// 每个 Google Drive 位置上一轮写出去的 catalog.yxs 指纹（design.md §24.2）。
  final _catalogWritten = <String, String>{};

  /// 已导入过的对端 catalog.yxs 远端签名（`accountId\npeer` -> `mtime:size:etag`），
  /// 文件未变化时后续轮次零请求跳过。
  final _catalogImported = <String, String>{};

  Future<SyncReport>? _inFlight;
  bool _disposed = false;

  int _failedRounds = 0;

  /// 所有位置都连不上的连续轮数。
  int get failedRounds => _failedRounds;

  /// 最近一次把本机播放状态封进 device.yxs 的时刻（`now()` 的毫秒；0 = 还没有
  /// 过）。接力在退出前据此判断还有没有没发出去的状态（design.md §21.4）。
  int relayPublishedAt = 0;

  /// §19.10.10 的黄色状态：所有位置连续 [kUnreachableRounds] 轮都连不上。
  bool get unreachable => _failedRounds >= kUnreachableRounds;

  List<String> get _excludeEntities =>
      _config.syncShareHistory ? const [] : const ['history', 'playstate'];

  /// 把系统安全存储里的密钥交给核心（已交过就什么都不做），返回同步状态。
  /// 没加入过同步库抛 [MailboxNotSetUp]。
  Future<SyncStatus> unlock() async {
    var status = await _repo.status();
    if (status.hasKey) return status;
    final saved = await _keys.read();
    if (saved == null) throw MailboxNotSetUp();
    await _repo.setKey(
        key: saved.key, libraryId: saved.libraryId, appVersion: appVersion);
    status = await _repo.status();
    if (!status.hasKey) throw MailboxNotSetUp(yxTr('密钥无效，请重新加入同步库'));
    return status;
  }

  void _log(String msg) {
    debugPrint(msg);
    _onLog?.call(msg);
  }

  void _setProgress(String? text) {
    if (!_disposed) progress.value = text;
  }

  void dispose() {
    _disposed = true;
    _inFlight = null;
    rounds.dispose();
    progress.dispose();
  }

  /// 和 `SyncEngine` 一样：手动和定时重叠时共用同一轮。
  @override
  Future<SyncReport> syncOnce() {
    if (_disposed) return Future.error(MailboxNotSetUp(yxTr('同步引擎已释放')));
    final running = _inFlight;
    if (running != null) return running;
    return _inFlight = _round().whenComplete(() => _inFlight = null);
  }

  Future<SyncReport> _round() async {
    final startedAt = _now();
    _setProgress(yxTr('正在连接同步位置…'));
    _log('投递箱：开始同步');
    try {
      final status = await unlock();
      final exclude = _excludeEntities;
      final locations = await _locations.locations();
      _log('投递箱：已解锁 library=${status.libraryId} device=${status.deviceId} '
          'locations=${locations.length}');
      final results = <SyncLocationStatus>[];
      final reachable = <SyncLocation>[];
      var pushed = 0;
      var me = status.deviceId;
      for (final loc in locations) {
        _setProgress(yxTr('正在上传本机变更（{name}）…', {'name': loc.displayName}));
        try {
          final r = await _publish(loc, status, deviceId: me, exclude: exclude);
          pushed += r.pushed;
          me = r.deviceId;
          results.add(SyncLocationStatus(
              accountId: loc.id, displayName: loc.displayName, ok: true));
          reachable.add(loc);
          _log('投递箱：发布「${loc.displayName}」成功 pushed=${r.pushed}');
        } on Object catch (e) {
          _log('投递箱：位置「${loc.displayName}」本轮失败：$e');
          results.add(SyncLocationStatus(
            accountId: loc.id,
            displayName: loc.displayName,
            ok: false,
            error: _describe(e),
          ));
        }
      }

      final tally = _Tally();
      if (reachable.isNotEmpty) {
        // 发布途中换过设备 id 的话，状态里的 deviceId / retiredDeviceIds 已经过期。
        final current = me == status.deviceId ? status : await _repo.status();
        try {
          await _pull(reachable,
              libraryId: current.libraryId,
              me: me,
              retired: current.retiredDeviceIds,
              peers: {for (final p in await _repo.peers()) p.deviceId: p},
              tally: tally);
          _setProgress(yxTr('正在收尾同步状态…'));
          final cursors = {
            for (final p in await _repo.peers()) p.deviceId: p.lastSeq,
          };
          for (final loc in reachable) {
            try {
              await _writeCursors(loc, current.libraryId, me, cursors);
            } on Object catch (e) {
              _log('投递箱：写「${loc.displayName}」的 cursors.yxs 失败：$e');
            }
          }
        } on Object catch (e) {
          _log('投递箱：拉取失败：$e');
        }
      }

      _setProgress(yxTr('正在合并待处理变更…'));
      final pending = await _repo.retryPending();
      if (locations.isNotEmpty && reachable.isEmpty) {
        _failedRounds++;
      } else {
        _failedRounds = 0;
      }
      if (reachable.isNotEmpty) {
        _config.syncLastSyncAt = _now().millisecondsSinceEpoch;
        await _config.save();
      }
      final report = SyncReport(
        pulled: tally.pulled,
        pushed: pushed,
        applied: tally.applied,
        stale: tally.stale,
        duplicate: tally.duplicate,
        unresolved: tally.unresolved,
        failed: tally.failed,
        pending: pending.pending,
        locations: results,
      );
      lastReport = report;
      final elapsed = _now().difference(startedAt).inMilliseconds;
      _log('投递箱：本轮完成（${elapsed}ms）pushed=$pushed pulled=${tally.pulled} '
          'applied=${tally.applied} pending=${pending.pending} '
          'failed=${tally.failed} reachable=${reachable.length}/${locations.length}');
      if (!_disposed) rounds.tick();
      return report;
    } on Object catch (e) {
      _log('投递箱：本轮异常中止：$e');
      rethrow;
    } finally {
      _setProgress(null);
    }
  }

  static String _describe(Object e) => switch (e) {
        StorageException(:final message) => message,
        CoreException(:final message) => message,
        _ => '$e',
      };

  // —— 发布（§19.10.5）——

  Future<({int pushed, String deviceId})> _publish(
      SyncLocation loc, SyncStatus status,
      {required String deviceId, required List<String> exclude}) async {
    final provider = loc.provider;
    if (provider == null) {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('这个账号需要先在本机授权'));
    }
    if (!provider.caps.canWrite) {
      // 老账号的 Google Drive 会说明「要重新授权」；别的网盘是本来就不能写。
      throw provider.writeBlocked ??
          StorageException(
              StorageErrorCode.unsupported, yxTr('这个网盘还不能写入，暂时不能当同步位置'));
    }
    var me = deviceId;
    String dirOf(String device) => MailboxLayout.deviceDir(
        MailboxLayout.libraryDir(loc.home, status.libraryId), device);
    var myDir = dirOf(me);
    var cur = await _repo.pubCursor(loc.id);
    var existing = await listMailboxDir(provider, myDir);

    // 库被还原过（§19.10.5）：这个位置上已经发布的比本机 change_log 还新——
    // 本机的 seq 从这里倒退了，再往同一个目录里写会和旧分段撞 seq。换一个身份
    // 重新发；旧目录留着（别的设备读过了，拉取时按 retiredDeviceIds 跳过）。
    final maxTo = existing
        .map((e) => MailboxLayout.parseSegment(
            MailboxLayout.nameOf(myDir, e.path) ?? ''))
        .nonNulls
        .fold(0, (m, s) => s.to > m ? s.to : m);
    if (cur.seq > cur.latestSeq || (cur.seq == 0 && maxTo > cur.latestSeq)) {
      final rotated = await _repo.rotateDeviceId();
      _log('投递箱：本机库比「${loc.displayName}」上已发布的旧，'
          '换设备 id ${rotated.previous} → ${rotated.deviceId}');
      me = rotated.deviceId;
      myDir = dirOf(me);
      cur = await _repo.pubCursor(loc.id);
      existing = await listMailboxDir(provider, myDir);
    }

    var pushed = 0;
    if (cur.seq == 0) {
      // 第一次往这个位置发布。老用户（行数超过 2000）直接给快照，别的设备不用
      // 从第一段追起；目录里已经有文件（账号删了又加、进度丢了）也重新给快照。
      if (cur.logRows > kFirstPublishSnapshotRows || existing.isNotEmpty) {
        final snap = await _repo.snapshot(excludeEntities: exclude);
        await _write(provider, loc, myDir, snap.name, snap.data);
        await _repo.setPubCursor(loc.id, snap.upTo);
        cur = SyncPubCursor(
            seq: snap.upTo, latestSeq: cur.latestSeq, logRows: cur.logRows);
        pushed += snap.count;
      }
    } else {
      pushed += await _compact(provider, loc, myDir, cur.seq, exclude);
    }

    while (true) {
      final seg =
          await _repo.build(afterSeq: cur.seq, excludeEntities: exclude);
      final data = seg.data;
      if (seg.name == null || data == null) break;
      await _write(provider, loc, myDir, seg.name!, data);
      // 写成功才推进度；写失败这个位置本轮到此为止，下一段也不会跳过去。
      await _repo.setPubCursor(loc.id, seg.to);
      cur = SyncPubCursor(
          seq: seg.to, latestSeq: cur.latestSeq, logRows: cur.logRows);
      pushed += seg.count;
      if (seg.count < kSegmentRows) break;
    }

    final card = <String, dynamic>{
      'name': _config.syncDeviceName,
      'platform': _platform,
      'lastSeenAt': _now().millisecondsSinceEpoch,
      'app': appVersion,
    };
    // 跨设备播放接力（design.md §21.3）：本机此刻在播什么随卡片走。跟着「播放
    // 记录不上传」那个开关——正在听什么比历史记录更私密，不该它关着这个还发。
    if (_config.syncShareHistory) {
      final record = await _repo.ownNowPlaying();
      if (record != null) card['nowPlaying'] = record;
    }
    // 接力在退出前拿这个和「最后一次写本机播放状态」比（relay_controller.dart），
    // 判断还有没有没发出去的状态。
    relayPublishedAt = _now().millisecondsSinceEpoch;
    final sealed = await _repo.sealMeta(MailboxLayout.deviceMeta, card);
    await _write(provider, loc, myDir, MailboxLayout.deviceMeta, sealed);

    // 静态网页端（design.md §24.2）：往 Google Drive 发布时顺手写一份加密的
    // catalog.yxs，供 github.io 纯浏览器模式秒开曲库。写失败只记日志，不拖累同步。
    final buildCatalog = _buildCatalog;
    if (provider.kind == 'gdrive' && buildCatalog != null) {
      try {
        final payload =
            await buildCatalog(loc.id, _now().millisecondsSinceEpoch);
        final key = '${loc.id}\n$me';
        if (payload != null && _catalogWritten[key] != payload.fingerprint) {
          final sealedCatalog =
              await _repo.sealMeta(MailboxLayout.catalogMeta, payload.body);
          await _write(
              provider, loc, myDir, MailboxLayout.catalogMeta, sealedCatalog);
          _catalogWritten[key] = payload.fingerprint;
        }
      } on Object catch (e) {
        _log('投递箱：写「${loc.displayName}」的 catalog.yxs 失败：$e');
      }
    }
    return (pushed: pushed, deviceId: me);
  }

  Future<void> _write(StorageProvider provider, SyncLocation loc, String dir,
      String name, String data) {
    return writeRemoteFile(provider,
        dir: dir,
        name: name,
        base64Data: data,
        madeDirs: _madeDirs,
        dirKey: loc.id);
  }

  // —— 整理（§19.10.8 / §19.2 #14、#15）——

  /// 分段太多或太大：先把已发布的前缀合进一份快照，再删被它覆盖的旧快照和
  /// 「近 30 天出现过的对端都读过了、或自己已经放了 30 天」的旧分段。只动自己
  /// 目录里的东西。返回快照的行数（没合就是 0）。
  Future<int> _compact(StorageProvider provider, SyncLocation loc, String myDir,
      int publishedSeq, List<String> exclude) async {
    final entries = await listMailboxDir(provider, myDir);
    final segments = [
      for (final e in entries)
        if (MailboxLayout.parseSegment(
                MailboxLayout.nameOf(myDir, e.path) ?? '')
            case final seg?)
          (entry: e, seg: seg),
    ];
    final bytes = segments.fold<int>(0, (sum, s) => sum + s.entry.size);
    if (segments.length <= kCompactSegments && bytes <= kCompactBytes) return 0;

    final snap =
        await _repo.snapshot(upTo: publishedSeq, excludeEntities: exclude);
    final alreadyThere = entries.any((e) =>
        MailboxLayout.parseSnapshot(
            MailboxLayout.nameOf(myDir, e.path) ?? '') ==
        snap.upTo);
    if (!alreadyThere) {
      await _write(provider, loc, myDir, snap.name, snap.data);
    }
    final nowMs = _now().millisecondsSinceEpoch;
    final cutoff = nowMs - kCompactionAckWindow.inMilliseconds;
    final recent =
        (await _repo.peers()).where((p) => p.lastSeenAt >= cutoff).toList();
    for (final e in entries) {
      final name = MailboxLayout.nameOf(myDir, e.path) ?? '';
      final oldSnap = MailboxLayout.parseSnapshot(name);
      final seg = MailboxLayout.parseSegment(name);
      if (oldSnap != null) {
        if (oldSnap < snap.upTo) await provider.delete(e.path);
        continue;
      }
      if (seg == null || seg.to > snap.upTo) continue;
      final everyoneRead = recent.every((p) => p.ackedSeq >= seg.to);
      if (everyoneRead || e.mtimeSec * 1000 < cutoff) {
        await provider.delete(e.path);
      } else {
        _log('投递箱：「${loc.displayName}」上 seg ${seg.from}-${seg.to} '
            '还有对端没读到，先留着');
      }
    }
    return alreadyThere ? 0 : snap.count;
  }

  // —— 拉取（§19.10.6）——

  Future<void> _pull(List<SyncLocation> locations,
      {required String libraryId,
      required String me,
      required List<String> retired,
      required Map<String, SyncPeer> peers,
      required _Tally tally}) async {
    // 本机以前的身份发过的目录也是「自己」，不读。
    final skip = {me, ...retired};
    final byPeer = <String, List<SyncLocation>>{};
    // 这一轮列到了设备目录的位置。只有在这些位置上「没列出某台设备」才算数；
    // 列目录失败的和根本没去列的（连不上、没授权、没勾用于同步）一概不下结论。
    final checked = <String>{};
    for (final loc in locations) {
      final devicesDir = MailboxLayout.devicesDir(
          MailboxLayout.libraryDir(loc.home, libraryId));
      final List<RemoteEntry> entries;
      try {
        entries = await listMailboxDir(loc.provider!, devicesDir);
      } on Object catch (e) {
        _log('投递箱：列「${loc.displayName}」的设备目录失败：$e');
        continue;
      }
      checked.add(loc.id);
      for (final e in entries) {
        if (!e.isDir) continue;
        final name = MailboxLayout.nameOf(devicesDir, e.path);
        if (name == null || skip.contains(name)) continue;
        byPeer.putIfAbsent(name, () => []).add(loc);
      }
    }
    // 台账里「在哪些位置上见过它」每轮整份维护（§19.14）：这一轮列到了的位置按
    // 实际结果改写，其余位置原先记着的留着。已经在台账里的设备先写这一条，
    // 后面读它的文件出什么错都不丢；新看到的设备等读到元信息再建行。
    for (final peer in {...peers.keys, ...byPeer.keys}) {
      final known = peers[peer];
      if (known == null) continue;
      final merged = mergePeerLocations(
          known.locations,
          [for (final l in byPeer[peer] ?? const <SyncLocation>[]) l.id],
          checked);
      if (listEquals(merged, known.locations)) continue;
      try {
        await _repo.touchPeer(peer, locations: merged);
      } on Object catch (e) {
        // 只是记不下来这一条，不该连带这一轮的拉取都不做。
        _log('投递箱：记对端 $peer 出现在哪些位置上失败：$e');
      }
    }
    final ids = byPeer.keys.toList()..sort();
    _log('投递箱：发现对端设备 ${ids.length} 台');

    // 多台对端设备时先并发预列每个对端首个同步位置的目录，减少串行往返耗时。
    final prefetchedDirs = <String, List<({RemoteEntry entry, String name})>>{};
    if (ids.length > 1) {
      await _runBounded(ids.length, kPullConcurrency, (idx) async {
        final peer = ids[idx];
        final loc = byPeer[peer]!.first;
        final provider = loc.provider!;
        final dir = MailboxLayout.deviceDir(
            MailboxLayout.libraryDir(loc.home, libraryId), peer);
        try {
          final entries = await listMailboxDir(provider, dir);
          prefetchedDirs['${loc.id}\n$peer'] = [
            for (final e in entries)
              if (!e.isDir)
                (entry: e, name: MailboxLayout.nameOf(dir, e.path) ?? ''),
          ];
        } on Object {
          // 预列失败留给 _pullPeer 正常走错误上报路径。
        }
      });
    }

    for (var idx = 0; idx < ids.length; idx++) {
      final peer = ids[idx];
      _setProgress(yxTr(
          '正在拉取对端数据（{done}/{total}）…', {'done': idx + 1, 'total': ids.length}));
      final known = peers[peer];
      final merged = mergePeerLocations(known?.locations ?? const [],
          [for (final l in byPeer[peer]!) l.id], checked);
      try {
        await _pullPeer(
          peer,
          byPeer[peer]!,
          merged,
          libraryId,
          me,
          known,
          tally,
          peerIndex: idx + 1,
          peerTotal: ids.length,
          prefetchedDirs: prefetchedDirs,
        );
      } on Object catch (e) {
        _log('投递箱：读对端 $peer 失败：$e');
      }
    }
  }

  Future<void> _pullPeer(
    String peer,
    List<SyncLocation> locs,
    List<String> locations,
    String libraryId,
    String me,
    SyncPeer? known,
    _Tally tally, {
    required int peerIndex,
    required int peerTotal,
    Map<String, List<({RemoteEntry entry, String name})>> prefetchedDirs =
        const {},
  }) async {
    final last = known?.lastSeq ?? 0;
    var metaRead = false;
    List<({RemoteEntry entry, String name, int from, int to})>? gapSegments;
    SyncLocation? gapLoc;
    for (final loc in locs) {
      final provider = loc.provider!;
      final dir = MailboxLayout.deviceDir(
          MailboxLayout.libraryDir(loc.home, libraryId), peer);
      final files = prefetchedDirs['${loc.id}\n$peer'] ??
          [
            for (final e in await listMailboxDir(provider, dir))
              if (!e.isDir)
                (entry: e, name: MailboxLayout.nameOf(dir, e.path) ?? ''),
          ];
      if (files.isEmpty) continue;
      if (!metaRead) {
        metaRead = true;
        await _readPeerMeta(provider, peer, me, files, locations);
      }
      if (loc.kind == 'gdrive') {
        await _maybeImportPeerCatalog(loc, provider, peer, files);
      }
      final segments = [
        for (final f in files)
          if (MailboxLayout.parseSegment(f.name) case final seg?)
            (entry: f.entry, name: f.name, from: seg.from, to: seg.to),
      ]..sort((a, b) => a.from.compareTo(b.from));
      final snapshots = [
        for (final f in files)
          if (MailboxLayout.parseSnapshot(f.name) case final upTo?)
            (entry: f.entry, name: f.name, upTo: upTo),
      ]..sort((a, b) => b.upTo.compareTo(a.upTo));
      final fresh = segments.where((s) => s.to > last).toList();
      _log('投递箱：对端 $peer（${loc.displayName}）last=$last '
          'segments=${segments.length} snapshots=${snapshots.length} '
          'fresh=${fresh.length}');
      var upTo = 0;
      // 新设备首次同步（last == 0）且对端已有非空快照（upTo > 0）时直接从最新快照起步，
      // 跳过大量旧分段；忽略 upTo == 0 的空快照，防止每轮同步都重复下载它。
      // 增量同步时只在有缺口（旧分段已被对端合进快照删掉）时用快照补齐。
      final hole = fresh.isEmpty || (last > 0 && fresh.first.from > last + 1);
      final snap = last == 0 && snapshots.isNotEmpty && snapshots.first.upTo > 0
          ? snapshots.first
          : (hole
              ? snapshots
                  .where((s) =>
                      s.upTo > last &&
                      s.upTo >=
                          (fresh.isEmpty ? last + 1 : fresh.first.from - 1))
                  .firstOrNull
              : null);
      if (snap != null && (hole || last == 0)) {
        _log('投递箱：对端 $peer 使用快照 ${snap.name}（跳过历史分段）');
        if (!await _ingest(provider, snap.entry, peer, snap.name, tally)) {
          return;
        }
        upTo = snap.upTo;
      } else if (fresh.isEmpty) {
        return; // 这里没有新东西
      } else if (hole) {
        // 没有快照补缺口：换下一个位置；都不行就跳过空洞应用后面的（LWW 容忍）。
        gapSegments = fresh;
        gapLoc = loc;
        continue;
      }
      final remaining = fresh.where((s) => s.to > upTo).toList();
      await _ingestSegments(
        provider,
        remaining,
        peer,
        tally,
        peerIndex: peerIndex,
        peerTotal: peerTotal,
      );
      return;
    }
    if (gapSegments != null) {
      _log('投递箱：对端 $peer 在「${gapLoc!.displayName}」上有缺口又没有快照，'
          '跳过空洞应用后面的分段');
      await _ingestSegments(
        gapLoc.provider!,
        gapSegments,
        peer,
        tally,
        peerIndex: peerIndex,
        peerTotal: peerTotal,
      );
    }
  }

  /// 分批并发下载多个分段，但严格按分段序依次合并进核心（保证回滚语义与有界内存）。
  Future<bool> _ingestSegments(
    StorageProvider provider,
    List<({RemoteEntry entry, String name, int from, int to})> segments,
    String peer,
    _Tally tally, {
    required int peerIndex,
    required int peerTotal,
  }) async {
    if (segments.isEmpty) return true;
    if (segments.length == 1) {
      return _ingest(
          provider, segments.first.entry, peer, segments.first.name, tally);
    }
    final batchSize = provider.caps.maxConcurrent.clamp(1, kPullConcurrency);
    var done = 0;
    for (var start = 0; start < segments.length; start += batchSize) {
      final end = math.min(start + batchSize, segments.length);
      final batch = segments.sublist(start, end);
      _setProgress(yxTr(
        '正在拉取对端数据（{done}/{total} · 第 {segDone}/{segTotal} 段）…',
        {
          'done': peerIndex,
          'total': peerTotal,
          'segDone': done + 1,
          'segTotal': segments.length,
        },
      ));
      final downloaded = await Future.wait([
        for (final seg in batch)
          readRemoteFile(provider, seg.entry)
              .then<({Uint8List? bytes, Object? error})>(
            (b) => (bytes: b, error: null),
            onError: (Object e) => (bytes: null, error: e),
          ),
      ]);
      for (var i = 0; i < batch.length; i++) {
        final item = downloaded[i];
        if (item.error != null) throw item.error!;
        final ok = await _ingestBytes(item.bytes!, peer, batch[i].name, tally);
        done++;
        if (!ok) return false;
      }
    }
    return true;
  }

  /// 合并一份文件。返回 false = 这份整份回滚（有行应用失败），这个对端本轮到此为止。
  Future<bool> _ingest(StorageProvider provider, RemoteEntry entry, String peer,
      String name, _Tally tally) async {
    final bytes = await readRemoteFile(provider, entry);
    return _ingestBytes(bytes, peer, name, tally);
  }

  Future<bool> _ingestBytes(
      Uint8List bytes, String peer, String name, _Tally tally) async {
    try {
      final r = await _repo.ingest(
          author: peer, name: name, data: base64Encode(bytes));
      tally.add(r);
      if (r.failed > 0) {
        _log('投递箱：「$peer/$name」有 ${r.failed} 条应用失败，整份回滚，下一轮重试');
        return false;
      }
      return true;
    } on CoreException catch (e) {
      _log('投递箱：「$peer/$name」解不开或头不对（${e.code}），跳过');
      return true;
    }
  }

  /// 同步到 Google Drive 位置时，自动消费对端设备发布的 `catalog.yxs` 曲库清单，
  /// 将对方已扫描好的 Google Drive 文件夹与曲目直接导入本机库，免去新设备全量重扫。
  Future<void> _maybeImportPeerCatalog(
    SyncLocation loc,
    StorageProvider provider,
    String peer,
    List<({RemoteEntry entry, String name})> files,
  ) async {
    final catalog =
        files.where((f) => f.name == MailboxLayout.catalogMeta).firstOrNull;
    if (catalog == null) return;
    final key = '${loc.id}\n$peer';
    final sig =
        '${catalog.entry.mtimeSec}:${catalog.entry.size}:${catalog.entry.etag ?? ''}';
    if (_catalogImported[key] == sig) return;
    try {
      final bytes = await readRemoteFile(provider, catalog.entry);
      final body = await _repo.openMeta(
        author: peer,
        name: MailboxLayout.catalogMeta,
        data: base64Encode(bytes),
      );
      final roots = body['roots'];
      final tracks = body['tracks'];
      if (roots is! List || tracks is! List || roots.isEmpty) {
        _catalogImported[key] = sig;
        return;
      }
      final res = await _repo.importDriveCatalog(loc.id, body);
      _catalogImported[key] = sig;
      _log(
          '投递箱：从对端 $peer 导入云端曲库清单（新根 ${res.rootsAdded}，导入 ${res.imported} 首，移除 ${res.removed} 首，跳过 ${res.skipped} 首，过时根 ${res.staleRoots}）');
    } on Object catch (e) {
      _log('投递箱：导入对端 $peer 的 catalog.yxs 失败：$e');
    }
  }

  /// device.yxs（名字 / 平台 / 最后出现）和 cursors.yxs（它读到了本机哪里）→
  /// 对端台账。读不到、解不开都只记一行。[locations] 是这一轮算出来的「在哪些
  /// 位置上见过它」，跟着元信息一起写——新看到的设备到这里才建行。
  Future<void> _readPeerMeta(
      StorageProvider provider,
      String peer,
      String me,
      List<({RemoteEntry entry, String name})> files,
      List<String> locations) async {
    final metaFiles = [
      for (final f in files)
        if (f.name == MailboxLayout.deviceMeta ||
            f.name == MailboxLayout.cursorsMeta)
          f,
    ];
    if (metaFiles.isEmpty) return;

    // 并发下载 device.yxs 与 cursors.yxs，减少每台对端的串行往返。
    final fetched = await Future.wait([
      for (final f in metaFiles)
        readRemoteFile(provider, f.entry)
            .then<({Uint8List? bytes, Object? error})>(
          (b) => (bytes: b, error: null),
          onError: (Object e) => (bytes: null, error: e),
        ),
    ]);

    String? name, platform;
    int? lastSeenAt, ackedSeq;
    for (var i = 0; i < metaFiles.length; i++) {
      final f = metaFiles[i];
      final result = fetched[i];
      if (result.error != null) {
        _log('投递箱：读 $peer/${f.name} 失败：${result.error}');
        continue;
      }
      try {
        final data = base64Encode(result.bytes!);
        final body =
            await _repo.openMeta(author: peer, name: f.name, data: data);
        if (f.name == MailboxLayout.deviceMeta) {
          name = body['name'] as String?;
          platform = body['platform'] as String?;
          lastSeenAt = body['lastSeenAt'] as int?;
          // 接力（design.md §21.3）：卡片里的播放记录落进那台设备的行。没有这个键
          // （老版本、或者对方关了「播放记录不上传」）= 它不再上报，行删掉。
          final record = body['nowPlaying'];
          await _repo.mergeNowPlaying(peer,
              name: name,
              record: record is Map<String, dynamic> ? record : null);
        } else if (body['peers'] case final Map peers?) {
          final acked = peers[me];
          if (acked is int) ackedSeq = acked;
        }
      } on Object catch (e) {
        _log('投递箱：读 $peer/${f.name} 失败：$e');
      }
    }
    if (name != null ||
        platform != null ||
        lastSeenAt != null ||
        ackedSeq != null) {
      await _repo.touchPeer(peer,
          name: name,
          platform: platform,
          lastSeenAt: lastSeenAt,
          ackedSeq: ackedSeq,
          locations: locations);
    }
  }

  /// cursors.yxs：本机读到了每个对端的哪里。只有和上次写出去的不一样才重写；
  /// 还没有任何对端时干脆不写（没人会读它）。
  Future<void> _writeCursors(SyncLocation loc, String libraryId, String me,
      Map<String, int> peers) async {
    final written = _cursorsWritten[loc.id];
    if (written == null && peers.isEmpty) return;
    if (_samePeers(written, peers)) return;
    final sealed = await _repo.sealMeta(MailboxLayout.cursorsMeta, {
      'peers': peers,
      'updatedAt': _now().millisecondsSinceEpoch,
    });
    final myDir = MailboxLayout.deviceDir(
        MailboxLayout.libraryDir(loc.home, libraryId), me);
    await _write(loc.provider!, loc, myDir, MailboxLayout.cursorsMeta, sealed);
    _cursorsWritten[loc.id] = Map.of(peers);
  }
}

/// 对端台账里「本机在哪些同步位置上见过这台设备」每轮这样维护（design.md
/// §19.14）：[checked] 是这一轮列到了设备目录的位置，只在它们上面按 [seen] 改写
/// ——列到了就记上，没列出就删掉；没列到的位置（连不上、没授权、没勾「用于
/// 同步」）原先记着的原样留着，不然断一次网就把记录冲掉了。结果按账号 id 排序。
List<String> mergePeerLocations(
        List<String> known, Iterable<String> seen, Set<String> checked) =>
    {
      ...known.where((id) => !checked.contains(id)),
      ...seen,
    }.toList()
      ..sort();

bool _samePeers(Map<String, int>? a, Map<String, int> b) {
  if (a == null || a.length != b.length) return false;
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) return false;
  }
  return true;
}

Future<void> _runBounded(
  int count,
  int concurrency,
  Future<void> Function(int index) work,
) async {
  if (count <= 0) return;
  final workers = math.min(count, math.max(1, concurrency));
  var next = 0;
  await Future.wait([
    for (var w = 0; w < workers; w++)
      () async {
        while (true) {
          final idx = next++;
          if (idx >= count) break;
          await work(idx);
        }
      }(),
  ]);
}
