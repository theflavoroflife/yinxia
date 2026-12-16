// L2 文件同步（requirements §8.4，design.md §6.7）：把「随身携带」的歌单里本机
// 还没有的歌，从同步服务器的曲库里拉下来。
//
// 怎么认歌：歌单项只带跨设备身份（§5.1：content_id → source+remote → 指纹），
// 服务器曲库（`GET /api/v1/tracks`）按同一套三级规则匹配——所以手机上一首
// 歌只需要在歌单里（L1 同步过来的占位项），不需要本机有文件。
//
// 怎么拉：**复用下载队列**（`download.enqueue` with kind=l2）：续传、并发、进度、
// 下载页的 UI 都是现成的；文件落进下载目录（本来就是库根）→ 入库 → 同步的
// 挂起队列里指向这首歌的占位项自动解析（核心在入库后调 retryPending）。
//
// 不做的（v1）：全量镜像、本地配额淘汰、让服务器按音质转码（NAS 性能弱，§8.4
// 说默认关）。仅 Wi-Fi 沿用 download.wifiOnly：计费网络下这一轮不入队，下一轮再说。
library;

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/app_config.dart';
import '../../core/models/download.dart';
import '../../core/models/playlist.dart';
import '../../core/models/track.dart';
import '../downloads/data/download_repository.dart';
import '../library/data/library_repository.dart';
import '../playlist/data/playlist_repository.dart';
import 'data/sync_server.dart';

/// L2 用的 sourceId（downloads.source_id，下载页 / removeAlbum 按它分组）。
const kL2SourceId = 'yinxia-l2';

/// 一轮 L2 规划的账。
class L2Report {
  const L2Report({
    required this.wanted,
    required this.alreadyLocal,
    required this.queued,
    required this.alreadyQueued,
    required this.notOnServer,
    required this.deferredMetered,
  });

  /// 随身携带的歌单里一共多少首（去重）。
  final int wanted;
  final int alreadyLocal;

  /// 这一轮新入队的。
  final int queued;
  final int alreadyQueued;

  /// 服务器曲库里也没有的（NAS 上没这张专辑 / 还没扫完）。
  final int notOnServer;

  /// 计费网络下推迟入队的。
  final int deferredMetered;

  bool get changed => queued > 0;

  String summary() {
    if (wanted == 0) return yxTr('没有标记随身携带的歌单。');
    return [
      yxTr('随身携带 {n} 首', {'n': wanted}),
      if (queued > 0) yxTr('新拉取 {n} 首', {'n': queued}),
      if (alreadyQueued > 0) yxTr('{n} 首在队列里', {'n': alreadyQueued}),
      if (alreadyLocal > 0) yxTr('{n} 首本机已有', {'n': alreadyLocal}),
      if (deferredMetered > 0) yxTr('{n} 首等 Wi-Fi', {'n': deferredMetered}),
      if (notOnServer > 0) yxTr('{n} 首服务器上没有', {'n': notOnServer}),
    ].join(yxTr('，'));
  }
}

/// 把 `trackRef` 字符串拆回 hint（`db/track_identity.h` 的三种格式）。
/// 拆不出来返回 null。
Map<String, dynamic>? hintFromTrackRef(String? ref) {
  if (ref == null || ref.isEmpty) return null;
  if (ref.startsWith('cid:')) {
    return {'contentId': ref.substring(4)};
  }
  if (ref.startsWith('src:')) {
    final rest = ref.substring(4);
    final colon = rest.indexOf(':');
    if (colon <= 0) return null;
    return {
      'sourceId': rest.substring(0, colon),
      'remoteId': rest.substring(colon + 1)
    };
  }
  if (ref.startsWith('fp:')) {
    final parts = ref.substring(3).split('|');
    if (parts.length < 4) return null;
    final sec = int.tryParse(parts[3]);
    return {
      'albumArtist': parts[0],
      'album': parts[1],
      'title': parts[2],
      if (sec != null) 'durationMs': sec * 1000,
    };
  }
  return null;
}

