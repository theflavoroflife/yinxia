// §7.4「崩溃」线的 Dart 一半 + M7 的「日志导出」（§7.2 设置页）。
// 放在 settings feature：唯一消费方是 main 的启动装配和设置页。
//
// CrashLog 把未捕获错误同步写进 <dataDir>\crash\flutter-*.txt（§8.1 的
// crash\ 目录，最多留 10 份，超了删最旧）。同步 IO 是刻意的——崩溃
// 路径上不该再赌事件循环还活着。§7.4 里另一半「核心 catch_unwind」
// 还没落地：核心侧目前只往 logs\ 写（yx_call 失败分支），crash\ 只有
// Dart 写。
//
// exportLogs 是纯文件搬运：logs\ 的 yinxia.log / yinxia.N.log 拷到目标
// 根，crash\ 的记录拷到目标 crash\ 子目录。不碰 FFI。
//
// previousCrashes / acknowledgeCrashes 是 §7.4「提示导出日志」的启动
// 检测：上次会话留下的崩溃记录（crash\ 里新出现的 flutter-*.txt）换
// 一次「导出还是忽略」的引导。记账在 crash\.seen（一行一个文件名），
// 导出和忽略都算「看过」——不然每次启动都弹，烦死人。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../platform/yx_platform.dart';

/// 装崩溃钩子 + 落盘。main 在核心初始化之前装：核心起不起得来，
/// 未捕获错误都得先有地方去。
class CrashLog {
  CrashLog(this.dir);

  /// crash\ 的绝对路径（§8.1）。
  final String dir;

  /// 留多少份。连环崩溃一次也就几份，10 份足够看清脉络，多了纯占磁盘。
  static const keep = 10;

  var _seq = 0;

  /// 换掉全局的两个错误出口。FlutterError.onError 只影响 framework
  /// 异常（debug 的红字、release 的灰屏之外的那些）；链上原处理器，
  /// 测试框架靠它把逃逸的 FlutterError 记成用例失败，别吞了。
  /// PlatformDispatcher.onError 兜住 release 里未捕获的异步错误——
  /// 返回 true 表示已处理，别让 isolate 顺带死掉。
  void install() {
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      record('flutter-error', details.exception, details.stack);
      previous?.call(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      record('uncaught', error, stack);
      return true;
    };
  }

  /// 写一份记录。两个钩子最终都到这，测试直接调它。绝不抛——
  /// 崩溃处理器自己炸了就是套娃。
  void record(String kind, Object error, StackTrace? stack) {
    try {
      final d = Directory(dir);
      d.createSync(recursive: true);
      final now = DateTime.now();
      final seq = (++_seq).toString().padLeft(2, '0');
      final file = File('$dir${YxPlatform.pathSeparator}flutter-'
          '${now.year}${_pad2(now.month)}${_pad2(now.day)}-'
          '${_pad2(now.hour)}${_pad2(now.minute)}${_pad2(now.second)}-$seq.txt');
      file.writeAsStringSync('time: ${now.toIso8601String()}\nkind: $kind\n'
          'error: $error\n\nstack:\n$stack\n');
      _trim();
    } on Object {
      // 落不了盘（磁盘满/目录没权限）就算了：崩溃处理器不能再炸。
    }
  }

  /// 超出 [keep] 份删最旧。文件名以秒级时间戳打头，字典序≈时间序；
  /// 同秒内靠两位序号，零填充后字典序仍然对。
  void _trim() {
    final files = Directory(dir)
        .listSync()
        .whereType<File>()
        .map((f) => f.path)
        .where((p) => _baseName(p).startsWith('flutter-'))
        .toList()
      ..sort();
    while (files.length > keep) {
      try {
        File(files.removeAt(0)).deleteSync();
      } on FileSystemException {
        break; // 删不动就留着，别为循环卡死崩溃处理器。
      }
    }
  }

  static String _pad2(int v) => v.toString().padLeft(2, '0');
}

/// §8.1 的日志文件名：核心的 yinxia.log + 轮转出来的 yinxia.N.log（N 上限 5，
/// 正则不锁上限——核心哪天调了轮转份数，这里别跟着僵），加上 Dart 侧投递箱
/// 同步写的 sync.log（导出日志时一并带上，方便真机排障）。
final RegExp _logName = RegExp(r'^(?:yinxia(\.\d+)?|sync)\.log$');

const _syncLogMaxBytes = 256 * 1024;
const _syncLogKeepBytes = 128 * 1024;

