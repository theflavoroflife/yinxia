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
  // 接近 Windows 媒体播放器 + 系统音频增强的通透饱满听感：
  // 低频扎实下潜、微收 400 Hz 去闷糊、人声清晰靠前、高频顺滑有空气感，且克制增益不削波。
  'clear': [2.5, 1.5, -0.5, 0.5, 1.5, 2.5, 2.0],
  // 参考哈曼声学目标曲线，适合多数耳机与桌面音箱，久听不累。
  'harman': [3.0, 1.5, -0.5, 0, 1.5, 1.5, 1.0],
  // 现场空间与乐器泛音分离度增强。
  'live': [2.0, 1.0, -0.5, 0.5, 2.0, 2.5, 2.0],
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
  AppConfig get _config => ref.read(appConfigProvider);

  Future<void> _apply() async {
    final config = _config;
    final service = ref.read(playerServiceProvider);
    unawaited(service.setGapless(config.playbackGapless));
    unawaited(service.setAudioExclusive(config.playbackAudioExclusive));
    unawaited(service.setFade(config.playbackFade));
    unawaited(service.setCrossfade(config.playbackCrossfade));
    await config.save();
  }

  Widget _idlePauseTile(BuildContext context, TextStyle secondary) {
    final config = _config;
    final current = config.playbackIdlePauseMinutes;
    final items = {...kIdlePausePresets, current}.toList()..sort();
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(context.tr('无操作自动暂停')),
      subtitle: Text(
        context.tr('连续播放期间无切歌、调音量等手动操作满设定时长后渐弱暂停（PC / 网页默认 2 小时，手机默认关闭）'),
        style: secondary,
      ),
      trailing: DropdownButton<int>(
        value: current,
        onChanged: (value) async {
          if (value == null) return;
          config.playbackIdlePauseMinutes = value;
          ref.read(sleepTimerProvider).setIdlePauseMinutes(value);
          setState(() {});
          await config.save();
        },
        items: [
          for (final m in items)
            DropdownMenuItem(
              value: m,
              child: Text(SleepTimerController.formatDurationMinutes(m)),
            ),
        ],
      ),
    );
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
            if (YxPlatform.isWindows) ...[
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
                title: Text(context.tr('WASAPI 独占直通')),
                subtitle: Text(
                  context
                      .tr('绕过 Windows 混音器与系统重采样，源码直通声卡（切歌后生效；开启时其他软件暂时无法出声）'),
                  style: secondary,
                ),
                value: config.playbackAudioExclusive,
                onChanged: (v) async {
                  config.playbackAudioExclusive = v;
                  setState(() {});
                  await _apply();
                },
              ),
            ],
            _idlePauseTile(context, secondary),
            const Divider(height: 24),
            Text(
              context.tr('云端播放音质'),
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              context.tr(
                '在电脑端生成 Google Drive 省流副本（AAC 192k）后，移动网络或省流模式下可省约 80% 流量；未生成时自动回退原文件。',
              ),
              style: Theme.of(context).textTheme.bodySmall?.merge(secondary),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<StreamQualityMode>(
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  padding: WidgetStatePropertyAll(
                    EdgeInsets.symmetric(horizontal: 8),
                  ),
                ),
                segments: [
                  ButtonSegment(
                    value: StreamQualityMode.auto,
                    label: Text(
                      context.tr('自动'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: StreamQualityMode.saver,
                    label: Text(
                      context.tr('省流优先'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: StreamQualityMode.original,
                    label: Text(
                      context.tr('原音质'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {config.playbackStreamQuality},
                onSelectionChanged: (selection) async {
                  config.playbackStreamQuality = selection.first;
                  setState(() {});
                  await config.save();
                },
              ),
            ),
            const Divider(height: 24),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('优先使用国内在线源省流量')),
              subtitle: Text(
                context
                    .tr('播放远程曲目时按「本地/缓存 → 在线搜歌 → QQ 登录 → Google Drive → 群晖」选源'),
              ),
              value: config.playbackPreferOnlineSources,
              onChanged: (value) async {
                config.playbackPreferOnlineSources = value;
                setState(() {});
                await config.save();
              },
            ),
            const Divider(height: 24),
            const EqualizerControls(),
          ],
        ),
      ),
    );
  }
}

/// 7 段均衡器控件（FR-5.8）：桌面/手机的 [PlaybackSettingsCard] 与网页设置页共用。
/// 改完立刻经 [PlayerService.setEqualizer] 打到后端（原生走 libmpv，网页走 Web Audio
/// API），并写回配置。
class EqualizerControls extends ConsumerStatefulWidget {
  const EqualizerControls({super.key});

  @override
  ConsumerState<EqualizerControls> createState() => _EqualizerControlsState();
}

class _EqualizerControlsState extends ConsumerState<EqualizerControls> {
  StreamSubscription<bool>? _eqSupportSub;
  bool _eqSupported = true;

  AppConfig get _config => ref.read(appConfigProvider);

  @override
  void initState() {
    super.initState();
    // 均衡器滤镜/Web Audio 上下文在实际出声那一刻才初始化，缺席时后端经此流上报。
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

  Future<void> _applyEq() async {
    final config = _config;
    final service = ref.read(playerServiceProvider);
    unawaited(service.setEqualizer(config.eqEnabled ? config.eqGains : null));
    await config.save();
  }

  String _presetLabel(BuildContext context, String key) => switch (key) {
        'flat' => context.tr('平直'),
        'clear' => context.tr('通透增强'),
        'harman' => context.tr('Hi-Fi 平衡'),
        'live' => context.tr('现场氛围'),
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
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
            await _applyEq();
          },
        ),
        if (config.eqEnabled && _eqSupported) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final e in _eqPresets.entries)
                ChoiceChip(
                  label: Text(_presetLabel(context, e.key)),
                  // 当前增益正好等于这个预设时选中（容忍浮点 0.05 dB 误差）。
                  selected: List.generate(
                    gains.length,
                    (i) => (gains[i] - e.value[i]).abs() < 0.05,
                  ).every((b) => b),
                  onSelected: (_) async {
                    config.eqGains = List<double>.of(e.value);
                    setState(() {});
                    await _applyEq();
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
                            Text(_fmtGain(gains[i]), style: secondary),
                            RotatedBox(
                              quarterTurns: 3,
                              // IsolatedSemantics：均衡器一排滑块，每个都要各占一个语义节点。
                              child: IsolatedSemantics(
                                child: Slider(
                                  value: gains[i],
                                  min: -kEqGainLimit,
                                  max: kEqGainLimit,
                                  divisions: (kEqGainLimit * 4).round(),
                                  label: '${_fmtGain(gains[i])} dB',
                                  onChanged: (v) {
                                    config.eqGains = [
                                      for (var j = 0; j < gains.length; j++)
                                        j == i ? v : gains[j]
                                    ];
                                    setState(() {});
                                  },
                                  onChangeEnd: (_) => _applyEq(),
                                ),
                              ),
                            ),
                            Text(_bandLabel(kEqBands[i]), style: secondary),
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
    );
  }

  static String _bandLabel(double hz) =>
      hz >= 1000 ? '${(hz / 1000).round()}k' : '${hz.round()}';

  static String _fmtGain(double db) {
    final rounded = (db * 2).round() / 2;
    final prefix = rounded > 0 ? '+' : '';
    final isWhole = (rounded - rounded.roundToDouble()).abs() < 0.01;
    return '$prefix${isWhole ? rounded.toStringAsFixed(0) : rounded.toStringAsFixed(1)}';
  }
}
