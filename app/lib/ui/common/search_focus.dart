// Ctrl+F / Esc（§7.5）和搜索框之间的握手点：壳里的快捷键要「聚焦当前
// 分区的搜索框」，而搜索框是各页面私有的 widget，controller 也不外借。
// 用一个共享的 FocusNode 解耦——当前页面的搜索框把这个 node 挂在自己
// 的 TextField 上；不在场的页面不挂，requestFocus 对没挂的 node 是空
// 操作（不聚焦任何东西），不会把别的分区拉过来。
import 'package:flutter/widgets.dart' show FocusNode;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 壳（Ctrl+F）和搜索框（歌曲/发现页）共用的焦点。
final searchFocusProvider = Provider<FocusNode>((ref) {
  final node = FocusNode();
  ref.onDispose(node.dispose);
  return node;
});
