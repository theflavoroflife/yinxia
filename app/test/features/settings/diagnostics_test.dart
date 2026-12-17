// diagnostics.dart 的两块：exportLogs 的文件搬运 + CrashLog 的落盘与
// 轮转。纯 dart:io，不碰 FFI 也不碰 widget——真异步 IO 在这里随便用
// （§15.7 陷阱 4 只锁 testWidgets 的 FakeAsync）。
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/settings/diagnostics.dart';

void main() {
  // rtk/ls 风格的路径拼接在 Windows 上给反斜杠，统一切平台分隔符。
  String p(String a, String b) => '$a${Platform.pathSeparator}$b';

  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('yinxia_diag_test_');
  });
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // 句柄偶尔没松开，systemTemp 自己会清。
    }
  });

  group('exportLogs', () {
    test('拷 yinxia.log 和轮转档，别的文件不碰；crash 进子目录', () async {
      final logs = Directory(p(dir.path, 'logs'))..createSync();
      File(p(logs.path, 'yinxia.log')).writeAsStringSync('current');
      File(p(logs.path, 'yinxia.3.log')).writeAsStringSync('rotated');
      File(p(logs.path, 'debug-notes.txt')).writeAsStringSync('not ours');
      final crash = Directory(p(dir.path, 'crash'))..createSync();
      File(p(crash.path, 'flutter-20261130-101010-01.txt'))
          .writeAsStringSync('boom');
      final dest = p(dir.path, 'out');

      final copied = await exportLogs(
        logsDir: logs.path,
        crashDir: crash.path,
        destDir: dest,
      );

      expect(copied, containsAll(['yinxia.log', 'yinxia.3.log']));
      expect(copied.length, 3); // 2 份日志 + 1 份崩溃记录。
      expect(File(p(dest, 'yinxia.log')).readAsStringSync(), 'current');
      expect(File(p(dest, 'yinxia.3.log')).readAsStringSync(), 'rotated');
      expect(
        File(p(p(dest, 'crash'), 'flutter-20261130-101010-01.txt'))
            .readAsStringSync(),
        'boom',
      );
      // 杂文件不搬，也不会出现在目标里。
      expect(File(p(dest, 'debug-notes.txt')).existsSync(), isFalse);
    });

    test('appendSyncLog 落盘且 exportLogs 一并导出 sync.log', () async {
      final logs = p(dir.path, 'logs');
      appendSyncLog(logs, '投递箱：开始同步');
      appendSyncLog(logs, '投递箱：本轮完成');
      final dest = p(dir.path, 'out');

      final copied = await exportLogs(
        logsDir: logs,
        crashDir: p(dir.path, 'nope-crash'),
        destDir: dest,
      );

      expect(copied, ['sync.log']);
      final text = File(p(dest, 'sync.log')).readAsStringSync();
      expect(text, contains('投递箱：开始同步'));
      expect(text, contains('投递箱：本轮完成'));
    });

    test('两边目录都没有 → 空表，不在用户盘上留空壳目录', () async {
      final dest = p(dir.path, 'out');
      final copied = await exportLogs(
        logsDir: p(dir.path, 'nope-logs'),
        crashDir: p(dir.path, 'nope-crash'),
        destDir: dest,
      );
      expect(copied, isEmpty);
      expect(Directory(dest).existsSync(), isFalse);
    });

    test('目录在但没匹配文件 → 同样空表不建目录', () async {
      final logs = Directory(p(dir.path, 'logs'))..createSync();
      File(p(logs.path, 'unrelated.bin')).writeAsStringSync('x');
      final dest = p(dir.path, 'out');
      final copied = await exportLogs(
        logsDir: logs.path,
        crashDir: p(dir.path, 'nope-crash'),
        destDir: dest,
      );
      expect(copied, isEmpty);
      expect(Directory(dest).existsSync(), isFalse);
    });
  });

  group('CrashLog', () {
    test('record 落盘：kind/error/stack 都在，超 10 份删最旧', () {
      final crashDir = p(dir.path, 'crash');
      final log = CrashLog(crashDir);
      for (var i = 0; i < 12; i++) {
        log.record('test', StateError('e$i'), StackTrace.current);
      }

      final names = Directory(crashDir)
          .listSync()
          .whereType<File>()
          .map((f) => f.path.split(RegExp(r'[\\/]')).last)
          .toList()
        ..sort();
      expect(names.length, CrashLog.keep);
      // 紧挨着写 12 份，大概率同秒：文件名只在两位序号上差，零填充下
      // 字典序就是写入序，被删的是 01/02 两份。
      expect(names.first, isNot(endsWith('-01.txt')));
      expect(names, isNot(contains(endsWith('-02.txt'))));
      // 内容三要素都在。
      final sample = File(p(crashDir, names.first)).readAsStringSync();
      expect(sample, contains('kind: test'));
      expect(sample, contains('error: Bad state: e'));
      expect(sample, contains('stack:'));
    });

    test('record 对坏目录也不抛（崩溃处理器不能再炸）', () {
      // crash 目录路径上压一个同名文件：createSync 会抛，record 得吃掉。
      File(p(dir.path, 'crash')).writeAsStringSync('i am a file');
      final log = CrashLog(p(dir.path, 'crash'));
      log.record('test', StateError('x'), null);
      // 没崩、没写进任何地方，就算对。
    });

    test('install 后 FlutterError.reportError 落盘（恢复原钩子）', () {
      final oldFlutter = FlutterError.onError;
      final oldPlatform = PlatformDispatcher.instance.onError;
      addTearDown(() {
        FlutterError.onError = oldFlutter;
        PlatformDispatcher.instance.onError = oldPlatform;
      });
      final crashDir = p(dir.path, 'crash');
      CrashLog(crashDir).install();

      FlutterError.reportError(FlutterErrorDetails(
        exception: StateError('render boom'),
        library: 'diagnostics test',
      ));

      final files = Directory(crashDir).listSync().whereType<File>().toList();
      expect(files, isNotEmpty);
      final text = File(files.first.path).readAsStringSync();
      expect(text, contains('kind: flutter-error'));
      expect(text, contains('render boom'));
    });
  });

  group('previousCrashes / acknowledgeCrashes（§7.4 启动检测）', () {
    Directory plant(String crashDir, List<String> names) {
      final d = Directory(p(dir.path, crashDir))..createSync();
      for (final n in names) {
        File(p(d.path, n)).writeAsStringSync('boom');
      }
      return d;
    }

    test('没见过的崩溃记录报出来（flutter-/core- 都认）；别的文件和空目录不报', () {
      final d = plant('crash-a', [
        'flutter-20261129-235959-01.txt',
        'flutter-20261130-101010-02.txt',
        // core-*.txt 是核心 catch(...) 兜底写的（crash_record.h），
        // 同一条管道一起报。
        'core-20261130-101010-03.txt',
        'notes.txt', // 不是崩溃记录，不触发提示。
      ]);
      expect(previousCrashes(d.path), [
        'core-20261130-101010-03.txt',
        'flutter-20261129-235959-01.txt',
        'flutter-20261130-101010-02.txt',
      ]);
      // 目录不存在 → 空表（启动路径常见形态）。
      expect(previousCrashes(p(dir.path, 'nope')), isEmpty);
    });

    test('记账后不再报；新文件进来只报新的', () {
      final d = plant('crash-b', ['flutter-20261130-101010-01.txt']);
      acknowledgeCrashes(d.path, previousCrashes(d.path));
      expect(previousCrashes(d.path), isEmpty);

      // 下次会话又崩了一份：只报这一份。
      File(p(d.path, 'flutter-20261130-202020-01.txt'))
          .writeAsStringSync('again');
      expect(previousCrashes(d.path), ['flutter-20261130-202020-01.txt']);
      acknowledgeCrashes(d.path, previousCrashes(d.path));
      expect(previousCrashes(d.path), isEmpty);
    });

    test('记账对坏路径/空名单不抛（启动路径不能炸）', () {
      // crash 目录路径上压个文件：writeAsStringSync 会抛，得吃掉。
      File(p(dir.path, 'blocked')).writeAsStringSync('i am a file');
      acknowledgeCrashes(p(dir.path, 'blocked'), ['flutter-x.txt']);
      // 空名单是显式 no-op。
      acknowledgeCrashes(p(dir.path, 'nope'), const []);
      // 顺带：探不出来也当没有。
      expect(previousCrashes(p(dir.path, 'blocked')), isEmpty);
    });
  });
}
