// §4.2 的 `transcode.*` 与 §4.3 的 `transcode.progress` / `transcode.done`。
//
// 这一层只做"JSON ↔ 类型"，**不做校验**：取值范围、预设展开、选项互斥全部在
// 核心的 `transcode/options.cpp` 里，那是命令行和 App 共用的同一份（§6.6）。
// 在 Dart 这边再写一遍，只会在两边规则漂移的时候变成"App 自己拦下了一个
// 其实合法的参数"。所以这里的枚举只负责保证**拼写**正确——线上值写错会在
// 核心那边变成 invalid_arg，编译期拦住比运行期好。
library;

import 'json.dart';

/// 输出格式（transcode.md §1）。只有这三种；OGG/Opus 只作为输入支持。
enum TranscodeFormat {
  flac('flac'),
  mp3('mp3'),
  aac('aac');

  const TranscodeFormat(this.wireName);
  final String wireName;
}

/// 有损输出的质量档。FLAC 不看这个，它用 [TranscodeRequest.flacLevel]。
enum TranscodeQuality {
  k320('320k'),
  k256('256k'),
  k192('192k'),
  vbr0('vbr0');

  const TranscodeQuality(this.wireName);
  final String wireName;
}

/// 输出目录结构。`artistAlbum` 是 `<艺术家>/<专辑>/` 两级——Walkman 这类
/// 设备靠目录结构做浏览。
enum TranscodeStructure {
  flat('flat'),
  artistAlbum('artist-album');

  const TranscodeStructure(this.wireName);
  final String wireName;
}

/// 参数预设（transcode.md §2.2）。预设只是一组选项的别名，
/// **显式选项永远压过预设**，这条规则由核心保证。
enum TranscodePreset {
  standard('standard'),
  walkman('walkman'),
  compat('compat');

  const TranscodePreset(this.wireName);
  final String wireName;
}

/// 任务状态。`done` 表示**任务**跑完了，不代表每个文件都成功——
/// 单文件失败是 [TranscodeJob.failed] 和 [TranscodeJob.errors]，
/// 只有整个任务没法开始（路径不存在、找不到 ffmpeg）才是 `failed`。
enum TranscodeJobState {
  queued,
  running,
  done,
  cancelled,
  failed;

  static TranscodeJobState parse(Object? v) {
    switch (v) {
      case 'running':
        return TranscodeJobState.running;
      case 'done':
        return TranscodeJobState.done;
      case 'cancelled':
        return TranscodeJobState.cancelled;
      case 'failed':
        return TranscodeJobState.failed;
      default:
        return TranscodeJobState.queued;
    }
  }

  /// 不会再有后续事件了。UI 靠它决定什么时候把那一行从"转换中"切回去。
  bool get isTerminal =>
      this == TranscodeJobState.done ||
      this == TranscodeJobState.cancelled ||
      this == TranscodeJobState.failed;
}

/// 单个文件的失败原因。[code] 是 transcode.md §3 的那组：
/// `decode_failed` / `unsupported_format` / `write_failed` / `too_large` /
/// `drm_protected` / `internal`。
class TranscodeFileError {
  const TranscodeFileError({
    required this.file,
    required this.code,
    required this.message,
  });

  factory TranscodeFileError.fromJson(Map<String, dynamic> json) => TranscodeFileError(
        file: asString(json['file']),
        code: asString(json['code']),
        message: asString(json['message']),
      );

  /// 相对输入根的路径。
  final String file;
  final String code;

  /// ffmpeg stderr 的最后一行，给人看的。
  final String message;
}

/// `transcode.list` 返回的一条（design.md §6.6 有字段说明）。
class TranscodeJob {
  const TranscodeJob({
    required this.jobId,
    required this.state,
    required this.format,
    required this.quality,
    required this.preset,
    required this.outDir,
    required this.total,
    required this.done,
    required this.skipped,
    required this.failed,
    required this.currentFile,
    required this.createdAt,
    required this.startedAt,
    required this.finishedAt,
    required this.error,
    required this.errors,
  });

  factory TranscodeJob.fromJson(Map<String, dynamic> json) => TranscodeJob(
        jobId: asString(json['jobId']),
        state: TranscodeJobState.parse(json['state']),
        format: asString(json['format']),
        quality: asString(json['quality']),
        preset: asString(json['preset']),
        outDir: asString(json['outDir']),
        total: asInt(json['total']),
        done: asInt(json['done']),
        skipped: asInt(json['skipped']),
        failed: asInt(json['failed']),
        currentFile: asString(json['currentFile']),
        createdAt: asInt(json['createdAt']),
        startedAt: asInt(json['startedAt']),
        finishedAt: asInt(json['finishedAt']),
        error: asString(json['error']),
        errors: asList(json['errors'], TranscodeFileError.fromJson),
      );

  final String jobId;
  final TranscodeJobState state;

  /// 回显用的字符串而不是枚举：核心哪天多支持一种格式，旧版 App 不该因为
  /// 认不出这个值就崩在 `fromJson` 里。
  final String format;
  final String quality;

  /// 没用预设时是空串。
  final String preset;

  /// 最终输出目录。没显式指定时要等任务开跑才填得上（§2.1 从输入推导），
  /// 所以 `queued` 状态下可能是空的。
  final String outDir;

