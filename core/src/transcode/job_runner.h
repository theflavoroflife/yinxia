// 把计划跑起来：探测 → 规划 → 并行执行 → 事件与退出码。
//
// 这是转码模块里唯一一个"既碰文件系统又起进程又开线程"的地方。能挪走的
// 决策都挪进了 plan.h / encode.h（那些是纯函数，可以在没有 ffmpeg 的机器上
// 全量验证），这里只剩编排。
#pragma once

#include <functional>
#include <iosfwd>
#include <string>

#include "ndjson_writer.h"
#include "options.h"

namespace yinxia::transcode {

struct RunResult {
  /// transcode.md §2.3 的退出码。
  int exitCode = 0;
  Summary summary;

  /// 被 [RunHooks::cancelled] 中断过。此时 summary 的三项加起来小于 total——
  /// 剩下的文件根本没被碰过，把它们算进 skipped 会让"跳过"这个词同时表示
  /// "已存在"和"没轮到"，UI 没法区分。
  bool cancelled = false;
};

/// 内嵌调用（`transcode.start`，§9.1）要的两个挂钩。命令行不需要它们：
/// 进程自己就是任务边界，取消等于 Ctrl-C，事件流等于 stdout。
struct RunHooks {
  /// 每取一个文件之前问一次"还要继续吗"。返回 true 表示停止**派发新文件**；
  /// 已经开工的那个会跑完（杀掉一个正在写的 ffmpeg 只会留下半截文件，而
  /// 等它结束最多几秒）。为空表示不可取消。
  std::function<bool()> cancelled;

  /// 每条事件回调一次，内容和 NDJSON 那一路完全相同（都来自 `events::`）。
  /// **会被多个工作线程调到，但 job_runner 保证调用是串行的**——事件之间的
  /// 先后本身就是契约的一部分（job 第一条、summary 最后一条）。
  std::function<void(const Json&)> onEvent;
};

/// 执行一次转换任务。
///
/// [out] 是给机器看的那一路：`--json` 时 NDJSON 走这里（§3 要求"不出现非
/// JSON 行"，所以非 JSON 的人类可读输出也走它，但两者互斥）。
/// [err] 只放诊断信息，任何模式下都不参与契约。
///
/// 这个函数不抛异常：单个文件的失败被隔离成一条 `error` 事件（§5「单文件
/// 失败不影响其他文件」），而整批的失败体现在返回的退出码上。
RunResult run(const Options& options, std::ostream& out, std::ostream& err, RunHooks hooks = {});

} // namespace yinxia::transcode
