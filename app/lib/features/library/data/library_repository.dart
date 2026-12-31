// design.md §15 的套路：一个 *Repository 包一组 FFI 方法 + 订阅相关事件，
// 业务代码不碰 CoreClient.call，也就不碰裸字符串方法名和裸 Map。
import 'dart:convert';

import '../../../core/core_client.dart';
import '../../../core/ffi/core_methods.dart';
import '../../../core/models/library.dart';
import '../../../core/models/lyrics.dart';
import '../../../core/models/track.dart';

/// `library.tracks.query` 的排序字段。值必须和 handlers_library.cpp 的
/// parseSortField 对上——写错了核心会抛 invalid_arg。
enum TrackSortField {
  addedAt('addedAt'),
  title('title'),
  artist('artist'),
  album('album'),
  durationMs('durationMs'),
  random('random');

  const TrackSortField(this.wireName);
  final String wireName;
}

/// 当天本地 0 点（00:00:00.000）的 Unix 毫秒时间戳，用作「每日随机」排序的种子：
/// 同一天内每次打开和翻页顺序稳定，跨到次日自动换一套全新顺序。
int dailyRandomSeed([DateTime? now]) {
  final t = now ?? DateTime.now();
  return DateTime(t.year, t.month, t.day).millisecondsSinceEpoch;
}

/// 32 位无符号乘法，拆高低 16 位避免 dart2js（53 位浮点整数）溢丢精度。
int _mul32(int a, int b) {
  final aLo = a & 0xffff;
  final aHi = (a >>> 16) & 0xffff;
  final bLo = b & 0xffff;
  final bHi = (b >>> 16) & 0xffff;
  final lo = aLo * bLo;
  final mid = (aLo * bHi + aHi * bLo) & 0xffff;
  return (lo + (mid << 16)) & 0xffffffff;
}

/// FNV-1a-32 + Murmur3 fmix32，与 C++ 核心 `repo_tracks.cpp` 的 `dailyShuffleKey`
/// 字节级一致，确保电脑 / 手机和网页端在同一天看到相同的每日随机顺序。
int dailyShuffleKey(int seed, String trackId) {
  var h = 2166136261;
  void mix(int b) {
    h = _mul32((h ^ (b & 0xff)) & 0xffffffff, 16777619);
  }

  // 取 seed 的 8 字节小端表示（正时间戳 ≤ 53 位，用整除兼容 dart2js）。
  var s = seed < 0 ? 0 : seed;
  for (var i = 0; i < 8; i++) {
    mix(s % 256);
    s = s ~/ 256;
  }
  for (final b in utf8.encode(trackId)) {
    mix(b);
  }
  h ^= h >>> 16;
  h = _mul32(h, 0x85ebca6b);
  h ^= h >>> 13;
  h = _mul32(h, 0xc2b2ae35);
  h ^= h >>> 16;
  return h & 0xffffffff;
}

class TrackSort {
  const TrackSort({
    this.field = TrackSortField.addedAt,
    this.descending = false,
    this.seed,
  });

  final TrackSortField field;
  final bool descending;

  /// 仅当 [field] 为 [TrackSortField.random] 时生效（由 [dailyRandomSeed] 生成）。
  final int? seed;

  bool get isRandom => field == TrackSortField.random;

  Map<String, dynamic> toJson() => {
        'field': field.wireName,
        'desc': descending,
        if (seed != null) 'seed': seed,
      };
}

class TrackFilter {
  const TrackFilter({
    this.rootId,
    this.sourceKind,
    this.search,
    this.album,
    this.albumArtist,
    this.artist,
  });

  /// 只看某个 root 下的曲目。
  final String? rootId;

  /// 只看某种来源类型的曲目（`local` / `gdrive` / `webdav` / `baidu`）。
  final String? sourceKind;

  /// 在标题/艺术家/专辑上做 LIKE 匹配。注意核心目前**不转义** `%` 和 `_`
  /// （见 repo_library.cpp 的说明），用户输入里的这两个字符会当通配符。
  final String? search;

