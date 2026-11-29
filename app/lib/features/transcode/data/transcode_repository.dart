// §4.2 的 `transcode.*` + §4.3 的两个 transcode 事件（design.md §6.6）。
//
// 和 LibraryRepository 的扫描那一段是同构的：start 返回一个 id，进度靠事件，
// 最终状态既能从事件拿也能从 list 轮询拿。两条路都留着，是因为 UI 有两种
// 场景——转换对话框开着的时候订阅事件最省事，而关掉再打开（或者 App 刚
// 启动）时只能靠 list 把当前状态问出来。
import 'dart:async';

import '../../../core/ffi/core_client.dart';
import '../../../core/ffi/core_methods.dart';
import '../../../core/models/transcode.dart';

class TranscodeRepository {
  TranscodeRepository(this._core);
  final CoreClient _core;

  /// 排一个转码任务，返回 jobId。**立刻返回**——扫输入目录、起 ffmpeg 都在
  /// 核心的后台线程上。参数不合法时抛 `CoreException(invalid_arg)`，消息是
  /// 核心给的那句中文（和命令行报的是同一句）。
  ///
  /// 注意"路径不存在"**不在**这里报：那要碰文件系统才知道，而 start 必须
  /// 立刻返回。它表现为一个立刻变成 [TranscodeJobState.failed] 的任务，
  /// 原因在 [TranscodeJob.error] 里。
  Future<String> start(TranscodeRequest request) async {
    final data = await _core.call(CoreMethods.transcodeStart, request.toJson());
    return data['jobId'] as String;
  }

  /// 取消。[jobId] 省略表示"取消正在跑的那个"。
  ///
  /// 返回 false 表示没什么可取消的（任务已经结束了，或者 id 不认识）——
  /// 这不是错误：点取消和任务自然结束之间天然有竞态。
  ///
  /// 语义是**不再派发新文件**，已经在转的那个会写完。所以调用返回之后任务
  /// 还会"running"一小会儿，真正的结束以 [done] 事件为准。
  Future<bool> cancel({String? jobId}) async {
    final data = await _core.call(CoreMethods.transcodeCancel, {
      if (jobId != null) 'jobId': jobId,
    });
    return data['ok'] == true;
  }

  /// 全部任务，按入队顺序。结束的任务核心最多留 50 个。
  Future<List<TranscodeJob>> list() async {
    final data = await _core.call(CoreMethods.transcodeList);
    return [
      for (final e in (data['items'] as List? ?? const []))
        if (e is Map<String, dynamic>) TranscodeJob.fromJson(e),
    ];
  }

  /// 单个任务。不认识的 id 返回 null 而不是抛——轮询一个已经被清理掉的
  /// 任务是正常情况。
  Future<TranscodeJob?> get(String jobId) async {
    final data = await _core.call(CoreMethods.transcodeList, {'jobId': jobId});
    final items = data['items'] as List? ?? const [];
    if (items.isEmpty) return null;
    final first = items.first;
    return first is Map<String, dynamic> ? TranscodeJob.fromJson(first) : null;
  }

  /// 进度事件（核心侧已节流到 250ms 一条）。多个任务的事件混在一条流里，
  /// 按 [TranscodeProgress.jobId] 自己筛。
  Stream<TranscodeProgress> get progress => _core.events
      .where((e) => e.type == CoreEvents.transcodeProgress)
      .map((e) => TranscodeProgress.fromJson(e.payload));

  /// 任务结束事件，每个任务必发且只发一条（成功、失败、取消都走这条）。
  Stream<TranscodeDone> get done => _core.events
      .where((e) => e.type == CoreEvents.transcodeDone)
      .map((e) => TranscodeDone.fromJson(e.payload));

  /// 排一个任务并等它结束。
  ///
  /// 存在的理由是**订阅必须先于 start**：`events` 是 broadcast 流，订阅之前
  /// 发生的事件收不到，而一个小目录可能在 `await start()` 返回之前就转完了。
  /// 让每个调用方自己记得这个顺序，早晚会有人写出偶发挂死的代码。
  ///
  /// UI 上通常不用它——转换对话框要的是过程中的进度。它主要给"转完就
  /// 接着干下一件事"的流程和用例使。
  Future<TranscodeDone> run(
    TranscodeRequest request, {
    Duration timeout = const Duration(minutes: 30),
  }) async {
    final completer = Completer<TranscodeDone>();
    // jobId 是 start **返回之后**才知道的，而事件可能在那之前就到了，
    // 所以先攒着，等 id 到手再回头匹配。
    final buffered = <TranscodeDone>[];
    String? jobId;

    void consider(TranscodeDone event) {
      if (completer.isCompleted) return;
      if (jobId == null) {
        buffered.add(event);
      } else if (event.jobId == jobId) {
        completer.complete(event);
      }
    }

    final subscription = done.listen(consider, onError: (Object e, StackTrace s) {
      if (!completer.isCompleted) completer.completeError(e, s);
    });
    try {
      jobId = await start(request);
      for (final event in buffered) {
        consider(event);
      }
      buffered.clear();
      return await completer.future.timeout(timeout);
    } finally {
      await subscription.cancel();
    }
  }
}
