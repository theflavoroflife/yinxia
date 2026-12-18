// §6.3 的队列规则，先于 PlayerService 落地：四种模式的 next/previous、
// 随机可回退、首曲环绕、3 秒规则全部是**纯逻辑**，不碰 media_kit——
// PlayerService（M3）拿着这个类去驱动真播放器，规则本身在这里一劳永逸
// 地测掉（§10.2 的「队列/播放模式」用例清单）。
//
// 队列里存的是曲目 id（字符串）：这一层不知道 Track 长什么样，也不该
// 知道——UI 把「当前视图的顺序」收成 id 列表交进来（§6.3：点列表某行
// → 以当前视图顺序整体入队，从该行开始）。
import 'dart:math';

/// §6.3 的四种模式。
enum PlayMode {
  /// 顺序播完即停。
  sequential,

  /// 列表循环。
  repeatAll,

  /// 单曲循环：自然播完重播本曲；手动 next 仍然前进。
  repeatOne,

  /// 洗牌：序列保存、可回退；播完一轮重新洗。
  shuffle,
}

/// `previous` 的结果。3 秒规则（§6.3）在这一层裁定：播放超过 3 秒时
/// previous 先回本曲开头，而不是真的退一首。
enum PreviousOutcome {
  /// 退到了上一首。
  steppedToEarlier,

  /// 回本曲开头（>3 秒时的 previous，或已在队首无处可退）。
  restartedCurrent,
}

class PlaybackQueue {
  PlaybackQueue({Random? random}) : _random = random ?? Random();

  final Random _random;

  /// 入队顺序（用户看到的列表顺序）。
  List<String> _ids = const [];

  /// 播放顺序：`_ids` 的下标序列。sequential/repeatAll/repeatOne 时就是
  /// 恒等序列；shuffle 时是洗牌序。`_cursor` 走的是这个序列——这正是
  /// 「随机可回退」的实现：previous 沿序列往回走，而不是再随机一次。
  List<int> _order = const [];

  /// 当前播到 `_order` 的第几个。-1 = 空/未开始。
  int _cursor = -1;

  PlayMode _mode = PlayMode.sequential;

  PlayMode get mode => _mode;

  /// 当前条目在入队顺序中的下标；同一首歌出现多次时也能区分。
  int? get currentIndex =>
      _cursor >= 0 && _cursor < _order.length ? _order[_cursor] : null;

  /// 当前曲目 id；空队列/没开始时为 null。
  String? get currentId => switch (currentIndex) {
        final index? => _ids[index],
        null => null,
      };

  /// 入队时已复制并冻结。读取列表可复用同一快照。
  List<String> get ids => _ids;

  bool get isEmpty => _ids.isEmpty;
  int get length => _ids.length;

  /// §6.3：点击列表某行 → 整个视图顺序入队，从该行开始。
  ///
  /// [startIndex] 越界时按钳制处理（<0 当 0，超长当末尾）——列表页的
  /// 索引来自刚渲染的数据，竞态下差一两个很正常，不值得为此炸。
  void playQueue(List<String> ids, {int startIndex = 0}) {
    _ids = List.unmodifiable(ids);
    _order = List.generate(_ids.length, (i) => i);
    if (_mode == PlayMode.shuffle) {
      _shuffleKeepingCurrentFirst(
          startIndex.clamp(0, _ids.isEmpty ? 0 : _ids.length - 1));
    } else {
      _cursor = _ids.isEmpty ? -1 : startIndex.clamp(0, _ids.length - 1);
    }
  }

