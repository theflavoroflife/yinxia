// 跨端 QQ 音乐下载 + 直传 Google Drive 执行管线（docs/mobile-downloader-design.md §4.4）。
//
// 原生端实现（依赖 dart:io）：
//  1. 从 QQ 音乐取直链并流式下载到应用私有 staging 目录；可选拉取 `.lrc` 歌词；
//  2. 本地模式：直接落盘到指定本地目录并触发扫描入库；
//  3. Google Drive 模式：
//     - 先查重，云端已有同名非空文件则跳过；
//     - 移动网络且开启「仅 Wi-Fi 自动上传」时停在 `awaitingUpload`（保留本地临时文件）；
//     - 使用 `GoogleDriveProvider.uploadFileToFolder` 分块流式上传音频与 `.lrc`；
//     - 目标目录不在已有 Google Drive 音乐源中且 `autoAddDriveSource=true` 时自动添加；
//     - 增量扫描该远程根让新歌立刻入库；
//     - 直接调用 `OfflineCache.adoptFile` 把本地临时文件转入离线缓存（秒播、零二次流量）。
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
import 'qq_music_client.dart';
import 'qq_music_download_queue.dart';
import 'qq_music_http_io.dart';

class DriveUploadPipeline {
  DriveUploadPipeline({
    required QqMusicClient client,
    required QqMusicHttpTransport http,
    required Future<String> Function() loadCookie,
    required Future<String> Function() dataDir,
    required Future<String> Function() defaultDownloadDir,
    required AccountRepository accounts,
    required LibraryRepository library,
    required Future<RemoteScanner> Function() scanner,
    required Future<OfflineCache> Function() offlineCache,
    required Future<bool> Function() isMetered,
    required bool Function() wifiOnlyUpload,
    void Function()? onLibraryUpdated,
    void Function()? onCacheUpdated,
  })  : _client = client,
        _http = http,
        _loadCookie = loadCookie,
        _dataDir = dataDir,
        _defaultDownloadDir = defaultDownloadDir,
        _accounts = accounts,
        _library = library,
        _scanner = scanner,
        _offlineCache = offlineCache,
        _isMetered = isMetered,
        _wifiOnlyUpload = wifiOnlyUpload,
        _onLibraryUpdated = onLibraryUpdated,
        _onCacheUpdated = onCacheUpdated;

  final QqMusicClient _client;
  final QqMusicHttpTransport _http;
  final Future<String> Function() _loadCookie;
  final Future<String> Function() _dataDir;
  final Future<String> Function() _defaultDownloadDir;
  final AccountRepository _accounts;
  final LibraryRepository _library;
  final Future<RemoteScanner> Function() _scanner;
  final Future<OfflineCache> Function() _offlineCache;
  final Future<bool> Function() _isMetered;
  final bool Function() _wifiOnlyUpload;
  final void Function()? _onLibraryUpdated;
  final void Function()? _onCacheUpdated;

  Future<void> execute(QqDownloadTask task, QqTaskReporter reporter) async {
    final dest = task.destination;
    if (dest.isGoogleDrive) {
      await _executeToGoogleDrive(task, reporter);
    } else {
      await _executeToLocal(task, reporter);
    }
  }

