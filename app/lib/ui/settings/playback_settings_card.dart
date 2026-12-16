// 设置页的播放参数和均衡器（design.md §6.3、§7.2）。
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart';
import '../../platform/yx_platform.dart';
import '../../playback/audio_backend.dart' show kEqBands, kEqGainLimit;
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart' show kMaxCrossfadeSeconds;
import '../common/isolated_semantics.dart';
import '../theme/theme.dart';

const _eqPresets = <String, List<double>>{
  'flat': [0, 0, 0, 0, 0, 0, 0],
  'pop': [4, 3, 1, 0, -1, -1, 1],
  'rock': [5, 4, 0, -2, -3, -2, 3],
  'jazz': [3, 2, 0, 1, -1, -1, 0],
  'classical': [3, 2, 0, -1, -1, -1, -2],
  'bass': [6, 4, 2, 0, 0, 0, 0],
  'treble': [0, 0, 0, 0, 1, 3, 5],
  'vocal': [-2, -1, 0, 2, 3, 2, 0],
};

/// 「播放」（FR-5.7 无缝播放 / 淡入淡出 / 交叉淡化，FR-5.8 均衡器）：开关 +
/// 交叉淡化滑块 + 预设 + 7 段滑块。
/// 改完立刻经 PlayerService 打到后端，并写回 config.json。
class PlaybackSettingsCard extends ConsumerStatefulWidget {
  const PlaybackSettingsCard({super.key});

  @override
  ConsumerState<PlaybackSettingsCard> createState() =>
      _PlaybackSettingsCardState();
}

class _PlaybackSettingsCardState extends ConsumerState<PlaybackSettingsCard> {
  StreamSubscription<bool>? _eqSupportSub;
  bool _eqSupported = true;

  AppConfig get _config => ref.read(appConfigProvider);

  @override
  void initState() {
    super.initState();
    // 均衡器滤镜在实际出声那一刻才初始化，缺席时后端从 mpv 日志里报出来。
    _eqSupportSub = ref
        .read(playerServiceProvider)
        .equalizerSupported
        .listen((ok) => setState(() => _eqSupported = ok));
  }

  @override
  void dispose() {
    _eqSupportSub?.cancel();
    super.dispose();
  }

  Future<void> _apply() async {
    final config = _config;
    final service = ref.read(playerServiceProvider);
    unawaited(service.setGapless(config.playbackGapless));
    unawaited(service.setFade(config.playbackFade));
    unawaited(service.setCrossfade(config.playbackCrossfade));
    unawaited(service.setEqualizer(config.eqEnabled ? config.eqGains : null));
    await config.save();
  }

  String _presetLabel(BuildContext context, String key) => switch (key) {
        'flat' => context.tr('平直'),
        'pop' => context.tr('流行'),
        'rock' => context.tr('摇滚'),
        'jazz' => context.tr('爵士'),
        'classical' => context.tr('古典'),
        'bass' => context.tr('低音增强'),
        'treble' => context.tr('高音增强'),
        'vocal' => context.tr('人声'),
        _ => key,
      };

