// §6.6 的 Windows「导入 MFLAC」入口：使用随包工具或配置本地工具，
// 显示逐首结果，成功后由用户决定是否扫描到曲库。
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../features/library/providers.dart';
import '../../features/transcode/data/mflac_converter.dart';
import '../../features/transcode/providers.dart';

Future<void> showMflacImportDialog(BuildContext context) => showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _MflacImportDialog(),
    );

class _MflacImportDialog extends ConsumerStatefulWidget {
  const _MflacImportDialog();

  @override
  ConsumerState<_MflacImportDialog> createState() => _MflacImportDialogState();
}

class _MflacImportDialogState extends ConsumerState<_MflacImportDialog> {
  static const _converter = MflacConverter();

  late String _um = ref.read(appConfigProvider).transcodeUm;
  late String _helper = ref.read(appConfigProvider).transcodeQmpcHelper;
  String? _sourceFolder;
  List<File> _files = [];
  String? _output;
  String? _message;
  List<MflacResult>? _results;
  String _current = '';
  int _completed = 0;
  int _total = 0;
  bool _busy = false;
  bool _stop = false;
  bool _importing = false;
  bool _imported = false;

  Future<void> _pickTool({required bool helper}) async {
    final file = await openFile(acceptedTypeGroups: [
      XTypeGroup(label: context.tr('Windows 程序'), extensions: const ['exe']),
    ]);
    if (!mounted || file == null) return;
    setState(() {
      if (helper) {
        _helper = file.path;
      } else {
        _um = file.path;
      }
    });
  }

  Future<void> _pickFiles() async {
    final files = await openFiles(acceptedTypeGroups: const [
      XTypeGroup(label: 'MFLAC', extensions: ['mflac']),
    ]);
    if (!mounted || files.isEmpty) return;
    setState(() {
      _files = files.map((file) => File(file.path)).toList();
      _sourceFolder = null;
      _results = null;
      _message = null;
    });
  }

  Future<void> _pickFolder({required bool output}) async {
    final folder = await getDirectoryPath(
      confirmButtonText: output ? context.tr('输出到此文件夹') : context.tr('转换此文件夹'),
    );
    if (!mounted || folder == null) return;
    setState(() {
      if (output) {
        _output = folder;
      } else {
        _sourceFolder = folder;
        _files = [];
      }
      _results = null;
      _message = null;
    });
  }

