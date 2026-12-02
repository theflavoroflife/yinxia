// sync.* 的 Repository（design.md §6.7）：L1 同步里「本机库」那一半。HTTP 在
// sync_server.dart，两者由 sync_engine.dart 串起来。
import '../../../core/ffi/core_client.dart';
import '../../../core/ffi/core_methods.dart';
import '../../../core/models/sync.dart';

class SyncRepository {
  SyncRepository(this._core);
  final CoreClient _core;

  Future<SyncStatus> status() async =>
      SyncStatus.fromJson(await _core.call(CoreMethods.syncStatus));

  /// 本机 change_log 里 [afterSeq] 之后（缺省 = push 游标之后）的变更。
  /// [excludeDevice] 跳过该设备的变更——充当 hub 的桌面端回给推送者时用。
  Future<SyncChanges> changes(
          {int? afterSeq,
          int limit = SyncApplyReport.kPullLimit,
          String? excludeDevice}) async =>
      SyncChanges.fromJson(await _core.call(CoreMethods.syncChanges, {
        'limit': limit,
        if (afterSeq != null) 'afterSeq': afterSeq,
        if (excludeDevice != null) 'excludeDevice': excludeDevice,
      }));

  /// 把拉下来的变更合进本机库。[cursor] = 服务器给的 nextSeq，和变更同一个
  /// 事务落地。[echo] 只有充当 hub 的桌面端才开。
  Future<SyncApplyReport> apply(
    List<Map<String, dynamic>> changes, {
    int? cursor,
    bool echo = false,
    bool requireComplete = false,
  }) async =>
      SyncApplyReport.fromJson(await _core.call(CoreMethods.syncApply, {
        'changes': changes,
        if (cursor != null) 'cursor': cursor,
        if (echo) 'echo': true,
        if (requireComplete) 'requireComplete': true,
      }));

  Future<void> markPushed(int seq) async =>
      _core.call(CoreMethods.syncMarkPushed, {'seq': seq});

  /// 挂起队列重试，返回 `{resolved, pending}`。
  Future<({int resolved, int pending})> retryPending() async {
    final data = await _core.call(CoreMethods.syncRetryPending);
    return (
      resolved: data['resolved'] as int? ?? 0,
      pending: data['pending'] as int? ?? 0
    );
  }

  /// 两个游标归零 + 清空挂起队列。换服务器 / 「解除配对」时用；不动业务表。
  Future<void> reset() async => _core.call(CoreMethods.syncReset);
}
