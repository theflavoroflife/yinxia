// design.md §20.5：iOS 重装之后把 App 记着的绝对路径搬到新容器下。比对和决定
// 在 config/ios_rebase.dart；账本的搬运在 saved_downloads_test.dart，核心库的
// 在 core/tests/test_repo_roots.cpp。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/app_config_file.dart';
import 'package:yinxia/config/ios_rebase.dart';

void main() {
  // 把 iOS 的目录布局搬到临时目录下：这次启动的容器是 <临时>/NEW，数据目录在
  // 它里面（config.json 跟着数据走，所以上一次记的容器还是 <临时>/OLD）。
  late Directory tmp;
  late String oldHome;
  late String newHome;
  late String dataDir;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('yinxia_ios_rebase_test_');
    oldHome = '${tmp.path}/OLD';
    newHome = '${tmp.path}/NEW';
    dataDir = '$newHome/Library/Application Support';
    Directory(dataDir).createSync(recursive: true);
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 句柄偶尔没松开，systemTemp 自己会清。
    }
  });

  /// 跑一次启动期的校正，返回（有没有搬，谁被叫去搬了）。
  Future<(bool, List<String>)> launch(
    AppConfig config, {
    String? documents,
    Future<void> Function(String from, String to)? rebaseCore,
    Future<void> Function(String from, String to)? rebaseLedger,
  }) async {
    final calls = <String>[];
    final moved = await rebaseIosPaths(
      config: config,
      dataDir: dataDir,
      documentsDir: documents ?? '$newHome/Documents',
      rebaseCore: (from, to) async {
        calls.add('core: $from -> $to');
        await rebaseCore?.call(from, to);
      },
      rebaseLedger: (from, to) async {
        calls.add('ledger: $from -> $to');
        await rebaseLedger?.call(from, to);
      },
    );
    return (moved, calls);
  }

  test('第一次启动（没记过容器）：只记下这次的容器，什么都不搬', () async {
    final config = await loadAppConfig(dataDir);
    expect(config.iosContainerHome, '');

    final (moved, calls) = await launch(config);
    expect(moved, isFalse);
    expect(calls, isEmpty);
    expect(config.iosContainerHome, newHome);
    // 落盘了，下次启动读得回来。
    expect((await loadAppConfig(dataDir)).iosContainerHome, newHome);
  });

  test('容器没变：不搬，也不再写盘', () async {
    final config = await loadAppConfig(dataDir);
    config.iosContainerHome = newHome;
    await config.save();
    final file = File('$dataDir/config.json');
    final before = file.lastModifiedSync();

    final (moved, calls) = await launch(config);
    expect(moved, isFalse);
    expect(calls, isEmpty);
    expect(file.lastModifiedSync(), before);
  });

  test('容器变了：核心、账本、配置三处一起搬，再记下新容器', () async {
    final config = await loadAppConfig(dataDir);
    config.iosContainerHome = oldHome;
    config.downloadDir = '$oldHome/Documents/Music/Yinxia';
    config.offlineCacheDir = '$oldHome/Documents/Cache';
    await config.save();

    final (moved, calls) = await launch(config);
    expect(moved, isTrue);
    expect(
        calls, ['core: $oldHome -> $newHome', 'ledger: $oldHome -> $newHome']);
    expect(config.iosContainerHome, newHome);
    expect(config.downloadDir, '$newHome/Documents/Music/Yinxia');
    expect(config.offlineCacheDir, '$newHome/Documents/Cache');
    // 不在旧容器下的目录不动。
    final again = await loadAppConfig(dataDir);
    expect(again.downloadDir, '$newHome/Documents/Music/Yinxia');
    expect(again.iosContainerHome, newHome);
  });

  test('配置里只有旧容器之外的目录：核心和账本照搬，配置原样', () async {
    final config = await loadAppConfig(dataDir);
    config.iosContainerHome = oldHome;
    config.downloadDir = '/private/var/mobile/Media/Yinxia';
    await config.save();

    final (moved, calls) = await launch(config);
    expect(moved, isTrue);
    expect(calls, hasLength(2));
    expect(config.downloadDir, '/private/var/mobile/Media/Yinxia');
  });

  test('核心那一步失败：不记新容器，下次启动整件事再来一遍', () async {
    final config = await loadAppConfig(dataDir);
    config.iosContainerHome = oldHome;

    await expectLater(
      launch(config, rebaseCore: (from, to) async => throw StateError('库被占了')),
      throwsStateError,
    );
    expect(config.iosContainerHome, oldHome);

    // 下次启动：核心是幂等的（旧前缀下已经没有东西），这次能走完。
    final (moved, _) = await launch(config);
    expect(moved, isTrue);
    expect(config.iosContainerHome, newHome);
  });

  test('账本那一步失败：同样不记，下次再来', () async {
    final config = await loadAppConfig(dataDir);
    config.iosContainerHome = oldHome;

    await expectLater(
      launch(config,
          rebaseLedger: (from, to) async => throw StateError('账本写不了')),
      throwsStateError,
    );
    expect(config.iosContainerHome, oldHome);
  });

  test('目录布局不是 iOS 的样子：什么都不做', () async {
    final config = await loadAppConfig(dataDir);
    config.iosContainerHome = oldHome;

    final (moved, calls) =
        await launch(config, documents: '/somewhere/else/Documents');
    expect(moved, isFalse);
    expect(calls, isEmpty);
    expect(config.iosContainerHome, oldHome);
  });
}
