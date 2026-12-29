// 免登录聚合下载管线（原生端 dart:io）：支持直接保存到本地目录或直传 Google Drive，
// 并自动加入音乐源、增量扫描入库与转存离线缓存。绝不携带用户 QQ Cookie。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/library.dart';
import '../../platform/yx_platform.dart';
import '../library/data/library_repository.dart';
import '../sources/account_repository.dart';
import '../sources/gdrive_provider.dart';
import '../sources/offline_cache.dart';
import '../sources/remote_scanner.dart';
import '../sources/storage_provider.dart';
import 'aggregator_client.dart';
import 'aggregator_models.dart';
import 'download_destination.dart';
import 'qq_music_http_io.dart';

class AggregatorDownloadResult {
  const AggregatorDownloadResult({
    required this.ok,
    required this.message,
    this.skipped = false,
  });

  final bool ok;
  final String message;
  final bool skipped;
}

class AggregatorDownloadPipeline {
  AggregatorDownloadPipeline({
    required AggregatorClient client,
    required QqMusicHttpTransport http,
    required Future<String> Function() dataDir,
    required Future<String> Function() defaultDownloadDir,
    required AccountRepository accounts,
    required LibraryRepository library,
    required Future<RemoteScanner> Function() scanner,
    required Future<OfflineCache> Function() offlineCache,
    void Function()? onLibraryUpdated,
    void Function()? onCacheUpdated,
  })  : _client = client,
        _http = http,
        _dataDir = dataDir,
        _defaultDownloadDir = defaultDownloadDir,
        _accounts = accounts,
        _library = library,
        _scanner = scanner,
        _offlineCache = offlineCache,
        _onLibraryUpdated = onLibraryUpdated,
        _onCacheUpdated = onCacheUpdated;

  final AggregatorClient _client;
  final QqMusicHttpTransport _http;
  final Future<String> Function() _dataDir;
  final Future<String> Function() _defaultDownloadDir;
  final AccountRepository _accounts;
  final LibraryRepository _library;
  final Future<RemoteScanner> Function() _scanner;
  final Future<OfflineCache> Function() _offlineCache;
  final void Function()? _onLibraryUpdated;
  final void Function()? _onCacheUpdated;

  /// 下载单首聚合曲目到本地或 Google Drive，并通过 [onStatus] 实时回报进度文案。
  Future<AggregatorDownloadResult> download(
    AggregatorTrack track, {
    required DownloadDestination destination,
    required bool autoAddDriveSource,
    required bool downloadLyrics,
    AggregatorResolved? preResolved,
    void Function(String status, double? progress)? onStatus,
  }) async {
    onStatus?.call(yxTr('正在解析免登录直链…'), null);
    final resolved = preResolved ?? await _client.resolveUrl(track);
    final fileName = track.fileNameFor(resolved.ext);

    if (destination.isGoogleDrive) {
      return _downloadToGoogleDrive(
        track,
        resolved: resolved,
        fileName: fileName,
        destination: destination,
        autoAddDriveSource: autoAddDriveSource,
        downloadLyrics: downloadLyrics,
        onStatus: onStatus,
      );
    }
    return _downloadToLocal(
      track,
      resolved: resolved,
      fileName: fileName,
      destination: destination,
      downloadLyrics: downloadLyrics,
      onStatus: onStatus,
    );
  }

  Future<AggregatorDownloadResult> _downloadToLocal(
    AggregatorTrack track, {
    required AggregatorResolved resolved,
    required String fileName,
    required DownloadDestination destination,
    required bool downloadLyrics,
    void Function(String status, double? progress)? onStatus,
  }) async {
    final dirPath = (destination.localDir?.trim().isNotEmpty ?? false)
        ? destination.localDir!.trim()
        : await _defaultDownloadDir();
    final dir = Directory(dirPath);
    await dir.create(recursive: true);
    final targetFile = File('${dir.path}${YxPlatform.pathSeparator}$fileName');
    if (await targetFile.exists() && await targetFile.length() > 0) {
      return AggregatorDownloadResult(
        ok: true,
        skipped: true,
        message: yxTr('本地已存在，已跳过'),
      );
    }
    final partFile = File('${targetFile.path}.part');
    await _http.downloadToFile(
      Uri.parse(resolved.url),
      partFile,
      headers: const {'User-Agent': 'Mozilla/5.0'},
      onProgress: (got, total) {
        final p = total > 0 ? got / total : null;
        onStatus?.call(
          total > 0
              ? yxTr('下载中 {pct}%', {'pct': (got * 100 / total).round()})
              : yxTr('下载中…'),
          p,
        );
      },
    );
    await partFile.rename(targetFile.path);
    if (downloadLyrics) {
      final lrc = await _client.fetchLyrics(track);
      if (lrc != null && lrc.isNotEmpty) {
        await File('${dir.path}${YxPlatform.pathSeparator}${track.lrcFileName}')
            .writeAsString(lrc, encoding: utf8);
      }
    }
    _onLibraryUpdated?.call();
    return AggregatorDownloadResult(
      ok: true,
      message: yxTr('已下载：{name}', {'name': fileName}),
    );
  }

