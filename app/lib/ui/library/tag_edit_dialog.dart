// FR-1.9 手动编辑标签（requirements §4.1）：歌曲行 ⋯ →「编辑标签…」，专辑详情页
// →「编辑专辑信息…」。核心 library.tracks.updateTags 负责写文件 + 改库，这里
// 只做表单。
//
// 两条规矩：
//   · 只发改过的字段——整专辑一起改时，各首原本不同的艺术家 / 年份不会被动；
//   · 空串 / 空的数字 = 清掉；手机上不写文件（文件多半不可写），只改库。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../core/core_client.dart';
import '../../../core/models/track.dart';
import '../../../features/library/providers.dart';
import '../../platform/yx_platform.dart';
import '../theme/theme.dart';

/// 返回 true = 保存了。[tracks] 一首 = 单曲编辑（全部字段）；多首 = 专辑级编辑
/// （只有专辑 / 专辑艺术家 / 年份 / 风格 / 艺术家）。
Future<bool> showTagEditDialog(
  BuildContext context,
  WidgetRef ref, {
  required List<Track> tracks,
  String? title,
}) async {
  if (tracks.isEmpty) return false;
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => _TagEditDialog(tracks: tracks, title: title),
  );
  return saved ?? false;
}

class _Fields {
  _Fields(Track t)
      : title = TextEditingController(text: t.title),
        artist = TextEditingController(text: t.artist),
        album = TextEditingController(text: t.album),
        albumArtist = TextEditingController(text: t.albumArtist),
        trackNo = TextEditingController(text: t.trackNo?.toString() ?? ''),
        discNo = TextEditingController(text: t.discNo?.toString() ?? ''),
        year = TextEditingController(text: t.year?.toString() ?? ''),
        genre = TextEditingController(text: t.genre ?? '');

  final TextEditingController title;
  final TextEditingController artist;
  final TextEditingController album;
  final TextEditingController albumArtist;
  final TextEditingController trackNo;
  final TextEditingController discNo;
  final TextEditingController year;
  final TextEditingController genre;

  void dispose() {
    for (final c in [
      title,
      artist,
      album,
      albumArtist,
      trackNo,
      discNo,
      year,
      genre
    ]) {
      c.dispose();
    }
  }
}

class _TagEditDialog extends ConsumerStatefulWidget {
  const _TagEditDialog({required this.tracks, this.title});

  final List<Track> tracks;
  final String? title;

  @override
  ConsumerState<_TagEditDialog> createState() => _TagEditDialogState();
}

class _TagEditDialogState extends ConsumerState<_TagEditDialog> {
  late final _Fields _f = _Fields(widget.tracks.first);
  bool _saving = false;

  /// 单曲 = 全部字段；多首 = 只有专辑级字段。
  bool get _single => widget.tracks.length == 1;

  @override
  void dispose() {
    _f.dispose();
    super.dispose();
  }

