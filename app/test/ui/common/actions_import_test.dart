// ui/common/actions.dart 的手机导入流程（design.md §20.5）：进度框先弹后收、
// 账怎么报、加根加没加、出错说什么。假的存储桥不碰通道，按剧本回放一次
// pickMusicFolder。iOS 的原生那一半（StorageBridge.swift）只能在 CI / 真机上验。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/platform/android_storage.dart';
import 'package:yinxia/ui/common/actions.dart';

/// 剧本：拿到进度回调之后先报进度，然后停在 [hold] 上等用例放行——真机上复制
/// 要好几秒，进度框就是在这段时间里挂着；用例趁这时看进度框，再 complete 给结局。
typedef _Script = Future<FolderPick> Function(
    void Function(int, int) progress, Completer<FolderPick> hold);

class _FakeStorage extends AndroidStorage {
  _FakeStorage(this.script)
      : super(channel: const MethodChannel('yinxia/storage.fake'));

  final _Script script;

  /// 这次 pickMusicFolder 收到的扩展名名单（null = 没传）。
  List<String>? extensions;

  /// 这一次 pickMusicFolder 的放行口（用例从这里给结局）。
  Completer<FolderPick>? hold;

  @override
  Future<FolderPick> pickMusicFolder({
    List<String>? extensions,
    void Function(int, int)? onProgress,
  }) {
    this.extensions = extensions;
    final completer = Completer<FolderPick>();
    hold = completer;
    return script(onProgress ?? (_, __) {}, completer);
  }
}

const _imported = FolderPicked(
  '/var/mobile/Containers/Data/Application/NEW/Documents/Music/专辑',
  imported: 3,
  skipped: 0,
  failed: 0,
  encrypted: 0,
);

