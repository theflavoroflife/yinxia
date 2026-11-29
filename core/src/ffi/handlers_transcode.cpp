#include "handlers_transcode.h"

#include <stdexcept>
#include <string>
#include <vector>

#include "handlers_common.h"
#include "transcode/job_manager.h"
#include "transcode/options.h"

namespace yinxia::core::ffi {
namespace {

using transcode::JobInfo;

/// JSON 入参 → Options。做法是**把 JSON 拼回一行命令行再交给 parseArgs**，
/// 而不是另写一份字段赋值。
///
/// 看着绕，但这是 options.h 开头那条约定（"两个入口必须给出同样的结果"）
/// 唯一靠得住的实现方式：取值范围校验、`--overwrite` 与 `--skip-existing`
/// 互斥、预设展开后显式选项仍然压过预设、vbr0 只对 mp3 有效……这些规则
/// 一共十几条，照抄一遍就等于埋下"终端里能转、App 里报错"的种子。
/// 多出来的开销是几十个 string，相对于一次转码任务可以忽略。
transcode::ParseResult optionsFromJson(const Json& args) {
  std::vector<std::string> argv;

  auto put = [&](const char* flag, const std::string& value) {
    argv.emplace_back(flag);
    argv.push_back(value);
  };

  if (auto v = optString(args, "format")) put("--format", *v);
  if (auto v = optString(args, "quality")) put("--quality", *v);
  if (auto v = optString(args, "preset")) put("--preset", *v);
  if (auto v = optString(args, "structure")) put("--structure", *v);
  if (auto v = optString(args, "outDir")) put("--out", *v);
  if (auto v = optString(args, "ffmpeg")) put("--ffmpeg", *v);

  if (args.is_object() && args.contains("flacLevel") && !args["flacLevel"].is_null()) {
    put("--flac-level", std::to_string(intOr(args, "flacLevel", 8)));
  }
  if (args.is_object() && args.contains("sampleRate") && !args["sampleRate"].is_null()) {
    put("--sample-rate", std::to_string(intOr(args, "sampleRate", 0)));
  }
  if (args.is_object() && args.contains("bitDepth") && !args["bitDepth"].is_null()) {
    put("--bit-depth", std::to_string(intOr(args, "bitDepth", 0)));
  }
  if (args.is_object() && args.contains("jobs") && !args["jobs"].is_null()) {
    put("--jobs", std::to_string(intOr(args, "jobs", 1)));
  }

  if (boolOr(args, "overwrite", false)) argv.emplace_back("--overwrite");
  if (boolOr(args, "dryRun", false)) argv.emplace_back("--dry-run");

  // 输入放最后、用 `--` 隔开：路径里以 `-` 开头的文件（`-live-.flac` 这种
  // 真的存在）不该被当成选项。
  argv.emplace_back("--");
  for (const auto& in : requireStringArray(args, "inputs")) argv.push_back(in);

  return transcode::parseArgs(argv);
}

Json toJson(const JobInfo& info) {
  Json errors = Json::array();
  for (const auto& e : info.errors) {
    errors.push_back(Json{{"file", e.file}, {"code", e.code}, {"message", e.message}});
  }
  return Json{
      {"jobId", info.jobId},
      {"state", transcode::jobStateName(info.state)},
      {"format", info.format},
      {"quality", info.quality},
      // 没用预设时是空串而不是省略这个键：结果的形状固定，前端不用逐字段判存在。
      {"preset", info.preset},
      {"outDir", info.outDir},
      {"total", info.total},
      {"done", info.done},
      {"skipped", info.skipped},
      {"failed", info.failed},
      {"currentFile", info.currentFile},
      {"createdAt", info.createdAt},
      {"startedAt", info.startedAt},
      {"finishedAt", info.finishedAt},
      {"error", info.error},
      {"errors", errors},
  };
}

} // namespace

Json handleTranscodeStart(CoreContext& ctx, const Json& args) {
  auto parsed = optionsFromJson(args);
  if (!parsed.ok()) {
    // 解析期的错误消息本来是写给终端用户看的（中文、带选项名），直接透给
    // UI 也成立——两个入口的选项名是同一套。
    throw std::runtime_error("invalid_arg: " + parsed.error);
  }
  // --help / --version 从 JSON 这条路进不来（没有对应的键），真出现了说明
  // 上面的拼装逻辑有 bug，当成内部错误而不是悄悄跑一个空任务。
  if (parsed.action != transcode::ParseAction::Run) {
    throw std::runtime_error("internal: unexpected parse action");
  }
  return Json{{"jobId", ctx.transcodeJobs().start(parsed.options)}};
}

Json handleTranscodeCancel(CoreContext& ctx, const Json& args) {
  auto jobId = optString(args, "jobId").value_or(std::string());
  // 和 library.scan.cancel 一样：取消按钮和任务自然结束之间天然有竞态，
  // 取消一个已经结束的任务返回 {ok:false} 而不是报错。
  return Json{{"ok", ctx.transcodeJobs().cancel(jobId)}};
}

Json handleTranscodeList(CoreContext& ctx, const Json& args) {
  auto jobId = optString(args, "jobId").value_or(std::string());
  Json items = Json::array();
  if (jobId.empty()) {
    for (const auto& info : ctx.transcodeJobs().list()) items.push_back(toJson(info));
  } else if (auto one = ctx.transcodeJobs().get(jobId)) {
    items.push_back(toJson(*one));
  }
  return Json{{"items", std::move(items)}};
}

} // namespace yinxia::core::ffi
