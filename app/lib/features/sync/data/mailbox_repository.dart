// 投递箱同步（design.md §19.12）里「本机库」那一半的 FFI 封装：同步库与密钥、
// 分段 / 快照的打包与合并、元信息文件、发布进度、对端台账、换设备 id。
//
// 和 SyncRepository 的分工：那边是 yinxiad 服务器模式的 sync.changes / apply；
// 这边是网盘投递箱的文件级调用。两边共用核心同一套 change_log 和合并逻辑，
// 但 Dart 侧各走各的引擎（§19.15）。二进制（.yxs）过 FFI 一律 base64，这里
// 原样透传，解 / 编在 mailbox_engine.dart 读写文件的时候做。
import '../../../core/core_client.dart';
import '../../../core/ffi/core_methods.dart';
import '../../../core/models/json.dart' show asList;
import '../../../core/models/now_playing.dart';
import '../../../core/models/sync.dart';
import '../../relay/data/relay_store.dart';

class MailboxRepository implements RelayStore {
  MailboxRepository(this._core);
  final CoreClient _core;

  // —— 同步库与密钥（§19.10.3）——

  /// 新建一个同步库。`key` 是派生密钥的 base64，只该进系统安全存储。
  Future<({String libraryJson, String libraryId, String key})> createLibrary(
      String passphrase) async {
    final data = await _core
        .call(CoreMethods.syncLibraryCreate, {'passphrase': passphrase});
    return (
      libraryJson: data['libraryJson'] as String,
      libraryId: data['libraryId'] as String,
      key: data['key'] as String,
    );
  }

  /// 用口令解开一份 library.json。口令错是 `ok:false`（不抛）。
  Future<({bool ok, String? key, String libraryId})> unlockLibrary(
      String libraryJson, String passphrase) async {
    final data = await _core.call(CoreMethods.syncLibraryUnlock, {
      'libraryJson': libraryJson,
      'passphrase': passphrase,
    });
    return (
      ok: data['ok'] == true,
      key: data['key'] as String?,
      libraryId: data['libraryId'] as String? ?? '',
    );
  }

  /// 把密钥交给核心（只进内存）。换了库时核心会清掉发布进度和对端台账。
  Future<void> setKey({
    required String key,
    required String libraryId,
    String appVersion = '',
  }) =>
      _core.call(CoreMethods.syncKeySet, {
        'key': key,
        'libraryId': libraryId,
        'appVersion': appVersion,
      });

  Future<void> clearKey() => _core.call(CoreMethods.syncKeyClear);

  // —— 分段 / 快照（§19.10.5 / §19.10.6 / §19.10.8）——

  Future<SyncStatus> status() async =>
      SyncStatus.fromJson(await _core.call(CoreMethods.syncStatus));

  Future<MailboxSegment> build({
    required int afterSeq,
    int limit = 500,
    List<String> excludeEntities = const [],
  }) =>
      _core.call(CoreMethods.syncMailboxBuild, {
        'afterSeq': afterSeq,
        'limit': limit,
        if (excludeEntities.isNotEmpty) 'excludeEntities': excludeEntities,
      }).then(MailboxSegment.fromJson);

  Future<MailboxSnapshot> snapshot({
    int? upTo,
    List<String> excludeEntities = const [],
  }) =>
      _core.call(CoreMethods.syncMailboxSnapshot, {
        if (upTo != null) 'upTo': upTo,
        if (excludeEntities.isNotEmpty) 'excludeEntities': excludeEntities,
      }).then(MailboxSnapshot.fromJson);

  /// [data] 是 .yxs 字节的 base64。解不开抛 `CoreException(tampered)`。
  Future<MailboxIngestReport> ingest({
    required String author,
    required String name,
    required String data,
  }) =>
      _core.call(CoreMethods.syncMailboxIngest, {
        'author': author,
        'name': name,
        'data': data,
      }).then(MailboxIngestReport.fromJson);

  // —— device.yxs / cursors.yxs ——

  /// 封装本机的元信息文件，返回 .yxs 字节的 base64。[name] 只认
  /// `device.yxs` / `cursors.yxs`。
  Future<String> sealMeta(String name, Map<String, dynamic> body) async =>
      (await _core.call(CoreMethods.syncMailboxSealMeta, {
        'name': name,
        'body': body,
      }))['data'] as String;

  /// 解开某个作者的元信息文件，返回第二行那个对象。
  Future<Map<String, dynamic>> openMeta({
    required String author,
    required String name,
    required String data,
  }) async =>
      (await _core.call(CoreMethods.syncMailboxOpenMeta, {
        'author': author,
        'name': name,
        'data': data,
      }))['body'] as Map<String, dynamic>? ??
      const {};

  // —— 发布进度（每个同步位置一份）——

  Future<SyncPubCursor> pubCursor(String accountId) async =>
      SyncPubCursor.fromJson(await _core
          .call(CoreMethods.syncPubCursor, {'accountId': accountId}));

  Future<void> setPubCursor(String accountId, int seq) => _core
      .call(CoreMethods.syncPubCursorSet, {'accountId': accountId, 'seq': seq});

  /// 全部发布进度清零（重新创建同步库时用），返回清掉的条数。
  Future<int> clearPubCursors() async =>
      (await _core.call(CoreMethods.syncPubCursorClear))['removed'] as int? ??
      0;

