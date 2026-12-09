// design.md §6.7：L1 同步在 Dart 侧的模型。变更本身（Change）由核心产出、
// 核心消费，Dart 只是搬运工——原样透传成 Map，不建类（建了就得多维护一份
// 字段表，而 Dart 根本不读里面的东西）。这里只有 UI 要显示的形状，
// 外加阶段 4 投递箱那几个文件级调用的壳（§19.10.5 / §19.10.6 / §19.10.8）。
library;

/// `sync.status` 的返回：本机设备 id、流水的最大 seq、两个游标、挂起数。
class SyncStatus {
  const SyncStatus({
    required this.deviceId,
    required this.latestSeq,
    required this.pushCursor,
    required this.pullCursor,
    required this.pending,
    this.hasKey = false,
    this.libraryId = '',
    this.retiredDeviceIds = const [],
  });

  factory SyncStatus.fromJson(Map<String, dynamic> j) => SyncStatus(
        deviceId: j['deviceId'] as String? ?? '',
        latestSeq: j['latestSeq'] as int? ?? 0,
        pushCursor: j['pushCursor'] as int? ?? 0,
        pullCursor: j['pullCursor'] as int? ?? 0,
        pending: j['pending'] as int? ?? 0,
        hasKey: j['hasKey'] == true,
        libraryId: j['libraryId'] as String? ?? '',
        retiredDeviceIds: [
          for (final id in (j['retiredDeviceIds'] as List? ?? const []))
            if (id is String) id,
        ],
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

  /// 投递箱的密钥在不在核心内存里（§19.10.3 落地注）。每次启动由 Dart 从系统
  /// 安全存储取出来交进去；false = 还没交，同步没开。
  final bool hasKey;

  /// 本机属于哪个同步库（meta `sync_library_id`）。空 = 没加入过。
  final String libraryId;

  /// 本机以前的设备 id（§19.10.5 换设备 id）。它们在同步位置上的目录还是
  /// 本机发的，拉取时要跳过；设置页把它们折叠成「本机以前的身份」。
  final List<String> retiredDeviceIds;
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

/// `sync.mailbox.ingest` 的返回：合并的账 + 这份文件在作者流里的位置。
/// `failed > 0` 表示整份（连同该作者的游标）已经回滚，下一轮会从这一份重来。
class MailboxIngestReport extends SyncApplyReport {
  const MailboxIngestReport({
    required super.applied,
    required super.stale,
    required super.duplicate,
    required super.unresolved,
    required super.failed,
    super.results,
    required this.from,
    required this.to,
    required this.rows,
    required this.skipped,
  });

  factory MailboxIngestReport.fromJson(Map<String, dynamic> j) =>
      MailboxIngestReport(
        applied: j['applied'] as int? ?? 0,
        stale: j['stale'] as int? ?? 0,
        duplicate: j['duplicate'] as int? ?? 0,
        unresolved: j['unresolved'] as int? ?? 0,
        failed: j['failed'] as int? ?? 0,
        results: [
          for (final r in (j['results'] as List? ?? const []))
            if (r is Map<String, dynamic>) r,
        ],
        from: j['from'] as int? ?? 0,
        to: j['to'] as int? ?? 0,
        rows: j['total'] as int? ?? 0,
        skipped: j['skipped'] as int? ?? 0,
      );

  /// 头里的 from（快照为 0）。
  final int from;

  /// 头里的 to / upTo。成功时该作者的游标推到这里。
  final int to;

  /// 文件里的变更行数（含被跳过的）。
  final int rows;

  /// seq 不大于该作者已有的游标、这次没再应用的行数。
  final int skipped;
}

/// `sync.mailbox.build` 的返回。没有可发的行时 [name] / [data] 为 null。
class MailboxSegment {
  const MailboxSegment({
    this.name,
    this.data,
    this.from = 0,
    this.to = 0,
    this.count = 0,
  });

  factory MailboxSegment.fromJson(Map<String, dynamic> j) => MailboxSegment(
        name: j['name'] as String?,
        data: j['data'] as String?,
        from: j['from'] as int? ?? 0,
        to: j['to'] as int? ?? 0,
        count: j['count'] as int? ?? 0,
      );

  /// `seg-<from:012>-<to:012>.yxs`。
  final String? name;

  /// .yxs 字节的 base64（二进制过 FFI 的约定，design.md §4.4）。
  final String? data;

  /// 这一批里真正发出去的首尾 seq（中间有被过滤掉的空洞没关系）。
  final int from;
  final int to;
  final int count;
}

/// `sync.mailbox.snapshot` 的返回；空快照也有一份合法文件（count = 0）。
class MailboxSnapshot {
  const MailboxSnapshot({
    required this.name,
    required this.data,
    required this.upTo,
    required this.count,
  });

  factory MailboxSnapshot.fromJson(Map<String, dynamic> j) => MailboxSnapshot(
        name: j['name'] as String? ?? '',
        data: j['data'] as String? ?? '',
        upTo: j['upTo'] as int? ?? 0,
        count: j['count'] as int? ?? 0,
      );

  /// `snap-<upTo:012>.yxs`。
  final String name;
  final String data;
  final int upTo;
  final int count;
}

/// `sync.pubCursor {accountId}` 的返回。
class SyncPubCursor {
  const SyncPubCursor({
    required this.seq,
    required this.latestSeq,
    required this.logRows,
  });

  factory SyncPubCursor.fromJson(Map<String, dynamic> j) => SyncPubCursor(
        seq: j['seq'] as int? ?? 0,
        latestSeq: j['latestSeq'] as int? ?? 0,
        logRows: j['logRows'] as int? ?? 0,
      );

  /// 已经发布到该位置的本机 change_log 最大 seq。0 = 这个位置还没发过。
  final int seq;

  /// 本机 change_log 的最大 seq（含不同步的行）。
  final int latestSeq;

  /// change_log 里同步实体的行数——「老用户第一次启用先发快照」拿它比。
  final int logRows;
}

/// `sync.peers.list` 的一项：一台设备在本机台账里的样子。
class SyncPeer {
  const SyncPeer({
    required this.deviceId,
    this.name = '',
    this.platform = '',
    this.lastSeq = 0,
    this.ackedSeq = 0,
    this.lastSeenAt = 0,
    this.hidden = false,
    this.locations = const [],
  });

  factory SyncPeer.fromJson(Map<String, dynamic> j) => SyncPeer(
        deviceId: j['deviceId'] as String? ?? '',
        name: j['name'] as String? ?? '',
        platform: j['platform'] as String? ?? '',
        lastSeq: j['lastSeq'] as int? ?? 0,
        ackedSeq: j['ackedSeq'] as int? ?? 0,
        lastSeenAt: j['lastSeenAt'] as int? ?? 0,
        hidden: j['hidden'] == true,
        locations: [
          for (final id in (j['locations'] as List? ?? const []))
            if (id is String) id,
        ],
      );

  final String deviceId;
  final String name;
  final String platform;

  /// 本机读到了它发布流的哪里。
  final int lastSeq;

  /// 它读到了本机发布流的哪里（来自它的 cursors.yxs）。
  final int ackedSeq;

  /// 它 device.yxs 里的 lastSeenAt。
  final int lastSeenAt;
  final bool hidden;

  /// 本机在哪些同步位置（账号 id）上见过它的目录，由引擎每轮维护（design.md
  /// §19.14）。空 = 不知道；设置页据此提示「本机读不到它所在的位置」。
  final List<String> locations;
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