  Future<void> _executeToLocal(
      QqDownloadTask task, QqTaskReporter reporter) async {
    final cookie = await _loadCookie();
    reporter.onStage(status: QqDownloadStatus.resolving, progress: 0);
    final resolved = await _client.resolveDownloadUrl(
      task.song,
      preferredQuality: task.preferredQuality,
      cookie: cookie,
      autoDowngrade: task.autoDowngrade,
    );
    if (reporter.isCancelled()) {
      reporter.onStage(status: QqDownloadStatus.cancelled);
      return;
    }

    final dirPath = (task.destination.localDir?.trim().isNotEmpty ?? false)
        ? task.destination.localDir!.trim()
        : await _defaultDownloadDir();
    final dir = Directory(dirPath);
    await dir.create(recursive: true);

    final fileName = task.song.fileNameFor(resolved.quality);
    final targetFile = File('${dir.path}${YxPlatform.pathSeparator}$fileName');
    if (await targetFile.exists() && await targetFile.length() > 0) {
      reporter.onStage(
        status: QqDownloadStatus.skipped,
        actualQuality: resolved.quality,
        downgraded: resolved.downgraded,
        progress: 1,
        message: yxTr('本地已存在，已跳过'),
      );
      return;
    }

    final partFile = File('${targetFile.path}.part');
    reporter.onStage(
      status: QqDownloadStatus.downloading,
      actualQuality: resolved.quality,
      downgraded: resolved.downgraded,
      progress: 0,
    );
    try {
      await _http.downloadToFile(
        Uri.parse(resolved.url),
        partFile,
        headers: _downloadHeaders(cookie),
        isCancelled: reporter.isCancelled,
        onProgress: (got, total) {
          reporter.onStage(
            status: QqDownloadStatus.downloading,
            receivedBytes: got,
            totalBytes: total > 0 ? total : 0,
            progress: total > 0 ? got / total : 0,
          );
        },
      );
      await partFile.rename(targetFile.path);
    } on Object catch (e) {
      if (isCancelledDownloadError(e) || reporter.isCancelled()) {
        reporter.onStage(status: QqDownloadStatus.cancelled);
        return;
      }
      rethrow;
    }

    if (task.downloadLyrics) {
      final lrc = await _client.fetchLyrics(task.song.songMid, cookie: cookie);
      if (lrc != null && lrc.isNotEmpty) {
        final lrcFile = File(
            '${dir.path}${YxPlatform.pathSeparator}${task.song.lrcFileName}');
        await lrcFile.writeAsString(lrc, encoding: utf8);
      }
    }

    // 如果该本地目录已在音乐库根内，触发一次增量扫描让歌曲立刻出现。
    try {
      final roots = await _library.roots();
      final matched = roots
          .where((r) => !r.isRemote && _isPathUnder(targetFile.path, r.path))
          .map((r) => r.id)
          .toList();
      if (matched.isNotEmpty) {
        await _library.startScan(rootIds: matched);
      }
    } on Object {
      // 扫描冲突（busy）不视为下载失败。
    }

    reporter.onStage(
      status: QqDownloadStatus.completed,
      actualQuality: resolved.quality,
      downgraded: resolved.downgraded,
      progress: 1,
    );
    _onLibraryUpdated?.call();
  }

  Future<void> _executeToGoogleDrive(
    QqDownloadTask task,
    QqTaskReporter reporter,
  ) async {
    final dest = task.destination;
    final accountId = dest.accountId!;
    final folderId = dest.driveFolderId!;
    final provider = await _accounts.providerFor(accountId);
    if (provider is! GoogleDriveProvider) {
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('所选账号不是 Google Drive'));
    }
    if (!provider.canWriteDrive) {
      throw provider.driveWriteBlocked!;
    }
    await provider.ensureAuthorized();

    // 1. 若尚未下完音频到本地临时区，先走下载（重试上传时直接复用 staged 文件）。
    File? stagedAudio =
        task.stagedAudioPath != null ? File(task.stagedAudioPath!) : null;
    File? stagedLrc =
        task.stagedLyricsPath != null ? File(task.stagedLyricsPath!) : null;
    QqAudioQuality? quality = task.actualQuality;
    var downgraded = task.downgraded;

