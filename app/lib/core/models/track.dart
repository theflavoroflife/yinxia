// design.md §5.2 的 tracks 表在 Dart 侧的样子，字段与
// core/src/ffi/handlers_library.cpp 的 trackToJson 一一对应。
//
// 手写 fromJson 而不是用 freezed/json_serializable：这些类都是**只读投影**，
// 不需要 copyWith，也不参与序列化回核心（写操作走各自的具名参数）。为这点
// 收益把 build_runner 引进来，换来的是每改一个字段就要跑一次代码生成。
import 'json.dart';

/// 一首曲目。字段语义见 design.md §5.2。
class Track {
  const Track({
    required this.id,
    required this.rootId,
    required this.path,
    required this.contentId,
    required this.title,
    required this.artist,
    required this.album,
    required this.albumArtist,
    required this.trackNo,
    required this.discNo,
    required this.year,
    required this.genre,
    required this.durationMs,
    required this.bitrate,
    required this.sampleRate,
    required this.channels,
    required this.format,
    required this.size,
    required this.mtime,
    required this.coverId,
    required this.sourceId,
    required this.remoteId,
    required this.addedAt,
    required this.rev,
    required this.updatedAt,
    required this.deletedAt,
    this.locator,
  });

  factory Track.fromJson(Map<String, dynamic> json) => Track(
        id: asString(json['id']),
        rootId: asString(json['rootId']),
        path: asString(json['path']),
        contentId: asStringOrNull(json['contentId']),
        title: asString(json['title']),
        artist: asString(json['artist']),
        album: asString(json['album']),
        albumArtist: asString(json['albumArtist']),
        trackNo: asIntOrNull(json['trackNo']),
        discNo: asIntOrNull(json['discNo']),
        year: asIntOrNull(json['year']),
        genre: asStringOrNull(json['genre']),
        durationMs: asInt(json['durationMs']),
        bitrate: asIntOrNull(json['bitrate']),
        sampleRate: asIntOrNull(json['sampleRate']),
        channels: asIntOrNull(json['channels']),
        format: asStringOrNull(json['format']),
        size: asInt(json['size']),
        mtime: asInt(json['mtime']),
        coverId: asStringOrNull(json['coverId']),
        sourceId: asStringOrNull(json['sourceId']),
        remoteId: asStringOrNull(json['remoteId']),
        addedAt: asInt(json['addedAt']),
        rev: asInt(json['rev']),
        updatedAt: asInt(json['updatedAt']),
        deletedAt: asIntOrNull(json['deletedAt']),
        locator: asStringOrNull(json['locator']),
      );

  /// UUIDv7，§5.1 的曲目身份。
  final String id;
  final String rootId;

  /// 相对 root 的路径，分隔符统一是 `/`（§5.2）。
  final String path;
  final String? locator;

  /// 音频帧的指纹，用于"文件移动了但内容没变"的识别。可能为空。
  final String? contentId;

  /// 标签里没有标题时核心会回退到文件名（§14.4 title_fallback），所以不会是空串。
  final String title;
  final String artist;
  final String album;

  /// 专辑的身份是 (albumArtist, album)，§6.2 借封面也按这个分组。
  final String albumArtist;
  final int? trackNo;
  final int? discNo;
  final int? year;
  final String? genre;
  final int durationMs;
  final int? bitrate;
  final int? sampleRate;
  final int? channels;

  /// `flac` / `mp3` / ...，小写。
  final String? format;
  final int size;

  /// 文件 mtime，毫秒。扫描靠 (size, mtime) 判断是否需要重新解析（§6.1）。
  final int mtime;

  /// 封面原图字节的 sha1；为 null 表示这首歌自己没有封面。注意**不等于**
  /// "取不到封面"——`cover.get` 还会按 §6.2 第三级去同专辑借一张。
  final String? coverId;

  /// 在线曲源（§6.4）。本地文件为 null。
  final String? sourceId;
  final String? remoteId;
  final int addedAt;

  /// §7 同步用的版本号。
  final int rev;
  final int updatedAt;

  /// 墓碑时间；非 null 表示这条已被删除。正常查询不会返回这种记录。
  final int? deletedAt;

  /// 用来显示的"艺术家"：曲目艺术家优先，空了退到专辑艺术家。
  String get displayArtist => artist.isNotEmpty ? artist : albumArtist;

  @override
  String toString() => 'Track($id, $title)';
}

/// `{total, items}` 形状的分页结果。total 是**过滤后的总数**，不是本页条数，
/// 所以 UI 能直接拿它算滚动条。
class Page<T> {
  const Page({required this.total, required this.items});

  factory Page.fromJson(
    Map<String, dynamic> json,
    T Function(Map<String, dynamic>) fromItem,
  ) =>
      Page(total: asInt(json['total']), items: asList(json['items'], fromItem));

  final int total;
  final List<T> items;

  bool get isEmpty => items.isEmpty;
  int get length => items.length;
}