/// 本机曲目 → hint（字段同核心的 trackHintOf）。
Map<String, dynamic> hintOfTrack(Track t) => {
      'contentId': t.contentId,
      'sourceId': t.sourceId,
      'remoteId': t.remoteId,
      'title': t.title,
      'artist': t.artist,
      'album': t.album,
      'albumArtist': t.albumArtist,
      'durationMs': t.durationMs,
    };

String? _str(Map<String, dynamic> m, String key) {
  final v = m[key];
  return v is String && v.isNotEmpty ? v : null;
}

int? _int(Map<String, dynamic> m, String key) {
  final v = m[key];
  return v is int ? v : null;
}

/// 三级匹配（和核心 resolveTrack 同一套顺序）：content_id → source+remote →
/// 指纹（albumArtist + album + title，时长 ±2s）。[candidates] 里第一个中的。
Map<String, dynamic>? matchHint(
    Map<String, dynamic> hint, Iterable<Map<String, dynamic>> candidates) {
  final cid = _str(hint, 'contentId');
  if (cid != null) {
    for (final c in candidates) {
      if (_str(c, 'contentId') == cid) return c;
    }
  }
  final sid = _str(hint, 'sourceId');
  final rid = _str(hint, 'remoteId');
  if (sid != null && rid != null) {
    for (final c in candidates) {
      if (_str(c, 'sourceId') == sid && _str(c, 'remoteId') == rid) return c;
    }
  }
  final title = _str(hint, 'title');
  final duration = _int(hint, 'durationMs');
  if (title == null || duration == null) return null;
  for (final c in candidates) {
    if (_str(c, 'title') != title) continue;
    if ((c['albumArtist'] ?? '') != (hint['albumArtist'] ?? '')) continue;
    if ((c['album'] ?? '') != (hint['album'] ?? '')) continue;
    final d = _int(c, 'durationMs');
    if (d != null && (d - duration).abs() <= 2000) return c;
  }
  return null;
}

/// 落盘用的扩展名：服务器曲目的 format（扫描器认出的容器），不像扩展名就从
/// path 的扩展名取；都不行按 flac（核心会校验 1–10 位字母数字，非法就不带）。
String extensionOfServerTrack(Map<String, dynamic> t) {
  bool safe(String? e) =>
      e != null && RegExp(r'^[A-Za-z0-9]{1,10}$').hasMatch(e);
  final format = t['format'];
  if (safe(format)) return format.toLowerCase();
  final path = t['path'];
  if (path is String && path.contains('.')) {
    final ext = path.split('.').last;
    if (safe(ext)) return ext.toLowerCase();
  }
  return 'flac';
}

class L2Sync {
  L2Sync(this._server, this._downloads, this._library, this._playlists,
      this._config)
      : _pairingToken = _config.syncToken;

  final SyncServer _server;
  final DownloadRepository _downloads;
  final LibraryRepository _library;
  final PlaylistRepository _playlists;
  final AppConfig _config;
  final String _pairingToken;
  bool _disposed = false;

  void dispose() => _disposed = true;

  bool get _active => !_disposed && _config.syncToken == _pairingToken;

  static const _empty = L2Report(
    wanted: 0,
    alreadyLocal: 0,
    queued: 0,
    alreadyQueued: 0,
    notOnServer: 0,
    deferredMetered: 0,
  );

