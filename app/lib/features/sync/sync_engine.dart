// design.md §6.7：客户端一轮同步。先拉后推：
//   1. health 探活（连不上就别碰游标）；
//   2. 拉取：从 pull 游标起按页拉，每页连 cursor 一起合进本机库；拉下来的
//      变更里指向本机没有的曲目的进挂起队列（核心做），不挡后面的；
//   3. 推送：本机 push 游标之后的变更按页推，服务器确认一页就推进一页游标——
//      中途断网不会丢，下一轮从没确认的那页重来，服务器那边幂等去重；
//   4. 挂起队列重试一次。
// 手动和定时调用共用同一轮。只有整页确认后才推进游标。
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/app_config.dart';
import '../../core/models/sync.dart';
import 'data/sync_repository.dart';
import 'data/sync_server.dart';

class SyncCancelled extends SyncServerException {
  SyncCancelled() : super(yxTr('同步连接已变更，本轮同步已停止。'));
}

/// 一轮同步的账，给设置页的 SnackBar 用。
class SyncReport {
  const SyncReport({
    required this.pulled,
    required this.pushed,
    required this.applied,
    required this.stale,
    required this.duplicate,
    required this.unresolved,
    required this.failed,
    required this.pending,
    this.locations = const [],
  });

  final int pulled;
  final int pushed;
  final int applied;
  final int stale;
  final int duplicate;

  /// 这次拉下来但本机库里还没有那首歌的（已挂起，扫描完会自动补上）。
  final int unresolved;
  final int failed;

  /// 挂起队列当前长度（含之前积压的）。
  final int pending;

  /// 投递箱模式（§19.10.10）：每个同步位置这一轮的结果。服务器模式为空。
  final List<SyncLocationStatus> locations;

  /// 一句话总结。
  String summary() {
    final unreachable = locations.where((l) => !l.ok).length;
    if (pulled == 0 && pushed == 0 && unreachable == 0) {
      return yxTr('已是最新，没有需要同步的变更。');
    }
    return [
      if (pulled > 0) yxTr('收到 {n} 条', {'n': pulled}),
      if (pushed > 0) yxTr('发送 {n} 条', {'n': pushed}),
      if (unresolved > 0) yxTr('{n} 条等本机曲库出现对应曲目后再补', {'n': unresolved}),
      if (failed > 0) yxTr('{n} 条失败', {'n': failed}),
      if (unreachable == 1)
        yxTr('「{name}」连不上',
            {'name': locations.firstWhere((l) => !l.ok).displayName}),
      if (unreachable > 1) yxTr('{n} 个同步位置连不上', {'n': unreachable}),
    ].join(yxTr('，'));
  }
}

/// 投递箱模式下，一个同步位置在一轮里的结果。连不上不弹窗，只在设置页显示
/// （§19.10.10）；[error] 是给人看的一句。
class SyncLocationStatus {
  const SyncLocationStatus({
    required this.accountId,
    required this.displayName,
    required this.ok,
    this.error,
  });

  final String accountId;
  final String displayName;
  final bool ok;
  final String? error;
}

/// 两种同步引擎共同的那一个入口，`SyncScheduler` 只认它（§19.10.10：按
/// `sync.mode` 选引擎，调度器复用）。
abstract interface class SyncRunner {
  Future<SyncReport> syncOnce();
}

class SyncEngine implements SyncRunner {
  SyncEngine(this._repo, this._server, this._config, {this.afterSync});

  final SyncRepository _repo;
  final SyncServer _server;
  final AppConfig _config;

  /// 每轮 L1 同步成功后跟着跑的（L2 文件同步的规划，providers.dart 接的）。
  /// 抛异常只记一行：L2 挂了不该把 L1 这一轮也判成失败。
  final Future<void> Function()? afterSync;
  Future<SyncReport>? _inFlight;
  Future<void>? _unpairing;
  int _generation = 0;
  bool _unpaired = false;
  bool _disposed = false;

  /// 配对：拿配对码换设备 token，存进 config。
  Future<void> pair(String code) async {
    if (_disposed || _unpairing != null) throw SyncCancelled();
    final generation = _generation;
    final r = await _server.pair(code.trim(), _config.syncDeviceName);
    _checkCurrent(generation);
    _config.syncToken = r.token;
    _config.syncFingerprint = r.fingerprint;
    _unpaired = false;
    await _config.save();
  }

  /// 解除配对：清 token、游标归零、挂起队列清空。业务表不动——收藏和歌单
  /// 是本机资料，不该因为换了个服务器就没了。
  Future<void> unpair() {
    if (_disposed) return Future.error(SyncCancelled());
    final pending = _unpairing;
    if (pending != null) return pending;
    _invalidateRound();
    return _unpairing = _resetConnection().whenComplete(() {
      _unpairing = null;
    });
  }

