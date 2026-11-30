// DownloadRepository 对着真核心跑一遍（design.md §6.5）。
//
// 和 core/tests/test_ffi_download.cpp 测的是同一组方法，但这边验的是 Dart
// 这一层：枚举有没有拼对线上值、事件有没有解析成对的模型、`run()` 会不会
// 因为"先 enqueue 后订阅"而偶发挂死。
//
// **一个字节的真实网络流量都不产生**：所有 URL 指向 127.0.0.1 的 1 号端口。
// 没 vendor libcurl 的构建里任务会以 `unsupported` 失败，vendor 了的构建里
// 会立刻连不上——两种结局这组用例都认，因为它测的不是"下载能不能成"（那是
// core/tests/test_download_manager.cpp 用假 HTTP 测的），而是失败这条路上
// Dart 侧的状态流转对不对。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/download.dart';
import 'package:yinxia/features/downloads/data/download_repository.dart';

import '../core_test_util.dart';

void main() {
  group('DownloadRepository',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    const deadUrl = 'http://127.0.0.1:1/never';

    Future<(DownloadRepository, CoreFixture)> fixture() async {
      final f = await CoreFixture.open();
      return (DownloadRepository(f.core), f);
    }

    DownloadRequest request({String remoteId = 'r1', String title = '歌名'}) =>
        DownloadRequest(
          sourceId: 'fake',
          remoteId: remoteId,
          url: deadUrl,
          format: 'mp3',
          title: title,
          artist: '艺术家',
          album: '专辑',
        );

    test('an enqueued task shows up in the list with the fields we sent', () async {
      final (repo, _) = await fixture();
      final id = await repo.enqueue(request());
      expect(id, isNotEmpty);

      final rows = await repo.list();
      expect(rows, hasLength(1));
      final t = rows.single;
      expect(t.id, id);
      expect(t.sourceId, 'fake');
      expect(t.remoteId, 'r1');
      expect(t.title, '歌名');
      expect(t.artist, '艺术家');
      expect(t.album, '专辑');
      expect(t.format, 'mp3');
      expect(t.bytesDone, 0);
      // 还没 configure，队列没被放行，所以它一定还排着。
      expect(t.state, DownloadState.queued);
      // 服务器没问过，总大小当然是未知。
      expect(t.bytesTotal, isNull);
      expect(t.progress, isNull);
      expect(t.filePath, isNull);
    });

    test('enqueueing the same track twice reuses the row', () async {
      final (repo, _) = await fixture();
      final first = await repo.enqueue(request(remoteId: 'same'));
      final second = await repo.enqueue(request(remoteId: 'same'));
      expect(second, first);
      expect(await repo.list(), hasLength(1));
    });

    test('get returns null for an id nobody knows', () async {
      final (repo, _) = await fixture();
      expect(await repo.get('没有这个任务'), isNull);
      final id = await repo.enqueue(request());
      expect((await repo.get(id))?.id, id);
    });

    test('the four id-taking methods say false instead of throwing', () async {
      // 按钮和任务自然结束之间天然有竞态，报错会让 UI 弹出一个用户无法理解
      // 的框。核心返回 {ok:false}，这边要如实透传成 false。
      final (repo, _) = await fixture();
      expect(await repo.pause('无'), isFalse);
      expect(await repo.resume('无'), isFalse);
      expect(await repo.cancel('无'), isFalse);
      expect(await repo.remove('无'), isFalse);
    });

    test('cancelling a queued task sticks, and it can be requeued', () async {
      final (repo, _) = await fixture();
      final id = await repo.enqueue(request());

      expect(await repo.cancel(id), isTrue);
      expect((await repo.get(id))?.state, DownloadState.cancelled);
      // 已经取消的再取消一次是 false，不是崩溃。
      expect(await repo.cancel(id), isFalse);

      expect(await repo.resume(id), isTrue);
      expect((await repo.get(id))?.state, DownloadState.queued);
    });

    test('removing a task drops it from the list', () async {
      final (repo, _) = await fixture();
      final id = await repo.enqueue(request());
      expect(await repo.remove(id), isTrue);
      expect(await repo.list(), isEmpty);
    });

    test('removeAlbum clears a whole group, other groups untouched', () async {
      // §7.2「按专辑删除」。没 configure（start 栅栏关着）→ 行稳稳排着，
      // 走的是纯同步路径；文件删除那条路核心侧用假 HTTP 钉（test_download_
      // manager.cpp 的 removeAlbum 组），Dart 这层只验键的透传和返回的账目。
      final (repo, _) = await fixture();
      await repo.enqueue(request(remoteId: 'a', title: '歌一'));
      await repo.enqueue(request(remoteId: 'b', title: '歌二'));
      await repo.enqueue(const DownloadRequest(
        sourceId: 'fake', remoteId: 'c', url: deadUrl, format: 'mp3',
        title: '别组的', artist: '别的艺术家', album: '别的专辑',
      ));

      final result = await repo.removeAlbum('艺术家', '专辑');
      expect(result.removed, 2);
      expect(result.filesDeleted, 0); // 排着队，没有文件可删。
      expect(result.bytesFreed, 0);

      final rest = await repo.list();
      expect(rest, hasLength(1));
      expect(rest.single.album, '别的专辑');

      // 空串键（「未知艺术家/未知专辑」那组）也能精确命中。
      await repo.enqueue(const DownloadRequest(
        sourceId: 'fake', remoteId: 'd', url: deadUrl, format: 'mp3',
        title: '没填专辑的',
      ));
      final blank = await repo.removeAlbum('', '');
      expect(blank.removed, 1);
      expect(await repo.list(), hasLength(1));
    });

    test('removeAlbum with no match returns zeros instead of throwing', () async {
      final (repo, _) = await fixture();
      await repo.enqueue(request());
      final result = await repo.removeAlbum('没有', '没有');
      expect(result.removed, 0);
      expect(result.filesDeleted, 0);
      expect(result.bytesFreed, 0);
      expect(await repo.list(), hasLength(1));
    });

    test('list filters by state and pages', () async {
      final (repo, _) = await fixture();
      for (var i = 0; i < 3; i++) {
        await repo.enqueue(request(remoteId: 'r$i', title: '歌$i'));
      }
      expect(await repo.list(), hasLength(3));
      expect(await repo.list(limit: 2), hasLength(2));
      expect(await repo.list(offset: 2), hasLength(1));

      expect(await repo.list(state: DownloadState.queued), hasLength(3));
      expect(await repo.list(state: DownloadState.done), isEmpty);
      expect(await repo.active(), hasLength(3));

      final ids = (await repo.list()).map((t) => t.id).toList();
      await repo.cancel(ids.first);
      expect(await repo.list(state: DownloadState.cancelled), hasLength(1));
      expect(await repo.active(), hasLength(2));
    });

    test('a bad state string is a parameter error, not an empty list', () async {
      final (_, f) = await fixture();
      await expectLater(
        f.core.call('download.list', {'state': '既不是队列也不是完成'}),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.invalidArg)),
      );
    });

    test('configure echoes what was actually applied', () async {
      final (repo, f) = await fixture();
      final target = f.sub('Yinxia');

      final applied = await repo.configure(DownloadSettings(
        dir: target,
        concurrency: 5,
        maxBytesPerSecond: 1024,
        userAgent: 'yinxia/test',
      ));
      expect(applied.dir, target);
      expect(applied.concurrency, 5);
      expect(applied.maxBytesPerSecond, 1024);
      expect(applied.userAgent, 'yinxia/test');
      // 这个构建到底有没有网络能力，设置页据此决定要不要把在线曲源灰掉。
      expect(applied.httpAvailable, isA<bool>());

      // 只改并发度时别的字段要保持原值——这正是 toJson 只发非 null 字段的
      // 用意，发一份带 null 的整设置会把目录清掉。
      final again = await repo.configure(const DownloadSettings(concurrency: 2));
      expect(again.dir, target);
      expect(again.userAgent, 'yinxia/test');
      expect(again.maxBytesPerSecond, 1024);
      expect(again.concurrency, 2);
    });

    test('an out of range concurrency is clamped, not refused', () async {
      final (repo, _) = await fixture();
      expect((await repo.configure(const DownloadSettings(concurrency: 0))).concurrency, 1);
      expect((await repo.configure(const DownloadSettings(concurrency: 99))).concurrency, 6);
    });

    test('a negative rate limit is a parameter error', () async {
      final (repo, _) = await fixture();
      await expectLater(
        repo.configure(const DownloadSettings(maxBytesPerSecond: -1)),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.invalidArg)),
      );
    });

    test('configure releases the queue', () async {
      // §6.5 的 start 栅栏：核心在拿到落盘目录之前不让队列跑，否则上次退出时
      // 还排着的任务会落到默认目录。configure 之后它才会动起来——这里"动起来"
      // 的结果是失败（地址是个死端口），但 queued 一定不会原地不动。
      final (repo, f) = await fixture();
      final id = await repo.enqueue(request());
      expect((await repo.get(id))?.state, DownloadState.queued);

      await repo.configure(DownloadSettings(dir: f.sub('Yinxia')));

      final deadline = DateTime.now().add(const Duration(seconds: 20));
      DownloadTask? task;
      while (DateTime.now().isBefore(deadline)) {
        task = await repo.get(id);
        if (task != null && task.state == DownloadState.failed) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(task?.state, DownloadState.failed,
          reason: '放行之后任务应该跑起来并因为连不上而失败');
      // 失败原因要落在记录上，下载页才能在那一行上显示出来。
      expect(task?.errorCode, isNotNull);
      expect(task?.errorCode, isNotEmpty);
    });

    test('run reports the failure as a typed exception', () async {
      // run() 的订阅必须先于 enqueue：一个立刻失败的任务，download.error 很
      // 可能在 enqueue 返回之前就发出来了。这条用例就是在盯这个顺序。
      final (repo, f) = await fixture();
      await repo.configure(DownloadSettings(dir: f.sub('Yinxia')));

      await expectLater(
        repo.run(request(), timeout: const Duration(seconds: 20)),
        throwsA(isA<DownloadFailure>()
            .having((e) => e.code, 'code', isNotEmpty)
            .having((e) => e.message, 'message', isA<String>())),
      );

      // 失败的任务留在列表里（UI 要给一个"重试"按钮），而不是悄悄消失。
      final rows = await repo.list(state: DownloadState.failed);
      expect(rows, hasLength(1));
      expect(rows.single.state.canResume, isTrue);
    });

    test('the error stream carries the same id as the task', () async {
      final (repo, f) = await fixture();
      await repo.configure(DownloadSettings(dir: f.sub('Yinxia')));

      final first = repo.errors.first;
      final id = await repo.enqueue(request());
      final error = await first.timeout(const Duration(seconds: 20));
      expect(error.id, id);
      expect(error.code, isNotEmpty);
    });
  });
}