  // —— 对端台账 ——

  Future<List<SyncPeer>> peers() async {
    final data = await _core.call(CoreMethods.syncPeersList);
    return [
      for (final item in (data['items'] as List? ?? const []))
        if (item is Map<String, dynamic>) SyncPeer.fromJson(item),
    ];
  }

  /// 有则更新（只覆盖给了值的字段），没有则建一行。不动它读到了哪里。
  /// [locations] 给了就整份替换「在哪些同步位置上见过它」（空列表 = 清掉）。
  Future<void> touchPeer(String deviceId,
      {String? name,
      String? platform,
      int? lastSeenAt,
      int? ackedSeq,
      List<String>? locations}) async {
    await _core.call(CoreMethods.syncPeersTouch, {
      'deviceId': deviceId,
      if (name != null) 'name': name,
      if (platform != null) 'platform': platform,
      if (lastSeenAt != null) 'lastSeenAt': lastSeenAt,
      if (ackedSeq != null) 'ackedSeq': ackedSeq,
      if (locations != null) 'locations': locations,
    });
  }

  Future<void> hidePeer(String deviceId, bool hidden) => _core.call(
      CoreMethods.syncPeersHide, {'deviceId': deviceId, 'hidden': hidden});

  Future<void> removePeer(String deviceId) =>
      _core.call(CoreMethods.syncPeersRemove, {'deviceId': deviceId});

  // —— 换设备 id（§19.10.5）——

  Future<({String deviceId, String previous})> rotateDeviceId() async {
    final data = await _core.call(CoreMethods.syncRotateDeviceId);
    return (
      deviceId: data['deviceId'] as String,
      previous: data['previous'] as String,
    );
  }

  // —— 跨设备播放接力（design.md §21.3）——

  @override
  Future<bool> setNowPlaying({
    String? trackId,
    required int positionMs,
    required bool playing,
    int? ratePermille,
    int? durationMs,
    List<String>? queueIds,
  }) async {
    final data = await _core.call(CoreMethods.nowPlayingSet, {
      // 不给曲目（试听在线曲、队列清空）只可能是「没在播」。
      'playing': trackId != null && playing,
      if (trackId != null) ...{
        'trackId': trackId,
        'positionMs': positionMs,
        if (ratePermille != null) 'ratePermille': ratePermille,
        if (durationMs != null) 'durationMs': durationMs,
        if (queueIds != null) 'queueIds': queueIds,
      },
    });
    return data['ok'] == true && data['applied'] != false;
  }

  @override
  Future<Map<String, dynamic>?> ownNowPlaying() async {
    final record = (await _core.call(CoreMethods.nowPlayingOwn))['record'];
    return record is Map<String, dynamic> ? record : null;
  }

  @override
  Future<void> mergeNowPlaying(String deviceId,
      {String? name, Map<String, dynamic>? record}) async {
    await _core.call(CoreMethods.nowPlayingMerge, {
      'deviceId': deviceId,
      if (name != null) 'name': name,
      'record': record,
    });
  }

  @override
  Future<({int now, List<NowPlaying> items})> listNowPlaying() async {
    final data = await _core.call(CoreMethods.nowPlayingList);
    return (
      now: data['now'] as int? ?? 0,
      items: asList(data['items'], NowPlaying.fromJson),
    );
  }

  @override
  Future<({String? trackId, List<String> queueIds})> resolveNowPlaying(
      String deviceId) async {
    final data =
        await _core.call(CoreMethods.nowPlayingResolve, {'deviceId': deviceId});
    return (
      trackId: data['trackId'] as String?,
      queueIds: [
        for (final id in (data['queueIds'] as List? ?? const []))
          if (id is String) id,
      ],
    );
  }

  /// 挂起队列重试，返回 `{resolved, pending}`。
  Future<({int resolved, int pending})> retryPending() async {
    final data = await _core.call(CoreMethods.syncRetryPending);
    return (
      resolved: data['resolved'] as int? ?? 0,
      pending: data['pending'] as int? ?? 0
    );
  }

  /// 从对端同步的 Google Drive `catalog.yxs` 导入远程目录与曲目元数据，免去新设备全量重扫。
  Future<
      ({
        int rootsAdded,
        int rootsMatched,
        int staleRoots,
        int imported,
        int removed,
        int skipped,
      })> importDriveCatalog(
    String accountId,
    Map<String, dynamic> catalogBody,
  ) async {
    final data = await _core.call(CoreMethods.libraryRemoteImportCatalog, {
      'accountId': accountId,
      if (catalogBody['updatedAt'] is int)
        'updatedAt': catalogBody['updatedAt'],
      'roots': catalogBody['roots'] ?? const <Object?>[],
      'tracks': catalogBody['tracks'] ?? const <Object?>[],
    });
    return (
      rootsAdded: data['rootsAdded'] as int? ?? 0,
      rootsMatched: data['rootsMatched'] as int? ?? 0,
      staleRoots: data['staleRoots'] as int? ?? 0,
      imported: data['imported'] as int? ?? 0,
      removed: data['removed'] as int? ?? 0,
      skipped: data['skipped'] as int? ?? 0,
    );
  }
}
