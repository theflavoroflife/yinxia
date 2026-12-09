// 「某台设备只在别的同步位置上」的两句提示（design.md §19.14）：什么时候出、出
// 哪一句、什么时候闭嘴。纯函数，不起核心。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/sync.dart';
import 'package:yinxia/features/sync/mailbox_locations.dart';
import 'package:yinxia/features/sync/mailbox_peer_hint.dart';
import 'package:yinxia/features/sync/sync_engine.dart';

import '../sources/fake_storage_provider.dart';

const _now = 1700000000000;

SyncLocation _account(String id, String name,
        {bool authorized = true, bool useForSync = true}) =>
    SyncLocation(
        id: id,
        displayName: name,
        kind: 'webdav',
        config: const {},
        provider: authorized ? FakeStorageProvider() : null,
        useForSync: useForSync);

SyncPeer _peer(String id, List<String> locations,
        {String name = '设备', bool hidden = false, int lastSeenAt = _now}) =>
    SyncPeer(
        deviceId: id,
        name: name,
        locations: locations,
        hidden: hidden,
        lastSeenAt: lastSeenAt);

SyncReport _report(List<(String, bool)> locations) => SyncReport(
      pulled: 0,
      pushed: 0,
      applied: 0,
      stale: 0,
      duplicate: 0,
      unresolved: 0,
      failed: 0,
      pending: 0,
      locations: [
        for (final (id, ok) in locations)
          SyncLocationStatus(accountId: id, displayName: id, ok: ok),
      ],
    );

