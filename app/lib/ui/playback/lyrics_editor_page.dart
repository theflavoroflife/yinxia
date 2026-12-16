// 编辑歌词的整页（design.md §6.2「改歌词」、§7.1 播放页）：一个多行文本框
// 加「保存」。用户对着 LRC 原文改，保存时过一遍核心的解析——空的、一行歌词
// 都解不出来的不收。桌面上的快捷键：Ctrl+S 保存，Esc 关闭（改过先问）。
//
// [LyricsEditorPage] 只管界面：初始文本、存到哪儿、保存 / 恢复的动作都是
// [showLyricsEditor] 交进来的，用例不碰文件就能测。读什么、存哪儿在
// features/lyrics/lyrics_edits.dart。
library;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/library.dart';
import '../../core/models/lyrics.dart';
import '../../core/models/track.dart';
import '../../features/library/data/library_repository.dart'
    show absoluteTrackPath;
import '../../features/library/providers.dart';
import '../../features/lyrics/lyrics_edits.dart';
import '../../features/lyrics/lyrics_sidecar.dart';
import '../../playback/player_providers.dart';
import '../theme/theme.dart';

class LyricsEditorPage extends StatefulWidget {
  const LyricsEditorPage({
    super.key,
    required this.title,
    required this.subtitle,
    required this.initialText,
    required this.where,
    required this.onSave,
    this.secondaryLabel,
    this.secondaryConfirm,
    this.onSecondary,
  });

  /// 歌名和歌手，写在页首。
  final String title;
  final String subtitle;

  /// 文本框里的初始文本。
  final String initialText;

  /// 存到哪儿的一句话（页首第三行）。
  final String where;

  /// 保存。成功回一句提示（页面关掉后显示）；回 null 表示用户自己取消了
  /// （比如在「覆盖已有的歌词？」里选了不替换），页面不关也不报错；
  /// 抛 [LyricsEditRejected] 时原因显示在文本框下面。
  final Future<String?> Function(String text) onSave;

  /// 次要动作（「恢复原歌词」/「删除歌词文件」），成功回一句提示、页面
  /// 关掉。不给就没有这个按钮。
  final String? secondaryLabel;
  final Future<String> Function()? onSecondary;

  /// 点次要动作先问一声时的话。
  final String? secondaryConfirm;

  @override
  State<LyricsEditorPage> createState() => _LyricsEditorPageState();
}

class _LyricsEditorPageState extends State<LyricsEditorPage> {
  late final _controller = TextEditingController(text: widget.initialText);

  /// 保存 / 恢复进行中：按钮先灰掉。
  bool _busy = false;

  /// 上一回保存没成的原因，显示在文本框下面。
  String? _error;

