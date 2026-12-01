// design.md §6.7：客户端一轮同步。先拉后推：
//   1. health 探活（连不上就别碰游标）；
//   2. 拉取：从 pull 游标起按页拉，每页连 cursor 一起合进本机库；拉下来的
//      变更里指向本机没有的曲目的进挂起队列（核心做），不挡后面的；
//   3. 推送：本机 push 游标之后的变更按页推，服务器确认一页就推进一页游标——
//      中途断网不会丢，下一轮从没确认的那页重来，服务器那边幂等去重；
//   4. 挂起队列重试一次。
// 不做定时：v1 只有设置页的「立即同步」和启动时一次（main 决定）。
import '../../config/app_config.dart';
import '../../core/models/sync.dart';
import 'data/sync_repository.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'data/sync_server.dart';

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

  /// 一句话总结。
  String summary() {
    if (pulled == 0 && pushed == 0) return '已是最新，没有需要同步的变更。';
    return [
      if (pulled > 0) '收到 $pulled 条',
      if (pushed > 0) '发送 $pushed 条',
      if (unresolved > 0) '$unresolved 条等本机曲库出现对应曲目后再补',
      if (failed > 0) '$failed 条失败',
    ].join('，');
  }
}

class SyncEngine {
  SyncEngine(this._repo, this._server, this._config, {this.afterSync});

  final SyncRepository _repo;
  final SyncServer _server;
  final AppConfig _config;

  /// 每轮 L1 同步成功后跟着跑的（L2 文件同步的规划，providers.dart 接的）。
  /// 抛异常只记一行：L2 挂了不该把 L1 这一轮也判成失败。
  final Future<void> Function()? afterSync;

  /// 配对：拿配对码换设备 token，存进 config。
  Future<void> pair(String code) async {
    final r = await _server.pair(code.trim(), _config.syncDeviceName);
    _config.syncToken = r.token;
    _config.syncFingerprint = r.fingerprint;
    await _config.save();
  }

  /// 解除配对：清 token、游标归零、挂起队列清空。业务表不动——收藏和歌单
  /// 是本机资料，不该因为换了个服务器就没了。
  Future<void> unpair() async {
    _config.syncToken = '';
    _config.syncFingerprint = '';
    _config.syncLastSyncAt = 0;
    await _config.save();
    await _repo.reset();
  }

  Future<void> _tail = Future<void>.value();

  /// 一轮同步。启动 / 定时 / 设置页手动三条路都可能同时来，排成一条队——
  /// 两轮并发只是把同样的变更拉两遍（合并是幂等的），白费流量还可能交错。
  Future<SyncReport> syncOnce() {
    final run = _tail.then((_) => _syncOnce());
    // 队列的尾巴不带上结果：前一轮失败不该让后面排队的也都失败。
    _tail = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<SyncReport> _syncOnce() async {
    await _server.checkHealth();
    final status = await _repo.status();
    var cursor = status.pullCursor;
    var pulled = 0,
        applied = 0,
        stale = 0,
        duplicate = 0,
        unresolved = 0,
        failed = 0;

    while (true) {
      final page = await _server.pull(cursor, excludeDevice: status.deviceId);
      if (page.changes.isEmpty || page.nextSeq <= cursor) {
        // 没有给我的变更（都是自己推的 / 不同步的实体）：游标直接跳到服务器的
        // 最大 seq，不然每次同步都从老地方重新扫一遍。
        if (page.latestSeq > cursor) {
          await _repo.apply(const [], cursor: page.latestSeq);
        }
        break;
      }
      final rep = await _repo.apply(page.changes, cursor: page.nextSeq);
      pulled += page.changes.length;
      applied += rep.applied;
      stale += rep.stale;
      duplicate += rep.duplicate;
      unresolved += rep.unresolved;
      failed += rep.failed;
      cursor = page.nextSeq;
      if (page.changes.length < SyncApplyReport.kPullLimit) break;
    }

    var pushed = 0;
    while (true) {
      final local = await _repo.changes(limit: SyncApplyReport.kPushLimit);
      if (local.changes.isEmpty) break;
      await _server.push(local.changes);
      await _repo.markPushed(local.nextSeq);
      pushed += local.changes.length;
      if (local.changes.length < SyncApplyReport.kPushLimit) break;
    }

    final pending = await _repo.retryPending();
    _config.syncLastSyncAt = DateTime.now().millisecondsSinceEpoch;
    await _config.save();
    if (afterSync != null) {
      try {
        await afterSync!();
      } on Object catch (e) {
        debugPrint('L2 文件同步失败：$e');
      }
    }
    return SyncReport(
      pulled: pulled,
      pushed: pushed,
      applied: applied,
      stale: stale,
      duplicate: duplicate,
      unresolved: unresolved,
      failed: failed,
      pending: pending.pending,
    );
  }
}