void main() {
  /// 挂一个按钮，点了就跑导入。返回「加过的根目录」。
  Future<List<String>> mount(
    WidgetTester tester,
    _FakeStorage storage, {
    Future<List<String>> Function()? scanExtensions,
    Future<void> Function(String path)? addRoot,
  }) async {
    final added = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => addMobileMusicFolder(
              context,
              storage: storage,
              scanExtensions: scanExtensions,
              addRoot: addRoot ?? (path) async => added.add(path),
            ),
            child: const Text('导入'),
          ),
        ),
      ),
    ));
    return added;
  }

  testWidgets('复制导入：进度框先弹后收，完事报账并加根', (tester) async {
    final storage = _FakeStorage((progress, hold) async {
      progress(0, 3);
      progress(1, 3);
      return hold.future;
    });
    final added = await mount(tester, storage,
        scanExtensions: () async => ['mp3', 'flac']);

    await tester.tap(find.text('导入'));
    await tester.pump();
    expect(find.text('导入音乐'), findsOneWidget);
    expect(find.text('正在把歌复制进音匣，请稍等。'), findsOneWidget);
    expect(find.text('1 / 3'), findsOneWidget);

    // 原生拷完了。
    storage.hold!.complete(_imported);
    await tester.pumpAndSettle();
    expect(find.text('导入音乐'), findsNothing);
    expect(find.text('已导入 3 首，正在扫描。'), findsOneWidget);
    expect(added, [_imported.path]);
    // 给了名单就交给原生。
    expect(storage.extensions, ['mp3', 'flac']);
  });

  testWidgets('Android 式的选目录：没有进度、不弹框、不报账，只加根', (tester) async {
    final storage =
        _FakeStorage((_, __) async => const FolderPicked('/sdcard/Music'));
    final added = await mount(tester, storage);

    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();
    expect(find.text('导入音乐'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(added, ['/sdcard/Music']);
    // 没给名单就不带这个参数。
    expect(storage.extensions, isNull);
  });

  testWidgets('选了用不了的文件夹：说出原因，不加根', (tester) async {
    final storage = _FakeStorage(
        (_, __) async => const FolderPickRejected('这个文件夹里没有能导入的歌。'));
    final added = await mount(tester, storage);

    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();
    expect(find.text('这个文件夹里没有能导入的歌。'), findsOneWidget);
    expect(added, isEmpty);
  });

  testWidgets('在选择器里点返回：什么都不发生', (tester) async {
    final storage = _FakeStorage((_, __) async => const FolderPickCancelled());
    final added = await mount(tester, storage);

    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(added, isEmpty);
  });

  testWidgets('复制到一半失败：进度框收走，说出原因，不加根', (tester) async {
    final storage = _FakeStorage((progress, hold) async {
      progress(0, 5);
      return hold.future;
    });
    final added = await mount(tester, storage);

    await tester.tap(find.text('导入'));
    await tester.pump();
    expect(find.text('导入音乐'), findsOneWidget);

    storage.hold!.completeError(
        PlatformException(code: 'import_failed', message: '磁盘满了'));
    await tester.pumpAndSettle();
    expect(find.text('导入音乐'), findsNothing);
    expect(find.text('导入不了：磁盘满了'), findsOneWidget);
    expect(added, isEmpty);
  });

  testWidgets('选择器本身打不开：另有一套说法', (tester) async {
    final storage = _FakeStorage((_, __) async {
      throw PlatformException(code: 'unavailable', message: '没有可用的窗口');
    });
    await mount(tester, storage);

    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();
    expect(find.text('打不开文件夹选择器：没有可用的窗口'), findsOneWidget);
  });

  testWidgets('加根失败：报「加不进来」', (tester) async {
    final storage = _FakeStorage((_, __) async => _imported);
    await mount(tester, storage,
        addRoot: (path) async => throw StateError('库里已有这个路径'));

    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();
    expect(find.textContaining('加不进来：'), findsOneWidget);
    expect(find.textContaining('已导入'), findsNothing);
  });

  group('importSummaryMessage', () {
    FolderPicked pick(
            {int imported = 0,
            int skipped = 0,
            int failed = 0,
            int encrypted = 0}) =>
        FolderPicked('/x',
            imported: imported,
            skipped: skipped,
            failed: failed,
            encrypted: encrypted);

    test('新导入的和之前已有的分开说', () {
      expect(importSummaryMessage(pick(imported: 3)), '已导入 3 首，正在扫描。');
      expect(importSummaryMessage(pick(imported: 3, skipped: 1)),
          '已导入 3 首（另有 1 首之前已经在音匣里），正在扫描。');
    });

    test('一首新的都没有', () {
      expect(importSummaryMessage(pick(skipped: 2)), '这 2 首之前已经在音匣里了，没有新导入的歌。');
      expect(importSummaryMessage(pick()), '没有导入任何歌曲。');
    });

    test('没拷成功的和加密文件各带一句', () {
      expect(
        importSummaryMessage(pick(imported: 1, failed: 2, encrypted: 3)),
        '已导入 1 首，正在扫描。'
        '有 2 个文件没拷成功，可以再导一次。'
        '另有 3 个加密文件（.ncm / .mflac 这类）导入不了。',
      );
    });
  });

  // iOS 的「导出日志」：拷进 Documents/Logs。真异步 IO，用普通 test()（§15.7）。
  test('exportDiagnosticsToFiles：日志拷到目标目录，返回文件数', () async {
    final tmp = Directory.systemTemp.createTempSync('yinxia_ios_logs_');
    try {
      final dataDir = '${tmp.path}/data';
      final dest = '${tmp.path}/Documents/Logs';
      Directory('$dataDir/logs').createSync(recursive: true);
      Directory('$dataDir/crash').createSync(recursive: true);
      File('$dataDir/logs/yinxia.log').writeAsStringSync('log');
      File('$dataDir/logs/notes.txt').writeAsStringSync('不是日志');
      File('$dataDir/crash/flutter-1.txt').writeAsStringSync('crash');

      expect(await exportDiagnosticsToFiles(null, dataDir, dest), 2);
      expect(File('$dest/yinxia.log').readAsStringSync(), 'log');
      expect(File('$dest/crash/flutter-1.txt').existsSync(), isTrue);
      expect(File('$dest/notes.txt').existsSync(), isFalse);

      expect(await exportDiagnosticsToFiles(null, '${tmp.path}/none', dest), 0);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });
}
