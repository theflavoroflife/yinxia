// 同步向导（design.md §19.10.3 / §19.14）的 widget 用例：先探所选位置上的
// library.json 再定创建 / 加入 / 铺过去；口令校验；连不上的位置挡住；只读网盘
// 不能选；一个账号都没有 → 去连接。MailboxSetup / 位置都换成假的，不碰网。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/features/sources/storage_provider.dart';
import 'package:yinxia/features/sync/mailbox_locations.dart';
import 'package:yinxia/features/sync/mailbox_setup.dart';
import 'package:yinxia/features/sync/providers.dart';
import 'package:yinxia/ui/settings/sync_wizard.dart';

import '../features/sources/fake_storage_provider.dart';

class _ReadOnlyProvider extends FakeStorageProvider {
  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: false, rangeRead: true, maxConcurrent: 4, requestsPerSec: 8);
}

class _FixedLocations implements SyncLocationSource {
  _FixedLocations(this._locations);
  final List<SyncLocation> _locations;

  @override
  Future<List<SyncLocation>> locations({bool includeUnused = false}) async =>
      _locations;
}

/// 假的创建 / 加入：只记调用；`at` 是每个位置上摆着的 library.json。
class _FakeSetup implements MailboxSetupApi {
  String? mine;
  final Map<String, String?> at = {};
  bool joinOk = true;
  final joins = <String>[];
  final creates = <String>[];
  List<SyncLocation>? propagated;

  @override
  Future<String?> currentLibraryJson() async => mine;

  @override
  Future<String?> libraryJsonAt(SyncLocation location) async {
    if (location.provider == null ||
        (location.provider as FakeStorageProvider).offline) {
      throw const StorageException(StorageErrorCode.offline, '网盘离线');
    }
    return at[location.id];
  }

  @override
  Future<String> create(String passphrase, List<SyncLocation> locations) async {
    creates.add(passphrase);
    for (final loc in locations) {
      at[loc.id] = '{"format":"yinxia-sync","libraryId":"lib-new"}';
    }
    return 'lib-new';
  }

  @override
  Future<bool> join(String passphrase, List<SyncLocation> locations) async {
    joins.add(passphrase);
    if (!joinOk) return false;
    mine = '{"format":"yinxia-sync","libraryId":"lib-old"}';
    return true;
  }

  @override
  Future<List<SyncLocation>> propagateLibraryJson(
      List<SyncLocation> locations) async {
    propagated = locations;
    return const [];
  }

  @override
  Future<void> leave() async {}
}

const _libOld = '{"format":"yinxia-sync","libraryId":"lib-old"}';
const _libOther = '{"format":"yinxia-sync","libraryId":"lib-other"}';

/// 账号上都没勾「用作同步位置」（useForSync=false），好断言向导把勾选写回。
SyncLocation _loc(String id, FakeStorageProvider provider,
        {String kind = 'webdav'}) =>
    SyncLocation(
        id: id,
        displayName: id.toUpperCase(),
        kind: kind,
        config: const {},
        provider: provider,
        useForSync: false);

/// 向导关掉时带回的结果 + 写回账号的勾选 + 假的创建 / 加入。
class _Opened {
  _Opened(this.setup);
  final _FakeSetup setup;
  SyncWizardResult? result;
  final toggles = <(String, bool)>[];
}

