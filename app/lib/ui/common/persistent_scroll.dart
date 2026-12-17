// 曲目列表滚动位置的持久化与恢复助手（网页刷新 / 重开应用回到上次浏览位置）。
// 纯 Flutter / Dart，不碰 IO 或 package:web，全端（Web / Windows / Android / iOS）共用。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart' show appConfigProvider;
import '../../platform/yx_platform.dart';

/// 维护单个列表页 [ScrollController] 的滚动位置持久化：
///   - 滚动时 250ms 防抖保存，滚动停止（[ScrollEndNotification]）或退出时立刻落盘；
///   - 页面挂载拿到数据后自动滚回上次位置；若是分页列表（如歌曲页）且目标在更后面，
///     会自动触发 [onLoadMore] 补齐页面再跳过去（最多 15 页防死循环）；
///   - 若尚无滚动记录但存在上次播放曲目 [fallbackTrackId]，自动滚到该曲目附近；
///   - 用户一旦手动滚动，立即取消尚未完成的自动恢复，绝不与用户抢滚动条。
class ScrollPositionKeeper {
  ScrollPositionKeeper({
    required this.controller,
    required this.config,
    required this.storageKey,
    required this.itemExtent,
    this.onLoadMore,
  }) : _pendingRestore = _readInitial(config, storageKey);

  final ScrollController controller;
  final AppConfig config;
  final String storageKey;
  final double itemExtent;
  final VoidCallback? onLoadMore;

  static const _maxLoadMoreAttempts = 30;

  double? _pendingRestore;
  bool _restored = false;
  bool _userScrolled = false;
  bool _jumping = false;
  bool _disposed = false;
  bool _enabled = true;
  int _loadMoreAttempts = 0;
  int _lastSavedPixels = -1;
  Timer? _saveTimer;

  static double? _readInitial(AppConfig config, String key) {
    final v = config.scrollOffsetFor(key);
    return v > 0 ? v : null;
  }

  /// 是否启用保存与恢复（例如处于搜索过滤态时临时关闭，不覆盖主列表位置）。
  bool get enabled => _enabled;
  set enabled(bool value) {
    _enabled = value;
    if (!value) {
      _saveTimer?.cancel();
      _saveTimer = null;
    }
  }

  /// 绑定到 [controller]；通常在 `initState` 中调用。
  void attach() {
    controller.addListener(_onScroll);
  }

