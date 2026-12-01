// §4.2 的 `download.*` 与 §4.3 的 `download.progress` / `download.done` /
// `download.error`（design.md §6.5）。
//
// 和 transcode.dart 一样只做"JSON ↔ 类型"，不做校验：URL 合不合法、并发度
// 在不在 1–6 之内都由核心说了算，在这边再写一遍只会在两边漂移时变成
// "App 自己拦下了一个其实合法的参数"。
library;

import 'json.dart';

/// 任务状态（design.md §6.5 的 `downloads.state`）。
///
/// 注意 `paused` 和 `cancelled` 的区别不在这个枚举里，而在磁盘上：暂停留着
/// 半截的 `.part`，取消把它删了。所以"取消过的任务重新排队"等于从头下。
enum DownloadState {
  queued('queued'),
  running('running'),
  paused('paused'),
  done('done'),
  failed('failed'),
  cancelled('cancelled');

  const DownloadState(this.wireName);
  final String wireName;

  static DownloadState parse(Object? v) {
    for (final s in DownloadState.values) {
      if (s.wireName == v) return s;
    }
    return DownloadState.queued;
  }

  /// 不会自己再动了。UI 靠它决定要不要继续订阅进度。
  /// 注意 `paused` 也算：它要等用户点"继续"才会重新跑起来。
  bool get isTerminal =>
      this != DownloadState.queued && this != DownloadState.running;

  /// 能点"继续"的状态。`done` 不行——要重下得走 [DownloadRepository.enqueue]，
  /// 那会复用同一行并清空进度。
  bool get canResume =>
      this == DownloadState.paused ||
      this == DownloadState.failed ||
      this == DownloadState.cancelled;
}

/// `download.list` 返回的一条。
class DownloadTask {
  const DownloadTask({
    required this.id,
    required this.sourceId,
    required this.remoteId,
    required this.title,
    required this.artist,
    required this.album,
    required this.url,
    required this.format,
    required this.quality,
    required this.bytesTotal,
    required this.bytesDone,
    required this.state,
    required this.errorCode,
    required this.license,
    required this.pageUrl,
    required this.coverUrl,
    required this.filePath,
    required this.createdAt,
    required this.updatedAt,
    this.kind = 'source',
  });

  factory DownloadTask.fromJson(Map<String, dynamic> json) => DownloadTask(
        id: asString(json['id']),
        sourceId: asString(json['sourceId']),
        remoteId: asString(json['remoteId']),
        title: asString(json['title']),
        artist: asString(json['artist']),
        album: asString(json['album']),
        url: asString(json['url']),
        format: asString(json['format']),
        quality: asStringOrNull(json['quality']),
        bytesTotal: asIntOrNull(json['bytesTotal']),
        bytesDone: asInt(json['bytesDone']),
        state: DownloadState.parse(json['state']),
        errorCode: asStringOrNull(json['errorCode']),
        license: asStringOrNull(json['license']),
        pageUrl: asStringOrNull(json['pageUrl']),
        coverUrl: asStringOrNull(json['coverUrl']),
        filePath: asStringOrNull(json['filePath']),
        createdAt: asInt(json['createdAt']),
        updatedAt: asInt(json['updatedAt']),
        kind:
            asString(json['kind']).isEmpty ? 'source' : asString(json['kind']),
      );

  final String id;

  /// `'source'`（在线曲源）| `'l2'`（从同步服务器拉的文件，L2Sync）。
  final String kind;

  /// 曲源 id（§6.4 的插件标识），和 [remoteId] 一起唯一确定一首歌。
  final String sourceId;
  final String remoteId;

  /// 曲源给的元数据。可能是空串——给不出来时落盘规则会用兜底值。
  final String title;
  final String artist;
  final String album;

  final String url;

  /// 扩展名，不带点。
  final String format;

  /// 曲源自己的音质标签（"320kbps"、"lossless"……），没有就是 null。
  final String? quality;

  /// 总字节数。**null 表示不知道**（服务器没给 Content-Length），不是 0——
  /// 进度条这时该显示成不确定状态，见 [progress]。
  final int? bytesTotal;
  final int bytesDone;

  final DownloadState state;