/// 往 `<logsDir>/sync.log` 追加一行带时间戳的同步诊断日志。
/// 超出 256 KB 时保留尾部 128 KB（从下一行起截断），绝不无限膨胀；
/// 任何 IO 失败静默吞掉，绝不拖累同步本体。
void appendSyncLog(String logsDir, String line) {
  try {
    Directory(logsDir).createSync(recursive: true);
    final file = File('$logsDir${YxPlatform.pathSeparator}sync.log');
    final stamp = DateTime.now().toIso8601String();
    file.writeAsStringSync('[$stamp] $line\n',
        mode: FileMode.append, flush: false);
    final size = file.lengthSync();
    if (size > _syncLogMaxBytes) {
      final bytes = file.readAsBytesSync();
      var start = bytes.length - _syncLogKeepBytes;
      if (start < 0) start = 0;
      // 跳过半截 UTF-8 / 半行，从下一个换行之后保留。
      while (start < bytes.length && bytes[start] != 0x0A) {
        start++;
      }
      if (start < bytes.length) start++;
      file.writeAsBytesSync(bytes.sublist(start), flush: false);
    }
  } on Object {
    // 落盘失败不影响同步。
  }
}

/// 把诊断文件拷进 [destDir]：logs\ 的轮转日志 → 目标根，crash\ 的崩溃
/// 记录 → 目标 crash\ 子目录。返回拷出来的相对名（给 SnackBar 报数）；
/// 两边都没东西（目录不存在 / 空）就返回空表，**不建目标目录**——
/// 没日志可导时不该在用户盘上留个空壳。
///
/// 枚举用同步接口（目录里就几项），拷贝用异步——日志加起来可能好几
/// MB，别卡帧。这条路径只被导出按钮走（后面跟着系统目录选择器，本来
/// 就出不了 testWidgets），纯 Dart 用例里真异步 IO 随便用（§15.7 陷阱 4
/// 只锁 FakeAsync）。
Future<List<String>> exportLogs({
  required String logsDir,
  required String crashDir,
  required String destDir,
}) async {
  final sep = YxPlatform.pathSeparator;
  final copied = <String>[];
  final logFiles = _files(logsDir, (name) => _logName.hasMatch(name));
  final crashFiles = _files(crashDir, (name) => name.endsWith('.txt'));
  if (logFiles.isEmpty && crashFiles.isEmpty) return copied;

  Directory(destDir).createSync(recursive: true);
  for (final f in logFiles) {
    await f.copy('$destDir$sep${_baseName(f.path)}');
    copied.add(_baseName(f.path));
  }
  if (crashFiles.isNotEmpty) {
    final dest = Directory('$destDir${sep}crash')..createSync(recursive: true);
    for (final f in crashFiles) {
      await f.copy('${dest.path}$sep${_baseName(f.path)}');
      copied.add('crash$sep${_baseName(f.path)}');
    }
  }
  return copied;
}

List<File> _files(String dir, bool Function(String name) match) {
  final d = Directory(dir);
  if (!d.existsSync()) return const [];
  return d
      .listSync()
      .whereType<File>()
      .where((f) => match(_baseName(f.path)))
      .toList();
}

/// 上次会话留下的崩溃记录（启动检测用）：crash\ 里没在 .seen 记过账的
/// 记录文件名，字典序。两种来源都算——flutter-*.txt 是 Dart 的 CrashLog
/// 写的，core-*.txt 是核心 catch(...) 兜底写的（core/src/ffi/crash_record.h，
/// 同目录同命名法）。空表 = 不弹。只认文件名不读内容——提示只需要个数，
/// 读内容是导出之后的事。
///
/// 全程不抛：探不出来（目录不存在/没权限）就当没有，启动路径不能炸。
List<String> previousCrashes(String crashDir) {
  try {
    final d = Directory(crashDir);
    if (!d.existsSync()) return const [];
    final seen = _seenNames(crashDir);
    final names = _files(crashDir, _isCrashRecord)
        .map((f) => _baseName(f.path))
        .where((name) => !seen.contains(name))
        .toList()
      ..sort();
    return names;
  } on Object {
    return const [];
  }
}

/// crash\ 里算「崩溃记录」的文件名：两种前缀（见 [previousCrashes]）。
bool _isCrashRecord(String name) =>
    name.startsWith('flutter-') || name.startsWith('core-');

/// 弹过提示了（导出/忽略都算）：把 [names] 记进 crash\.seen，下次启动
/// 不再弹。同步小写、绝不抛——记不上账的代价只是下次多弹一遍。
void acknowledgeCrashes(String crashDir, List<String> names) {
  if (names.isEmpty) return;
  try {
    final f = File('$crashDir${YxPlatform.pathSeparator}.seen');
    final prev = f.existsSync() ? f.readAsStringSync() : '';
    f.writeAsStringSync(
        prev.isEmpty ? names.join('\n') : '$prev\n${names.join('\n')}');
  } on Object {
    // 见方法注释：宁可重复提示也不在启动路径上炸。
  }
}

Set<String> _seenNames(String crashDir) {
  try {
    final f = File('$crashDir${YxPlatform.pathSeparator}.seen');
    if (!f.existsSync()) return const {};
    return f
        .readAsStringSync()
        .split('\n')
        .where((line) => line.isNotEmpty)
        .toSet();
  } on Object {
    return const {};
  }
}

/// listSync 给的是平台分隔符的路径，拷贝目标是我们自己拼的——两种
/// 分隔符都劈，别在 Windows 上赌哪边给正斜杠。
String _baseName(String path) => path.split(RegExp(r'[\\/]')).last;
