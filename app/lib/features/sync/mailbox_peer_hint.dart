// 「某台设备只在别的同步位置上」的提示（design.md §19.14）。
//
// 投递箱里每台设备只往自己用的同步位置上发布，位置之间不转发：两台设备各用
// 各的位置，就互相看不到对方的改动；某台设备只在别的位置上，本机也收不到它
// 的更新。本机读不到的位置上有什么，本机无从知道，所以能提示的只有两件事：
//   1. 台账里记着「在某几个位置上见过这台设备」，而那些位置本机现在全都读
//      不到（账号移除了、没授权、没勾「用于同步」、这一轮连不上）；
//   2. 两台还在出现的设备，记着的位置没有交集。
// 两种判断都是纯函数，写在这里；引擎（mailbox_engine.dart）负责把「在哪些
// 位置上见过」记进台账，设置页负责把账号的现状和上一轮的账喂进来。
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/sync.dart';
import 'mailbox_locations.dart';
import 'sync_engine.dart' show SyncLocationStatus, SyncReport;

/// 多久没出现就不当它还在用：和整理分段时「近 30 天出现过的对端」同一个窗口
/// （§19.2 #15）。换掉的手机、早就卸载的电脑不该一直挂在提示里。
const kPeerActiveWindow = Duration(days: 30);

/// 本机现在为什么读不到一个同步位置。
enum LocationUnreadable {
  /// 这个账号已经从本机移除了（台账里只剩它的 id，叫不出名字）。
  removed,

  /// 账号还在，凭证没了：要先在本机授权。
  unauthorized,

  /// 账号上没勾「用作同步位置」。
  notUsed,

  /// 用作同步位置，但上一轮连不上。
  unreachable,
}

/// [id] 这个同步位置本机现在读得到吗。读得到 → null。[accounts] 是全部账号
/// （含没勾「用于同步」的）；[lastReport] 是上一轮的账，还没有过一轮时为 null，
/// 这时只按「授权了没有、勾没勾」判断。
LocationUnreadable? locationUnreadable(
  String id, {
  required List<SyncLocation> accounts,
  required SyncReport? lastReport,
}) {
  SyncLocation? account;
  for (final a in accounts) {
    if (a.id == id) {
      account = a;
      break;
    }
  }
  if (account == null) return LocationUnreadable.removed;
  if (account.provider == null) return LocationUnreadable.unauthorized;
  if (!account.useForSync) return LocationUnreadable.notUsed;
  for (final s in lastReport?.locations ?? const <SyncLocationStatus>[]) {
    if (s.accountId == id) return s.ok ? null : LocationUnreadable.unreachable;
  }
  return null;
}

/// [peer] 记着的同步位置本机现在全都读不到 → 一句提示。读得到其中任何一个、
/// 不知道它在哪儿（台账里还没记）、已经隐藏、超过 [kPeerActiveWindow] 没出现
/// → null。
///
/// 几个位置都读不到时，按账号的顺序取第一个还叫得出名字的来写（「没授权」
/// 「没用作同步位置」比「账号已经移除了」更有可操作性）；只剩已移除的账号时
/// 就不提名字。
String? peerLocationHint(
  SyncPeer peer, {
  required List<SyncLocation> accounts,
  required SyncReport? lastReport,
  required int nowMs,
}) {
  if (peer.hidden || !_active(peer, nowMs) || peer.locations.isEmpty) {
    return null;
  }
  (LocationUnreadable, String)? first;
  for (final account in accounts) {
    if (!peer.locations.contains(account.id)) continue;
    final why = locationUnreadable(account.id,
        accounts: accounts, lastReport: lastReport);
    if (why == null) return null; // 读得到其中任何一个
    first ??= (why, account.displayName);
  }
  final (why, name) = first ?? (LocationUnreadable.removed, '');
  return switch (why) {
    LocationUnreadable.removed => yxTr('本机已经移除了这台设备所在的同步位置，收不到它的更新。'),
    LocationUnreadable.unauthorized =>
      yxTr('本机还没授权「{name}」，收不到这台设备的更新。', {'name': name}),
    LocationUnreadable.notUsed =>
      yxTr('本机没有把「{name}」用作同步位置，收不到这台设备的更新。', {'name': name}),
    LocationUnreadable.unreachable =>
      yxTr('本机这次连不上「{name}」，收不到这台设备的更新。', {'name': name}),
  };
}

/// 两台还在出现的设备各用各的同步位置、没有交集 → 一句提示（只报按设备
/// 顺序的第一对）。它们互相看不到对方的改动，哪怕本机两处都看得到。
///
/// 依据只是本机看得到的位置：它们也许还共用着一个本机没加的位置，所以措辞
/// 留了余地；记着的位置里有本机已经移除的账号（叫不出名字）时干脆不下结论。
String? splitLocationsHint(
  List<SyncPeer> peers, {
  required List<SyncLocation> accounts,
  required int nowMs,
}) {
  final active = peers
      .where((p) => !p.hidden && p.locations.isNotEmpty && _active(p, nowMs))
      .toList();
  String? nameOf(String id) {
    for (final a in accounts) {
      if (a.id == id) return a.displayName;
    }
    return null;
  }

  String listed(SyncPeer p) => [
        for (final id in p.locations) yxTr('「{name}」', {'name': nameOf(id)})
      ].join(yxTr('、'));
  for (var i = 0; i < active.length; i++) {
    for (var j = i + 1; j < active.length; j++) {
      final a = active[i];
      final b = active[j];
      if (a.locations.any(b.locations.contains)) continue;
      if ([...a.locations, ...b.locations].any((id) => nameOf(id) == null)) {
        continue;
      }
      return yxTr(
        '按本机看得到的位置：「{a}」只出现在{aLocs}，「{b}」只出现在{bLocs}。它们没有共同的同步位置，互相看不到对方的改动。',
        {
          'a': _peerName(a),
          'aLocs': listed(a),
          'b': _peerName(b),
          'bLocs': listed(b),
        },
      );
    }
  }
  return null;
}

bool _active(SyncPeer peer, int nowMs) =>
    peer.lastSeenAt > 0 &&
    peer.lastSeenAt >= nowMs - kPeerActiveWindow.inMilliseconds;

String _peerName(SyncPeer peer) =>
    peer.name.isEmpty ? yxTr('未命名设备') : peer.name;
