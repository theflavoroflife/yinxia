// §6.4 的在线曲源抽象。这一层**不走 FFI**：搜索、解析试听/下载地址都是
// 纯 Dart 的 HTTP 请求，只有最终"下载"那一步才把 [SourceTrack] 变成
// DownloadRequest 交给核心（features/downloads）。
//
// 模型也因此住在 feature 里而不是 core/models——那边是"跨 FFI 边界的 DTO"
// （§15.5），这些对象从没进过核心。
library;

/// 下载音质档位（requirements §4.4 的三档）。对 Jamendo 实际只影响展示
// 标签（它只提供 mp3 下载），但接口按 §6.4 保留 tier，多源聚合（P1）时
/// FLAC-capable 的源才真正按它换 URL。
enum QualityTier {
  losslessFirst('losslessFirst'),
  compact('compact'),
  auto('auto');

  const QualityTier(this.wireName);

  /// config.json `download.qualityTier` 的线上值（§8.2）。
  final String wireName;

  static QualityTier parse(Object? v) {
    for (final t in QualityTier.values) {
      if (t.wireName == v) return t;
    }
    return QualityTier.losslessFirst;
  }
}

/// 一条搜索/浏览结果。字段名与 §13.2 的"落地到 SourceTrack"一一对应。
class SourceTrack {
  const SourceTrack({
    required this.sourceId,
    required this.remoteId,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    required this.streamUrl,
    this.downloadUrl,
    this.coverUrl,
    this.license,
    this.pageUrl,
    this.isCollection = false,
    this.downloadOptions = const <DownloadSpec>[],
  });

  /// 曲源标识（'jamendo' / 'archive'）。和 [remoteId] 一起唯一确定一首歌，也是
  /// DownloadRequest.sourceId 的取值。
  final String sourceId;
  final String remoteId;

  /// 曲源给的元数据，给不出来就是空串（不是 null）——落盘时核心会兜底成
  /// 「未知艺术家」/「未知专辑」（§6.5 落地说明）。
  final String title;
  final String artist;
  final String album;

  final int durationMs;

  /// 试听流地址。搜索结果里就带回来了，直接交给 media_kit，不落盘（§6.4）。
  final String streamUrl;

  /// 下载直链。**null = 这首不提供下载**（`audiodownload_allowed=false`），
  /// UI 上下载按钮置灰并提示「该曲目不提供下载，仅可试听」（§13.2）。
  final String? downloadUrl;

  /// 列表缩略图。注意它是小图：下载后嵌进文件的那张封面核心会自己去取
  /// 完整尺寸的（§6.5 标签写回）。
  final String? coverUrl;

  /// 许可协议的规范链接（`license_ccurl`）。**必须展示**（FR-2.2），
  /// 下载后还会写进 sidecar 存档。
  final String? license;

  /// 源站页面（`shareurl`），「查看来源」按钮用。
  final String? pageUrl;

  /// 这一条是「一组曲目」而不是一首歌（Internet Archive 的 item：搜索只
  /// 给到 item 级，逐首要再调一次 metadata）。为 true 时 streamUrl 为空、
  /// downloadUrl 为 null，UI 显示成可展开的专辑行，逐首经
  /// [MusicSource.tracksOf] 取。
  final bool isCollection;

  /// 源提供的多档下载版本，**按质量从高到低**（FLAC 在前、64k MP3 在后）。
  /// 空 = 只有 [downloadUrl] 那一档（Jamendo）。resolveDownload 按档位从
  /// 这里挑，规则见 [pickDownloadOption]。
  final List<DownloadSpec> downloadOptions;

  bool get canDownload => downloadUrl != null && downloadUrl!.isNotEmpty;

  /// 人能一眼看懂的许可简称（"CC BY-NC-ND 4.0"），见 [ccLicenseShortName]。
  String? get licenseShort =>
      license == null ? null : ccLicenseShortName(license!);
}

/// `search` 的一页结果。
class SearchPage {
  const SearchPage({
    required this.items,
    required this.offset,
    required this.limit,
    this.totalCount,
    this.failedSources = const <String>[],
  });

  final List<SourceTrack> items;
  final int offset;
  final int limit;

  /// 聚合搜索里这一页**没拿到结果的曲源**（displayName）。非空时 UI 在
  /// 结果上方提一句「XX 暂不可用」——其余曲源的结果照常显示（FR-2.6）。
  /// 单源实现恒为空：它失败就直接抛了。
  final List<String> failedSources;

  /// 源告知的结果总数（Jamendo 的 `headers.results_fullcount`），「共 N 条」
  /// 用。null = 源没说，UI 就别显示总数。
  final int? totalCount;

  /// 还要不要继续翻页。**空页一律 false**——服务器已经用行动说了没有了，
  /// totalCount 是发请求之前算的，可能已经过期。总数未知时看这页满没满：
  /// 满页可能还有（拉到空页自然停），不满一页就是到底了。
  bool get hasMore {
    if (items.isEmpty) return false;
    final total = totalCount;
    if (total == null) return items.length >= limit;
    return offset + items.length < total;
  }
}

