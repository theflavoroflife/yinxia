// 设置页的在线歌词和桌面悬浮歌词（design.md §6.2、§7.8）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart';
import '../../features/lyrics/providers.dart';
import '../../platform/desktop_host.dart';
import '../../playback/floating_lyrics.dart'
    show setFloatingLyrics, setFloatingLyricsLocked;
import '../theme/theme.dart';

/// 歌词（design.md §6.2「在线歌词」）：在线歌词的开关 + 用哪几家。关着的时候
/// 只看本地的 .lrc 和内嵌歌词。顺序固定（QQ 音乐 → LRCLIB），不做拖拽——
/// 两家而已，前面那家中文歌覆盖面好，后面那家兜底。
class LyricsSettingsCard extends ConsumerStatefulWidget {
  const LyricsSettingsCard({super.key});

  @override
  ConsumerState<LyricsSettingsCard> createState() => _LyricsSettingsCardState();
}

class _LyricsSettingsCardState extends ConsumerState<LyricsSettingsCard> {
  AppConfig get _config => ref.read(appConfigProvider);

  String _providerName(BuildContext context, String id) => switch (id) {
        'qq' => context.tr('QQ 音乐'),
        'lrclib' => 'LRCLIB',
        _ => AppConfig.lyricsProviderNames[id] ?? id,
      };

  String _noteFor(BuildContext context, String id) => switch (id) {
        'qq' => context.tr('中文歌覆盖面最好，原文和译文都有；先问这家'),
        'lrclib' => context.tr('开放社区维护的歌词库，欧美 / 独立音乐为主，一部分带逐字时间'),
        _ => '',
      };

  Future<void> _setOnline(bool value) async {
    final config = _config;
    config.lyricsOnline = value;
    await config.save();
    // AppConfig 是可变对象，读它的两个 provider 不会自己重算。
    ref.invalidate(lyricsOnlineProvider);
    ref.invalidate(lyricsServiceProvider);
    if (mounted) setState(() {});
  }

  Future<void> _toggleSource(String id, bool value) async {
    final config = _config;
    config.setLyricsProviderEnabled(id, value);
    await config.save();
    ref.invalidate(lyricsServiceProvider);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final config = _config;
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('在线歌词')),
              subtitle: Text(
                context.tr('本地没有带时间轴的歌词时，拿歌名、歌手和时长去网上找；会把这三样发给下面的歌词接口'),
                style: secondary,
              ),
              value: config.lyricsOnline,
              onChanged: _setOnline,
            ),
            // 桌面悬浮歌词（design.md §7.8）：只有 Windows 的原生端有。
            if (ref.watch(desktopHostProvider).supported) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.tr('桌面悬浮歌词')),
                subtitle: Text(
                  context.tr('在所有窗口之上显示正在唱的歌词，可以拖着走；在它上面右键能锁定、切换单 / 双行、调字号'),
                  style: secondary,
                ),
                value: config.lyricsFloating,
                onChanged: (v) async {
                  await setFloatingLyrics(ref, v);
                  if (mounted) setState(() {});
                },
              ),
              // 锁定之后那个窗口鼠标点不到，解锁得从这里（或播放页的锁）来。
              if (config.lyricsFloating)
                SwitchListTile(
                  key: const ValueKey('floating-lyrics-lock'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(context.tr('锁定桌面歌词')),
                  subtitle: Text(
                    context.tr('锁定后鼠标点不到悬浮歌词，直接点到后面的窗口；要拖动它先在这里解开'),
                    style: secondary,
                  ),
                  value: config.lyricsFloatingLocked,
                  onChanged: (v) async {
                    await setFloatingLyricsLocked(ref, v);
                    if (mounted) setState(() {});
                  },
                ),
            ],
            if (config.lyricsOnline)
              for (final id in AppConfig.knownLyricsProviders)
                SwitchListTile(
                  key: ValueKey('lyrics-source-$id'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(_providerName(context, id)),
                  subtitle: Text(_noteFor(context, id), style: secondary),
                  value: config.lyricsProviderEnabled(id),
                  onChanged: (v) => _toggleSource(id, v),
                ),
          ],
        ),
      ),
    );
  }
}