  /// 失败原因的机器码（`not_found` / `network` / `disk_full` /
  /// `unsupported` …）。给人看的那句话在 [DownloadError.message] 里，
  /// 列表这一层只存码。
  final String? errorCode;

  /// 许可证与来源页，下完会写进 `<文件名>.license.json`（§6.5）。
  final String? license;
  final String? pageUrl;

  final String? coverUrl;

  /// 下好的文件在哪儿。只有 `done` 才有。
  final String? filePath;

  final int createdAt;
  final int updatedAt;

  /// 0.0–1.0。总大小未知时返回 null——这时候进度条要画成不确定的那种，
  /// 硬凑一个百分比只会让它卡在某个数字上不动。
  double? get progress {
    final total = bytesTotal;
    if (total == null || total <= 0) return null;
    final ratio = bytesDone / total;
    return ratio < 0 ? 0.0 : (ratio > 1 ? 1.0 : ratio);
  }
}

/// `download.removeAlbum` 的返回（§7.2 下载页「按专辑删除」）。
///
/// 三个数都是**实际发生的**：被占用没删掉的文件不计入 filesDeleted /
/// bytesFreed，交给 worker 收尾的正在跑任务计入 removed——SnackBar 拿这组数
/// 如实报账，别报"理论值"。
class AlbumRemovalResult {
  const AlbumRemovalResult({
    required this.removed,
    required this.filesDeleted,
    required this.bytesFreed,
  });

  factory AlbumRemovalResult.fromJson(Map<String, dynamic> json) =>
      AlbumRemovalResult(
        removed: asInt(json['removed']),
        filesDeleted: asInt(json['filesDeleted']),
        bytesFreed: asInt(json['bytesFreed']),
      );

  /// 移除的任务记录数（含交给 worker 收尾的正在跑任务）。
  final int removed;

  /// 删掉的文件数（成品 + `.license.json` sidecar + 半截 `.part`）。
  final int filesDeleted;

  /// 删掉的文件实际字节数。
  final int bytesFreed;
}

/// `download.enqueue` 的入参。四个必填字段是核心真正需要的最小集合；
/// 元数据给多少算多少。
class DownloadRequest {
  const DownloadRequest({
    required this.sourceId,
    required this.remoteId,
    required this.url,
    required this.format,
    this.title,
    this.artist,
    this.album,
    this.quality,
    this.bytesTotal,
    this.license,
    this.pageUrl,
    this.coverUrl,
    this.kind,
    this.headers,
  });

  final String sourceId;
  final String remoteId;
  final String url;

  /// 扩展名，不带点（`mp3` / `flac` / …）。落盘文件名用它。
  final String format;

  final String? title;
  final String? artist;
  final String? album;
  final String? quality;

  /// 曲源提前知道文件多大时填上，进度条一开始就能是确定的。
  final int? bytesTotal;

  /// 许可信息。CC 授权的曲源（Jamendo 这类）必须带上，§6.5 要求把它
  /// 连同来源页一起写成 sidecar 存档。
  final String? license;
  final String? pageUrl;
  final String? coverUrl;

  /// `'source'`（缺省：在线曲源）| `'l2'`（从同步服务器拉的文件，
  /// `features/sync/l2_sync.dart`）。`l2` 必须带 [headers]。
  final String? kind;

  /// 随每次 HTTP 请求带的额外头（L2 的 `Authorization`）。
  final Map<String, String>? headers;

  Map<String, dynamic> toJson() => {
        'sourceId': sourceId,
        'remoteId': remoteId,
        'url': url,
        'format': format,
        if (title != null) 'title': title,
        if (artist != null) 'artist': artist,
        if (album != null) 'album': album,
        if (quality != null) 'quality': quality,
        if (bytesTotal != null) 'bytesTotal': bytesTotal,
        if (license != null) 'license': license,
        if (pageUrl != null) 'pageUrl': pageUrl,
        if (coverUrl != null) 'coverUrl': coverUrl,
        if (kind != null) 'kind': kind,
        if (headers != null) 'headers': headers,
      };
}

/// `download.configure` 的入参兼回显。
///
/// 只发非 null 的字段：核心会把省略的键保持原值，所以"只改并发度"不需要把
/// 整份设置重新发一遍。
class DownloadSettings {
  const DownloadSettings({
    this.dir,
    this.concurrency,
    this.maxBytesPerSecond,
    this.userAgent,
    this.httpAvailable = true,
  });