  /// 待处理的文件总数。同样要扫完输入目录才知道，`queued` 时是 0。
  final int total;
  final int done;
  final int skipped;
  final int failed;

  /// 正在转的那个文件，结束后清空。
  final String currentFile;

  final int createdAt;
  final int startedAt;
  final int finishedAt;

  /// **整个任务**失败的原因，带 `input_error:` / `ffmpeg_missing:` /
  /// `internal:` 前缀。没失败时是空串。
  final String error;

  /// 逐文件的失败，最多 100 条。
  final List<TranscodeFileError> errors;

  /// 已经有结果的文件数。进度条该用它除以 [total]，而不是只用 [done]——
  /// 跳过和失败的文件也已经"处理完了"。
  int get processed => done + skipped + failed;
}

/// `transcode.start` 的入参。只把非 null 的字段发出去：缺省值由核心定，
/// 在这边再写一份默认值等于把"默认 FLAC 第 8 级"这种决定复制到两处。
class TranscodeRequest {
  const TranscodeRequest({
    required this.inputs,
    this.outDir,
    this.format,
    this.quality,
    this.preset,
    this.structure,
    this.flacLevel,
    this.sampleRate,
    this.bitDepth,
    this.jobs,
    this.overwrite,
    this.dryRun,
    this.ffmpeg,
  });

  /// 输入文件或目录（目录递归）。至少一个，空列表会被核心拒成 invalid_arg。
  final List<String> inputs;

  /// 输出目录。省略 = 按 §2.1 从输入推导（`<输入目录同级>/<目录名>_<format>`）。
  final String? outDir;

  final TranscodeFormat? format;
  final TranscodeQuality? quality;
  final TranscodePreset? preset;
  final TranscodeStructure? structure;

  /// FLAC 压缩级别 0–8。
  final int? flacLevel;

  /// 重采样目标；省略 = 保持原值。
  final int? sampleRate;

  /// FLAC 位深，只能是 16 或 24。
  final int? bitDepth;

  /// 并行度 ≥1，默认 CPU/2。
  final int? jobs;

  /// 目标已存在时覆盖；默认是跳过。
  final bool? overwrite;

  /// 只出计划不写文件。注意 dry-run 下每个文件都算 `skipped`，不是 `done`。
  final bool? dryRun;

  /// ffmpeg 可执行文件路径；省略 = 按 transcode.md §6 自动查找。
  final String? ffmpeg;

  Map<String, dynamic> toJson() => {
        'inputs': inputs,
        if (outDir != null) 'outDir': outDir,
        if (format != null) 'format': format!.wireName,
        if (quality != null) 'quality': quality!.wireName,
        if (preset != null) 'preset': preset!.wireName,
        if (structure != null) 'structure': structure!.wireName,
        if (flacLevel != null) 'flacLevel': flacLevel,
        if (sampleRate != null) 'sampleRate': sampleRate,
        if (bitDepth != null) 'bitDepth': bitDepth,
        if (jobs != null) 'jobs': jobs,
        if (overwrite != null) 'overwrite': overwrite,
        if (dryRun != null) 'dryRun': dryRun,
        if (ffmpeg != null) 'ffmpeg': ffmpeg,
      };
}

/// `transcode.progress` 事件（核心侧已节流到 250ms 一条）。
class TranscodeProgress {
  const TranscodeProgress({
    required this.jobId,
    required this.done,
    required this.total,
    required this.file,
  });

  factory TranscodeProgress.fromJson(Map<String, dynamic> json) => TranscodeProgress(
        jobId: asString(json['jobId']),
        done: asInt(json['done']),
        total: asInt(json['total']),
        file: asString(json['file']),
      );

  final String jobId;

  /// 已经有结果的文件数（含跳过和失败）。
  final int done;
  final int total;

  /// 刚处理完的那个文件。
  final String file;
}

/// `transcode.done` 事件。每个任务必发且只发一条——**成功、失败、取消都走
/// 这一条**，用 [state] 区分结局。
class TranscodeDone {
  const TranscodeDone({
    required this.jobId,
    required this.state,
    required this.done,
    required this.skipped,
    required this.failed,
    required this.total,
    required this.elapsedMs,
    required this.outDir,
    required this.error,
    required this.errors,
  });

  factory TranscodeDone.fromJson(Map<String, dynamic> json) {
    final summary = json['summary'];
    final s = summary is Map<String, dynamic> ? summary : const <String, dynamic>{};
    return TranscodeDone(
      jobId: asString(json['jobId']),
      state: TranscodeJobState.parse(json['state']),
      done: asInt(s['done']),
      skipped: asInt(s['skipped']),
      failed: asInt(s['failed']),
      total: asInt(s['total']),
      elapsedMs: asInt(s['elapsedMs']),
      outDir: asString(json['outDir']),
      error: asString(json['error']),
      errors: asList(json['errors'], TranscodeFileError.fromJson),
    );
  }

  final String jobId;
  final TranscodeJobState state;
  final int done;
  final int skipped;
  final int failed;
  final int total;
  final int elapsedMs;
  final String outDir;
  final String error;
  final List<TranscodeFileError> errors;

  /// 一个文件都没出错。注意它和 `state == done` 不是一回事：部分文件失败时
  /// 任务仍然是 `done`。
  bool get allSucceeded => failed == 0 && error.isEmpty;
}