  /// 专辑详情页的精确过滤键（§5.2：专辑身份是 albumArtist+album 组合）。
  /// 空串是合法值——那是「未知专辑」那一堆；null 才是「不过滤」。
  final String? album;

  /// 见 [album]。
  final String? albumArtist;

  /// 艺术家详情页的精确过滤键（与 artists.query 的分组键一致）。
  final String? artist;

  bool get isEmpty =>
      rootId == null &&
      sourceKind == null &&
      search == null &&
      album == null &&
      albumArtist == null &&
      artist == null;

  Map<String, dynamic> toJson() => {
        if (rootId != null) 'rootId': rootId,
        if (sourceKind != null) 'sourceKind': sourceKind,
        if (search != null) 'search': search,
        if (album != null) 'album': album,
        if (albumArtist != null) 'albumArtist': albumArtist,
        if (artist != null) 'artist': artist,
      };
}

/// 曲库的读写入口：根目录管理、扫描、查询、封面。
class LibraryRepository {
  LibraryRepository(this._core);
  final CoreClient _core;

  // —— 根目录 ——

  /// 把一个目录纳入曲库，返回 rootId。**不触发扫描**——用户通常要先把几个
  /// 目录都加上再统一扫一次。重复添加同一路径返回原来的 id。
  Future<String> addRoot(String path) async {
    final data = await _core.call(CoreMethods.libraryAddRoot, {'path': path});
    return data['rootId'] as String;
  }

  /// 移除一个根目录。**两个取值都会让本机库里这个根下的曲目消失**
  /// （`tracks.root_id` 是 NOT NULL 外键，跟着根一起被删；文件不动）。
  /// [deleteTracks] 决定的是要不要同步给其他设备：true 先给曲目和收藏打
  /// 墓碑并写 change_log，别的设备同步后也删掉各自的副本；false 什么都不写，
  /// 别的设备保留（design.md §6.1 的补充说明）。
  Future<void> removeRoot(String rootId, {bool deleteTracks = false}) async {
    await _core.call(CoreMethods.libraryRemoveRoot, {
      'rootId': rootId,
      'deleteTracks': deleteTracks,
    });
  }

  Future<List<LibraryRoot>> roots() async {
    final data = await _core.call(CoreMethods.libraryRoots);
    return [
      for (final e in (data['items'] as List? ?? const []))
        if (e is Map<String, dynamic>) LibraryRoot.fromJson(e),
    ];
  }

  // —— 查询 ——

  Future<Page<Track>> queryTracks({
    TrackFilter? filter,
    TrackSort? sort,
    bool dedupe = false,
    int offset = 0,
    int limit = 200,
  }) async {
    final data = await _core.call(CoreMethods.libraryTracksQuery, {
      if (filter != null && !filter.isEmpty) 'filter': filter.toJson(),
      if (sort != null) 'sort': sort.toJson(),
      'dedupe': dedupe,
      'offset': offset,
      'limit': limit,
    });
    return Page.fromJson(data, Track.fromJson);
  }

  /// 取单首曲目。不存在时抛 `CoreException(not_found)`。
  Future<Track> getTrack(String id) async {
    final data = await _core.call(CoreMethods.libraryTracksGet, {'id': id});
    return Track.fromJson(data['track'] as Map<String, dynamic>);
  }

  Future<List<Track>> alternates(String id) async {
    final data =
        await _core.call(CoreMethods.libraryTracksAlternates, {'id': id});
    return [
      for (final item in data['items'] as List? ?? const [])
        if (item is Map<String, dynamic>) Track.fromJson(item),
    ];
  }

  /// 按 id 批量加载曲目，缺失的 id 不进结果。
  /// 每批最多 500 个 id，与 §4.2 的跨 FFI 约定一致。
  Future<Map<String, Track>> getTracksById(Iterable<String> ids) async {
    const batchSize = 500;
    final uniqueIds = ids.where((id) => id.isNotEmpty).toSet().toList();
    final tracks = <String, Track>{};
    for (var start = 0; start < uniqueIds.length; start += batchSize) {
      final remaining = uniqueIds.length - start;
      final count = remaining < batchSize ? remaining : batchSize;
      final data = await _core.call(CoreMethods.libraryTracksGetMany, {
        'ids': uniqueIds.sublist(start, start + count),
      });
      for (final item in data['items'] as List) {
        final track = Track.fromJson(item as Map<String, dynamic>);
        tracks[track.id] = track;
      }
    }
    return tracks;
  }

