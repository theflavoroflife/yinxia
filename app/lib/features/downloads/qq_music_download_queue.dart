// 跨端 QQ 音乐下载 + 直传 Google Drive 队列状态机（docs/mobile-downloader-design.md §4.4）。
//
// 纯 Dart，不碰 dart:io：具体文件下载、云端上传、入库扫描与离线缓存转存由注入的
// [QqDownloadExecutor] 实现，方便单元测试完整覆盖状态流转。
library;

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:yinxia/l10n/yx_l10n.dart';

import 'download_destination.dart';
import 'qq_music_client.dart';

enum QqDownloadStatus {
  queued,
  resolving,
  downloading,
  awaitingUpload,
  uploading,
  indexing,
  completed,
  skipped,
  failed,
  cancelled,
}

class QqDownloadTask {
  QqDownloadTask({
    required this.id,
    required this.song,
    required this.preferredQuality,
    required this.destination,
    required this.autoDowngrade,
    required this.downloadLyrics,
    required this.autoAddDriveSource,
  });

  final String id;
  final QqSongResult song;
  final QqAudioQuality preferredQuality;
  final DownloadDestination destination;
  final bool autoDowngrade;
  final bool downloadLyrics;
  final bool autoAddDriveSource;

  QqDownloadStatus status = QqDownloadStatus.queued;
  QqAudioQuality? actualQuality;
  bool downgraded = false;

  /// 当前阶段进度（0..1）。
  double progress = 0.0;
  int receivedBytes = 0;
  int totalBytes = 0;

  /// 已下载到本地临时区、尚未上传到 Google Drive 的文件路径（重试上传用）。
  String? stagedAudioPath;
  String? stagedLyricsPath;
  String? message;
  bool cancelled = false;
  bool allowMeteredUpload = false;

  bool get isActive =>
      status == QqDownloadStatus.queued ||
      status == QqDownloadStatus.resolving ||
      status == QqDownloadStatus.downloading ||
      status == QqDownloadStatus.uploading ||
      status == QqDownloadStatus.indexing;

  bool get canRetry =>
      status == QqDownloadStatus.failed ||
      status == QqDownloadStatus.cancelled ||
      status == QqDownloadStatus.awaitingUpload;

  String get displayStatus {
    final qual = actualQuality;
    final qualNote = (downgraded && qual != null) ? ' · ${qual.label}' : '';
    return switch (status) {
      QqDownloadStatus.queued => yxTr('排队中'),
      QqDownloadStatus.resolving => yxTr('正在获取下载链接…'),
      QqDownloadStatus.downloading => totalBytes > 0
          ? yxTr('下载中 {pct}%{note}', {
              'pct': (progress * 100).round().clamp(0, 100),
              'note': qualNote,
            })
          : yxTr('下载中…'),
      QqDownloadStatus.awaitingUpload =>
        message ?? yxTr('已下载，等待 Wi-Fi 上传到 Google Drive'),
      QqDownloadStatus.uploading => yxTr('上传至 Google Drive {pct}%', {
          'pct': (progress * 100).round().clamp(0, 100),
        }),
      QqDownloadStatus.indexing => yxTr('正在入库并同步…'),
      QqDownloadStatus.completed => message ??
          (downgraded && qual != null
              ? yxTr('已完成（已自动降级为 {quality}）', {'quality': qual.label})
              : yxTr('已完成')),
      QqDownloadStatus.skipped => message ?? yxTr('已存在，已跳过'),
      QqDownloadStatus.failed => message ?? yxTr('下载失败'),
      QqDownloadStatus.cancelled => yxTr('已取消'),
    };
  }
}

/// 队列任务进度回调句柄。
class QqTaskReporter {
  const QqTaskReporter({
    required this.onStage,
    required this.isCancelled,
  });

  final void Function({
    required QqDownloadStatus status,
    double? progress,
    int? receivedBytes,
    int? totalBytes,
    QqAudioQuality? actualQuality,
    bool? downgraded,
    String? stagedAudioPath,
    String? stagedLyricsPath,
    String? message,
  }) onStage;

  final bool Function() isCancelled;
}

/// 单条下载/上传任务的实际执行器。
typedef QqDownloadExecutor = Future<void> Function(
  QqDownloadTask task,
  QqTaskReporter reporter,
);

/// 跨端 QQ 音乐下载与直传队列控制器。
class QqMusicDownloadQueue extends ChangeNotifier {
  QqMusicDownloadQueue({
    required QqDownloadExecutor executor,
    this.maxConcurrent = 2,
  }) : _executor = executor;

  final QqDownloadExecutor _executor;
  final int maxConcurrent;

  final _tasks = <QqDownloadTask>[];
  final _pending = Queue<QqDownloadTask>();
  var _running = 0;
  var _seq = 0;
  bool _disposed = false;

  List<QqDownloadTask> get tasks => List.unmodifiable(_tasks);

