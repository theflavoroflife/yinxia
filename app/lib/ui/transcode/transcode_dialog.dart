// §6.6 / §7.2 的「转换格式…」对话框：选格式（FLAC/MP3/AAC）、质量、
// 输出目录 → 开始 → 进度（transcode.progress 事件）→ 完成
// （transcode.done 事件）→「打开输出目录」。
//
// 入口三个（§6.6）：歌曲行 ⋯ 菜单（单文件）、专辑详情（整专辑的文件
// 列表）、文件夹树（目录递归）。预设/目录结构/重采样这些高级选项核心
// 都支持（transcode.md §2.1），对话框 v1 只摆最常见的三样，高级的等
// 反馈再上——选项越多，用户越不知道选什么（transcode.md §1 的立场）。
// 唯一例外是「导出到 Walkman」开关（FR-3.13）：它是一个打包好的预设，
// 开了反而让表单更少（格式锁 FLAC），见 design.md §6.6。
//
// 事件订阅必须**先于** start（broadcast 流的语义，TranscodeRepository.run
// 的注释）：fake ffmpeg 毫秒级就能把一个小目录转完，晚订阅会整场错过。
// _RunTracker 就是干这个的，顺带把事件变成 ChangeNotifier 供对话框刷新。
import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../core/models/transcode.dart';
import '../../features/transcode/data/transcode_repository.dart';
import '../../features/transcode/providers.dart';
import '../../platform/yx_platform.dart';
import '../theme/theme.dart';

/// 这个平台有没有转码（FR-3.11：转码只在 PC，Android 构建里也不带
/// ffmpeg / yinxia-convert）。为 false 时各入口（行菜单、专辑页、文件夹页、
/// 设置页的转码卡）一律不显示，而不是点了才报错。
final bool transcodeAvailable = !(YxPlatform.isAndroid || YxPlatform.isIOS);

Future<void> showTranscodeDialog(
  BuildContext context, {
  required List<String> inputs,
  required String title,
}) {
  return showDialog<void>(
    context: context,
    // 转换一旦开始，误触对话框外面把进度视图关掉就没有再打开的入口了
    // （没有独立的转码队列页）。关闭统一走按钮。
    barrierDismissible: false,
    builder: (context) => _TranscodeDialog(inputs: inputs, title: title),
  );
}

class _TranscodeDialog extends ConsumerStatefulWidget {
  const _TranscodeDialog({required this.inputs, required this.title});

  final List<String> inputs;
  final String title;

  @override
  ConsumerState<_TranscodeDialog> createState() => _TranscodeDialogState();
}

class _TranscodeDialogState extends ConsumerState<_TranscodeDialog> {
  TranscodeFormat _format = TranscodeFormat.flac;
  // 有损质量按格式各有默认（transcode.md §2.1：mp3 320k / aac 256k），
  // 切格式时跟着换，免得出现「aac + vbr0 一脸困惑」的组合。
  TranscodeQuality _quality = TranscodeQuality.k320;
  int _flacLevel = 8;
  String? _outDir; // null = 核心按输入推导（§2.1）。
  bool _overwrite = false;

  /// 「导出到 Walkman」预设（FR-3.13，transcode.md §2.2）：格式锁 FLAC，
  /// 16bit / JPEG 封面 / artist-album 目录 / 覆盖重跑都由核心的预设展开，
  /// 对话框只要求选一个目标目录（设备上的 MUSIC 文件夹）。
  bool _walkman = false;

  _RunTracker? _run;
  String? _startError;

  /// start 的 FFI 往返进行中（防连点）。
  bool _starting = false;

  @override
  void initState() {
    super.initState();
    // §8.2 transcode：默认值是上次的选择（config.json）。线上值拼错/
    // 版本升级后枚举换了 → 回内置默认，别把对话框开在坏状态上。
    final config = ref.read(appConfigProvider);
    _format = _formatByWire(config.transcodeFormat) ?? TranscodeFormat.flac;
    _quality = _qualityByWire(config.transcodeQuality) ?? TranscodeQuality.k320;
  }