  /// 只收集和初始值不同的字段；数字解析失败返回 null 并提示。
  Map<String, Object?>? _collect() {
    final t = widget.tracks.first;
    final out = <String, Object?>{};
    void text(String key, TextEditingController c, String initial) {
      final v = c.text.trim();
      if (v != initial) out[key] = v;
    }

    int? number(String key, TextEditingController c, int? initial,
        List<String> errors) {
      final v = c.text.trim();
      if (v.isEmpty) {
        if (initial != null) out[key] = null; // 清掉
        return 0;
      }
      final n = int.tryParse(v);
      if (n == null) {
        errors.add(key);
        return null;
      }
      if (n != initial) out[key] = n;
      return n;
    }

    if (_single) text('title', _f.title, t.title);
    text('artist', _f.artist, t.artist);
    text('album', _f.album, t.album);
    text('albumArtist', _f.albumArtist, t.albumArtist);
    text('genre', _f.genre, t.genre ?? '');
    final errors = <String>[];
    if (_single) number('trackNo', _f.trackNo, t.trackNo, errors);
    if (_single) number('discNo', _f.discNo, t.discNo, errors);
    number('year', _f.year, t.year, errors);
    if (errors.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(context
              .tr('{fields} 要填数字（留空 = 清掉）', {'fields': errors.join(' / ')}))));
      return null;
    }
    return out;
  }

  Future<void> _save() async {
    final changes = _collect();
    if (changes == null) return;
    if (changes.isEmpty) {
      Navigator.pop(context, false);
      return;
    }
    setState(() => _saving = true);
    try {
      final repo = ref.read(libraryRepositoryProvider);
      final result = await repo.updateTags(
        [for (final t in widget.tracks) t.id],
        changes,
        // 手机上文件多半不可写（SAF 选的目录没有写权限）：只改库，下次扫描
        // 文件还是旧标签——这是 FR-1.9 允许的「移动端可能只写库」。
        writeFile: !YxPlatform.isAndroid && !YxPlatform.isIOS,
      );
      if (!mounted) return;
      final wrote = result.where((r) => r.fileWritten).length;
      final message = wrote == result.length
          ? context.tr('已保存，文件也更新了')
          : wrote > 0
              ? context.tr(
                  '已保存（{wrote} 首文件更新，{dbOnly} 首只改了曲库）',
                  {'wrote': wrote, 'dbOnly': result.length - wrote},
                )
              : context.tr('已保存到曲库（文件没改：手机上或文件不可写）');
      // 先拿 messenger 再 pop：pop 之后对话框的 context 就在拆了。
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context, true);
      messenger.showSnackBar(SnackBar(content: Text(message)));
    } on CoreException catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
        e.code == 'io_error'
            ? context.tr('写文件失败，没有保存：{message}', {'message': e.message})
            : context.tr('保存失败：{message}', {'message': e.message}),
      )));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _textField(String label, TextEditingController c,
      {bool enabled = true, TextInputType? keyboard, bool autofocus = false}) {
    return TextField(
      controller: c,
      enabled: enabled && !_saving,
      autofocus: autofocus,
      keyboardType: keyboard,
      decoration: InputDecoration(labelText: label, isDense: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.title ??
        (_single
            ? widget.tracks.first.title
            : context.tr('{count} 首曲目', {'count': widget.tracks.length}));
    return AlertDialog(
      title: Text(_single ? context.tr('编辑标签') : context.tr('编辑专辑信息')),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: YxColors.of(context).textSecondary)),
              const SizedBox(height: 12),
              if (_single) ...[
                _textField(context.tr('标题'), _f.title, autofocus: true),
                const SizedBox(height: 8),
              ],
              _textField(context.tr('艺术家'), _f.artist),
              const SizedBox(height: 8),
              _textField(context.tr('专辑'), _f.album),
              const SizedBox(height: 8),
              _textField(context.tr('专辑艺术家'), _f.albumArtist),
              const SizedBox(height: 8),
              if (_single) ...[
                Row(children: [
                  Expanded(
                      child: _textField(context.tr('音轨号'), _f.trackNo,
                          keyboard: TextInputType.number)),
                  const SizedBox(width: 8),
                  Expanded(
                      child: _textField(context.tr('碟号'), _f.discNo,
                          keyboard: TextInputType.number)),
                ]),
                const SizedBox(height: 8),
              ],
              Row(children: [
                Expanded(
                    child: _textField(context.tr('年份'), _f.year,
                        keyboard: TextInputType.number)),
                const SizedBox(width: 8),
                Expanded(child: _textField(context.tr('风格'), _f.genre)),
              ]),
              const SizedBox(height: 8),
              Text(
                _single
                    ? context.tr('会写进文件本身，也会更新曲库；留空 = 清掉这一项。')
                    : context.tr('只改填的和现在不一样的项，各首原本不同的值会保留。'),
                style: TextStyle(
                    color: YxColors.of(context).textSecondary, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: Text(context.tr('取消')),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: Text(context.tr('保存')),
        ),
      ],
    );
  }
}