  Future<void> _resetConnection() async {
    final token = _config.syncToken;
    _config.syncToken = '';
    try {
      // 已提交给 CoreClient 的旧操作排在 reset 前。晚到的网络响应会被拦下。
      await _repo.reset();
    } on Object {
      _config.syncToken = token;
      rethrow;
    }
    _config.syncFingerprint = '';
    _config.syncLastSyncAt = 0;
    _unpaired = true;
    await _config.save();
  }

  void dispose() {
    _disposed = true;
    _invalidateRound();
  }

  void _invalidateRound() {
    _generation++;
    _inFlight = null;
  }

  /// 「立即同步」和定时器重叠时共用结果，完成后下一次调用才开启新一轮。
  @override
  Future<SyncReport> syncOnce() {
    if (_disposed || _unpaired || _unpairing != null) {
      return Future.error(SyncCancelled());
    }
    final running = _inFlight;
    if (running != null) return running;
    final generation = _generation;
    return _inFlight = _syncOnce(generation).whenComplete(() {
      if (generation == _generation) _inFlight = null;
    });
  }

  void _checkCurrent(int generation) {
    if (generation != _generation) throw SyncCancelled();
  }

  Future<SyncReport> _syncOnce(int generation) async {
    await _server.checkHealth();
    _checkCurrent(generation);
    final status = await _repo.status();
    _checkCurrent(generation);
    var cursor = status.pullCursor;
    var pulled = 0, applied = 0, stale = 0, duplicate = 0, unresolved = 0;

    while (true) {
      final page = await _server.pull(cursor, excludeDevice: status.deviceId);
      _checkCurrent(generation);
      _checkPullPage(page, cursor);
      if (page.changes.isEmpty) {
        // 没有给我的变更（都是自己推的 / 不同步的实体）：游标直接跳到服务器的
        // 最大 seq，不然每次同步都从老地方重新扫一遍。
        if (page.latestSeq > cursor) {
          await _repo.apply(const [], cursor: page.latestSeq);
          _checkCurrent(generation);
        }
        break;
      }
      final rep = await _repo.apply(
        page.changes,
        cursor: page.nextSeq,
        requireComplete: true,
      );
      _checkCurrent(generation);
      if (rep.failed > 0) {
        throw SyncServerException(
            yxTr('收到的变更有 {n} 条无法合并，本页留待重试。', {'n': rep.failed}));
      }
      pulled += page.changes.length;
      applied += rep.applied;
      stale += rep.stale;
      duplicate += rep.duplicate;
      unresolved += rep.unresolved;
      cursor = page.nextSeq;
      if (page.changes.length < SyncApplyReport.kPullLimit) break;
    }

    final pushed = await _pushAll(generation);
    _checkCurrent(generation);
    final pending = await _repo.retryPending();
    _checkCurrent(generation);
    _config.syncLastSyncAt = DateTime.now().millisecondsSinceEpoch;
    await _config.save();
    _checkCurrent(generation);
    if (afterSync != null) {
      try {
        await afterSync!();
      } on Object catch (e) {
        debugPrint('L2 文件同步失败：$e');
      }
    }
    _checkCurrent(generation);
    return SyncReport(
      pulled: pulled,
      pushed: pushed,
      applied: applied,
      stale: stale,
      duplicate: duplicate,
      unresolved: unresolved,
      failed: 0,
      pending: pending.pending,
    );
  }

  void _checkPullPage(SyncChanges page, int cursor) {
    var previous = cursor;
    for (final change in page.changes) {
      final seq = change['seq'];
      if (seq is! int || seq <= previous) {
        throw SyncServerException(yxTr('服务器返回的同步页序号无效。'));
      }
      previous = seq;
    }
    if (page.nextSeq != previous || page.latestSeq < previous) {
      throw SyncServerException(yxTr('服务器返回的同步游标无效或已回退。'));
    }
  }

  Future<int> _pushAll(int generation) async {
    var pushed = 0;
    while (true) {
      final local = await _repo.changes(limit: SyncApplyReport.kPushLimit);
      _checkCurrent(generation);
      if (local.changes.isEmpty) return pushed;
      final ack = await _server.push(local.changes);
      _checkCurrent(generation);
      if (ack.total != local.changes.length) {
        throw SyncServerException(yxTr('服务器返回的同步确认数量不符，本页留待重试。'));
      }
      if (ack.failed > 0) {
        throw SyncServerException(
            yxTr('服务器有 {n} 条变更未接收，本页留待重试。', {'n': ack.failed}));
      }
      await _repo.markPushed(local.nextSeq);
      _checkCurrent(generation);
      pushed += local.changes.length;
      if (local.changes.length < SyncApplyReport.kPushLimit) return pushed;
    }
  }
}