  /// FR-1.9 手动编辑标签。[fields] 只放要改的键：`title / artist / album /
  /// albumArtist / genre`（String，空串 = 清掉）、`trackNo / discNo / year`
  /// （int，null = 清掉）；没放的键不动。`title / trackNo / discNo` 只能配单个
  /// id（整专辑一起改的是专辑级字段）。[writeFile] 把文件也改了——先拷副本改、
  /// 再替换回去，写失败核心会抛 `io_error` 且**整批不落库**；手机上文件可能不可
  /// 写，传 false 只改库。返回每首的 `fileWritten`。核心改完会发 `library.changed`，
  /// 列表自动刷新。
  Future<List<({String id, bool fileWritten})>> updateTags(
    List<String> ids,
    Map<String, Object?> fields, {
    bool writeFile = true,
  }) async {
    final data = await _core.call(CoreMethods.libraryTracksUpdateTags, {
      'ids': ids,
      ...fields,
      'writeFile': writeFile,
    });
    return [
      for (final e in (data['items'] as List? ?? const []))
        if (e is Map<String, dynamic>)
          (
            id: e['id'] as String,
            fileWritten: e['fileWritten'] as bool? ?? false
          ),
    ];
  }

  Future<Page<Album>> queryAlbums({
    String? search,
    bool dedupe = false,
    int offset = 0,
    int limit = 200,
  }) async {
    final data = await _core.call(CoreMethods.libraryAlbumsQuery, {
      if (search != null) 'filter': {'search': search},
      'dedupe': dedupe,
      'offset': offset,
      'limit': limit,
    });
    return Page.fromJson(data, Album.fromJson);
  }

  Future<Page<Artist>> queryArtists({
    String? search,
    bool dedupe = false,
    int offset = 0,
    int limit = 200,
  }) async {
    final data = await _core.call(CoreMethods.libraryArtistsQuery, {
      if (search != null) 'filter': {'search': search},
      'dedupe': dedupe,
      'offset': offset,
      'limit': limit,
    });
    return Page.fromJson(data, Artist.fromJson);
  }

  /// 某个 root 的目录树。返回的是根节点，它的 name/path 都是空串。
  Future<FolderNode> folders(String rootId) async {
    final data =
        await _core.call(CoreMethods.libraryFoldersQuery, {'rootId': rootId});
    return FolderNode.fromJson(data['tree'] as Map<String, dynamic>);
  }

  /// [rootId] 省略表示统计整个库。
  Future<LibraryStats> stats({String? rootId}) async {
    final data = await _core.call(CoreMethods.libraryStats, {
      if (rootId != null) 'rootId': rootId,
    });
    return LibraryStats.fromJson(data);
  }

  // —— 扫描（§6.1）——

  /// 开始扫描，返回 scanId。[rootIds] 省略表示扫描全部启用的 root。
  /// 已有扫描在跑时抛 `CoreException(busy)`。
  Future<String> startScan({List<String>? rootIds}) async {
    final data = await _core.call(CoreMethods.libraryScanStart, {
      if (rootIds != null) 'rootIds': rootIds,
    });
    return data['scanId'] as String;
  }

  /// 取消扫描。返回 false 表示"没有东西可取消"——这不是错误：用户点取消
  /// 和扫描自然结束之间天然有竞态。
  Future<bool> cancelScan({String? scanId}) async {
    final data = await _core.call(CoreMethods.libraryScanCancel, {
      if (scanId != null) 'scanId': scanId,
    });
    return data['ok'] == true;
  }

  Future<ScanStatus> scanStatus() async {
    return ScanStatus.fromJson(await _core.call(CoreMethods.libraryScanStatus));
  }

