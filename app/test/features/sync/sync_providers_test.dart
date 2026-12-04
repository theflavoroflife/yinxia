// sync/providers.dart 的接线（design.md §19.10.10）：调度器按 sync.mode 选引擎，
// 建出来时把自己的 tick 接到触发器上；没有调度器时触发器空转。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sync/data/mailbox_key_store.dart';
import 'package:yinxia/features/sync/mailbox_locations.dart';
import 'package:yinxia/features/sync/providers.dart';

import '../../core_test_util.dart';
import '../sources/fake_storage_provider.dart';

class _FixedLocations implements SyncLocationSource {
  _FixedLocations(this._locations);
  final List<SyncLocation> _locations;

  @override
  Future<List<SyncLocation>> locations({bool includeUnused = false}) async =>
      _locations;
}

void main() {
  test('调度器按模式选引擎；触发器跟着调度器接上 / 断开', () async {
    final f = await CoreFixture.open();
    final config = AppConfig.forTesting()..syncAutoSync = false;
    final loc = SyncLocation(
        id: 'acct',
        displayName: 'NAS',
        kind: 'webdav',
        config: const {},
        provider: FakeStorageProvider());
    final container = ProviderContainer(overrides: [
      appConfigProvider.overrideWithValue(config),
      coreClientProvider.overrideWithValue(f.core),
      mailboxKeyStoreProvider.overrideWithValue(
          CredentialMailboxKeyStore(MemoryCredentialStore())),
      mailboxLocationsProvider.overrideWithValue(_FixedLocations([loc])),
    ]);
    addTearDown(container.dispose);

    expect(container.read(syncSchedulerProvider), isNull, reason: '缺省 off');
    expect(container.read(syncTriggerProvider).run, isNull);

    config.syncMode = SyncMode.mailbox;
    container.invalidate(syncSchedulerProvider);
    final scheduler = container.read(syncSchedulerProvider);
    expect(scheduler, isNotNull);
    expect(scheduler!.isRunning, isFalse, reason: '自动同步关着，不起计时器');
    expect(container.read(mailboxEngineProvider), isNotNull);
    final trigger = container.read(syncTriggerProvider);
    expect(trigger.run, isNotNull);

    config.syncMode = SyncMode.off;
    container.invalidate(syncSchedulerProvider);
    container.invalidate(mailboxEngineProvider);
    expect(container.read(syncSchedulerProvider), isNull);
    expect(trigger.run, isNull, reason: '调度器没了，触发器断开');
  });
}
