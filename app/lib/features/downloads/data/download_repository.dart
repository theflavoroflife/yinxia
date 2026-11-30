// §4.2 的 `download.*` + §4.3 的三个 download 事件（design.md §6.5）。
//
// 和 TranscodeRepository 的区别在**队列住在哪儿**：转码任务只在内存里，App
// 一关就没了；下载队列落在 `downloads` 表里，所以这边的 [list] 不只是"看看
// 现在在跑什么"，它是重开 App 之后恢复整个下载页的唯一来源。
import 'dart:async';

import '../../../core/ffi/core_client.dart';
import '../../../core/ffi/core_methods.dart';
import '../../../core/models/download.dart';

class DownloadRepository {
  DownloadRepository(this._core);
  final CoreClient _core;

  /// 把设置交给核心，返回**实际生效**的那一份。
  ///
  /// 必须在 App 启动时调一次，而且要在用户可能点下载之前：核心在收到这一
  /// 次调用之前不会让队列跑起来（见 DownloadManager::start 的注释），否则
  /// 上次退出时还排着队的任务会落到默认目录而不是用户设的那个。
  ///
  /// 返回值和入参可能不一样（并发度会被夹到 1–6），设置页该用返回的值刷新
  /// 控件。[DownloadSettings.httpAvailable] 只在返回值里有意义。
  Future<DownloadSettings> configure(DownloadSettings settings) async {
    final data =
        await _core.call(CoreMethods.downloadConfigure, settings.toJson());
    return DownloadSettings.fromJson(data);
  }

  /// 入队，返回任务 id。同一首歌（sourceId + remoteId）重复入队会复用同一
  /// 行并清空进度——"重新下载"就是再 enqueue 一次，不需要先删。
  Future<String> enqueue(DownloadRequest request) async {
    final data =
        await _core.call(CoreMethods.downloadEnqueue, request.toJson());
    return data['id'] as String;
  }

  /// 暂停。半截的 `.part` 留着，[resume] 会从断点续传。
  ///
  /// 返回 false = 这个 id 不认识，或者它已经处在不能暂停的状态。和
  /// transcode.cancel 一样**不是错误**：按钮和任务自然结束之间天然有竞态。
  ///
  /// 注意正在跑的任务不会立刻停——核心是在收下一块数据时才看到停止标志的，
  /// 所以调用返回之后状态还会 `running` 一小会儿。
  Future<bool> pause(String id) => _ok(CoreMethods.downloadPause, id);

  /// 重新排队。paused / failed / cancelled 都行，`done` 不行（要重下就再
  /// [enqueue] 一次）。
  Future<bool> resume(String id) => _ok(CoreMethods.downloadResume, id);

  /// 取消。和 [pause] 的唯一区别是**`.part` 会被删掉**——取消意味着不打算
  /// 再下了，续传的半截文件没有留的理由。取消过的还能 [resume]，只是会从
  /// 头开始。
  Future<bool> cancel(String id) => _ok(CoreMethods.downloadCancel, id);

  /// 删任务记录。正在跑的会先停下来。**已经下好的文件不删**——清任务和删歌
  /// 是两件事（§6.5）。
  Future<bool> remove(String id) => _ok(CoreMethods.downloadRemove, id);

  /// §7.2 下载页「按专辑删除」：把 [artist]/[album] 分组的任务**连同落盘
  /// 文件**一起清掉——和 [remove] 的区别就在这里。键用 downloads 表里的原始
  /// 字符串（空串 = 「未知艺术家/未知专辑」那组），`album_groups.dart` 的
  /// 分组键就是同一份，那边怎么分组这边就删哪组。
  ///
  /// 入库过的曲目会被核心打上墓碑并广播 `library.changed`，库页面自己刷新；
  /// **这一组任务本身不发任何事件**（同 pause/resume/cancel/remove），调完
  /// 自己失效列表。库里没有匹配的分组返回全 0，不是错误。
  Future<AlbumRemovalResult> removeAlbum(String artist, String album) async {
    final data = await _core.call(
        CoreMethods.downloadRemoveAlbum, {'artist': artist, 'album': album});
    return AlbumRemovalResult.fromJson(data);
  }

  Future<bool> _ok(String method, String id) async {
    final data = await _core.call(method, {'id': id});
    return data['ok'] == true;
  }

  /// 任务列表，最近入队的在前。[state] 省略 = 全部。
  Future<List<DownloadTask>> list({
    DownloadState? state,
    int offset = 0,
    int limit = 200,
  }) async {
    final data = await _core.call(CoreMethods.downloadList, {
      if (state != null) 'state': state.wireName,
      'offset': offset,
      'limit': limit,
    });
    return [
      for (final e in (data['items'] as List? ?? const []))
        if (e is Map<String, dynamic>) DownloadTask.fromJson(e),
    ];
  }