  Future<void> _start(MflacTools? bundled) async {
    setState(() {
      _busy = true;
      _stop = false;
      _imported = false;
      _message = null;
      _results = null;
      _total = 0;
      _completed = 0;
      _current = '';
    });
    try {
      final files = _sourceFolder == null
          ? _files
          : await _converter.filesIn(_sourceFolder!);
      if (files.isEmpty) {
        if (mounted) setState(() => _message = context.tr('文件夹里没有 .mflac 文件。'));
        return;
      }
      if (!mounted) return;
      if (bundled == null) {
        final config = ref.read(appConfigProvider);
        config.transcodeUm = _um;
        config.transcodeQmpcHelper = _helper;
        await config.save();
      }
      _total = files.length;
      final results = await _converter.convert(
        files: files,
        output: Directory(_output!),
        um: bundled?.um ?? File(_um),
        helper: bundled?.helper ?? File(_helper),
        onProgress: (completed, name) {
          if (!mounted) return;
          setState(() {
            _completed = completed;
            _current = name;
          });
        },
        stopRequested: () => _stop || !mounted,
      );
      if (mounted) setState(() => _results = results);
    } on FileSystemException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    setState(() {
      _importing = true;
      _message = null;
    });
    try {
      final library = ref.read(libraryRepositoryProvider);
      final rootId = await library.addRoot(_output!);
      await library.startScan(rootIds: [rootId]);
      if (mounted) {
        setState(() {
          _imported = true;
          _message = context.tr('已加入曲库，正在扫描。');
        });
      }
    } on Object {
      if (mounted) setState(() => _message = context.tr('无法开始扫描，可稍后从音乐库重试。'));
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bundled = ref.watch(bundledMflacToolsProvider);
    final results = _results;
    final converted =
        results?.where((r) => r.status == MflacStatus.converted).length ?? 0;
    final skipped =
        results?.where((r) => r.status == MflacStatus.skipped).length ?? 0;
    final failed = (results?.length ?? 0) - converted - skipped;
    final editing = !_busy && !_importing;
    final canStart = editing &&
        (bundled != null || (_um.isNotEmpty && _helper.isNotEmpty)) &&
        _output != null &&
        (_files.isNotEmpty || _sourceFolder != null);
    return PopScope(
      canPop: editing,
      child: AlertDialog(
        title: Text(context.tr('导入 MFLAC')),
        content: SizedBox(
          width: 540,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(context.tr('使用本机 Unlock Music 将 .mflac 转为 FLAC。')),
                if (bundled == null) ...[
                  _pathRow(context.tr('选择 um.exe'), _um,
                      editing ? () => _pickTool(helper: false) : null),
                  _pathRow(context.tr('选择 qmpc-mmkv-cli.exe'), _helper,
                      editing ? () => _pickTool(helper: true) : null),
                ],
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                        onPressed: editing ? _pickFiles : null,
                        child: Text(context.tr('选择歌曲…'))),
                    OutlinedButton(
                        onPressed:
                            editing ? () => _pickFolder(output: false) : null,
                        child: Text(context.tr('选择源文件夹…'))),
                  ],
                ),
                if (_sourceFolder != null || _files.isNotEmpty)
                  Text(_sourceFolder ??
                      (_files.length == 1
                          ? _files.single.uri.pathSegments.last
                          : context
                              .tr('已选择 {count} 首', {'count': _files.length}))),
                _pathRow(context.tr('选择输出文件夹…'), _output ?? '',
                    editing ? () => _pickFolder(output: true) : null),
                if (_busy) ...[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                      value: _total == 0 ? null : _completed / _total),
                  Text(_total == 0
                      ? context.tr('正在查找歌曲…')
                      : context.tr('正在处理 {current}/{total}  {name}', {
                          'current': _completed + 1,
                          'total': _total,
                          'name': _current,
                        })),
                ],
                if (results != null) ...[
                  const SizedBox(height: 12),
                  Text(results.length < _total
                      ? context.tr(
                          '成功 {converted} 首，跳过 {skipped} 首，失败 {failed} 首，未处理 {unprocessed} 首',
                          {
                            'converted': converted,
                            'skipped': skipped,
                            'failed': failed,
                            'unprocessed': _total - results.length,
                          },
                        )
                      : context.tr(
                          '成功 {converted} 首，跳过 {skipped} 首，失败 {failed} 首',
                          {
                            'converted': converted,
                            'skipped': skipped,
                            'failed': failed,
                          },
                        )),
                  for (final result
                      in results.where((r) => r.message.isNotEmpty))
                    Text('${result.name}：${result.message}'),
                ],
                if (_message != null) Text(_message!),
              ],
            ),
          ),
        ),
        actions: [
          if (_busy)
            TextButton(
              onPressed: _stop ? null : () => setState(() => _stop = true),
              child: Text(_stop ? context.tr('正在停止…') : context.tr('停止')),
            )
          else
            TextButton(
              onPressed: editing ? () => Navigator.pop(context) : null,
              child: Text(context.tr('关闭')),
            ),
          if (converted > 0)
            OutlinedButton(
              onPressed: editing && !_imported ? _import : null,
              child: Text(context.tr('加入曲库')),
            ),
          FilledButton(
            onPressed: canStart ? () => _start(bundled) : null,
            child: Text(context.tr('转换为 FLAC')),
          ),
        ],
      ),
    );
  }

  Widget _pathRow(String label, String path, VoidCallback? choose) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            OutlinedButton(onPressed: choose, child: Text(label)),
            if (path.isNotEmpty) ...[
              const SizedBox(width: 8),
              Expanded(
                  child: Tooltip(
                      message: path,
                      child: Text(path, overflow: TextOverflow.ellipsis))),
            ],
          ],
        ),
      );
}
