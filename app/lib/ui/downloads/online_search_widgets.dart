// 「在线搜歌」PC / 手机 / Web 共用的视觉组件（纯 Flutter，零 dart:io / package:web）。
// 遵循音匣设计令牌（YxColors / YxRadii），不写死色值。
library;

import 'package:material_ui/material_ui.dart';

import '../../features/downloads/aggregator_models.dart';
import '../theme/theme.dart';

/// 42×42 圆角专辑封面缩略图，无图或加载失败时平滑回退到音符占位。
class OnlineSearchCover extends StatelessWidget {
  const OnlineSearchCover({
    super.key,
    required this.url,
    this.size = 42,
  });

  final String url;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final placeholder = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: colors.fill,
        borderRadius: const BorderRadius.all(YxRadii.coverSmall),
      ),
      child: Icon(
        Icons.music_note_rounded,
        size: size * 0.48,
        color: colors.textTertiary,
      ),
    );
    final trimmed = url.trim();
    if (trimmed.isEmpty) return placeholder;
    return ClipRRect(
      borderRadius: const BorderRadius.all(YxRadii.coverSmall),
      child: Image.network(
        trimmed,
        width: size,
        height: size,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => placeholder,
      ),
    );
  }
}

/// 音源小标签（如「网易云」「QQ 聚合」「酷狗」「酷我」）。
class OnlineSourceBadge extends StatelessWidget {
  const OnlineSourceBadge({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: colors.fill,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          height: 1.25,
          color: colors.textSecondary,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

/// 格式/音质小标签（FLAC 用主色描边强调）。
class OnlineQualityBadge extends StatelessWidget {
  const OnlineQualityBadge({super.key, required this.ext});

  final String ext;

  @override
  Widget build(BuildContext context) {
    final fmt = ext.trim().toUpperCase();
    if (fmt.isEmpty) return const SizedBox.shrink();
    final colors = YxColors.of(context);
    final lossless = fmt == 'FLAC' || fmt == 'WAV' || fmt == 'APE';
    final tint = lossless ? colors.primary : colors.textTertiary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4),
        border:
            Border.all(color: tint.withValues(alpha: lossless ? 0.65 : 0.4)),
      ),
      child: Text(
        fmt,
        style: TextStyle(
          fontSize: 10,
          height: 1.2,
          fontWeight: FontWeight.w600,
          color: tint,
        ),
      ),
    );
  }
}

/// 居中空状态视图（替代大片留白里孤零零的一行字）。
class OnlineSearchEmptyView extends StatelessWidget {
  const OnlineSearchEmptyView({
    super.key,
    required this.icon,
    required this.message,
  });

  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: colors.fill,
                shape: BoxShape.circle,
              ),
              child: Icon(icon, size: 28, color: colors.textTertiary),
            ),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium
                  ?.copyWith(color: colors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

/// 统一的「在线搜歌」结果行：序号/播放图标 + 封面 + 标题/音源徽章/歌手专辑 + 音质/时长/操作。
class OnlineSearchTrackRow extends StatelessWidget {
  const OnlineSearchTrackRow({
    super.key,
    required this.index,
    required this.track,
    required this.sourceLabel,
    required this.active,
    required this.busy,
    this.status,
    this.progress,
    this.playTooltip,
    this.favoriteTooltip,
    this.downloadTooltip,
    this.favorited = false,
    required this.onPlay,
    this.onToggleFavorite,
    this.onDownload,
  });

  final int index;
  final AggregatorTrack track;
  final String sourceLabel;
  final bool active;
  final bool busy;
  final String? status;
  final double? progress;
  final String? playTooltip;
  final String? favoriteTooltip;
  final String? downloadTooltip;
  final bool favorited;
  final VoidCallback onPlay;
  final VoidCallback? onToggleFavorite;
  final VoidCallback? onDownload;

  static String _fmtDuration(int sec) {
    if (sec <= 0) return '';
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  static String _fmtSize(int bytes) {
    if (bytes <= 0) return '';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final durationText = _fmtDuration(track.durationSec);
    final sizeText = _fmtSize(track.sizeBytes);
    final subText = [
      if (track.artist.isNotEmpty) track.artist,
      if (track.album.isNotEmpty) track.album,
      if (sizeText.isNotEmpty) sizeText,
    ].join(' · ');

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onDoubleTap: busy ? null : onPlay,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: active
            ? BoxDecoration(
                color: colors.primary.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
              )
            : null,
        child: Row(
          children: [
            SizedBox(
              width: 28,
              child: Center(
                child: active
                    ? Icon(
                        Icons.graphic_eq_rounded,
                        size: 18,
                        color: colors.primary,
                      )
                    : Text(
                        '${index + 1}',
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textTertiary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 6),
            OnlineSearchCover(url: track.coverUrl, size: 42),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight:
                                active ? FontWeight.w600 : FontWeight.w500,
                            color: active ? colors.primary : colors.textPrimary,
                          ),
                        ),
                      ),
                      if (track.ext.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        OnlineQualityBadge(ext: track.ext),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      OnlineSourceBadge(label: sourceLabel),
                      if (subText.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            subText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (status != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      status!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: colors.primary),
                    ),
                  ],
                  if (busy) ...[
                    const SizedBox(height: 4),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: LinearProgressIndicator(
                        value: progress,
                        minHeight: 2.5,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (durationText.isNotEmpty) ...[
              const SizedBox(width: 10),
              Text(
                durationText,
                style: TextStyle(
                  fontSize: 12,
                  color: colors.textTertiary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
            const SizedBox(width: 6),
            if (onToggleFavorite != null)
              IconButton(
                tooltip: favoriteTooltip,
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  favorited
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  size: 20,
                  color: favorited ? colors.primary : colors.textSecondary,
                ),
                onPressed: onToggleFavorite,
              ),
            IconButton(
              tooltip: playTooltip,
              visualDensity: VisualDensity.compact,
              icon: Icon(
                active ? Icons.graphic_eq_rounded : Icons.play_arrow_rounded,
                color: active ? colors.primary : colors.textSecondary,
              ),
              onPressed: busy ? null : onPlay,
            ),
            if (onDownload != null)
              IconButton(
                tooltip: downloadTooltip,
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.download_rounded,
                  size: 20,
                  color: colors.textSecondary,
                ),
                onPressed: busy ? null : onDownload,
              ),
          ],
        ),
      ),
    );
  }
}
