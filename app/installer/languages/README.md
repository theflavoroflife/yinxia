# Inno Setup 中文语言文件

`ChineseSimplified.isl` 直接取自 Inno Setup 官方仓库（同一份文件也随完整安装包
进 `Languages\` 目录）：

- 来源：<https://github.com/jrsoftware/issrc/blob/main/Files/Languages/ChineseSimplified.isl>
- 版本注记：文件头写明面向 Inno Setup 6.5.0+；本项目要求 ISCC 6.3+（`x64compatible`）
- 许可：随 Inno Setup 源码分发，使用条款同 Inno Setup 本身的许可（仅用于编译
  安装包时读取消息文本，不修改）

**为什么要入库**：Inno Setup 的静默安装（`choco install innosetup`、CI runner 的
预装版本）只装编译器本体，**不装** `Languages\*.isl`。引用
`compiler:Languages\ChineseSimplified.isl` 会在没有完整安装的机器上编译失败
（2026-11-30 CI 第一次跑安装包就是这个错）。入库之后本地和 CI 编译结果一致。

升级 Inno 大版本时顺手核一眼 [官方仓库](https://github.com/jrsoftware/issrc/tree/main/Files/Languages)
有没有更新这份文件，有就整份替换，别手改。