  @override
  void dispose() {
    _run?.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    // start 是一次 FFI 往返（核心要先建作业表）：这期间再点一下「开始」
    // 就是第二批一模一样的作业。
    if (_starting || _run != null) return;
    setState(() => _starting = true);
    final repo = ref.read(transcodeRepositoryProvider);
    final run = _RunTracker(repo);
    try {
      await run.start(TranscodeRequest(
        inputs: widget.inputs,
        outDir: _outDir,
        format: _walkman ? TranscodeFormat.flac : _format,
        quality: _walkman || _format == TranscodeFormat.flac ? null : _quality,
        flacLevel:
            _walkman || _format == TranscodeFormat.flac ? _flacLevel : null,
        preset: _walkman ? TranscodePreset.walkman : null,
        // 缺省就是「跳过已存在」，只有勾了覆盖才显式传。walkman 预设自己
        // 默认覆盖（重导一张专辑要的是新的那份），这里不传。
        overwrite: !_walkman && _overwrite ? true : null,
        // 并发作业数：config.json §8.2 transcode.jobs（缺省 4）。手编的
        // 合法值从这里生效；对话框不摆这个选项（§2.1 的高级位）。
        jobs: ref.read(appConfigProvider).transcodeJobs,
        // 设置页「转码」卡片写的路径（config.json §8.2）；测试里 override
        // transcodeFfmpegPathProvider 注入假 ffmpeg。null = 自动查找。
        ffmpeg: ref.read(transcodeFfmpegPathProvider),
      ));
    } on Object catch (e) {
      run.dispose();
      if (!mounted) return;
      // 参数被核心拒了（invalid_arg）：留在表单上让人改，别把对话框关了。
      setState(() {
        _starting = false;
        _startError = '$e';
      });
      return;
    }
    if (!mounted) {
      // 对话框在 start 途中被关了：作业已经在跑，没人看进度也照跑完
      // （和关掉进度对话框同一个语义），这里只把订阅收掉。
      run.dispose();
      return;
    }
    setState(() {
      _run = run;
      _starting = false;
      _startError = null;
    });
    // §8.2 transcode：记住这次的选择，下次打开就是默认值。落盘失败不
    // 影响转换本身（unawaited），下次记住的就是上上次而已。
    final config = ref.read(appConfigProvider);
    if (_walkman) {
      // Walkman 是一次性的用途，不改「平时转什么格式」的记忆。
      config.transcodeWalkmanDir = _outDir!;
    } else {
      config.transcodeFormat = _format.wireName;
      if (_format != TranscodeFormat.flac) {
        config.transcodeQuality = _quality.wireName;
      }
    }
    unawaited(config.save());
  }

  Future<void> _pickOutDir() async {
    final path = await getDirectoryPath(confirmButtonText: context.tr('选这里'));
    if (path != null) setState(() => _outDir = path);
  }

  void _setWalkman(bool on) {
    setState(() {
      _walkman = on;
      if (on) {
        // 上次导出的目录还在（设备插着）就直接用；不在就让人重选。
        final last = ref.read(appConfigProvider).transcodeWalkmanDir;
        _outDir = last.isNotEmpty && Directory(last).existsSync() ? last : null;
      } else {
        _outDir = null;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final run = _run;
    return AlertDialog(
      title: Text(run == null ? context.tr('转换格式') : context.tr('正在转换')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: run == null ? _buildForm(theme) : _RunView(run: run),
      ),
      actions: [
        if (run == null) ...[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.tr('取消')),
          ),
          FilledButton(
            // Walkman 没有「自动推导」的输出目录：导到源目录旁边毫无意义。
            onPressed:
                _starting || (_walkman && _outDir == null) ? null : _start,
            child: Text(context.tr('开始转换')),
          ),
        ],
      ],
    );
  }

  Widget _buildForm(ThemeData theme) {
    final inputsLabel = widget.inputs.length == 1
        ? context.tr('1 个文件')
        : context.tr('{count} 项', {'count': widget.inputs.length});
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$inputsLabel · ${widget.title}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: YxColors.of(context).textSecondary)),
        SwitchListTile(
          value: _walkman,
          onChanged: _setWalkman,
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text(context.tr('导出到 Walkman')),
          subtitle:
              Text(context.tr('16bit FLAC · JPEG 封面 · 艺术家/专辑目录 · 单文件 < 4 GB')),
        ),
        const SizedBox(height: 8),
        if (!_walkman) ...[
          SegmentedButton<TranscodeFormat>(
            segments: const [
              ButtonSegment(value: TranscodeFormat.flac, label: Text('FLAC')),
              ButtonSegment(value: TranscodeFormat.mp3, label: Text('MP3')),
              ButtonSegment(value: TranscodeFormat.aac, label: Text('AAC')),
            ],
            selected: {_format},
            onSelectionChanged: (sel) => setState(() {
              _format = sel.first;
              _quality = switch (_format) {
                // aac 的默认档是 256k（transcode.md §2.1）。
                TranscodeFormat.aac => TranscodeQuality.k256,
                _ => TranscodeQuality.k320,
              };
            }),
          ),
          const SizedBox(height: 16),
        ],
        if (_walkman || _format == TranscodeFormat.flac)
          Row(
            children: [
              Text(context.tr('压缩级别'), style: theme.textTheme.bodyMedium),
              const SizedBox(width: 16),
              DropdownButton<int>(
                value: _flacLevel,
                items: [
                  for (var l = 0; l <= 8; l++)
                    DropdownMenuItem(value: l, child: Text('$l')),
                ],
                onChanged: (v) => setState(() => _flacLevel = v ?? _flacLevel),
              ),
            ],
          )
        else
          Row(
            children: [
              Text(context.tr('质量'), style: theme.textTheme.bodyMedium),
              const SizedBox(width: 16),
              DropdownButton<TranscodeQuality>(
                value: _quality,
                items: [
                  for (final q in TranscodeQuality.values)
                    DropdownMenuItem(value: q, child: Text(q.wireName)),
                ],
                onChanged: (v) => setState(() => _quality = v ?? _quality),
              ),
            ],
          ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: Text(
                _outDir ??
                    (_walkman
                        ? context.tr('选 Walkman 上的 MUSIC 文件夹')
                        : context.tr('输出目录：自动推导')),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                    color: _outDir == null
                        ? YxColors.of(context).textSecondary
                        : theme.textTheme.bodySmall?.color),
              ),
            ),
            TextButton.icon(
              onPressed: _pickOutDir,
              icon: const Icon(Icons.folder_open, size: 18),
              label:
                  Text(_outDir == null ? context.tr('选择…') : context.tr('换一个')),
            ),
          ],
        ),
        if (_walkman)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(context.tr('同名文件会被覆盖——重导一张专辑，设备上留的是新的那份。'),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: YxColors.of(context).textSecondary)),
          )
        else
          CheckboxListTile(
            value: _overwrite,
            onChanged: (v) => setState(() => _overwrite = v ?? false),
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(context.tr('覆盖已存在的输出')),
            subtitle: Text(context.tr('不勾时同名文件直接跳过')),
          ),
        if (_startError != null) ...[
          const SizedBox(height: 8),
          Text(_startError!,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: YxColors.of(context).danger)),
        ],
      ],
    );
  }
}

