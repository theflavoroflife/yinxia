// §18.8 Android 选目录：权限 → 选择器 → 真实路径的三种结局。原生那一半
// （StorageBridge.kt 的 URI → 路径还原）要在设备上验，这里只测 Dart 的分支。
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/platform/android_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('yinxia/storage');
  late List<String> calls;

  void answer({bool granted = true, Object? picked}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'requestAudioPermission' => granted,
        'pickMusicFolder' => picked,
        _ => null,
      };
    });
  }

  setUp(() => calls = []);
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  test('有权限、选到本机目录：拿真实路径', () async {
    answer(picked: {
      'uri':
          'content://com.android.externalstorage.documents/tree/primary%3AMusic',
      'path': '/storage/emulated/0/Music',
    });
    final r = await AndroidStorage().pickMusicFolder();
    expect(r, isA<FolderPicked>());
    expect((r as FolderPicked).path, '/storage/emulated/0/Music');
    expect(calls, ['requestAudioPermission', 'pickMusicFolder']);
  });

  test('没给权限：不弹选择器，直接说明去哪开', () async {
    answer(granted: false);
    final r = await AndroidStorage().pickMusicFolder();
    expect(r, isA<FolderPickRejected>());
    expect((r as FolderPickRejected).message, contains('音乐和音频'));
    expect(calls, ['requestAudioPermission']);
  });

  test('选择器里点返回：取消', () async {
    answer();
    expect(
        await AndroidStorage().pickMusicFolder(), isA<FolderPickCancelled>());
  });

  test('选到云盘之类还原不出路径的：拒绝并说明', () async {
    answer(picked: {
      'uri': 'content://com.google.android.apps.docs/tree/x',
      'path': null
    });
    final r = await AndroidStorage().pickMusicFolder();
    expect(r, isA<FolderPickRejected>());
    expect((r as FolderPickRejected).message, contains('SD 卡'));
  });

  test('shareFiles：路径表和标题原样交给原生（导出日志）', () async {
    Object? args;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      args = call.arguments;
      return true;
    });
    await AndroidStorage().shareFiles(
        ['/f/log-export/yinxia.log', '/f/log-export/crash/a.txt'],
        title: '音匣日志');
    expect(calls, ['shareFiles']);
    expect(args, {
      'paths': ['/f/log-export/yinxia.log', '/f/log-export/crash/a.txt'],
      'title': '音匣日志',
    });
  });

  test('isMeteredNetwork：原生说计费就是计费', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'isMeteredNetwork';
    });
    expect(await AndroidStorage().isMeteredNetwork(), isTrue);
    expect(calls, ['isMeteredNetwork']);
  });

  test('isMeteredNetwork：原生没接/出错一律当不计费（不挡下载）', () async {
    // 没装 handler = MissingPluginException。
    expect(await AndroidStorage().isMeteredNetwork(), isFalse);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'boom');
    });
    expect(await AndroidStorage().isMeteredNetwork(), isFalse);
  });

  // design.md §20.5：Android、iOS 去问原生；别的平台（跑用例的这台 Windows 机
  // 就是）恒「不计费」、不碰通道——桌面上没有「仅 Wi-Fi 下载」这回事。
  test('meteredNetworkProvider：不是手机的平台上不问原生，恒不计费', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return true;
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(await container.read(meteredNetworkProvider)(), isFalse);
    expect(calls, isEmpty);
  });

  // design.md §20.5：iOS 是从「文件」App 选文件夹、原生把歌复制进 App。
  group('iOS 导入', () {
    /// 原生在 pickMusicFolder 返回之前发进度（真机上也这个顺序）。
    void answerImport({
      required List<(int, int)> progress,
      required Map<String, Object?> picked,
    }) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'requestAudioPermission') return true;
        if (call.method != 'pickMusicFolder') return null;
        // handlePlatformMessage 走的是「原生 → Dart」那条路，和真机一样。
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        for (final (done, total) in progress) {
          await messenger.handlePlatformMessage(
            'yinxia/storage',
            const StandardMethodCodec().encodeMethodCall(MethodCall(
                'importProgress',
                <String, Object?>{'done': done, 'total': total})),
            (_) {},
          );
        }
        return picked;
      });
    }

    test('扩展名名单交给原生，进度回调一路报上来，账映射成 imported 等', () async {
      answerImport(
        progress: [(0, 2), (1, 2), (2, 2)],
        picked: {
          'uri': 'file:///private/.../Documents/Music/%E4%B8%93%E8%BE%91',
          'path':
              '/var/mobile/Containers/Data/Application/NEW/Documents/Music/专辑',
          'copied': 2,
          'skipped': 1,
          'failed': 3,
          'encrypted': 4,
          'total': 3,
        },
      );
      final seen = <(int, int)>[];
      final r = await AndroidStorage().pickMusicFolder(
        extensions: ['mp3', 'flac'],
        onProgress: (done, total) => seen.add((done, total)),
      );
      expect(seen, [(0, 2), (1, 2), (2, 2)]);
      expect(calls, ['requestAudioPermission', 'pickMusicFolder']);
      expect(r, isA<FolderPicked>());
      final pick = r as FolderPicked;
      expect(pick.path, contains('/Documents/Music/专辑'));
      expect(pick.isImport, isTrue);
      expect(pick.imported, 2);
      expect(pick.skipped, 1);
      expect(pick.failed, 3);
      expect(pick.encrypted, 4);
    });

    test('Android 的选择器不带账：imported 等是 null，isImport 为 false', () async {
      answer(picked: {'uri': 'content://x/tree/y', 'path': '/sdcard/Music'});
      final pick = await AndroidStorage().pickMusicFolder() as FolderPicked;
      expect(pick.isImport, isFalse);
      expect(pick.imported, isNull);
    });

    test('没传扩展名就不带这个参数', () async {
      Object? args;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'requestAudioPermission') return true;
        args = call.arguments;
        return {'path': '/sdcard/Music'};
      });
      await AndroidStorage().pickMusicFolder();
      expect(args, isNot(contains('extensions')));
    });

    test('文件夹里一首歌都没有：拒绝，加密文件单独说', () async {
      answerImport(progress: [], picked: {'path': '/x/Music/空', 'total': 0});
      final empty =
          await AndroidStorage().pickMusicFolder() as FolderPickRejected;
      expect(empty.message, contains('没有能导入的歌'));

      answerImport(
          progress: [(1, 0)],
          picked: {'path': '/x/Music/加密', 'total': 0, 'encrypted': 2});
      final encrypted =
          await AndroidStorage().pickMusicFolder() as FolderPickRejected;
      expect(encrypted.message, contains('2 个加密文件'));
    });

    test('原生复制失败：PlatformException 原样抛给调用方', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'requestAudioPermission') return true;
        throw PlatformException(code: 'import_failed', message: '磁盘满了');
      });
      await expectLater(
        AndroidStorage().pickMusicFolder(),
        throwsA(isA<PlatformException>()
            .having((e) => e.code, 'code', 'import_failed')),
      );
    });
  });
}