  @override
  void initState() {
    super.initState();
    // 「保存」亮不亮、返回键拦不拦，都看改没改。
    _controller.addListener(_changed);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _modified => _controller.text != widget.initialText;

  void _changed() => setState(() {});

  Widget get _saveButton => FilledButton.icon(
        onPressed: _busy || !_modified ? null : _save,
        icon: const Icon(Icons.check),
        label: Text(context.tr('保存')),
      );

  Future<void> _save() async {
    // 没改过不存（和按钮灰着一致；快捷键照这个来）。
    if (_busy || !_modified) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? message;
    try {
      message = await widget.onSave(_controller.text);
    } on LyricsEditRejected catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.message;
        });
      }
      return;
    } on Object {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = context.tr('没保存成功，稍后再试');
        });
      }
      return;
    }
    if (!mounted || message == null) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    Navigator.of(context).pop(message);
  }

  Future<void> _secondary() async {
    if (_busy) return;
    final action = widget.onSecondary;
    if (action == null) return;
    final confirm = widget.secondaryConfirm;
    if (confirm != null) {
      final ok =
          await _ask(confirm, context.tr('取消'), widget.secondaryLabel!) ??
              false;
      if (!ok || !mounted) return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final String message;
    try {
      message = await action();
    } on Object {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = context.tr('没做成，稍后再试');
        });
      }
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop(message);
  }

  /// 返回键 / Esc：改过的先问一声。
  Future<void> _close() async {
    if (_busy) return;
    if (_modified) {
      final discard = await _ask(
        context.tr('还有没保存的改动，关闭之后就没有了。'),
        context.tr('继续编辑'),
        context.tr('放弃'),
      );
      if (discard != true || !mounted) return;
    }
    Navigator.of(context).pop();
  }

  /// 是 / 否的对话框，回 true / false，关掉对话框算否。
  Future<bool?> _ask(String message, String no, String yes) => showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(no),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(yes),
            ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final secondary = widget.onSecondary;
    final muted =
        theme.textTheme.bodySmall?.copyWith(color: colors.textSecondary);
    return PopScope(
      // 改过之后返回键先问一声（下面 onPopInvokedWithResult）。
      canPop: !_modified,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): _close,
          // 保存用 Ctrl+S 而不是 Ctrl+Enter：回车是字符键，桌面端的输入通道
          // 可能顺手往文本框里再敲进一个换行；Ctrl+S 不产生字符。
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _save,
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(context.tr('编辑歌词')),
            actions: [
              if (secondary != null)
                TextButton(
                  onPressed: _busy ? null : _secondary,
                  child: Text(widget.secondaryLabel!),
                ),
              Padding(
                padding: const EdgeInsets.only(right: 12),
                // 手机上没有键盘快捷键，不提。
                child: canSaveLyricsBeside
                    ? Tooltip(
                        message: context.tr('保存（Ctrl+S）'),
                        child: _saveButton,
                      )
                    : _saveButton,
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [widget.subtitle, widget.where]
                            .where((part) => part.isNotEmpty)
                            .join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        context.tr('每行开头写时间，例如 [01:23.45]这句歌词；不带时间的行不会跟着滚动。'),
                        style: muted,
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: TextField(
                      controller: _controller,
                      autofocus: true,
                      maxLines: null,
                      expands: true,
                      textAlignVertical: TextAlignVertical.top,
                      keyboardType: TextInputType.multiline,
                      // 等宽数字：时间戳的列对得齐，改起来好认。
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                      decoration: InputDecoration(
                        hintText: context.tr('把歌词写在这里'),
                        border: const OutlineInputBorder(),
                        contentPadding: const EdgeInsets.all(12),
                      ),
                    ),
                  ),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                    child: Text(
                      _error!,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.error),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 从播放页 / 歌词区打开编辑器（design.md §6.2「改歌词」）。存下来之后重读
/// 歌词、提示一声；关掉时什么都没存就不动。
Future<void> showLyricsEditor(
  BuildContext context,
  WidgetRef ref,
  String trackId,
) async {
  // ref 只能在还挂着的时候用：先把它管的都读出来，后面只用局部变量。
  final container = ProviderScope.containerOf(context, listen: false);
  final repo = ref.read(libraryRepositoryProvider);
  final store = await ref.read(lyricsEditStoreProvider.future);
  if (!context.mounted) return;
  try {
    final track = await repo.getTrack(trackId);
    final roots = await repo.roots();
    final current = await _currentLyrics(container, trackId);
    if (!context.mounted) return;
    final target = lyricsEditTargetFor(track, roots);
    final start = await loadLyricsEdit(
      track: track,
      roots: roots,
      current: current,
      store: store,
      target: target,
    );
    final remote =
        roots.any((root) => root.id == track.rootId && root.isRemote);
    if (!context.mounted) return;
    final message = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (pageContext) => LyricsEditorPage(
          title: track.title,
          subtitle: track.artist,
          where: switch (target) {
            LyricsEditTarget.beside => pageContext.tr('保存后写回歌曲旁边的 .lrc'),
            LyricsEditTarget.inAppData => remote
                ? pageContext.tr('这首歌在远程音乐源上：改过的歌词只保存在这台设备的音匣里')
                : pageContext.tr('改过的歌词保存在这台设备的音匣里，不往歌曲所在的目录写文件'),
          },
          initialText: start.text,
          onSave: (text) async {
            // 歌曲旁边已经有 .lrc、而文本框里的不是从它来的（内嵌 / 在线歌词
            // 重新拼的、非 UTF-8 的那份）：那是用户的东西，先问一声。
            var overwrite = true;
            if (target == LyricsEditTarget.beside &&
                start.hasFile &&
                !start.fromFile) {
              overwrite =
                  await _confirmOverwrite(context, track, roots) ?? false;
              if (!overwrite) return null;
            }
            final saved = await saveLyricsEdit(
              track: track,
              roots: roots,
              repo: repo,
              store: store,
              target: target,
              text: text,
              overwrite: overwrite,
            );
            return switch (saved) {
              LyricsEditSaved.beside => yxTr('已保存到歌曲旁边'),
              LyricsEditSaved.inAppData => target == LyricsEditTarget.beside
                  ? yxTr('歌曲所在的目录写不进去，这份歌词改存进了音匣里')
                  : yxTr('已保存'),
            };
          },
          onSecondary: start.hasOverlay
              ? () async {
                  await revertLyricsEdit(store, trackId);
                  return yxTr('已恢复原来的歌词');
                }
              : start.hasFile
                  ? () async {
                      await deleteLyricsBesideTrack(track: track, roots: roots);
                      return yxTr('已删除歌曲旁边的歌词文件');
                    }
                  : null,
          secondaryLabel: start.hasOverlay
              ? pageContext.tr('恢复原歌词')
              : pageContext.tr('删除歌词文件'),
          secondaryConfirm: start.hasOverlay
              ? pageContext.tr('丢掉在音匣里改过的这份，回到原来的歌词？')
              : start.hasFile
                  ? pageContext.tr('删除歌曲旁边的 .lrc？删了之后这首歌回到没有这份歌词的样子，音匣不能把它找回来。')
                  : null,
        ),
      ),
    );
    if (message == null || !context.mounted) return;
    // 存进音匣里的那一份盖在最前：重读一遍才是新的。写回文件的也一样
    // （核心每次都重读文件）。
    ref.invalidate(lyricsProvider(trackId));
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  } on Object {
    // 曲目刚被移出库、数据目录读不到……播放页不该因此报错。
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(context.tr('没能打开歌词编辑，稍后再试'))));
    }
  }
}