  /// 扫描进度事件（§4.3，核心侧已节流到 250ms 一条）。
  Stream<Map<String, dynamic>> get scanProgress => _core.events
      .where((e) => e.type == CoreEvents.scanProgress)
      .map((e) => e.payload);

  /// 扫描结束事件，每次扫描必发且只发一条。
  Stream<Map<String, dynamic>> get scanDone => _core.events
      .where((e) => e.type == CoreEvents.scanDone)
      .map((e) => e.payload);

  /// 曲库内容变了，列表该刷新了。
  Stream<String> get libraryChanged => _core.events
      .where((e) => e.type == CoreEvents.libraryChanged)
      .map((e) => e.payload['scope'] as String? ?? '');

  // —— 封面（§6.2）——

  /// 取封面文件路径。[px] 只能是 0（原图）/ 160 / 320，别的值会被核心拒掉。
  ///
  /// 返回 null 表示**没有可显示的封面**（这首歌没有，同专辑也借不到），
  /// UI 该上占位图——那是 §6.2 优先级的第四级，核心不管。
  Future<String?> coverPath(String trackId, {int px = 0}) async {
    final data = await _core.call(CoreMethods.coverGet, {
      'trackId': trackId,
      'px': px,
    });
    return data['path'] as String?;
  }

  /// 按 coverId 直取封面：专辑/曲目聚合（`Album.coverId`、`Track.coverId`）
  /// 带出来的 sha1 就是这个方法的入参。和 [coverPath] 的差别：不做同专辑
  /// 借封面（聚合时已经借过了），未知 id / 缓存缺文件一律 null 而非错误。
  ///
  /// 专辑网格走这一条：`px: 160` 的缩略图对网格尺寸刚好，也省解码。
  Future<String?> coverPathById(String coverId, {int px = 0}) async {
    final data = await _core.call(CoreMethods.coverGet, {
      'coverId': coverId,
      'px': px,
    });
    return data['path'] as String?;
  }

  // —— 歌词（§6.2）——

  /// 同名 .lrc 优先、其次内嵌。没有歌词返回 [Lyrics.isEmpty] 的结果而不是
  /// 抛错；曲目不存在才抛 `CoreException(not_found)`。核心不缓存，每次都
  /// 重新读文件——用户改了 .lrc，重开播放页就能看到。
  Future<Lyrics> lyrics(String trackId) async {
    final data = await _core.call(CoreMethods.lyricsGet, {'trackId': trackId});
    return Lyrics.fromJson(data);
  }

  /// `lyrics.parse`：在线歌词取回的 LRC 文本交给核心解析（§6.2「在线歌词」）。
  /// 和 [lyrics] 同一个解析器、同一个行表形状，只是文本来自调用方；译文 /
  /// 音译是单独的整段文本时分开给，核心按时间戳合并。结果的 source 固定是
  /// `online`，来源那家由调用方补（`Lyrics.withProvider`）。
  Future<Lyrics> parseLyrics({
    required String text,
    String translation = '',
    String transliteration = '',
    String source = 'online',
  }) async {
    final data = await _core.call(CoreMethods.lyricsParse, {
      'text': text,
      if (translation.isNotEmpty) 'translation': translation,
      if (transliteration.isNotEmpty) 'transliteration': transliteration,
    });
    return Lyrics.fromJson({...data, 'source': source});
  }
}

/// 曲目的绝对文件路径。[Track.path] 是相对所属 root 的（核心内部自己拼），
/// 转码（§6.6）这类要把路径递给碰文件系统的入口时，得在这里拼回绝对。
///
/// 曲目的 root 不在列表里时（比如根刚被移除，播放队列里还留着旧曲目）
/// 返回原样的相对路径——让核心用 `input_error` 把话说清楚，比在这层猜一个
/// 路径好。
String absoluteTrackPath(Track track, List<LibraryRoot> roots) {
  for (final r in roots) {
    if (r.id == track.rootId) {
      // root.path 以 '\' 结尾与否都拼得上：'/' 在 Windows 的文件系统里
      // 同样是分隔符，核心的 std::filesystem 认。
      return '${r.path}/${track.path}';
    }
  }
  return track.path;
}