  /// 单个任务。不认识的 id 返回 null——轮询一个刚被删掉的任务是正常情况。
  ///
  /// 核心没有"按 id 查"的方法（§4.2 的 `download.list` 只支持按状态筛），
  /// 所以这里是在客户端过滤的。下载队列顶天几十条，不值得为它加一个方法。
  /// limit 取核心允许的上限 500（超了会被 invalid_arg 拒掉）。
  Future<DownloadTask?> get(String id) async {
    for (final task in await list(limit: 500)) {
      if (task.id == id) return task;
    }
    return null;
  }

  /// 正在跑和排着队的。下载页顶部那块"进行中"用它。
  Future<List<DownloadTask>> active() async {
    final rows = await list(limit: 500);
    return [
      for (final t in rows)
        if (t.state == DownloadState.running || t.state == DownloadState.queued)
          t,
    ];
  }

  /// 进度事件（核心侧已节流到 250ms 一条）。所有任务的事件混在一条流里，
  /// 按 [DownloadProgress.id] 自己筛。
  Stream<DownloadProgress> get progress => _core.events
      .where((e) => e.type == CoreEvents.downloadProgress)
      .map((e) => DownloadProgress.fromJson(e.payload));

  /// 完成/取消事件。**失败不走这条**，走 [errors]。
  Stream<DownloadDone> get done => _core.events
      .where((e) => e.type == CoreEvents.downloadDone)
      .map((e) => DownloadDone.fromJson(e.payload));

  Stream<DownloadError> get errors => _core.events
      .where((e) => e.type == CoreEvents.downloadError)
      .map((e) => DownloadError.fromJson(e.payload));

  /// 入队并等到这一首有结局为止。
  ///
  /// 和 TranscodeRepository.run 一样，存在的理由是**订阅必须先于 enqueue**：
  /// `events` 是 broadcast 流，订阅之前发生的事件收不到，而一首小文件可能在
  /// `await enqueue()` 返回之前就下完了。
  ///
  /// 失败时抛 [DownloadFailure]，取消时正常返回（[DownloadDone.isCancelled]
  /// 为 true）。**暂停不算结局**，会一直等到超时——暂停是用户的决定，谁按的
  /// 谁知道该怎么办，这里没法替他决定。
  ///
  /// UI 上一般不用它：下载页要的是过程中的进度。它主要给"下完就播"这类
  /// 流程和用例使。
  Future<DownloadDone> run(
    DownloadRequest request, {
    Duration timeout = const Duration(minutes: 30),
  }) async {
    final completer = Completer<DownloadDone>();
    // id 是 enqueue **返回之后**才知道的，而事件可能在那之前就到了，
    // 所以先攒着，等 id 到手再回头匹配。
    final bufferedDone = <DownloadDone>[];
    final bufferedErrors = <DownloadError>[];
    String? id;

    void considerDone(DownloadDone event) {
      if (completer.isCompleted) return;
      if (id == null) {
        bufferedDone.add(event);
      } else if (event.id == id) {
        completer.complete(event);
      }
    }

    void considerError(DownloadError event) {
      if (completer.isCompleted) return;
      if (id == null) {
        bufferedErrors.add(event);
      } else if (event.id == id) {
        completer.completeError(DownloadFailure(event));
      }
    }

    void fail(Object e, StackTrace s) {
      if (!completer.isCompleted) completer.completeError(e, s);
    }

    final doneSub = done.listen(considerDone, onError: fail);
    final errorSub = errors.listen(considerError, onError: fail);
    try {
      id = await enqueue(request);
      // 先看错误再看完成：同一个任务不会两者都有，但缓冲区里可能攒着**别的**
      // 任务的事件，顺序无所谓，照单过一遍即可。
      for (final e in bufferedErrors) {
        considerError(e);
      }
      for (final e in bufferedDone) {
        considerDone(e);
      }
      bufferedErrors.clear();
      bufferedDone.clear();
      return await completer.future.timeout(timeout);
    } finally {
      await doneSub.cancel();
      await errorSub.cancel();
    }
  }
}

/// [DownloadRepository.run] 在任务失败时抛的。
///
/// 不复用 CoreException：那是"调用本身失败了"，而这里调用成功了，是**任务**
/// 失败了——两者在 UI 上的处理完全不同（前者多半是 bug，后者要给用户一个
/// "重试"按钮）。
class DownloadFailure implements Exception {
  const DownloadFailure(this.error);
  final DownloadError error;

  String get code => error.code;
  String get message => error.message;

  @override
  String toString() => 'DownloadFailure($code): $message';
}