    if (stagedAudio == null || !await stagedAudio.exists() || quality == null) {
      final cookie = await _loadCookie();
      reporter.onStage(status: QqDownloadStatus.resolving, progress: 0);
      final resolved = await _client.resolveDownloadUrl(
        task.song,
        preferredQuality: task.preferredQuality,
        cookie: cookie,
        autoDowngrade: task.autoDowngrade,
      );
      quality = resolved.quality;
      downgraded = resolved.downgraded;
      if (reporter.isCancelled()) {
        reporter.onStage(status: QqDownloadStatus.cancelled);
        return;
      }

      // 云端同名查重：目标目录已存在该音频文件则直接跳过。
      final targetName = task.song.fileNameFor(quality);
      final existing = await provider.findChildFile(folderId, targetName);
      if (existing != null && existing.size > 0) {
        reporter.onStage(
          status: QqDownloadStatus.skipped,
          actualQuality: quality,
          downgraded: downgraded,
          progress: 1,
          message: yxTr('Google Drive 已存在同名文件，已跳过'),
        );
        return;
      }

      final stagingDir = Directory(
          '${await _dataDir()}${YxPlatform.pathSeparator}qq_downloads_staging');
      await stagingDir.create(recursive: true);
      final audioFile = File(
          '${stagingDir.path}${YxPlatform.pathSeparator}${task.id}.$targetName');
      reporter.onStage(
        status: QqDownloadStatus.downloading,
        actualQuality: quality,
        downgraded: downgraded,
        progress: 0,
      );
      try {
        await _http.downloadToFile(
          Uri.parse(resolved.url),
          audioFile,
          headers: _downloadHeaders(cookie),
          isCancelled: reporter.isCancelled,
          onProgress: (got, total) {
            reporter.onStage(
              status: QqDownloadStatus.downloading,
              receivedBytes: got,
              totalBytes: total > 0 ? total : 0,
              progress: total > 0 ? got / total : 0,
            );
          },
        );
      } on Object catch (e) {
        if (isCancelledDownloadError(e) || reporter.isCancelled()) {
          reporter.onStage(status: QqDownloadStatus.cancelled);
          return;
        }
        rethrow;
      }
      stagedAudio = audioFile;

      if (task.downloadLyrics) {
        final lrc =
            await _client.fetchLyrics(task.song.songMid, cookie: cookie);
        if (lrc != null && lrc.isNotEmpty) {
          final lrcFile = File(
              '${stagingDir.path}${YxPlatform.pathSeparator}${task.id}.lrc');
          await lrcFile.writeAsString(lrc, encoding: utf8);
          stagedLrc = lrcFile;
        }
      }

      reporter.onStage(
        status: QqDownloadStatus.downloading,
        stagedAudioPath: stagedAudio.path,
        stagedLyricsPath: stagedLrc?.path,
        actualQuality: quality,
        downgraded: downgraded,
        progress: 1,
      );
    }

    // 2. 仅 Wi-Fi 上传保护：移动网络下先停留在待上传状态，保留本地临时文件。
    if ((YxPlatform.isAndroid || YxPlatform.isIOS) &&
        !task.allowMeteredUpload &&
        _wifiOnlyUpload() &&
        await _isMetered()) {
      reporter.onStage(
        status: QqDownloadStatus.awaitingUpload,
        stagedAudioPath: stagedAudio.path,
        stagedLyricsPath: stagedLrc?.path,
        progress: 0,
        message: yxTr('已下载，当前为移动网络，等待 Wi-Fi 上传（点重试可强制用流量上传）'),
      );
      return;
    }

    // 3. 分块流式上传音频到目标 Google Drive 目录。
    final remoteName = task.song.fileNameFor(quality);
    final totalBytes = await stagedAudio.length();
    reporter.onStage(
      status: QqDownloadStatus.uploading,
      progress: 0,
      totalBytes: totalBytes,
      receivedBytes: 0,
    );
    final uploaded = await provider.uploadFileToFolder(
      parentId: folderId,
      name: remoteName,
      file: stagedAudio,
      mimeType: _mimeFor(quality),
      isCancelled: reporter.isCancelled,
      onProgress: (sent, total) {
        reporter.onStage(
          status: QqDownloadStatus.uploading,
          receivedBytes: sent,
          totalBytes: total,
          progress: total > 0 ? sent / total : 0,
        );
      },
    );