/// 任务进度视图：跟 [run] 的状态走。queued（total 还是 0）→ 不确定进度条；
/// running → processed/total + 当前文件；done 事件一到就切总结。
class _RunView extends StatelessWidget {
  const _RunView({required this.run});

  final _RunTracker run;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: run,
      builder: (context, _) {
        final theme = Theme.of(context);
        final done = run.done;
        if (done != null) return _SummaryView(done: done);
        return _ProgressView(run: run, theme: theme);
      },
    );
  }
}

class _ProgressView extends StatelessWidget {
  const _ProgressView({required this.run, required this.theme});

  final _RunTracker run;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    final progress = run.progress;
    final total = progress?.total ?? 0;
    final processed = progress?.done ?? 0;
    final current = progress?.file ?? '';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // total 要等核心扫完输入目录才有（§6.6）：之前只能显示不确定进度。
        SizedBox(
          height: 8,
          child: total > 0
              ? LinearProgressIndicator(value: processed / total)
              : const LinearProgressIndicator(),
        ),
        const SizedBox(height: 12),
        Text(
          total > 0
              ? context.tr(
                  '已处理 {done} / {total} 首', {'done': processed, 'total': total})
              : context.tr('正在排队 / 扫描输入…'),
          style: theme.textTheme.bodyMedium,
        ),
        if (current.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(context.tr('正在转换：{file}', {'file': current}),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: YxColors.of(context).textSecondary)),
        ],
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: () => run.cancel(),
            child: Text(context.tr('取消（正在写的文件会写完）')),
          ),
        ),
      ],
    );
  }
}

class _SummaryView extends StatelessWidget {
  const _SummaryView({required this.done});

  final TranscodeDone done;

