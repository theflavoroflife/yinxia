import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/download_destination.dart';
import 'package:yinxia/features/downloads/qq_music_client.dart';
import 'package:yinxia/features/downloads/qq_music_download_queue.dart';

void main() {
  const songA = QqSongResult(
    songMid: 'm1',
    mediaMid: 'mm1',
    title: '晴天',
    artist: '周杰伦',
    album: '叶惠美',
    durationSec: 269,
    sizeFlac: 50000000,
    size320: 10000000,
    size128: 4000000,
  );
  const songB = QqSongResult(
    songMid: 'm2',
    mediaMid: 'mm2',
    title: '七里香',
    artist: '周杰伦',
    album: '七里香',
    durationSec: 299,
    sizeFlac: 55000000,
    size320: 11000000,
    size128: 4500000,
  );

  test('DownloadDestination JSON 往返持久化（本地与 Google Drive）', () {
    const local = DownloadDestination.local('/music/downloads');
    final localReloaded = DownloadDestination.fromJson(local.toJson());
    expect(localReloaded.isGoogleDrive, isFalse);
    expect(localReloaded.localDir, '/music/downloads');

    const drive = DownloadDestination.googleDrive(
      accountId: 'acc-1',
      driveFolderId: 'fld-123',
      driveFolderName: '2026新歌',
      displayPath: 'music / 2026新歌',
    );
    final driveReloaded = DownloadDestination.fromJson(drive.toJson());
    expect(driveReloaded.isGoogleDrive, isTrue);
    expect(driveReloaded.accountId, 'acc-1');
    expect(driveReloaded.driveFolderId, 'fld-123');
    expect(driveReloaded.displayLabel(), 'Google Drive / music / 2026新歌');
  });

  test('队列支持去重、取消、待上传重试（allowMeteredUpload）与清理已完成', () async {
    final gate = Completer<void>();
    var calls = 0;
    bool? lastAllowMetered;
    final queue = QqMusicDownloadQueue(
      maxConcurrent: 1,
      executor: (task, reporter) async {
        calls++;
        lastAllowMetered = task.allowMeteredUpload;
        if (task.song.songMid == 'm1' && calls == 1) {
          reporter.onStage(
            status: QqDownloadStatus.awaitingUpload,
            stagedAudioPath: '/tmp/m1.flac',
            message: '等待 Wi-Fi 上传',
          );
          return;
        }
        if (task.song.songMid == 'm2') {
          reporter.onStage(status: QqDownloadStatus.downloading, progress: 0.5);
          await gate.future;
        }
        reporter.onStage(
          status: QqDownloadStatus.completed,
          actualQuality: QqAudioQuality.mp3320,
          downgraded: true,
          progress: 1,
        );
      },
    );
    addTearDown(queue.dispose);

    const dest = DownloadDestination.googleDrive(
      accountId: 'acc-1',
      driveFolderId: 'fld-1',
      driveFolderName: 'music',
    );
    final added = queue.enqueue(
      const [songA, songA, songB],
      preferredQuality: QqAudioQuality.flac,
      destination: dest,
      autoDowngrade: true,
      downloadLyrics: true,
      autoAddDriveSource: true,
    );
    expect(added, 2);
    await pumpEventQueue();

    final taskA = queue.tasks.firstWhere((t) => t.song.songMid == 'm1');
    final taskB = queue.tasks.firstWhere((t) => t.song.songMid == 'm2');
    expect(taskA.status, QqDownloadStatus.awaitingUpload);
    expect(taskB.status, QqDownloadStatus.downloading);

    // 取消正在下载的 songB
    queue.cancel(taskB.id);
    gate.complete();
    await pumpEventQueue();
    expect(taskB.status, QqDownloadStatus.completed); // 已完成回调覆盖后清理

    // 重试待上传的 songA（允许使用流量上传）
    queue.retry(taskA.id, allowMeteredUpload: true);
    await pumpEventQueue();
    expect(lastAllowMetered, isTrue);
    expect(taskA.status, QqDownloadStatus.completed);
    expect(taskA.displayStatus, contains('高品 320k MP3'));

    queue.clearFinished();
    expect(queue.tasks, isEmpty);
  });
}