void main() {
  Future<_Opened> openWizard(WidgetTester tester,
      {required _FakeSetup setup,
      required List<SyncLocation> locations,
      bool recreate = false}) async {
    final opened = _Opened(setup);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        mailboxSetupProvider.overrideWithValue(setup),
        mailboxLocationsProvider.overrideWithValue(_FixedLocations(locations)),
        syncLocationToggleProvider.overrideWithValue((location, value) async {
          opened.toggles.add((location.id, value));
        }),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                opened.result = await showDialog<SyncWizardResult>(
                  context: context,
                  builder: (_) => SyncWizard(recreate: recreate),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    return opened;
  }

  /// 「下一步」→ 探位置（异步）→ 等它落到口令那一步或报错。
  Future<void> next(WidgetTester tester) async {
    await tester.tap(find.text('下一步'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();
  }

  Future<void> enterPassphrase(WidgetTester tester, String pass,
      {String? again}) async {
    await tester.enterText(find.widgetWithText(TextField, '口令'), pass);
    if (again != null) {
      await tester.enterText(find.widgetWithText(TextField, '再输一遍'), again);
    }
  }

  testWidgets('位置上没有库、本机也没加入 → 创建：口令两遍、至少 8 位，勾选写回账号', (tester) async {
    final nas = FakeStorageProvider();
    final usb = FakeStorageProvider()..offline = true;
    final setup = _FakeSetup();
    final opened = await openWizard(tester,
        setup: setup, locations: [_loc('nas', nas), _loc('usb', usb)]);

    // 能写的默认勾上；下一步先探：连不上的位置挡住，不让往下走。
    expect(find.text('还没有同步库'), findsNothing);
    await next(tester);
    expect(find.textContaining('有同步位置连不上'), findsOneWidget);
    expect(setup.creates, isEmpty);

    // 取消勾选连不上的那个再继续。
    await tester.tap(find.widgetWithText(CheckboxListTile, 'USB'));
    await tester.pump();
    await next(tester);
    expect(find.text('创建同步库'), findsOneWidget);

    // 口令太短 / 两遍不一样都不创建。
    await enterPassphrase(tester, 'short', again: 'short');
    await tester.tap(find.text('创建'));
    await tester.pump();
    expect(find.text('口令至少 8 位'), findsOneWidget);
    await enterPassphrase(tester, 'correct horse', again: 'correct horsE');
    await tester.tap(find.text('创建'));
    await tester.pump();
    expect(find.text('两遍口令不一样'), findsOneWidget);
    expect(setup.creates, isEmpty);

    await enterPassphrase(tester, 'correct horse', again: 'correct horse');
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();
    expect(setup.creates, ['correct horse']);
    expect(opened.result?.done, isTrue);
    // 勾选写回：nas 从没勾变勾；usb 本来就没勾、这次也没选，不动它。
    expect(opened.toggles, [('nas', true)]);
  });

  testWidgets('位置上有一套库 → 加入；口令不对留在原地', (tester) async {
    final nas = FakeStorageProvider();
    final setup = _FakeSetup()..at['nas'] = _libOld;
    final opened =
        await openWizard(tester, setup: setup, locations: [_loc('nas', nas)]);

    await next(tester);
    expect(find.text('加入同步库'), findsOneWidget);
    expect(find.text('输入这个同步库的口令。'), findsOneWidget);

    // 回上一步：探测结果（位置上已有同步库）留在列表里。
    await tester.tap(find.text('上一步'));
    await tester.pump();
    expect(find.textContaining('已有同步库'), findsOneWidget);
    await next(tester);
    expect(find.text('加入同步库'), findsOneWidget);

    setup.joinOk = false;
    await enterPassphrase(tester, 'wrong password');
    await tester.tap(find.text('加入'));
    await tester.pump();
    expect(find.text('口令不对'), findsOneWidget);

    setup.joinOk = true;
    await enterPassphrase(tester, 'right password');
    await tester.tap(find.text('加入'));
    await tester.pumpAndSettle();
    expect(setup.joins, ['wrong password', 'right password']);
    expect(opened.result?.done, isTrue);
    expect(setup.propagated, hasLength(1), reason: '加入后把没库的位置补上');
  });

  testWidgets('本机已在库里、新位置是空的 → 直接铺过去，不问口令', (tester) async {
    final nas = FakeStorageProvider();
    final setup = _FakeSetup()..mine = _libOld;
    final opened =
        await openWizard(tester, setup: setup, locations: [_loc('nas', nas)]);

    await next(tester);
    await tester.pumpAndSettle();
    expect(opened.result?.done, isTrue);
    expect(setup.propagated, hasLength(1));
    expect(setup.creates, isEmpty);
    expect(setup.joins, isEmpty);
  });

  testWidgets('所选位置上的库不属于同一套 → 挡住，不创建也不加入', (tester) async {
    final a = FakeStorageProvider();
    final b = FakeStorageProvider();
    final setup = _FakeSetup()
      ..at['a'] = _libOther
      ..at['b'] = '{"format":"yinxia-sync","libraryId":"lib-third"}';
    final opened = await openWizard(tester,
        setup: setup, locations: [_loc('a', a), _loc('b', b)]);

    await next(tester);
    expect(find.textContaining('不属于同一套'), findsOneWidget);
    expect(setup.creates, isEmpty);
    expect(setup.joins, isEmpty);
    expect(opened.result, isNull);
  });

  testWidgets('一套别人的库、本机已有库 → 警告；可改为创建（要确认覆盖）', (tester) async {
    final a = FakeStorageProvider();
    final setup = _FakeSetup()
      ..mine = _libOld
      ..at['a'] = _libOther;
    final opened =
        await openWizard(tester, setup: setup, locations: [_loc('a', a)]);

    await next(tester);
    expect(find.text('加入同步库'), findsOneWidget);
    expect(find.textContaining('本机已经在另一个同步库里'), findsOneWidget);

    await tester.tap(find.text('改为创建新的同步库'));
    await tester.pump();
    expect(find.text('创建同步库'), findsOneWidget);
    expect(find.text('我知道会覆盖这些位置上已有的同步数据'), findsOneWidget);
    await enterPassphrase(tester, 'overwrite it', again: 'overwrite it');
    await tester.tap(find.text('创建'));
    await tester.pump();
    expect(find.textContaining('先勾上确认'), findsOneWidget);
    expect(setup.creates, isEmpty);

    await tester.tap(find.text('我知道会覆盖这些位置上已有的同步数据'));
    await tester.pump();
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();
    expect(setup.creates, ['overwrite it']);
    expect(opened.result?.done, isTrue);
  });

  testWidgets('只读网盘不能选；一个能选的都没有 → 「下一步」灰着', (tester) async {
    final setup = _FakeSetup();
    final opened = await openWizard(tester, setup: setup, locations: [
      _loc('drive', _ReadOnlyProvider(), kind: 'gdrive'),
      _loc('nas', _ReadOnlyProvider()),
    ]);

    expect(find.textContaining('还不能写入'), findsNWidgets(2));
    expect(
        tester
            .widget<CheckboxListTile>(
                find.widgetWithText(CheckboxListTile, 'NAS'))
            .onChanged,
        isNull);
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '下一步'))
            .onPressed,
        isNull);
    expect(opened.result, isNull);
  });

  testWidgets('一个存储账号都没有 → 「去连接存储账号」，向导交回打开音乐源页', (tester) async {
    final setup = _FakeSetup();
    final opened = await openWizard(tester, setup: setup, locations: const []);
    expect(find.textContaining('还没有连接存储账号'), findsOneWidget);
    expect(find.text('下一步'), findsNothing);
    await tester.tap(find.text('去连接存储账号'));
    await tester.pumpAndSettle();
    expect(opened.result?.openSources, isTrue);
    expect(opened.result?.done, isFalse);
  });

  testWidgets('「重新创建」不探测直接走创建，仍要确认覆盖', (tester) async {
    final nas = FakeStorageProvider();
    final setup = _FakeSetup()..at['nas'] = _libOld;
    final opened = await openWizard(tester,
        setup: setup, locations: [_loc('nas', nas)], recreate: true);

    expect(find.text('重新创建同步库'), findsOneWidget);
    await next(tester);
    expect(find.text('创建同步库'), findsOneWidget);
    expect(find.text('我知道会覆盖这些位置上已有的同步数据'), findsOneWidget);
    await enterPassphrase(tester, 'brand new passphrase',
        again: 'brand new passphrase');
    await tester.tap(find.text('创建'));
    await tester.pump();
    expect(setup.creates, isEmpty);
    await tester.tap(find.text('我知道会覆盖这些位置上已有的同步数据'));
    await tester.pump();
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();
    expect(setup.creates, ['brand new passphrase']);
    expect(opened.result?.done, isTrue);
  });
}