  /// 跑一轮：收集随身携带的歌 → 对照服务器曲库 → 缺的入队。
  /// [isMetered] 为 true（移动数据 + 仅 Wi-Fi 开着）时只算账不入队。
  Future<L2Report> plan({bool isMetered = false}) async {
    final carry = _config.syncCarryPlaylists;
    if (!_active || carry.isEmpty) return _empty;

    // 1. 想要的歌：按 hint 去重（同一首在两个歌单里只拉一次）。
    final wanted = <String, Map<String, dynamic>>{}; // key → hint
    final localKeys = <String>{};
    for (final playlistId in carry) {
      if (!_active) return _empty;
      List<PlaylistItem> items;
      try {
        items = await _playlists.items(playlistId);
      } on Object {
        continue; // 歌单被删了 / 还没同步过来
      }
      for (final item in items) {
        if (!_active) return _empty;
        Map<String, dynamic>? hint;
        var local = false;
        if (item.trackId != null && item.trackId!.isNotEmpty) {
          try {
            hint = hintOfTrack(await _library.getTrack(item.trackId!));
            local = true;
          } on Object {
            // 曲目行不在了：按占位项处理。
          }
        }
        hint ??= hintFromTrackRef(item.trackRef);
        if (hint == null) continue;
        final key = _hintKey(hint);
        wanted[key] = hint;
        if (local) localKeys.add(key);
      }
    }
    if (!_active || wanted.isEmpty) return _empty;

    // 2. 服务器曲库全量拉一遍（分页 200）。一万首也就五十次请求，L2 规划
    //    不是热路径，先这样。
    final serverTracks = <Map<String, dynamic>>[];
    var offset = 0;
    while (true) {
      final page = await _server.listTracks(offset: offset, limit: 200);
      if (!_active) return _empty;
      serverTracks.addAll(page.items);
      offset += page.items.length;
      if (page.items.isEmpty || offset >= page.total) break;
    }

    // 3. 已经在队列里的 l2 任务（任何状态）：核心按 (source_id, remote_id) 去重，
    //    done 的不会再下，但这里先跳过省一次 FFI。
    final queuedKeys = <String>{};
    final existing = await _downloads.list();
    if (!_active) return _empty;
    for (final t in existing) {
      if (t.kind != 'l2') continue;
      for (final c in serverTracks) {
        if (c['id'] == t.remoteId) queuedKeys.add(_hintKey(c));
      }
    }

    // 4. 对账。
    var alreadyLocal = 0,
        queued = 0,
        alreadyQueued = 0,
        notOnServer = 0,
        deferred = 0;
    for (final entry in wanted.entries) {
      if (!_active) break;
      if (localKeys.contains(entry.key)) {
        alreadyLocal++;
        continue;
      }
      final server = matchHint(entry.value, serverTracks);
      if (server == null) {
        notOnServer++;
        continue;
      }
      final serverKey = _hintKey(server);
      if (queuedKeys.contains(serverKey)) {
        alreadyQueued++;
        continue;
      }
      if (isMetered) {
        deferred++;
        continue;
      }
      await _enqueueFromServer(server);
      queuedKeys.add(serverKey);
      queued++;
    }
    return L2Report(
      wanted: wanted.length,
      alreadyLocal: alreadyLocal,
      queued: queued,
      alreadyQueued: alreadyQueued,
      notOnServer: notOnServer,
      deferredMetered: deferred,
    );
  }

  Future<void> _enqueueFromServer(Map<String, dynamic> t) async {
    final id = t['id'] as String;
    await _downloads.enqueue(DownloadRequest(
      sourceId: kL2SourceId,
      remoteId: id,
      url: _server.trackStreamUrl(id),
      format: extensionOfServerTrack(t),
      title: (t['title'] as String?) ?? id,
      artist: t['artist'] as String?,
      album: t['album'] as String?,
      kind: 'l2',
      headers: _server.authHeaders,
    ));
  }

  /// 去重键：身份三级里最具体的那一级。
  static String _hintKey(Map<String, dynamic> h) {
    final cid = _str(h, 'contentId');
    if (cid != null) return 'cid:$cid';
    final sid = _str(h, 'sourceId');
    final rid = _str(h, 'remoteId');
    if (sid != null && rid != null) return 'src:$sid:$rid';
    final d = _int(h, 'durationMs');
    return 'fp:${h['albumArtist'] ?? ''}|${h['album'] ?? ''}|${h['title'] ?? ''}|${d == null ? '' : (d / 1000).round()}';
  }
}
