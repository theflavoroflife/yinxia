// §6.6 的 Windows MFLAC 导入：逐首调用本机的 Unlock Music CLI，
// 验证输出后再发布到目标目录，让失败或重试不影响原文件与已有 FLAC。
import 'dart:convert';
import 'dart:io';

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
      throw const FileSystemException('请重新选择两个转换工具。');
    }
    final directory = output.absolute;
    final results = <MflacResult>[];
    for (final file in files) {
      if (stopRequested()) break;
      final name = file.uri.pathSegments.last;
      onProgress(results.length, name);
      results.add(await _convertFile(
        file.absolute,
        name,
        directory,
        um.absolute,
        helper.absolute,
      ));
    }
    return results;
  }

  Future<MflacResult> _convertFile(
    File input,
    String name,
    Directory directory,
    File um,
    File helper,
  ) async {
    if (!isMflac(name)) {
      return MflacResult(name, MflacStatus.failed, '请选择 .mflac 文件。');
    }
    final outputName = '${name.substring(0, name.length - 6)}.flac';
    final destination = File.fromUri(directory.uri.resolveUri(
      Uri(pathSegments: [outputName]),
    ));
    Directory? stage;
    try {
      if (await _exists(destination)) {
        return MflacResult(name, MflacStatus.skipped, '同名目标已存在。');
      }
      stage = await directory.createTemp('.yinxia-mflac-');
      final result = await runProcess(um.path, [
        '--qmpc-mmkv-cli-exe',
        helper.path,
        '-o',
        stage.path,
        input.path,
      ]);
      final staged = File.fromUri(stage.uri.resolveUri(
        Uri(pathSegments: [outputName]),
      ));
      if (result.exitCode != 0 || !await _isFlac(staged)) {
        final log = '${result.stdout}\n${result.stderr}';
        return MflacResult(
          name,
          MflacStatus.failed,
          log.contains('no key found') || log.contains('init metadata failed')
              ? '未读到匹配的 QQ 音乐密钥。请确认使用下载歌曲的 Windows 用户。'
              : '转换工具没有生成有效的 FLAC。',
        );
      }

      // 独占创建占位，避免转换期间出现的新目标被 rename 覆盖。
      try {
        await destination.create(exclusive: true);
      } on FileSystemException {
        if (!await _exists(destination)) rethrow;
        return MflacResult(name, MflacStatus.skipped, '同名目标已存在。');
      }
      try {
        await staged.rename(destination.path);
      } on FileSystemException {
        await destination.delete();
        rethrow;
      }
      return MflacResult(name, MflacStatus.converted);
    } on ProcessException {
      return MflacResult(name, MflacStatus.failed, '无法启动转换工具。');
    } on FileSystemException {
      return MflacResult(name, MflacStatus.failed, '无法读取歌曲或写入输出目录。');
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
