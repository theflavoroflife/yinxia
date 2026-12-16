// §6.6 的 Windows MFLAC 导入：逐首调用本机的 Unlock Music CLI，
// 优先读取原始 MMKV 缓存，规避文本密钥导出时的错配。
// 验证输出后再发布到目标目录，让失败或重试不影响原文件与已有 FLAC。
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

typedef MflacTools = ({File um, File helper});

enum MflacStatus { converted, skipped, failed }

class MflacResult {
  const MflacResult(this.name, this.status, [this.message = '']);

  final String name;
  final MflacStatus status;
  final String message;
}

class MflacConverter {
  const MflacConverter({this.runProcess = Process.run});

  final Future<ProcessResult> Function(String, List<String>) runProcess;

  static MflacTools? bundledTools(Directory installDirectory) {
    final um = File.fromUri(
      installDirectory.uri.resolve('mflac-tools/um.exe'),
    );
    final helper = File.fromUri(
      installDirectory.uri.resolve('mflac-tools/qmpc-mmkv-cli.exe'),
    );
    return um.existsSync() && helper.existsSync()
        ? (um: um, helper: helper)
        : null;
  }

  static bool isMflac(String name) => name.toLowerCase().endsWith('.mflac');

  Future<List<File>> filesIn(String path) async {
    final files = await Directory(path)
        .absolute
        .list(recursive: true, followLinks: false)
        .where((entry) => entry is File && isMflac(entry.path))
        .cast<File>()
        .toList();
    return files..sort((a, b) => a.path.compareTo(b.path));
  }

  Future<List<MflacResult>> convert({
    required List<File> files,
    required Directory output,
    required File um,
    required File helper,
    required void Function(int completed, String name) onProgress,
    required bool Function() stopRequested,
  }) async {
    if (!await um.exists() || !await helper.exists()) {
      throw FileSystemException(yxTr('请重新选择两个转换工具。'));
    }
    if (files.isEmpty || stopRequested()) return [];
    final directory = output.absolute;
    final results = <MflacResult>[];
    final executable = um.absolute;
    final cacheHelper = helper.absolute;
    Directory? cacheDirectory;
    try {
      // 只在首次需要转换时创建一次。密钥快照留在当前用户的临时目录。
      late final Future<File?> rawCache = () async {
        try {
          final temp = await Directory.systemTemp.createTemp('yinxia-mflac-');
          cacheDirectory = temp;
          final cache = File.fromUri(temp.uri.resolve('audio-cache.mmkv'));
          final exported = await runProcess(cacheHelper.path, [
            '-f',
            'raw',
            '-o',
            cache.path,
            '-l',
            'error',
          ]);
          return exported.exitCode == 0 &&
                  await cache.exists() &&
                  await cache.length() > 4
              ? cache
              : null;
        } on ProcessException {
          return null;
        } on FileSystemException {
          return null;
        }
      }();
      for (final file in files) {
        if (stopRequested()) break;
        final name = file.uri.pathSegments.last;
        onProgress(results.length, name);
        results.add(await _convertFile(
          file.absolute,
          name,
          directory,
          executable,
          cacheHelper,
          () => rawCache,
        ));
      }
      return results;
    } finally {
      await cacheDirectory?.delete(recursive: true);
    }
  }

  Future<MflacResult> _convertFile(
    File input,
    String name,
    Directory directory,
    File um,
    File helper,
    Future<File?> Function() readRawCache,
  ) async {
    if (!isMflac(name)) {
      return MflacResult(name, MflacStatus.failed, yxTr('请选择 .mflac 文件。'));
    }
    final outputName = '${name.substring(0, name.length - 6)}.flac';
    final destination = File.fromUri(directory.uri.resolveUri(
      Uri(pathSegments: [outputName]),
    ));
    Directory? stage;
    try {
      if (await _exists(destination)) {
        return MflacResult(name, MflacStatus.skipped, yxTr('同名目标已存在。'));
      }
      stage = await directory.createTemp('.yinxia-mflac-');
      final staged = File.fromUri(stage.uri.resolveUri(
        Uri(pathSegments: [outputName]),
      ));
      final cache = await readRawCache();
      Future<ProcessResult> run(File? rawCache) => runProcess(um.path, [
            if (rawCache == null) ...['--qmpc-mmkv-cli-exe', helper.path],
            if (rawCache != null) ...[
              '--qmpc-mmkv-cli-exe=',
              '--qmc-mmkv',
              rawCache.path,
            ],
            '-o',
            stage!.path,
            input.path,
          ]);
      var result = await run(cache);
      var keyError = _keyError(result);
      if (cache != null && result.exitCode != 0 && keyError != null) {
        // 原始缓存没有可用密钥时，保留文本导入的兼容路径。
        if (await staged.exists()) await staged.delete();
        result = await run(null);
        keyError = _keyError(result) ?? keyError;
      }
      if (result.exitCode != 0 || !await _isFlac(staged)) {
        return MflacResult(
          name,
          MflacStatus.failed,
          keyError ?? yxTr('转换工具没有生成有效的 FLAC。'),
        );
      }

      // 独占创建占位，避免转换期间出现的新目标被 rename 覆盖。
      try {
        await destination.create(exclusive: true);
      } on FileSystemException {
        if (!await _exists(destination)) rethrow;
        return MflacResult(name, MflacStatus.skipped, yxTr('同名目标已存在。'));
      }
      try {
        await staged.rename(destination.path);
      } on FileSystemException {
        await destination.delete();
        rethrow;
      }
      return MflacResult(name, MflacStatus.converted);
    } on ProcessException {
      return MflacResult(name, MflacStatus.failed, yxTr('无法启动转换工具。'));
    } on FileSystemException {
      return MflacResult(name, MflacStatus.failed, yxTr('无法读取歌曲或写入输出目录。'));
    } finally {
      if (stage != null) {
        try {
          await stage.delete(recursive: true);
        } on FileSystemException {
          // 防病毒软件可能暂时占用临时文件。保留已记录的转换结果。
        }
      }
    }
  }

  static String? _keyError(ProcessResult result) {
    final log = '${result.stdout}\n${result.stderr}';
    if (log.contains('illegal base64 data') ||
        log.contains('zero check failed')) {
      return yxTr('QQ 音乐缓存中的密钥无法解析或校验失败。');
    }
    if (log.contains('no key found') || log.contains('init metadata failed')) {
      return yxTr('未读到匹配的 QQ 音乐密钥。请确认使用下载歌曲的 Windows 用户。');
    }
    return null;
  }

  static Future<bool> _exists(File file) async =>
      await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.notFound;

  static Future<bool> _isFlac(File file) async {
    if (!await file.exists() || await file.length() <= 42) return false;
    final data = await file.open();
    try {
      return ascii.decode(await data.read(4), allowInvalid: true) == 'fLaC';
    } finally {
      await data.close();
    }
  }
}
