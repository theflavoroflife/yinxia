// 「临时文件改名盖掉原文件」被别的程序占用时的重试（core/atomic_file.dart）。
// 占用本身造不出来（Dart 打开文件时不拦别人改名），所以重试的逻辑用会抛错的
// 闭包验，真的改名另算一条。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/atomic_file.dart';

import '../core_test_util.dart' show deleteTempDir;

void main() {
  FileSystemException busy() => const FileSystemException(
      'Cannot rename file', 'x.tmp', OSError('拒绝访问。', 5));

  test('一次就成：不等', () {
    final waits = <Duration>[];
    final result = retryWhileFileBusy(() => 'ok', pause: waits.add);
    expect(result, 'ok');
    expect(waits, isEmpty);
  });

  test('被占用：等一下再试，试到成为止；间隔逐次加长', () {
    var attempts = 0;
    final waits = <Duration>[];
    final result = retryWhileFileBusy(() {
      if (++attempts < 3) throw busy();
      return 'ok';
    }, pause: waits.add);

    expect(result, 'ok');
    expect(attempts, 3);
    expect(waits, fileBusyWaits.take(2));
  });

  test('「另一个程序正在使用」（errno 32）同样重试', () {
    var attempts = 0;
    final result = retryWhileFileBusy(() {
      if (++attempts < 2) {
        throw const FileSystemException(
            'Cannot rename file', 'x.tmp', OSError('占着', 32));
      }
      return 'ok';
    }, pause: (_) {});
    expect(result, 'ok');
    expect(attempts, 2);
  });

  test('一直被占用：重试用完，把最后一次的错误原样抛出去', () {
    var attempts = 0;
    final waits = <Duration>[];
    final error = busy();

    expect(
      () => retryWhileFileBusy(() {
        attempts++;
        throw error;
      }, pause: waits.add),
      throwsA(same(error)),
    );
    expect(attempts, fileBusyWaits.length + 1);
    expect(waits, fileBusyWaits);
  });

  test('不是占用的错误（路径不存在）不重试', () {
    var attempts = 0;
    final waits = <Duration>[];

    expect(
      () => retryWhileFileBusy(() {
        attempts++;
        throw const FileSystemException(
            'Cannot rename file', 'x.tmp', OSError('找不到文件。', 2));
      }, pause: waits.add),
      throwsA(isA<FileSystemException>()),
    );
    expect(attempts, 1);
    expect(waits, isEmpty);
  });

  test('真的改名：盖掉已有的文件，内容是新写的那份', () {
    final dir = Directory.systemTemp.createTempSync('yinxia_rename_test_');
    addTearDown(() => deleteTempDir(dir));
    final target = File('${dir.path}${Platform.pathSeparator}state.json')
      ..writeAsStringSync('旧');
    final tmp = File('${target.path}.tmp')..writeAsStringSync('新');

    renameOverSync(tmp, target);

    expect(target.readAsStringSync(), '新');
    expect(tmp.existsSync(), isFalse);
  });

  test('异步版：被占用时同样等一下再试；renameOver 照常改名', () async {
    var attempts = 0;
    final waits = <Duration>[];
    final dir = Directory.systemTemp.createTempSync('yinxia_rename_test_');
    addTearDown(() => deleteTempDir(dir));
    final target = File('${dir.path}${Platform.pathSeparator}lyrics.json');
    final tmp = File('${target.path}.tmp')..writeAsStringSync('词');

    final result = await retryWhileFileBusyAsync(() async {
      if (++attempts < 2) throw busy();
      return await tmp.rename(target.path);
    }, pause: (duration) async => waits.add(duration));

    expect(result.path, target.path);
    expect(attempts, 2);
    expect(waits, [fileBusyWaits.first]);
    expect(target.readAsStringSync(), '词');

    // renameOver 自己走的是同一条路。
    tmp.writeAsStringSync('词 2');
    await renameOver(tmp, target);
    expect(target.readAsStringSync(), '词 2');
    expect(tmp.existsSync(), isFalse);
  });
}