  bool get hasActiveTasks => _tasks.any((t) => t.isActive);

  int get activeCount => _tasks.where((t) => t.isActive).length;

  /// 将一首或多首歌曲加入队列（忽略正在队列中同 songMid + 同目标的任务）。
  int enqueue(
    Iterable<QqSongResult> songs, {
    required QqAudioQuality preferredQuality,
    required DownloadDestination destination,
    required bool autoDowngrade,
    required bool downloadLyrics,
    required bool autoAddDriveSource,
  }) {
    var added = 0;
    for (final song in songs) {
      final dup = _tasks.any((t) =>
          t.song.songMid == song.songMid &&
          t.isActive &&
          t.destination.type == destination.type &&
          t.destination.driveFolderId == destination.driveFolderId);
      if (dup) continue;
      final task = QqDownloadTask(
        id: 'qq-${DateTime.now().millisecondsSinceEpoch}-${_seq++}',
        song: song,
        preferredQuality: preferredQuality,
        destination: destination,
        autoDowngrade: autoDowngrade,
        downloadLyrics: downloadLyrics,
        autoAddDriveSource: autoAddDriveSource,
      );
      _tasks.insert(0, task);
      _pending.add(task);
      added++;
    }
    if (added > 0) {
      _notify();
      _pump();
    }
    return added;
  }

  void cancel(String taskId) {
    final task = _find(taskId);
    if (task == null) return;
    task.cancelled = true;
    if (task.status == QqDownloadStatus.queued) {
      _pending.remove(task);
      task.status = QqDownloadStatus.cancelled;
      task.progress = 0;
      _notify();
    } else if (task.isActive) {
      _notify();
    }
  }

  /// 重试失败/取消/待上传任务；[allowMeteredUpload] 为 true 时允许使用移动流量上传。
  void retry(String taskId, {bool allowMeteredUpload = false}) {
    final task = _find(taskId);
    if (task == null || !task.canRetry) return;
    task.cancelled = false;
    task.allowMeteredUpload = allowMeteredUpload;
    task.message = null;
    task.status = QqDownloadStatus.queued;
    task.progress = 0;
    _pending.add(task);
    _notify();
    _pump();
  }

  /// 一键重试所有等待 Wi-Fi 上传到 Google Drive 的任务。
  void retryAwaitingUploads({bool allowMeteredUpload = false}) {
    var count = 0;
    for (final task in _tasks) {
      if (task.status == QqDownloadStatus.awaitingUpload) {
        task.cancelled = false;
        task.allowMeteredUpload = allowMeteredUpload;
        task.message = null;
        task.status = QqDownloadStatus.queued;
        task.progress = 0;
        _pending.add(task);
        count++;
      }
    }
    if (count > 0) {
      _notify();
      _pump();
    }
  }

  void clearFinished() {
    _tasks.removeWhere((t) =>
        t.status == QqDownloadStatus.completed ||
        t.status == QqDownloadStatus.skipped ||
        t.status == QqDownloadStatus.cancelled);
    _notify();
  }

  QqDownloadTask? _find(String id) {
    for (final t in _tasks) {
      if (t.id == id) return t;
    }
    return null;
  }

  void _pump() {
    while (!_disposed && _running < maxConcurrent && _pending.isNotEmpty) {
      final task = _pending.removeFirst();
      if (task.cancelled) {
        task.status = QqDownloadStatus.cancelled;
        _notify();
        continue;
      }
      _running++;
      unawaited(_runTask(task));
    }
  }

  Future<void> _runTask(QqDownloadTask task) async {
    final reporter = QqTaskReporter(
      isCancelled: () => task.cancelled || _disposed,
      onStage: ({
        required status,
        progress,
        receivedBytes,
        totalBytes,
        actualQuality,
        downgraded,
        stagedAudioPath,
        stagedLyricsPath,
        message,
      }) {
        if (_disposed) return;
        task.status = status;
        if (progress != null) task.progress = progress.clamp(0.0, 1.0);
        if (receivedBytes != null) task.receivedBytes = receivedBytes;
        if (totalBytes != null) task.totalBytes = totalBytes;
        if (actualQuality != null) task.actualQuality = actualQuality;
        if (downgraded != null) task.downgraded = downgraded;
        if (stagedAudioPath != null) task.stagedAudioPath = stagedAudioPath;
        if (stagedLyricsPath != null) task.stagedLyricsPath = stagedLyricsPath;
        if (message != null) task.message = message;
        _notify();
      },
    );
    try {
      await _executor(task, reporter);
    } on Object catch (e) {
      if (!_disposed) {
        if (task.cancelled) {
          task.status = QqDownloadStatus.cancelled;
        } else {
          task.status = QqDownloadStatus.failed;
          task.message = e.toString();
        }
        _notify();
      }
    } finally {
      _running--;
      _pump();
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _pending.clear();
    super.dispose();
  }
}