  /// 换模式。切到 shuffle 时**重洗**且把当前曲提到序列首位（§6.3：
  /// 「当前曲目保留首位」——正在播的歌不能被切模式打断）；从 shuffle
  /// 切回别的模式时回到列表顺序，当前曲不变。
  set mode(PlayMode value) {
    if (value == _mode) return;
    final currentIndex = _cursor < 0 ? null : _order[_cursor];
    _mode = value;
    if (_ids.isEmpty) return;
    switch (value) {
      case PlayMode.shuffle:
        _shuffleKeepingCurrentFirst(currentIndex ?? 0);
      case PlayMode.sequential:
      case PlayMode.repeatAll:
      case PlayMode.repeatOne:
        _order = List.generate(_ids.length, (i) => i);
        _cursor = currentIndex ?? -1;
    }
  }

  /// 前进一首。返回 **false 表示该停**（sequential 播到末尾）。
  ///
  /// [auto] 为 true 表示「曲目自然播完」：repeatOne 时重播本曲。手动
  /// next（用户按 ⏭）总是前进，单曲循环也拦不住——这是所有主流播放器
  /// 的共识行为，写在 §6.3 的模式语义里。
  bool next({bool auto = false}) {
    if (_order.isEmpty) return false;
    if (_cursor < 0) {
      _cursor = 0;
      return true;
    }
    if (auto && _mode == PlayMode.repeatOne) return true; // 重播本曲。
    if (_cursor + 1 < _order.length) {
      _cursor++;
      return true;
    }
    switch (_mode) {
      case PlayMode.sequential:
        return false; // 播完即停，cursor 留在最后一首。
      case PlayMode.repeatAll:
      case PlayMode.repeatOne:
        _cursor = 0;
        return true;
      case PlayMode.shuffle:
        // 一轮播完：重新洗牌接着播。正在播的这首也参与新序列（它已经
        // 播完了，没有理由豁免）。
        _order = List.generate(_ids.length, (i) => i)..shuffle(_random);
        _cursor = 0;
        return true;
    }
  }

  /// 自然播完之后会落到哪一首——交叉淡化要提前把它打开（§6.3）。**只看不
  /// 动**：不改游标、不重洗。答得准才答，答不准回 null：单曲循环（重播本曲，
  /// 不叠）、顺序播放的末曲（播完即停）、洗牌一轮播完（要重洗才知道下一首）。
  String? peekNext({bool auto = false}) {
    if (_order.isEmpty || _cursor < 0) return null;
    if (auto && _mode == PlayMode.repeatOne) return null;
    if (_cursor + 1 < _order.length) return _ids[_order[_cursor + 1]];
    return switch (_mode) {
      PlayMode.repeatAll || PlayMode.repeatOne => _ids[_order[0]],
      PlayMode.sequential || PlayMode.shuffle => null,
    };
  }

  /// 后退。序列可回退（shuffle 也沿保存的序列走）。队首时：
  /// 循环模式环绕到最后一首（§10.2 的「首曲 previous 环绕」）；
  /// sequential 无处可退，回本曲开头。
  PreviousOutcome previous() {
    if (_order.isEmpty) return PreviousOutcome.restartedCurrent;
    if (_cursor < 0) {
      _cursor = 0;
      return PreviousOutcome.restartedCurrent;
    }
    if (_cursor > 0) {
      _cursor--;
      return PreviousOutcome.steppedToEarlier;
    }
    switch (_mode) {
      case PlayMode.repeatAll:
      case PlayMode.repeatOne:
      case PlayMode.shuffle:
        _cursor = _order.length - 1;
        return PreviousOutcome.steppedToEarlier;
      case PlayMode.sequential:
        return PreviousOutcome.restartedCurrent;
    }
  }

  /// §6.3 的 3 秒规则：播放超过 [positionMs] 3 秒时，previous 的语义是
  /// 「回本曲开头」而不是退一首。PlayerService 拿当前进度问这一句。
  PreviousOutcome requestPrevious(int positionMs) {
    if (positionMs > rewindThresholdMs) {
      return PreviousOutcome.restartedCurrent;
    }
    return previous();
  }

