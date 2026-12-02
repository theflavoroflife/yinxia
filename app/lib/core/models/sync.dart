// design.md §6.7：L1 同步在 Dart 侧的模型。变更本身（Change）由核心产出、
// 核心消费，Dart 只是搬运工——原样透传成 Map，不建类（建了就得多维护一份
// 字段表，而 Dart 根本不读里面的东西）。这里只有两个 UI 要显示的形状。
library;

/// `sync.status` 的返回：本机设备 id、流水的最大 seq、两个游标、挂起数。
class SyncStatus {
  const SyncStatus({
    required this.deviceId,
    required this.latestSeq,
    required this.pushCursor,
    required this.pullCursor,
    required this.pending,
  });

  factory SyncStatus.fromJson(Map<String, dynamic> j) => SyncStatus(
        deviceId: j['deviceId'] as String? ?? '',
        latestSeq: j['latestSeq'] as int? ?? 0,
        pushCursor: j['pushCursor'] as int? ?? 0,
        pullCursor: j['pullCursor'] as int? ?? 0,
        pending: j['pending'] as int? ?? 0,
      );

  final String deviceId;

  /// 本机 change_log 的最大 seq（含 tracks 那些不同步的行）。
  final int latestSeq;

  /// 已经推给服务器的最大 seq。
  final int pushCursor;

  /// 已经应用的、服务器流水的最大 seq。
  final int pullCursor;

  /// 挂起队列长度：本机库里还没找到曲目的收藏 / 歌单项变更。
  final int pending;
}

/// 一次 `sync.apply`（或服务器的 push）的账。各计数之和 = 入参条数。
class SyncApplyReport {
  const SyncApplyReport({
    required this.applied,
    required this.stale,
    required this.duplicate,
    required this.unresolved,
    required this.failed,
    this.results = const [],
  });

  factory SyncApplyReport.fromJson(Map<String, dynamic> j) => SyncApplyReport(
        applied: j['applied'] as int? ?? 0,
        stale: j['stale'] as int? ?? 0,
        duplicate: j['duplicate'] as int? ?? 0,
        unresolved: j['unresolved'] as int? ?? 0,
        failed: j['failed'] as int? ?? 0,
        results: [
          for (final r in (j['results'] as List? ?? const []))
            if (r is Map<String, dynamic>) r,
        ],
      );

  final int applied;
  final int stale;
  final int duplicate;

  /// 指向的曲目本机库里没有，进了挂起队列（等扫描完再试）。
  final int unresolved;
  final int failed;

  int get total => applied + stale + duplicate + unresolved + failed;

  /// 逐条结果 `{index, entityId, status, error?}`，只有排障时才看。
  final List<Map<String, dynamic>> results;

  /// 一条 pull / push 页：`changes` 按 seq 升序；`nextSeq` 是最后一条的 seq
  /// （没有新变更时等于请求时的 cursor），可以安全当游标用。
  static const int kPullLimit = 500;
  static const int kPushLimit = 200;
}

/// `sync.changes` / 服务器 `GET /sync/pull` 的返回。
class SyncChanges {
  const SyncChanges({
    required this.changes,
    required this.nextSeq,
    required this.latestSeq,
  });

  factory SyncChanges.fromJson(Map<String, dynamic> j) => SyncChanges(
        changes: [
          for (final c in (j['changes'] as List? ?? const []))
            if (c is Map<String, dynamic>) c,
        ],
        nextSeq: j['nextSeq'] as int? ?? 0,
        latestSeq: j['latestSeq'] as int? ?? 0,
      );

  final List<Map<String, dynamic>> changes;
  final int nextSeq;
  final int latestSeq;
}