/// 现在显示的那份歌词，等 [lyricsProvider] 出结果。窄屏的播放页默认显示
/// 唱片、不建歌词区，没人盯着它——不等的话读到的是「还没有」，文本框就
/// 成了空白，内嵌 / 在线歌词明明有。它是 autoDispose 的，等的时候挂一个
/// 监听把它按住（design.md §15.7 陷阱 16）。读失败和「没有歌词」一回事。
Future<Lyrics> _currentLyrics(
  ProviderContainer container,
  String trackId,
) async {
  final keepAlive = container.listen(
    lyricsProvider(trackId),
    (_, __) {},
    onError: (_, __) {},
  );
  try {
    return await container.read(lyricsProvider(trackId).future);
  } on Object {
    return Lyrics.none;
  } finally {
    keepAlive.close();
  }
}

Future<bool?> _confirmOverwrite(
        BuildContext context, Track track, List<LibraryRoot> roots) =>
    showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(dialogContext.tr('覆盖已有的歌词？')),
        content: Text(
          dialogContext.tr(
            '歌曲旁边已经有一份 .lrc 了。要用现在编辑的这份替换它吗？原来的那份找不回来。\n\n{path}',
            {'path': sidecarPathFor(absoluteTrackPath(track, roots))},
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(dialogContext.tr('不替换')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(dialogContext.tr('替换')),
          ),
        ],
      ),
    );
