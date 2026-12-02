// 让一段子树从自己的语义节点开始（design.md §15.8，2026-12-02）。
// 目前只用在 Slider 上。
//
// 背景：Slider 内部一直挂着一个浮层（拖动时的数值提示），Flutter 的
// OverlayPortal 让这个浮层在无障碍树里挂到「滑块所在的那个语义节点」上。
// 但一个节点只记得住一个这样的挂接：同一个语义节点里有两个滑块时，后一个
// 把前一个盖掉，前一个滑块的浮层就成了谁也不认领的孤儿节点。
//
// 孤儿节点本身只是读屏软件少读到一点东西，但 Windows 引擎（Flutter 3.50.1）
// 建无障碍树时会被它带偏——把孤儿当成根节点，整棵树建坏，之后窗口一改大小
// 就崩在 flutter_windows.dll 里。播放栏里进度、音量两个滑块正好落进同一个
// 节点，所以只要机器上有读屏 / 自动化类程序在启动时查询窗口（这台开发机上
// 就有），v0.1.0 那版改窗口大小就会闪退。
//
// 所以凡是 Slider（播放栏、播放页、均衡器）外面都包一层本控件：各占一个语义
// 节点，挂接关系就不会互相覆盖。排查过程和验证办法见 design.md §15.8。
import 'package:material_ui/material_ui.dart';

/// 让 [child] 自己成为一个语义节点（`Semantics(container: true)`），不和外面
/// 的节点合并。读屏软件照常读到里面的内容，只是层级上多一层。
class IsolatedSemantics extends StatelessWidget {
  const IsolatedSemantics({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Semantics(container: true, child: child);
}