  /// 按 [keep] 过滤队列，移除已不在曲库中的曲目，同时保持顺序/洗牌序列的相对次序。
  /// 若当前曲目仍保留，游标精确留在原曲；若当前曲目被移除，游标顺延到播放序中
  /// 下一首仍存活的曲目（循环/洗牌模式末尾回绕到队首）。
  ({int removed, bool currentRemoved}) retainWhere(
      bool Function(String id) keep) {
    if (_ids.isEmpty) return (removed: 0, currentRemoved: false);
    final oldToNew = List<int>.filled(_ids.length, -1);
    final nextIds = <String>[];
    for (var i = 0; i < _ids.length; i++) {
      if (keep(_ids[i])) {
        oldToNew[i] = nextIds.length;
        nextIds.add(_ids[i]);
      }
    }
    final removed = _ids.length - nextIds.length;
    if (removed == 0) return (removed: 0, currentRemoved: false);
    if (nextIds.isEmpty) {
      _ids = const [];
      _order = const [];
      _cursor = -1;
      return (removed: removed, currentRemoved: true);
    }

    final nextOrder = <int>[];
    var nextCursor = -1;
    var currentRemoved = false;
    for (var pos = 0; pos < _order.length; pos++) {
      final mapped = oldToNew[_order[pos]];
      if (pos == _cursor) {
        if (mapped >= 0) {
          nextCursor = nextOrder.length;
        } else {
          currentRemoved = true;
          // 先记录「当前位置之后第一首仍存活的曲目」将落入的下标。
          nextCursor = nextOrder.length;
        }
      }
      if (mapped >= 0) nextOrder.add(mapped);
    }

    _ids = List.unmodifiable(nextIds);
    _order = nextOrder;
    if (_cursor < 0) {
      _cursor = -1;
    } else if (nextCursor >= _order.length) {
      _cursor = switch (_mode) {
        PlayMode.repeatAll || PlayMode.repeatOne || PlayMode.shuffle => 0,
        PlayMode.sequential => _order.length - 1,
      };
    } else {
      _cursor = nextCursor;
    }
    return (removed: removed, currentRemoved: currentRemoved);
  }

  /// 从队列中摘除当前游标所指的一条（例如播到刚被删掉的曲目时就地清理）。
  /// 返回移除后队列中是否仍有曲目可继续播放。
  bool removeCurrent() {
    if (_cursor < 0 || _cursor >= _order.length) return false;
    final victimIdx = _order[_cursor];
    final nextIds = <String>[
      for (var i = 0; i < _ids.length; i++)
        if (i != victimIdx) _ids[i],
    ];
    if (nextIds.isEmpty) {
      _ids = const [];
      _order = const [];
      _cursor = -1;
      return false;
    }
    final nextOrder = <int>[];
    for (var pos = 0; pos < _order.length; pos++) {
      if (pos == _cursor) continue;
      final idx = _order[pos];
      nextOrder.add(idx > victimIdx ? idx - 1 : idx);
    }
    _ids = List.unmodifiable(nextIds);
    _order = nextOrder;
    if (_cursor >= _order.length) {
      switch (_mode) {
        case PlayMode.sequential:
          _cursor = _order.length - 1;
          return false;
        case PlayMode.repeatAll:
        case PlayMode.repeatOne:
        case PlayMode.shuffle:
          _cursor = 0;
          return true;
      }
    }
    return true;
  }

  /// 3 秒阈值，§6.3 原文。
  static const int rewindThresholdMs = 3000;

  /// 洗牌序列：当前曲固定在首位，其余随机。`_cursor` 落回 0。
  void _shuffleKeepingCurrentFirst(int currentIndex) {
    final rest = [
      for (var i = 0; i < _ids.length; i++)
        if (i != currentIndex) i,
    ]..shuffle(_random);
    _order = [
      if (currentIndex >= 0 && currentIndex < _ids.length) currentIndex,
      ...rest
    ];
    _cursor = _order.isEmpty ? -1 : 0;
  }
}