  /// 释放监听器与防抖计时器，并在有未落盘滚动位置时补存一次。
  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    _saveTimer = null;
    controller.removeListener(_onScroll);
    if (_enabled && _userScrolled && controller.hasClients) {
      _persist(controller.offset);
    }
  }

  /// 挂在列表外层 `NotificationListener<ScrollNotification>` 上：
  /// 网页端写 `localStorage` 几乎零开销，停滚立刻落盘（防刚滚完立刻按 F5 丢位置）；
  /// PC / 手机端写 `config.json` 走原子改名，保留 300ms 防抖避免快速拨滚轮高频写盘。
  bool handleNotification(ScrollNotification notification) {
    if (_disposed || !_enabled || _jumping) return false;
    if (YxPlatform.isWeb &&
        notification is ScrollEndNotification &&
        controller.hasClients) {
      _saveTimer?.cancel();
      _saveTimer = null;
      _persist(controller.offset);
    }
    return false;
  }

  /// 列表数据就绪或补页更新后调用：尝试恢复到上次滚动位置（或上次播放曲目附近）。
  void scheduleRestore({
    required List<String> trackIds,
    required bool hasMore,
    String? fallbackTrackId,
  }) {
    if (_disposed || !_enabled || _restored || _userScrolled) return;
    if (trackIds.isEmpty) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !_enabled || _restored || _userScrolled) return;
      if (!controller.hasClients) return;
      final pos = controller.position;
      if (!pos.hasContentDimensions) return;

      final viewport = pos.hasViewportDimension ? pos.viewportDimension : 0.0;
      // Flutter 的 SliverFixedExtentList 在滚动位置停在顶部时，即使 itemCount 已经
      // 从 200 补页涨到 400，也不会立刻重算 pos.maxScrollExtent（见 Flutter sliver.dart
      // 的 underflow 注释）。用已知的 trackIds.length * itemExtent 算真实最大范围，
      // 既能准确判断是否还需要继续 loadMore，jumpTo 时也会立刻触发重新布局把范围更新到 400。
      final expectedMax = math.max(
        pos.maxScrollExtent,
        math.max(0.0, trackIds.length * itemExtent - viewport),
      );

      double? target = _pendingRestore;
      if (target == null || target <= 0) {
        final id = fallbackTrackId;
        if (id != null && id.isNotEmpty) {
          final idx = trackIds.indexOf(id);
          if (idx >= 3) {
            final ideal = idx * itemExtent - viewport / 3;
            target = ideal > 0 ? ideal : 0.0;
          } else if (idx < 0 &&
              hasMore &&
              onLoadMore != null &&
              _loadMoreAttempts < _maxLoadMoreAttempts) {
            _loadMoreAttempts++;
            onLoadMore!();
            return;
          }
        }
      }

      if (target == null || target <= 0) {
        _restored = true;
        _pendingRestore = null;
        return;
      }

      if (target > expectedMax &&
          hasMore &&
          onLoadMore != null &&
          _loadMoreAttempts < _maxLoadMoreAttempts) {
        _loadMoreAttempts++;
        onLoadMore!();
        return;
      }

      final clamped = target.clamp(0.0, expectedMax);
      _jumping = true;
      try {
        controller.jumpTo(clamped);
      } finally {
        _jumping = false;
      }
      _lastSavedPixels = clamped.round();
      _restored = true;
      _pendingRestore = null;
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 主动切排序等需要回到顶部的操作：清掉已存位置并滚回顶部。
  void resetToTop() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _pendingRestore = null;
    _restored = true;
    _lastSavedPixels = 0;
    config.setScrollOffset(storageKey, 0);
    unawaited(config.save());
    if (controller.hasClients && controller.offset > 0) {
      _jumping = true;
      try {
        controller.jumpTo(0);
      } finally {
        _jumping = false;
      }
    }
  }

  /// 立即把当前位置落盘（如用户双击播某首歌时，确保此刻位置立刻保存）。
  void flushNow() {
    if (_disposed || !_enabled || !controller.hasClients) return;
    _saveTimer?.cancel();
    _saveTimer = null;
    _persist(controller.offset);
  }

  void _onScroll() {
    if (_disposed || !_enabled || _jumping || !controller.hasClients) return;
    _userScrolled = true;
    _pendingRestore = null;
    _restored = true;
    final offset = controller.offset;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 300), () {
      if (_disposed || !_enabled) return;
      _persist(offset);
    });
  }

  void _persist(double offset) {
    final rounded = offset.isFinite && offset > 0 ? offset.round() : 0;
    if (rounded == _lastSavedPixels) return;
    _lastSavedPixels = rounded;
    config.setScrollOffset(storageKey, rounded.toDouble());
    unawaited(config.save());
  }
}

/// 给非分页列表（收藏、歌单详情、最近播放）直接套用的持久化滚动容器。
class PersistentScrollView extends ConsumerStatefulWidget {
  const PersistentScrollView({
    super.key,
    required this.storageKey,
    required this.trackIds,
    required this.itemExtent,
    required this.builder,
  });

  final String storageKey;
  final List<String> trackIds;
  final double itemExtent;
  final Widget Function(
    BuildContext context,
    ScrollController controller,
    VoidCallback flushScroll,
  ) builder;

  @override
  ConsumerState<PersistentScrollView> createState() =>
      _PersistentScrollViewState();
}

class _PersistentScrollViewState extends ConsumerState<PersistentScrollView> {
  final _scroll = ScrollController();
  late AppConfig _config;
  late ScrollPositionKeeper _keeper;

  @override
  void initState() {
    super.initState();
    _config = ref.read(appConfigProvider);
    _keeper = _createKeeper(widget.storageKey);
    _restore();
  }

  ScrollPositionKeeper _createKeeper(String key) => ScrollPositionKeeper(
        controller: _scroll,
        config: _config,
        storageKey: key,
        itemExtent: widget.itemExtent,
      )..attach();

  void _restore() {
    _keeper.scheduleRestore(
      trackIds: widget.trackIds,
      hasMore: false,
      fallbackTrackId: _config.lastTrackId,
    );
  }

  @override
  void didUpdateWidget(covariant PersistentScrollView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.storageKey != widget.storageKey) {
      _keeper.dispose();
      _keeper = _createKeeper(widget.storageKey);
      _restore();
    } else if (oldWidget.trackIds.length != widget.trackIds.length) {
      _restore();
    }
  }

  @override
  void dispose() {
    _keeper.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: _keeper.handleNotification,
      child: widget.builder(context, _scroll, _keeper.flushNow),
    );
  }
}
