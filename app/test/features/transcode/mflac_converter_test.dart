// §6.6：覆盖 Windows MFLAC 导入的文件发现、转换发布和失败恢复。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/transcode/data/mflac_converter.dart';

void main() {
  late Directory root;
  late Directory input;
  late Directory output;
  late File um;
  late File helper;

  String child(Directory parent, String name) =>
      '${parent.path}${Platform.pathSeparator}$name';

  Future<File> song(String name) =>
      File(child(input, name)).writeAsString('原始缓存', flush: true);

  Future<void> writeFlac(String path) =>
      File(path).writeAsBytes([102, 76, 97, 67, ...List.filled(64, 0)]);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('yinxia_mflac_test_');
    input = await Directory(child(root, '原文件')).create();
    output = await Directory(child(root, '输出 文件夹')).create();
    um = await File(child(root, 'um.exe')).create();
    helper = await File(child(root, 'qmpc-mmkv-cli.exe')).create();
  });

  tearDown(() => root.delete(recursive: true));

  test('批量转换报告单首失败并继续，保留原文件和同名 FLAC', () async {
    final first = await song('01 无密钥.mflac');
    final second = await song('02 枫.MFLAC');
    final third = await song('03 已有.mflac');
    final nested = await Directory(child(input, '子目录')).create();
    final fourth = await File(child(nested, '04 另一首.mflac')).create();
    await File(child(input, '说明.txt')).create();
    final existing =
        await File(child(output, '03 已有.flac')).writeAsString('已有文件');
    final started = <String>[];
    final snapshots = <File>[];
    final converter = MflacConverter(runProcess: (exe, args) async {
      if (exe == helper.path) {
        expect(args.take(3), ['-f', 'raw', '-o']);
        final snapshot = File(args[3]);
        expect(snapshot.parent.parent.path, Directory.systemTemp.path);
        snapshots.add(snapshot);
        await snapshot.writeAsString('原始密钥缓存');
        return ProcessResult(1, 0, '', '');
      }
      expect(exe, um.path);
      final file = File(args.last);
      final usesRawCache = args.first == '--qmpc-mmkv-cli-exe=';
      if (usesRawCache) {
        expect(args.take(3), [
          '--qmpc-mmkv-cli-exe=',
          '--qmc-mmkv',
          snapshots.single.path,
        ]);
        expect(await snapshots.single.exists(), isTrue);
      } else {
        expect(args.take(3), ['--qmpc-mmkv-cli-exe', helper.path, '-o']);
        expect(file.path, first.path);
      }
      if (file.path == first.path) {
        return ProcessResult(1, 1, '', 'no key found for musicex tag');
      }
      final name = file.uri.pathSegments.last;
      await writeFlac(child(
        Directory(args[args.length - 2]),
        '${name.substring(0, name.length - 6)}.flac',
      ));
      return ProcessResult(1, 0, '', '');
    });

    final files = await converter.filesIn(input.path);
    expect(files.map((file) => file.path), [
      first.path,
      second.path,
      third.path,
      fourth.path,
    ]);
    final results = await converter.convert(
      files: files,
      output: output,
      um: um,
      helper: helper,
      onProgress: (_, name) => started.add(name),
      stopRequested: () => false,
    );
    expect(started, results.map((result) => result.name));
    expect(results.map((result) => result.status), [
      MflacStatus.failed,
      MflacStatus.converted,
      MflacStatus.skipped,
      MflacStatus.converted,
    ]);
    expect(results.first.message, contains('密钥'));
    expect(await first.readAsString(), '原始缓存');
    expect(await second.readAsString(), '原始缓存');
    expect(await existing.readAsString(), '已有文件');
    expect(await output.list().length, 3);
    expect(await snapshots.single.parent.exists(), isFalse);
  });

  test('无效输出不发布，停止后不处理下一首', () async {
    final first = await song('01.mflac');
    final second = await song('02.mflac');
    var stop = false;
    final converter = MflacConverter(runProcess: (exe, args) async {
      if (exe == helper.path) return ProcessResult(1, 1, '', '');
      expect(args.take(3), ['--qmpc-mmkv-cli-exe', helper.path, '-o']);
      await File(child(Directory(args[3]), '01.flac')).writeAsString('损坏文件');
      stop = true;
      return ProcessResult(1, 0, '', '');
    });

    final results = await converter.convert(
      files: [first, second],
      output: output,
      um: um,
      helper: helper,
      onProgress: (_, __) {},
      stopRequested: () => stop,
    );
    expect(results.single.status, MflacStatus.failed);
    expect(await output.list().isEmpty, isTrue);
  });

  test('转换期间出现同名文件时保留它', () async {
    final file = await song('枫.mflac');
    final target = File(child(output, '枫.flac'));
    final converter = MflacConverter(runProcess: (exe, args) async {
      if (exe == helper.path) return ProcessResult(1, 1, '', '');
      await target.writeAsString('同时写入');
      await writeFlac(child(Directory(args[3]), '枫.flac'));
      return ProcessResult(1, 0, '', '');
    });

    final results = await converter.convert(
      files: [file],
      output: output,
      um: um,
      helper: helper,
      onProgress: (_, __) {},
      stopRequested: () => false,
    );
    expect(results.single.status, MflacStatus.skipped);
    expect(await target.readAsString(), '同时写入');
    expect(await output.list().length, 1);
  });

  test('文本回退保留密钥校验错误，清理任务使用的原始缓存', () async {
    final source = await song('青花瓷.mflac');
    late File snapshot;
    final converter = MflacConverter(runProcess: (exe, args) async {
      if (exe == helper.path) {
        snapshot = await File(args[3]).writeAsString('原始密钥缓存');
        return ProcessResult(1, 0, '', '');
      }
      if (args.contains('--qmc-mmkv')) {
        return ProcessResult(1, 1, '', 'no key found for musicex tag');
      }
      return ProcessResult(1, 1, '', 'zero check failed');
    });
    final results = await converter.convert(
      files: [source],
      output: output,
      um: um,
      helper: helper,
      onProgress: (_, __) {},
      stopRequested: () => false,
    );
    expect(results.single.message, contains('校验失败'));
    expect(await snapshot.parent.exists(), isFalse);
    expect(await output.list().isEmpty, isTrue);
  });
}