  Future<void> _openOutDir(String dir) async {
    // explorer 即使成功也返回退出码 1，结果不检查。
    if (YxPlatform.isWindows) {
      await Process.run('explorer', [dir]);
    } else if (YxPlatform.isLinux) {
      await Process.run('xdg-open', [dir]);
    } else if (YxPlatform.isMacOS) {
      await Process.run('open', [dir]);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final heading = switch (done.state) {
      TranscodeJobState.done when done.allSucceeded => context.tr('完成'),
      TranscodeJobState.done => context.tr('完成（部分文件失败）'),
      TranscodeJobState.cancelled => context.tr('已取消'),
      _ => context.tr('失败'),
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(heading, style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          context.tr(
            '成功 {done} · 跳过 {skipped} · 失败 {failed} · 用时 {elapsed}',
            {
              'done': done.done,
              'skipped': done.skipped,
              'failed': done.failed,
              'elapsed': _formatElapsed(context, done.elapsedMs),
            },
          ),
          style: theme.textTheme.bodySmall
              ?.copyWith(color: YxColors.of(context).textSecondary),
        ),
        if (done.error.isNotEmpty) ...[
          const SizedBox(height: 8),
          // 整任务失败的原因（input_error: / ffmpeg_missing: / internal: 前缀）。
          Text(done.error,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: YxColors.of(context).danger)),
        ],
        if (done.errors.isNotEmpty) ...[
          const SizedBox(height: 8),
          // 逐文件失败最多 100 条（§6.6），对话框里摆前几条意思到了，
          // 全量清单留给将来的转码队列页。
          for (final e in done.errors.take(3))
            Text('${e.file}：${e.message}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: YxColors.of(context).danger)),
          if (done.errors.length > 3)
            Text(
                context.tr(
                    '…还有 {count} 个失败没列出来', {'count': done.errors.length - 3}),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: YxColors.of(context).textSecondary)),
        ],
        const SizedBox(height: 16),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            if (done.outDir.isNotEmpty)
              FilledButton.tonalIcon(
                onPressed: () => _openOutDir(done.outDir),
                icon: const Icon(Icons.folder_open, size: 18),
                label: Text(context.tr('打开输出目录')),
              ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.tr('关闭')),
            ),
          ],
        ),
      ],
    );
  }
}

String _formatElapsed(BuildContext context, int ms) {
  final s = ms ~/ 1000;
  if (s < 60) return context.tr('{seconds} 秒', {'seconds': s});
  return context.tr('{minutes} 分 {seconds} 秒', {
    'minutes': s ~/ 60,
    'seconds': s % 60,
  });
}

/// config.json 里的线上值 → 枚举（initState 的默认值用）。拼不上给
/// null，调用方回内置默认——枚举的取值校验归核心（models/transcode.dart
/// 的立场），这里只是「上次的选择还认不认识」。
TranscodeFormat? _formatByWire(String wire) {
  for (final f in TranscodeFormat.values) {
    if (f.wireName == wire) return f;
  }
  return null;
}

TranscodeQuality? _qualityByWire(String wire) {
  for (final q in TranscodeQuality.values) {
    if (q.wireName == wire) return q;
  }
  return null;
}

/// 订阅一个转码任务的 progress/done 事件，转成 [ChangeNotifier]。
///
/// 两件事非它不可：
/// 1. **订阅先于 start**——broadcast 流收不到订阅前的事件，而小目录可能
///    在 `await start()` 返回前就转完了（fake ffmpeg 毫秒级）。start 回来
///    之前的事件先攒在缓冲里，jobId 到手后回放。
/// 2. jobId 是 start **之后**才知道的，攒下的事件先记着，等 id 出来再按
///    它筛（同一个 TranscodeRepository 的流里混着所有任务的事件）。
class _RunTracker extends ChangeNotifier {
  _RunTracker(this._repo);

  final TranscodeRepository _repo;
  StreamSubscription<TranscodeProgress>? _progressSub;
  StreamSubscription<TranscodeDone>? _doneSub;
  final _progressBuffer = <TranscodeProgress>[];
  final _doneBuffer = <TranscodeDone>[];

  String? jobId;
  TranscodeProgress? progress;
  TranscodeDone? done;

  Future<void> start(TranscodeRequest request) async {
    _progressSub = _repo.progress.listen(_onProgress);
    _doneSub = _repo.done.listen(_onDone);
    try {
      jobId = await _repo.start(request);
    } finally {
      // invalid_arg 抛出去给调用方（对话框要留在表单上），订阅也到此为止。
      final p = List.of(_progressBuffer);
      final d = List.of(_doneBuffer);
      _progressBuffer.clear();
      _doneBuffer.clear();
      for (final e in p) {
        _onProgress(e);
      }
      for (final e in d) {
        _onDone(e);
      }
      notifyListeners();
    }
  }

  /// 「不再派发新文件」（§6.6）：调用返回后任务还会 running 一小会儿，
  /// 结束以 done 事件为准，对话框会自己切到总结。
  Future<bool> cancel() => _repo.cancel(jobId: jobId);

  void _onProgress(TranscodeProgress e) {
    if (jobId == null) {
      _progressBuffer.add(e);
      return;
    }
    if (e.jobId == jobId) {
      progress = e;
      notifyListeners();
    }
  }

  void _onDone(TranscodeDone e) {
    if (jobId == null) {
      _doneBuffer.add(e);
      return;
    }
    if (e.jobId == jobId) {
      done = e;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _progressSub?.cancel();
    _doneSub?.cancel();
    super.dispose();
  }
}