  Future<AggregatorDownloadResult> _downloadToGoogleDrive(
    AggregatorTrack track, {
    required AggregatorResolved resolved,
    required String fileName,
    required DownloadDestination destination,
    required bool autoAddDriveSource,
    required bool downloadLyrics,
    void Function(String status, double? progress)? onStatus,
  }) async {
    final accountId = destination.accountId!;
    final folderId = destination.driveFolderId!;
    final provider = await _accounts.providerFor(accountId);
    if (provider is! GoogleDriveProvider) {
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('所选账号不是 Google Drive'));
    }
    if (!provider.canWriteDrive) throw provider.driveWriteBlocked!;
    await provider.ensureAuthorized();

    final existing = await provider.findChildFile(folderId, fileName);
    if (existing != null && existing.size > 0) {
      return AggregatorDownloadResult(
        ok: true,
        skipped: true,
        message: yxTr('Google Drive 已存在同名文件，已跳过'),
      );
    }

    final stagingDir = Directory(
        '${await _dataDir()}${YxPlatform.pathSeparator}agg_downloads_staging');
    await stagingDir.create(recursive: true);
    final staged = File(
        '${stagingDir.path}${YxPlatform.pathSeparator}${DateTime.now().millisecondsSinceEpoch}.$fileName');

    await _http.downloadToFile(
      Uri.parse(resolved.url),
      staged,
      headers: const {'User-Agent': 'Mozilla/5.0'},
      onProgress: (got, total) {
        final p = total > 0 ? got / total : null;
        onStatus?.call(
          total > 0
              ? yxTr('下载中 {pct}%', {'pct': (got * 100 / total).round()})
              : yxTr('下载中…'),
          p,
        );
      },
    );

    onStatus?.call(yxTr('上传至 Google Drive 0%'), 0);
    final uploaded = await provider.uploadFileToFolder(
      parentId: folderId,
      name: fileName,
      file: staged,
      mimeType: _mimeFor(resolved.ext),
      onProgress: (sent, total) {
        onStatus?.call(
          yxTr('上传至 Google Drive {pct}%',
              {'pct': total > 0 ? (sent * 100 / total).round() : 0}),
          total > 0 ? sent / total : null,
        );
      },
    );

    if (downloadLyrics) {
      final lrc = await _client.fetchLyrics(track);
      if (lrc != null && lrc.isNotEmpty) {
        final lrcFile = File('${staged.path}.lrc');
        try {
          await lrcFile.writeAsString(lrc, encoding: utf8);
          final existingLrc =
              await provider.findChildFile(folderId, track.lrcFileName);
          await provider.uploadFileToFolder(
            parentId: folderId,
            name: track.lrcFileName,
            file: lrcFile,
            mimeType: 'text/plain; charset=utf-8',
            existingFileId: existingLrc?.locator,
          );
        } on Object {
          // 歌词上传失败不阻断。
        } finally {
          if (await lrcFile.exists()) await lrcFile.delete();
        }
      }
    }

    // 自动加入音乐源 + 增量扫描 + 直接转存离线缓存。
    final root = await _ensureRoot(
      accountId: accountId,
      folderId: folderId,
      folderName: destination.driveFolderName ?? folderId,
      autoAdd: autoAddDriveSource,
    );
    var adopted = false;
    if (root != null) {
      try {
        final scanner = await _scanner();
        await scanner.scan(root, provider);
      } on Object {
        // 扫描失败不回滚上传。
      }
      try {
        final page = await _library.queryTracks(
          filter: TrackFilter(rootId: root.id, search: track.title),
          limit: 20,
        );
        final hit = page.items.where((t) {
          if (uploaded.locator != null &&
              uploaded.locator!.isNotEmpty &&
              t.locator == uploaded.locator) {
            return true;
          }
          return t.path.endsWith(fileName);
        }).firstOrNull;
        if (hit != null) {
          final cache = await _offlineCache();
          adopted = await cache.adoptFile(
            hit,
            staged,
            extOverride: resolved.ext,
            deleteSource: true,
          );
          if (adopted) _onCacheUpdated?.call();
        }
      } on Object {
        adopted = false;
      }
      _onLibraryUpdated?.call();
    }
    if (!adopted && await staged.exists()) {
      try {
        await staged.delete();
      } on Object {
        // 忽略。
      }
    }
    return AggregatorDownloadResult(
      ok: true,
      message: adopted
          ? yxTr('已上传至 Google Drive 并缓存离线秒播')
          : yxTr('已上传至 Google Drive'),
    );
  }

  Future<LibraryRoot?> _ensureRoot({
    required String accountId,
    required String folderId,
    required String folderName,
    required bool autoAdd,
  }) async {
    final roots = await _library.roots();
    for (final r in roots) {
      if (r.kind == 'gdrive' &&
          r.accountId == accountId &&
          r.locator == folderId) {
        return r;
      }
    }
    if (!autoAdd) return null;
    try {
      final accounts = await _accounts.list();
      final account = accounts.where((a) => a.id == accountId).firstOrNull;
      if (account == null) return null;
      final id =
          await _accounts.addFolder(account, folderName, locator: folderId);
      return (await _library.roots()).where((r) => r.id == id).firstOrNull;
    } on Object {
      return null;
    }
  }

  static String _mimeFor(String ext) => switch (ext.toLowerCase()) {
        'flac' => 'audio/flac',
        'm4a' => 'audio/mp4',
        'ogg' => 'audio/ogg',
        'wav' => 'audio/wav',
        'ape' => 'audio/ape',
        _ => 'audio/mpeg',
      };
}
