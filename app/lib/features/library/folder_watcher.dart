// 监视文件夹自动更新（design.md §13.1 原定 v1.1，2026-12-01 提前做）：曲库根
// 目录下有文件增删改时，等一会儿（防抖）自动增量扫描那个根。
//
// 几条取舍：
//   · 用 dart:io 的 `Directory.watch(recursive: true)`——Windows 上是
//     ReadDirectoryChangesW，不轮询；移动端默认不开（config
//     `library.watchFolders`，电池 / SAF 路径不一定能 watch）。
//   · 防抖 2s：拷一张专辑进来是几百个事件，扫到一半再扫一遍没意义。
//   · 一次只扫一个根、扫描进行中再来事件就记下来，扫完再补一次（核心本来就
//     只允许一个扫描）；核心按 mtime/size 增量，重扫一遍很便宜。
//   · 根目录增删不自己盯：每 30s 和每次补扫后对一次 roots 列表，少了的
//     退订、新加的订阅（`library.changed` 不覆盖 roots 变化）。
library;

import 'dart:async';
import 'dart:io';

import '../../../core/models/library.dart';
import 'data/library_repository.dart';

class FolderWatcher {
  FolderWatcher(
    this._library, {
    this.debounce = const Duration(seconds: 2),
    this.resyncEvery = const Duration(seconds: 30),
  });

  final LibraryRepository _library;
  final Duration debounce;
  final Duration resyncEvery;

  final _subs = <String, StreamSubscription<FileSystemEvent>>{};
  final _timers = <String, Timer>{};
  final _dirty = <String>{};
  Timer? _resync;
  StreamSubscription<Object?>? _scanDoneSub;
  bool _scanning = false;
  bool _running = false;

  /// 正在监视的根数（用例 / 设置页显示）。
  int get watchedRoots => _subs.length;

  /// 这一轮里触发过几次补扫（用例断言）。
  int triggeredScans = 0;

  Future<void> start() async {
    if (_running) return;
    _running = true;
    // 扫描结束事件：进行中标志归零，期间攒下的脏根补一次。
    _scanDoneSub = _library.scanDone.listen((_) async {
      _scanning = false;
      if (_dirty.isNotEmpty) {
        final roots = _dirty.toList();
        _dirty.clear();
        await _scan(roots);
      }
    });
    await resync();
    _resync = Timer.periodic(resyncEvery, (_) => unawaited(resync()));
  }

  Future<void> stop() async {
    _running = false;
    _resync?.cancel();
    await _scanDoneSub?.cancel();
    for (final s in _subs.values) {
      await s.cancel();
    }
    _subs.clear();
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    _dirty.clear();
  }

  /// 对一次 roots：新加的订阅、没了的退订。目录不存在（U 盘没插）的先不订，
  /// 下次对账再看。
  Future<void> resync() async {
    if (!_running) return;
    List<LibraryRoot> roots;
    try {
      roots = await _library.roots();
    } on Object {
      return; // 核心没起来
    }
    final wanted = {
      for (final r in roots)
        if (!r.isRemote) r.id: r.path
    };
    for (final id in _subs.keys.toList()) {
      if (!wanted.containsKey(id)) {
        await _subs.remove(id)?.cancel();
        _timers.remove(id)?.cancel();
        _dirty.remove(id);
      }
    }
    for (final MapEntry(key: id, value: path) in wanted.entries) {
      if (_subs.containsKey(id)) continue;
      Stream<FileSystemEvent> events;
      try {
        events = Directory(path).watch(recursive: true);
      } on FileSystemException {
        continue; // 目录没了 / 没权限：下次对账再试。
      }
      _subs[id] = events.listen((_) => _onEvent(id), onError: (_) {
        // 目录被删掉时流报错：退订，等对账。
        _subs.remove(id)?.cancel();
        _timers.remove(id)?.cancel();
      });
    }
  }

  void _onEvent(String rootId) {
    _timers.remove(rootId)?.cancel();
    _timers[rootId] = Timer(debounce, () {
      _timers.remove(rootId);
      _dirty.add(rootId);
      unawaited(_flush());
    });
  }

  Future<void> _flush() async {
    if (_scanning || _dirty.isEmpty) return;
    final roots = _dirty.toList();
    _dirty.clear();
    await _scan(roots);
  }

  Future<void> _scan(List<String> rootIds) async {
    _scanning = true;
    try {
      triggeredScans++;
      await _library.startScan(rootIds: rootIds);
    } on Object {
      // 扫描没起来（核心关了）：当没扫，下一轮事件再试。
      _scanning = false;
      return;
    }
    // startScan 的 scanId 回来时扫描已经在跑；结束由 scanDone 事件收。
  }
}
