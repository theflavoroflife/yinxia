// 「先写临时文件、再改名盖掉原文件」的最后一步：把 `<文件>.tmp` 改名成
// `<文件>`。设置（§8.2）、已保存曲目的账本（§7.2）、在线歌词的缓存（§6.2）、
// 备份导出（§6.9）都这么落盘——同一个目录里改名是原子的，断电只可能丢这一次
// 写，不会留下半截 JSON。
//
// Windows 上这一步偶尔被别的程序搅黄：刚写出来的文件正被开着（杀毒软件的实时
// 扫描、搜索索引、正好在读它的别的程序），改名报「拒绝访问」（errno 5）或
// 「另一个程序正在使用此文件」（errno 32）。2026-12-10 全量跑用例时撞到过一次
// （`saved_downloads_test` 的二十笔连写），单跑那一条就过。这种占用一下就过去，
// 所以等一小会儿再试；几次都不行才把最后一次的错误原样抛出去。
library;

import 'dart:io';

/// 被占用时等多久再试，逐次加长，一共半秒。公开是给用例核对间隔的。
const List<Duration> fileBusyWaits = [
  Duration(milliseconds: 20),
  Duration(milliseconds: 30),
  Duration(milliseconds: 50),
  Duration(milliseconds: 80),
  Duration(milliseconds: 120),
  Duration(milliseconds: 200),
];

/// Windows 的 ERROR_ACCESS_DENIED / ERROR_SHARING_VIOLATION。别的错误码（路径
/// 不存在、这个目录本来就写不了……）重试也没用，直接抛。
const _accessDenied = 5;
const _sharingViolation = 32;

bool _isBusy(Object error) {
  if (error is! FileSystemException) return false;
  final code = error.osError?.errorCode;
  return code == _accessDenied || code == _sharingViolation;
}

/// 把 [tmp] 改名成 [target]（[target] 已经有了就被盖掉）；被占用时等一会儿
/// 再试（见文件头）。同步版，给本来就同步写盘的地方用（§15.7 陷阱 4：widget
/// 用例里等不到真异步 IO）。
void renameOverSync(File tmp, File target) =>
    retryWhileFileBusy(() => tmp.renameSync(target.path));

/// [renameOverSync] 的异步版。
Future<void> renameOver(File tmp, File target) =>
    retryWhileFileBusyAsync(() => tmp.rename(target.path));

/// 跑 [attempt]，因为「文件被占用」失败时等一会儿再跑，直到成功或者重试用完
/// （那时抛出最后一次的错误）。[pause] 是等待本身，给用例换成不真睡的。
T retryWhileFileBusy<T>(
  T Function() attempt, {
  void Function(Duration)? pause,
}) {
  var waits = 0;
  for (;;) {
    try {
      return attempt();
    } on Object catch (error) {
      if (!_isBusy(error) || waits >= fileBusyWaits.length) rethrow;
      (pause ?? sleep)(fileBusyWaits[waits]);
      waits++;
    }
  }
}

/// [retryWhileFileBusy] 的异步版。
Future<T> retryWhileFileBusyAsync<T>(
  Future<T> Function() attempt, {
  Future<void> Function(Duration)? pause,
}) async {
  var waits = 0;
  for (;;) {
    try {
      return await attempt();
    } on Object catch (error) {
      if (!_isBusy(error) || waits >= fileBusyWaits.length) rethrow;
      await (pause ?? Future.delayed)(fileBusyWaits[waits]);
      waits++;
    }
  }
}