    // 顺手上传同名 .lrc 歌词（失败不阻塞音频入库）。
    if (stagedLrc != null && await stagedLrc.exists()) {
      try {
        final existingLrc =
            await provider.findChildFile(folderId, task.song.lrcFileName);
        await provider.uploadFileToFolder(
          parentId: folderId,
          name: task.song.lrcFileName,
          file: stagedLrc,
          mimeType: 'text/plain; charset=utf-8',
          existingFileId: existingLrc?.locator,
        );
      } on Object {
        // 歌词上传失败忽略。
      }
      try {
        await stagedLrc.delete();
      } on Object {
        // 忽略清理失败。
      }
    }

    // 4. 自动入库（若目录不在已有音乐源里则按用户确认默认自动加入）+ 转存离线缓存。
    reporter.onStage(status: QqDownloadStatus.indexing, progress: 1);
    final root = await _ensureRootForDriveFolder(
      accountId: accountId,
      folderId: folderId,
      folderName: dest.driveFolderName ?? folderId,
      autoAdd: task.autoAddDriveSource,
    );

    var adopted = false;
    if (root != null) {
      try {
        final scanner = await _scanner();
        await scanner.scan(root, provider);
      } on Object {
        // 扫描偶发失败不回滚已上传文件。
      }
      // 查出刚入库的曲目并直接把本地音频文件转入离线缓存（决策 #2：秒播、不占双份空间）。
      try {
        final page = await _library.queryTracks(
          filter: TrackFilter(rootId: root.id, search: task.song.title),
          limit: 20,
        );
        final hit = page.items.where((t) {
          if (uploaded.locator != null &&
              uploaded.locator!.isNotEmpty &&
              t.locator == uploaded.locator) {
            return true;
          }
          return t.path.endsWith(remoteName);
        }).firstOrNull;
        if (hit != null) {
          final cache = await _offlineCache();
          adopted = await cache.adoptFile(
            hit,
            stagedAudio,
            extOverride: quality.ext,
            deleteSource: true,
          );
          if (adopted) _onCacheUpdated?.call();
        }
      } on Object {
        adopted = false;
      }
      _onLibraryUpdated?.call();
    }

    // 若未成功移入离线缓存（例如未勾选自动加入音乐源），清理 staging 文件避免长期占空间。
    if (!adopted && await stagedAudio.exists()) {
      try {
        await stagedAudio.delete();
      } on Object {
        // 忽略。
      }
    }

    final note = adopted
        ? (downgraded
            ? yxTr('已上传并缓存离线秒播（{quality}）', {'quality': quality.label})
            : yxTr('已上传至 Google Drive 并缓存离线秒播'))
        : (downgraded
            ? yxTr('已上传至 Google Drive（{quality}）', {'quality': quality.label})
            : yxTr('已上传至 Google Drive'));
    reporter.onStage(
      status: QqDownloadStatus.completed,
      actualQuality: quality,
      downgraded: downgraded,
      progress: 1,
      message: note,
    );
  }

  Future<LibraryRoot?> _ensureRootForDriveFolder({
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
      final newRootId = await _accounts.addFolder(
        account,
        folderName,
        locator: folderId,
      );
      final updatedRoots = await _library.roots();
      return updatedRoots.where((r) => r.id == newRootId).firstOrNull;
    } on Object {
      return null;
    }
  }

  static Map<String, String> _downloadHeaders(String cookie) => {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
        'Referer': 'https://y.qq.com/',
        if (cookie.isNotEmpty) 'Cookie': cookie,
      };

  static String _mimeFor(QqAudioQuality quality) => switch (quality) {
        QqAudioQuality.flac => 'audio/flac',
        QqAudioQuality.mp3320 => 'audio/mpeg',
        QqAudioQuality.m4a128 => 'audio/mp4',
      };

  static bool _isPathUnder(String filePath, String rootPath) {
    final f = filePath.replaceAll('\\', '/').toLowerCase();
    final r = rootPath.replaceAll('\\', '/').toLowerCase();
    return f == r || f.startsWith(r.endsWith('/') ? r : '$r/');
  }
}