void main() {
  group('locationUnreadable', () {
    final accounts = [
      _account('nas', 'NAS'),
      _account('cloud', '云端硬盘', authorized: false),
      _account('spare', '备用盘', useForSync: false),
    ];

    test('账号移除了 / 没授权 / 没勾用于同步 / 这一轮连不上，各是一种读不到', () {
      expect(locationUnreadable('gone', accounts: accounts, lastReport: null),
          LocationUnreadable.removed);
      expect(locationUnreadable('cloud', accounts: accounts, lastReport: null),
          LocationUnreadable.unauthorized);
      expect(locationUnreadable('spare', accounts: accounts, lastReport: null),
          LocationUnreadable.notUsed);
      expect(
          locationUnreadable('nas',
              accounts: accounts, lastReport: _report([('nas', false)])),
          LocationUnreadable.unreachable);
    });

    test('授权了、勾了用于同步、上一轮连得上（或者还没跑过一轮）→ 读得到', () {
      expect(locationUnreadable('nas', accounts: accounts, lastReport: null),
          isNull);
      expect(
          locationUnreadable('nas',
              accounts: accounts, lastReport: _report([('nas', true)])),
          isNull);
    });
  });

  group('peerLocationHint', () {
    test('记着的位置全都读不到时，按原因各说一句', () {
      final accounts = [
        _account('nas', 'NAS'),
        _account('cloud', '云端硬盘', authorized: false),
        _account('spare', '备用盘', useForSync: false),
      ];
      String? hint(SyncPeer p, [SyncReport? report]) => peerLocationHint(p,
          accounts: accounts, lastReport: report, nowMs: _now);

      expect(hint(_peer('a', ['cloud'])), '本机还没授权「云端硬盘」，收不到这台设备的更新。');
      expect(hint(_peer('a', ['spare'])), '本机没有把「备用盘」用作同步位置，收不到这台设备的更新。');
      expect(hint(_peer('a', ['nas'], name: '书房'), _report([('nas', false)])),
          '本机这次连不上「NAS」，收不到这台设备的更新。');
      expect(hint(_peer('a', ['gone'])), '本机已经移除了这台设备所在的同步位置，收不到它的更新。');
    });

    test('几个位置都读不到时，按账号顺序取第一个还叫得出名字的', () {
      final accounts = [
        _account('b', '乙', authorized: false),
        _account('a', '甲', useForSync: false),
      ];
      // 账号顺序是 乙、甲：先说乙。已移除的账号排在最后。
      expect(
          peerLocationHint(_peer('p', ['gone', 'a', 'b']),
              accounts: accounts, lastReport: null, nowMs: _now),
          '本机还没授权「乙」，收不到这台设备的更新。');
      expect(
          peerLocationHint(_peer('p', ['gone', 'a']),
              accounts: accounts, lastReport: null, nowMs: _now),
          '本机没有把「甲」用作同步位置，收不到这台设备的更新。');
    });

    test('读得到其中任何一个位置就不提示', () {
      final accounts = [_account('nas', 'NAS'), _account('cloud', '云端硬盘')];
      expect(
          peerLocationHint(_peer('p', ['nas', 'cloud']),
              accounts: accounts, lastReport: null, nowMs: _now),
          isNull);
      // 位置读得到，只是这一轮连不上另一个：那个位置上没有它。
      expect(
          peerLocationHint(_peer('p', ['nas']),
              accounts: accounts,
              lastReport: _report([('nas', true), ('cloud', false)]),
              nowMs: _now),
          isNull);
    });

    test('不知道它在哪儿、已经隐藏、超过 30 天没出现、从没读到过它的，都不提示', () {
      final accounts = [_account('cloud', '云端硬盘', authorized: false)];
      String? hint(SyncPeer p) => peerLocationHint(p,
          accounts: accounts, lastReport: null, nowMs: _now);
      expect(hint(_peer('p', [])), isNull, reason: '台账里没记位置');
      expect(hint(_peer('p', ['cloud'], hidden: true)), isNull);
      final limit = kPeerActiveWindow.inMilliseconds;
      expect(
          hint(_peer('p', ['cloud'], lastSeenAt: _now - limit + 1)), isNotNull);
      expect(hint(_peer('p', ['cloud'], lastSeenAt: _now - limit - 1)), isNull);
      expect(hint(_peer('p', ['cloud'], lastSeenAt: 0)), isNull);
    });
  });

  group('splitLocationsHint', () {
    final accounts = [
      _account('nas', 'NAS'),
      _account('cloud', '云端硬盘'),
      _account('spare', '备用盘'),
    ];
    String? hint(List<SyncPeer> peers) =>
        splitLocationsHint(peers, accounts: accounts, nowMs: _now);

    test('两台还在出现的设备各用各的位置、没有交集 → 提示第一对', () {
      expect(
          hint([
            _peer('a', ['nas'], name: '书房的电脑'),
            _peer('b', ['cloud'], name: '手机'),
          ]),
          '按本机看得到的位置：「书房的电脑」只出现在「NAS」，「手机」只出现在「云端硬盘」。'
          '它们没有共同的同步位置，互相看不到对方的改动。');
      // 多出来的位置都列上；没名字的设备叫「未命名设备」。
      expect(
          hint([
            _peer('a', ['nas', 'spare'], name: ''),
            _peer('b', ['cloud']),
          ]),
          '按本机看得到的位置：「未命名设备」只出现在「NAS」、「备用盘」，「设备」只出现在「云端硬盘」。'
          '它们没有共同的同步位置，互相看不到对方的改动。');
    });

    test('有共同的位置、或者对方不知道在哪儿 / 隐藏了 / 早就没出现 → 不提示', () {
      expect(
          hint([
            _peer('a', ['nas']),
            _peer('b', ['nas', 'cloud'])
          ]),
          isNull);
      expect(
          hint([
            _peer('a', ['nas']),
            _peer('b', [])
          ]),
          isNull);
      expect(
          hint([
            _peer('a', ['nas']),
            _peer('b', ['cloud'], hidden: true)
          ]),
          isNull);
      expect(
          hint([
            _peer('a', ['nas']),
            _peer('b', ['cloud'],
                lastSeenAt: _now - kPeerActiveWindow.inMilliseconds - 1),
          ]),
          isNull);
    });

    test('记着的位置里有本机已经移除的账号：叫不出名字，不下结论', () {
      expect(
          hint([
            _peer('a', ['nas', 'gone']),
            _peer('b', ['cloud'])
          ]),
          isNull);
    });
  });
}
