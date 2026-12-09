// design.md §19.10.1：同步位置上的路径和文件名。纯字符串用例，任何机器都能跑。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sync/mailbox_layout.dart';

void main() {
  test('路径按 §19.10.1 拼，序号补零到 12 位', () {
    expect(MailboxLayout.libraryJson('.yinxia-sync'),
        '.yinxia-sync/v1/library.json');
    expect(MailboxLayout.v1Dir('dav/sync'), 'dav/sync/v1');
    expect(MailboxLayout.libraryDir('.yinxia-sync', 'lib-1'),
        '.yinxia-sync/v1/lib-lib-1');
    expect(MailboxLayout.deviceDir('.yinxia-sync/v1/lib-x', 'dev-a'),
        '.yinxia-sync/v1/lib-x/devices/dev-a');
    expect(MailboxLayout.devicesDir('.yinxia-sync/v1/lib-x'),
        '.yinxia-sync/v1/lib-x/devices');
  });

  test('syncHome：WebDAV 可改、缺省 .yinxia-sync；Drive / 百度固定', () {
    expect(MailboxLayout.syncHome(const {}, 'webdav'), '.yinxia-sync');
    expect(
        MailboxLayout.syncHome({'syncHome': 'dav/sync'}, 'webdav'), 'dav/sync');
    expect(MailboxLayout.syncHome({'syncHome': '/dav//sync/'}, 'webdav'),
        'dav/sync');
    expect(MailboxLayout.syncHome({'syncHome': ''}, 'webdav'), '.yinxia-sync');
    expect(MailboxLayout.syncHome({'syncHome': 'elsewhere'}, 'gdrive'),
        'appDataFolder/yinxia-sync');
    // 百度的账号根就是应用目录，同步位置在它下面；不认 WebDAV 的 syncHome。
    expect(MailboxLayout.syncHome({'syncHome': 'elsewhere'}, 'baidu'),
        'yinxia-sync');
  });

  test('认得出分段和快照，别的一律不当', () {
    expect(MailboxLayout.parseSegment('seg-000000000001-000000000500.yxs'),
        (from: 1, to: 500));
    expect(MailboxLayout.parseSegment('snap-000000000500.yxs'), isNull);
    expect(MailboxLayout.parseSnapshot('snap-000000000500.yxs'), 500);
    expect(MailboxLayout.parseSnapshot('seg-000000000001-000000000500.yxs'),
        isNull);
    // 临时文件、元信息、别人的东西、序号倒着写的都不认。
    for (final name in [
      'seg-000000000001-000000000500.yxs.tmp-abcd',
      'device.yxs',
      'cursors.yxs',
      'library.json',
      'seg-000000000500-000000000001.yxs',
      'seg-1-2.yxs',
      'seg-000000000001-000000000500.txt',
      '',
    ]) {
      expect(MailboxLayout.parseSegment(name), isNull, reason: name);
      expect(MailboxLayout.parseSnapshot(name), isNull, reason: name);
    }
    // 序号超过 12 位也认（真到那一天也不用改代码）。
    expect(MailboxLayout.parseSegment('seg-1000000000000-1000000000001.yxs'),
        (from: 1000000000000, to: 1000000000001));
  });

  test('libraryIdOfDir 认 lib-<id> 目录，别的不认', () {
    expect(MailboxLayout.libraryIdOfDir('lib-0193a1b2-7c3d-4e5f'),
        '0193a1b2-7c3d-4e5f');
    expect(MailboxLayout.libraryIdOfDir('lib-'), isNull, reason: '没有 id');
    // library.json、别人放的目录、去掉前缀后才是 lib- 的，都不算。
    for (final name in ['library.json', 'photos', 'my-lib-x', 'lib', '']) {
      expect(MailboxLayout.libraryIdOfDir(name), isNull, reason: name);
    }
  });

  test('nameOf 从列目录的条目路径里取文件名', () {
    expect(MailboxLayout.nameOf('d/devices/x', 'd/devices/x/seg-1.yxs'),
        'seg-1.yxs');
    expect(MailboxLayout.nameOf('d/devices/x', 'd/devices/x/'), isNull);
    expect(MailboxLayout.nameOf('d/devices/x', 'd/devices/y/a.yxs'), isNull);
    expect(MailboxLayout.nameOf('d/devices/x', 'd/devices/x/a/b.yxs'), isNull);
  });
}
