// 「换一条」的对话框（design.md §6.2「在线歌词」、§7.1 落地注「手动换一条」）：
// 自动匹配找错了歌词时，把各家搜到的候选列出来让用户挑一条。
//
// 搜索要联网，所以对话框先弹出来转着圈等，搜到了再列；挑中一条返回它，取消
// 返回 null。取词、记缓存是调用方的事（LyricsView._pick），这里只管列和选，
// 不碰 Riverpod。搜索由对话框自己起（调用方给的是个函数），原因见
// [showLyricsCandidateDialog]。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/lyrics/online_lyrics.dart';
import '../common/views.dart' show formatDuration;
import '../theme/theme.dart';

/// 列出 [search] 搜到的候选（已经排好序，见 `rankCandidates`）让用户挑一条。
/// [currentRef] 是现在显示着的那一条（`Lyrics.refKey`），列表里给它标「当前」；
/// 没有在线歌词、或者不知道是哪一条时给 null。
///
/// 搜索由对话框自己起（给的是个函数，不是 Future）：对话框一建出来就把
/// FutureBuilder 接上去。要是让调用方先起搜索再把 Future 传进来，搜索一出错
/// 的那一刻 FutureBuilder 还没画出来，这个错误就没人接、漏成未处理异常。
Future<LyricsCandidateHit?> showLyricsCandidateDialog(
  BuildContext context, {
  required Future<List<LyricsCandidateHit>> Function() search,
  String? currentRef,
}) =>
    showDialog<LyricsCandidateHit>(
      context: context,
      builder: (_) => _CandidateDialog(search: search, currentRef: currentRef),
    );

class _CandidateDialog extends StatefulWidget {
  const _CandidateDialog({required this.search, required this.currentRef});

  final Future<List<LyricsCandidateHit>> Function() search;
  final String? currentRef;

  @override
  State<_CandidateDialog> createState() => _CandidateDialogState();
}

class _CandidateDialogState extends State<_CandidateDialog> {
  late final Future<List<LyricsCandidateHit>> _hits;

  @override
  void initState() {
    super.initState();
    // 起在这儿：紧接着的 build 就把它交给 FutureBuilder，中间不会插进别的
    // 微任务，出错的 Future 一定有人接。
    _hits = widget.search();
  }

  @override
  Widget build(BuildContext context) {
    final currentRef = widget.currentRef;
    return AlertDialog(
      title: Text(context.tr('选择歌词')),
      content: FutureBuilder<List<LyricsCandidateHit>>(
        future: _hits,
        builder: (context, snapshot) {
          if (snapshot.hasError) return _Note(context.tr('没搜到歌词，稍后再试'));
          final list = snapshot.data;
          if (list == null) {
            return const SizedBox(
              width: 280,
              height: 96,
              child: Center(child: CircularProgressIndicator()),
            );
          }
          if (list.isEmpty) return _Note(context.tr('没有搜到歌词'));
          // 一行两行字，大约 60 高；多了在框里滚。
          return SizedBox(
            width: 440,
            height: math.min(48.0 + list.length * 60.0, 432.0),
            child: ListView.builder(
              itemCount: list.length + 1,
              itemBuilder: (context, index) => index == 0
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                      child: Text(
                        context.tr('按匹配程度排列。选中的会一直用到你点「重新搜索」为止。'),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: YxColors.of(context).textSecondary),
                      ),
                    )
                  : _CandidateTile(
                      hit: list[index - 1],
                      isCurrent: list[index - 1].candidate.refKey == currentRef,
                    ),
            ),
          );
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(context.tr('取消')),
        ),
      ],
    );
  }
}

class _CandidateTile extends StatelessWidget {
  const _CandidateTile({required this.hit, required this.isCurrent});

  final LyricsCandidateHit hit;

  /// 现在显示的就是这一条。
  final bool isCurrent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final candidate = hit.candidate;
    final caption =
        theme.textTheme.bodySmall?.copyWith(color: colors.textSecondary);
    final detail = [
      if (candidate.artists.isNotEmpty) candidate.artists.join(' / '),
      if (candidate.album.isNotEmpty) candidate.album,
      if (candidate.durationMs > 0) formatDuration(candidate.durationMs),
      // 搜的时候就看得出没有时间轴的（LRCLIB）说一声；看不出的（QQ）不说。
      if (candidate.synced == false) context.tr('纯文本'),
    ].join(' · ');
    return ListTile(
      key: ValueKey('lyrics-candidate-${candidate.refKey}'),
      dense: true,
      title:
          Text(candidate.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(detail,
          maxLines: 1, overflow: TextOverflow.ellipsis, style: caption),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(candidate.providerName, style: caption),
          if (isCurrent) ...[
            const SizedBox(width: 6),
            Text(context.tr('当前'),
                style: caption?.copyWith(color: theme.colorScheme.primary)),
          ],
        ],
      ),
      onTap: () => Navigator.of(context).pop(hit),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 8),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: Theme.of(context)
            .textTheme
            .bodyMedium
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
    );
  }
}
