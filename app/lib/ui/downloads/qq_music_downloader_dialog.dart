// §6.5：Windows 下载页打开随包的 QQ 音乐终端下载器，并复用曲库扫描。
// 音匣只传下载目录，登录和下载由外部程序处理。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/library/providers.dart';
import '../../platform/desktop_host.dart';
import '../../platform/yx_platform.dart';

final qqMusicDownloaderDirectoryProvider = Provider<Directory>(
  (ref) => Directory.fromUri(
    File(YxPlatform.resolvedExecutable)
        .parent
        .uri
        .resolve('qqmusic-downloader/'),
  ),
);

Future<void> showQqMusicDownloaderDialog(
        BuildContext context, String directory) =>
    showDialog<void>(
      context: context,
      builder: (_) => QqMusicDownloaderDialog(directory: directory),
    );

class QqMusicDownloaderDialog extends ConsumerStatefulWidget {
  const QqMusicDownloaderDialog({required this.directory, super.key});

  final String directory;

  @override
  ConsumerState<QqMusicDownloaderDialog> createState() =>
      _QqMusicDownloaderDialogState();
}

class _QqMusicDownloaderDialogState
    extends ConsumerState<QqMusicDownloaderDialog> {
  String? _message;
  bool _busy = false;

  Future<void> _open() {
    final l10n = context.l10n;
    return _perform(() async {
      final bundle = ref.read(qqMusicDownloaderDirectoryProvider).uri;
      final executable = File.fromUri(bundle.resolve('python.exe'));
      final entry = File.fromUri(bundle.resolve('run_downloader.py'));
      if (!await executable.exists() || !await entry.exists()) {
        return l10n.tr('当前安装缺少下载器文件，请重新解压完整的音匣软件包。');
      }
      final directory = Directory(widget.directory).absolute;
      await directory.create(recursive: true);
      if (!mounted) return '';
      final opened = await ref
          .read(desktopHostProvider)
          .openQqMusicDownloader(executable.path, directory.path);
      return opened
          ? l10n.tr('下载完成后，回到这里点「扫描入库」。')
          : l10n.tr('无法启动随包的 QQ 音乐下载器。');
    }, l10n.tr('无法创建下载目录或打开下载器。'));
  }

  Future<void> _scan() {
    final l10n = context.l10n;
    return _perform(() async {
      if (!await Directory(widget.directory).exists()) {
        return l10n.tr('下载目录还不存在。');
      }
      if (!mounted) return '';
      final library = ref.read(libraryRepositoryProvider);
      final root = await library.addRoot(widget.directory);
      await library.startScan(rootIds: [root]);
      return l10n.tr('正在扫描下载目录。');
    }, l10n.tr('无法开始扫描，请稍后重试。'));
  }

  Future<void> _perform(
    Future<String> Function() action,
    String failure,
  ) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    String message;
    try {
      message = await action();
    } on Object {
      message = failure;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _message = message;
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_busy,
        child: AlertDialog(
          title: Text(context.tr('QQ 音乐下载器')),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(context.tr('下载目录')),
                SelectableText(widget.directory),
                if (_message != null) ...[
                  const SizedBox(height: 8),
                  Text(_message!),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: _busy ? null : () => Navigator.pop(context),
              child: Text(context.tr('关闭')),
            ),
            OutlinedButton(
              onPressed: _busy ? null : _scan,
              child: Text(context.tr('扫描入库')),
            ),
            FilledButton(
              onPressed: _busy ? null : _open,
              child: Text(context.tr('打开下载器')),
            ),
          ],
        ),
      );
}