/// `resolveDownload` 的产物：交给 DownloadRepository.enqueue 之前还差的那
/// 一步信息——文件扩展名和给 UI 看的音质标签。
class DownloadSpec {
  const DownloadSpec({
    required this.url,
    required this.format,
    this.quality,
  });

  /// 下载直链（SourceTrack.downloadUrl，多数源不需要再换一次）。
  final String url;

  /// 文件扩展名，不带点——对应 DownloadRequest.format。
  final String format;

  /// 给 UI 的音质标签（"mp3"），不进核心。
  final String? quality;

  /// 无损格式（requirements §4.4：FLAC 首选，WAV/AIFF/APE 也算无损）。
  bool get isLossless => kLosslessFormats.contains(format);
}

/// 算「无损」的扩展名。ALAC 的扩展名是 m4a，和 AAC 撞了，判不出来——
/// 按有损算（宁可在「省空间」档下多下一个 ALAC，也不在「无损优先」档下
/// 把 AAC 当无损挑出来）。
const kLosslessFormats = {'flac', 'wav', 'aiff', 'aif', 'ape', 'wv'};

/// 按音质档位从 [options]（质量从高到低）里挑一档（requirements §4.4）：
///   · losslessFirst：第一档——有无损就是无损，没有就是最高码率有损；
///     但 **WAV/AIFF 不用于存储**（§4.4 格式表），有 FLAC 以外的无损时
///     跳到最好的有损；
///   · compact：第一个有损档；全是无损就退回第一档（总得有东西下）；
///   · auto：调用方按网络换成上面两档之一（discover 页：计费网络 →
///     compact），这里按 losslessFirst 处理。
/// [options] 为空返回 null。
DownloadSpec? pickDownloadOption(List<DownloadSpec> options, QualityTier tier) {
  if (options.isEmpty) return null;
  if (tier == QualityTier.compact) {
    for (final o in options) {
      if (!o.isLossless) return o;
    }
    return options.first;
  }
  for (final o in options) {
    if (o.format == 'flac' || !o.isLossless) return o;
  }
  return options.first;
}

/// §6.4 的曲源接口。实现：JamendoSource、InternetArchiveSource，以及把
/// 多个源合成一个的 AggregateSource（FR-2.4 / FR-2.7）。
abstract class MusicSource {
  String get id; // jamendo / archive
  String get displayName;

  Future<SearchPage> search(String query, {int offset = 0, int limit = 20});
  Future<List<SourceTrack>> browse({String? tag});
  Future<Uri> resolveStream(SourceTrack track); // 试听
  Future<DownloadSpec> resolveDownload(SourceTrack track, QualityTier tier);

  /// 展开一条 [SourceTrack.isCollection] 的结果，拿逐首曲目。对本来就是
  /// 单曲的结果返回 `[track]`（Jamendo 就是这样）。
  Future<List<SourceTrack>> tracksOf(SourceTrack track);
}

/// 曲源层的失败。code 是机器码，UI 拿它选降级文案（§6.4：network →
/// 「曲源暂不可用」，quota → 「今日额度用尽」），本地库功能不受影响。
class SourceException implements Exception {
  const SourceException(this.code, this.message);

  /// 网络/服务端不可用。
  static const network = 'network';

  /// 配额耗尽（429）。
  static const quota = 'quota';

  /// 响应不是合法 JSON、或结构和契约对不上——多半是曲源改了 API。
  static const badResponse = 'badResponse';

  /// 这首不可下载，仅可试听（§13.2）。
  static const notDownloadable = 'notDownloadable';

  /// clientId 没配（config.json sources.jamendo.clientId 为空）。
  static const unconfigured = 'unconfigured';

  final String code;
  final String message;

  @override
  String toString() => 'SourceException($code): $message';
}

/// 从 creativecommons.org 的 URL 推出人话简称：
/// `…/licenses/by-nc-nd/3.0/` → `CC BY-NC-ND 3.0`；
/// `…/publicdomain/zero/1.0/` → `CC0 1.0`。
///
/// 认不出来的输入**原样返回**：许可必须展示（FR-2.2），宁可显示一长串
/// URL 也不显示空白。放在这里而不是 jamendo_source.dart，是因为 CC 的
/// URL 形态是所有曲源共用的（Musopen / Internet Archive 也用它）。
String ccLicenseShortName(String url) {
  var trimmed = url.trim();
  while (trimmed.endsWith('/')) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  final segments =
      Uri.tryParse(trimmed)?.pathSegments ?? const <String>[];

  final licenseAt = segments.indexOf('licenses');
  if (licenseAt >= 0 && licenseAt + 1 < segments.length) {
    final deed = segments[licenseAt + 1].split('-').join('-').toUpperCase();
    final version =
        licenseAt + 2 < segments.length ? segments[licenseAt + 2] : null;
    return version == null || version.isEmpty
        ? 'CC $deed'
        : 'CC $deed $version';
  }

  final domainAt = segments.indexOf('publicdomain');
  if (domainAt >= 0 && domainAt + 1 < segments.length) {
    final kind = segments[domainAt + 1];
    final version =
        domainAt + 2 < segments.length ? segments[domainAt + 2] : null;
    final label = kind == 'mark' ? 'CC PDM' : 'CC0';
    return version == null || version.isEmpty
        ? label
        : '$label $version';
  }

  return url;
}