  factory DownloadSettings.fromJson(Map<String, dynamic> json) =>
      DownloadSettings(
        dir: asString(json['dir']),
        concurrency: asInt(json['concurrency']),
        maxBytesPerSecond: asInt(json['maxBytesPerSecond']),
        userAgent: asString(json['userAgent']),
        httpAvailable: asBool(json['httpAvailable'], true),
      );

  /// 落盘根目录。App 按平台算好传进来（§6.5 的 `Music/Yinxia`）。
  final String? dir;

  /// 并发槽位，1–6。超出范围核心会夹断而不是报错，所以回显的值可能和发
  /// 出去的不一样——设置页该用回显的值刷新滑块。
  final int? concurrency;

  /// 单任务限速，字节/秒。0 = 不限。
  final int? maxBytesPerSecond;

  final String? userAgent;

  /// 这个构建有没有网络能力（§16.6：没 vendor libcurl 的构建是 false）。
  /// **只在回显里有意义**，发给核心时会被忽略。设置页据此把在线曲源整块
  /// 灰掉，而不是等用户点了下载才告诉他不支持。
  final bool httpAvailable;

  Map<String, dynamic> toJson() => {
        if (dir != null) 'dir': dir,
        if (concurrency != null) 'concurrency': concurrency,
        if (maxBytesPerSecond != null) 'maxBytesPerSecond': maxBytesPerSecond,
        if (userAgent != null) 'userAgent': userAgent,
      };
}

/// `download.progress` 事件（核心侧已节流到 250ms 一条）。
class DownloadProgress {
  const DownloadProgress({
    required this.id,
    required this.bytes,
    required this.total,
    required this.bps,
  });

  factory DownloadProgress.fromJson(Map<String, dynamic> json) =>
      DownloadProgress(
        id: asString(json['id']),
        bytes: asInt(json['bytes']),
        // 事件里拿不到总大小时核心发的是 -1（不是 null），统一成 null。
        total: () {
          final v = asIntOrNull(json['total']);
          return v == null || v < 0 ? null : v;
        }(),
        bps: asInt(json['bps']),
      );

  final String id;
  final int bytes;

  /// null = 不知道总共多大，同 [DownloadTask.bytesTotal]。
  final int? total;

  /// 瞬时速度，字节/秒。核心按 500ms 的窗口采样，所以刚开始下的头半秒是 0。
  final int bps;

  double? get fraction {
    final t = total;
    if (t == null || t <= 0) return null;
    final ratio = bytes / t;
    return ratio < 0 ? 0.0 : (ratio > 1 ? 1.0 : ratio);
  }
}

/// `download.done` 事件。**成功和取消都走这一条**，用 [state] 区分；
/// 失败走 [DownloadError]，暂停**不发事件**（它随时可能继续，发一条 done
/// 会让 UI 把那一行收起来）。
class DownloadDone {
  const DownloadDone({
    required this.id,
    required this.state,
    required this.trackId,
    required this.path,
  });

  factory DownloadDone.fromJson(Map<String, dynamic> json) => DownloadDone(
        id: asString(json['id']),
        state: DownloadState.parse(json['state']),
        trackId: asString(json['trackId']),
        path: asString(json['path']),
      );

  final String id;
  final DownloadState state;

  /// 并入音乐库之后的曲目 id。**空串是正常情况**：下载目录没被加成音乐库
  /// 根时文件照样在盘上，只是还没进库（§6.5）。
  final String trackId;

  /// 落盘路径。取消时是空串。
  final String path;

  bool get isCancelled => state == DownloadState.cancelled;
}

/// `download.error` 事件。
class DownloadError {
  const DownloadError({
    required this.id,
    required this.code,
    required this.message,
  });

  factory DownloadError.fromJson(Map<String, dynamic> json) => DownloadError(
        id: asString(json['id']),
        code: asString(json['code']),
        message: asString(json['message']),
      );

  final String id;

  /// 机器码，和 [DownloadTask.errorCode] 是同一组值。
  final String code;

  /// 给人看的那句话。
  final String message;
}
