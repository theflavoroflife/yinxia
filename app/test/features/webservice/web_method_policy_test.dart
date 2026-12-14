// design.md §23.2「白名单」：核心方法总表里的每一个方法都要在表里归过类；
// 放行的只有浏览、播放、歌单和收藏。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/webservice/web_method_policy.dart';

void main() {
  test('核心方法总表里的每一个方法都在白名单表里归了类', () {
    final unclassified = CoreMethods.kAllMethods
        .where((m) => !WebMethodPolicy.table.containsKey(m))
        .toList();
    expect(unclassified, isEmpty,
        reason: '这些方法没归类——新加的核心方法要在这里决定给不给网页：$unclassified');
  });

  test('白名单表里没有核心已经不认识的方法', () {
    final stale = WebMethodPolicy.table.keys
        .where((m) => !CoreMethods.kAllMethods.contains(m))
        .toList();
    expect(stale, isEmpty, reason: '核心里已经没有这些方法了：$stale');
  });

  test('表里没有的方法一律不给', () {
    expect(WebMethodPolicy.accessOf('no.such.method'), WebMethodAccess.denied);
    expect(WebMethodPolicy.accessOf(''), WebMethodAccess.denied);
  });

  test('曲源账号、音乐目录、扫描、缓存、下载、转码、同步、备份、接力都不给', () {
    final deniedPrefixes = [
      'account.',
      'cache.',
      'download.',
      'transcode.',
      'sync.',
      'backup.',
      'nowplaying.',
    ];
    for (final method in CoreMethods.kAllMethods) {
      final expectDenied = deniedPrefixes.any(method.startsWith) ||
          (method.startsWith('library.scan.') &&
              method != CoreMethods.libraryScanStatus);
      if (expectDenied) {
        expect(WebMethodPolicy.accessOf(method), WebMethodAccess.denied,
            reason: method);
      }
    }
    for (final method in [
      CoreMethods.libraryAddRoot,
      CoreMethods.libraryRemoveRoot,
      CoreMethods.libraryUpdateRoot,
      CoreMethods.libraryRebasePaths,
      CoreMethods.libraryFoldersQuery,
      CoreMethods.libraryTracksUpdateTags,
    ]) {
      expect(WebMethodPolicy.accessOf(method), WebMethodAccess.denied,
          reason: method);
    }
  });

  test('放行的是查询、封面、歌词，和歌单 / 收藏 / 历史 / 进度的读写', () {
    expect(WebMethodPolicy.accessOf(CoreMethods.appInfo), WebMethodAccess.read);
    expect(WebMethodPolicy.accessOf(CoreMethods.libraryTracksQuery),
        WebMethodAccess.read);
    expect(
        WebMethodPolicy.accessOf(CoreMethods.coverGet), WebMethodAccess.read);
    expect(
        WebMethodPolicy.accessOf(CoreMethods.lyricsGet), WebMethodAccess.read);
    expect(WebMethodPolicy.accessOf(CoreMethods.libraryScanStatus),
        WebMethodAccess.read);
    expect(WebMethodPolicy.accessOf(CoreMethods.playlistList),
        WebMethodAccess.read);
    expect(WebMethodPolicy.accessOf(CoreMethods.playlistCreate),
        WebMethodAccess.write);
    expect(WebMethodPolicy.accessOf(CoreMethods.favoriteSet),
        WebMethodAccess.write);
    expect(WebMethodPolicy.accessOf(CoreMethods.historyRecord),
        WebMethodAccess.write);
    expect(WebMethodPolicy.accessOf(CoreMethods.playstateSet),
        WebMethodAccess.write);
  });
}