  @override
  Widget build(BuildContext context) {
    final config = _config;
    final gains = config.eqGains;
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('无缝播放')),
              subtitle: Text(context.tr('切歌时不留静音间隙（同一首歌分开录的音轨连着放）'),
                  style: secondary),
              value: config.playbackGapless,
              onChanged: (v) async {
                config.playbackGapless = v;
                setState(() {});
                await _apply();
              },
            ),
            // 淡入淡出（FR-5.7）：一首歌自己的音量斜坡，和下面两首叠着放的
            // 交叉淡化各管各的。
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('淡入淡出')),
              subtitle:
                  Text(context.tr('开始和继续时渐强，暂停、切歌和退出时渐弱'), style: secondary),
              value: config.playbackFade,
              onChanged: (v) async {
                config.playbackFade = v;
                setState(() {});
                await _apply();
              },
            ),
            // 交叉淡化（FR-5.7）：两首叠着放。拖到最左边就是关；开着的时候
            // 每首歌快完会提前把下一首在另一个后端上备好（player_service.dart）。
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('交叉淡化')),
              subtitle: Text(context.tr('上一首快结束时下一首渐起、上一首渐弱，中间不留停顿'),
                  style: secondary),
              trailing: Text(
                config.playbackCrossfade == 0
                    ? context.tr('关')
                    : context.tr(
                        '{seconds} 秒', {'seconds': config.playbackCrossfade}),
                style: secondary,
              ),
            ),
            // IsolatedSemantics：见它的文件头（滑块要各占一个语义节点）。
            IsolatedSemantics(
              child: Slider(
                min: 0,
                max: kMaxCrossfadeSeconds.toDouble(),
                divisions: kMaxCrossfadeSeconds,
                value: config.playbackCrossfade.toDouble(),
                label: config.playbackCrossfade == 0
                    ? context.tr('关')
                    : context.tr(
                        '{seconds} 秒', {'seconds': config.playbackCrossfade}),
                // 拖动中只改内存里的值并打到播放器；松手再落盘。
                onChanged: (v) {
                  config.playbackCrossfade = v.round();
                  setState(() {});
                  unawaited(
                    ref
                        .read(playerServiceProvider)
                        .setCrossfade(config.playbackCrossfade),
                  );
                },
                onChangeEnd: (_) => config.save(),
              ),
            ),
            // FR-5.6：只有 Windows 发「默认输出设备变了」的通知，别的平台整行不出。
            if (YxPlatform.isWindows)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.tr('拔耳机时暂停')),
                subtitle:
                    Text(context.tr('默认音频输出设备断开或切换时暂停播放'), style: secondary),
                value: config.playbackPauseOnUnplug,
                onChanged: (v) async {
                  config.playbackPauseOnUnplug = v;
                  setState(() {});
                  await config.save();
                },
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('均衡器')),
              subtitle: Text(
                _eqSupported
                    ? context.tr('7 段，松手后生效；关掉就是原声')
                    : context.tr('这个版本的解码库配不出均衡器滤镜，开了也不起作用'),
                style: secondary,
              ),
              value: config.eqEnabled,
              onChanged: (v) async {
                config.eqEnabled = v;
                setState(() {});
                await _apply();
              },
            ),
            if (config.eqEnabled) ...[
              if (_eqSupported) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    for (final e in _eqPresets.entries)
                      ChoiceChip(
                        label: Text(_presetLabel(context, e.key)),
                        // 当前增益正好等于这个预设时选中。
                        selected: List.generate(
                                gains.length, (i) => gains[i] == e.value[i])
                            .every((b) => b),
                        onSelected: (_) async {
                          config.eqGains = List<double>.of(e.value);
                          setState(() {});
                          await _apply();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text('-12'),
                    Expanded(
                      child: Row(
                        children: [
                          for (var i = 0; i < kEqBands.length; i++)
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                      '${gains[i] > 0 ? '+' : ''}${gains[i].toStringAsFixed(0)}',
                                      style: secondary),
                                  RotatedBox(
                                    quarterTurns: 3,
                                    // IsolatedSemantics：均衡器一排滑块，每个
                                    // 都要各占一个语义节点（见它的文件头）。
                                    child: IsolatedSemantics(
                                      child: Slider(
                                        value: gains[i],
                                        min: -kEqGainLimit,
                                        max: kEqGainLimit,
                                        divisions: (kEqGainLimit * 2).round(),
                                        label:
                                            '${gains[i].toStringAsFixed(0)} dB',
                                        onChanged: (v) {
                                          config.eqGains = [
                                            for (var j = 0;
                                                j < gains.length;
                                                j++)
                                              j == i ? v : gains[j]
                                          ];
                                          setState(() {});
                                        },
                                        onChangeEnd: (_) => _apply(),
                                      ),
                                    ),
                                  ),
                                  Text(_bandLabel(kEqBands[i]),
                                      style: secondary),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const Text('+12'),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  static String _bandLabel(double hz) =>
      hz >= 1000 ? '${(hz / 1000).round()}k' : '${hz.round()}';
}
