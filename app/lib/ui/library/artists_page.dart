// §7.2 的「艺术家」页：列表（艺术家名 + 专辑数/歌曲数/总时长），点进
// 详情看全部曲目（artist_detail_page.dart，按专辑分组）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../features/library/providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import 'artist_detail_page.dart';

class ArtistsPage extends ConsumerWidget {
  const ArtistsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final artists = ref.watch(artistsProvider);
    return AsyncSectionView(
      async: artists,
      onRetry: () => ref.invalidate(artistsProvider),
      data: (context) {
        final page = artists.requireValue;
        if (page.isEmpty) {
          return Center(
            child: Text(context.tr('还没有艺术家'),
                style: TextStyle(color: YxColors.of(context).textSecondary)),
          );
        }
        return ListView.builder(
          itemExtent: 56,
          padding: const EdgeInsets.symmetric(vertical: 8),
          itemCount: page.items.length,
          itemBuilder: (context, i) {
            final a = page.items[i];
            final name = a.artist.isEmpty ? context.tr('未知艺术家') : a.artist;
            return ListTile(
              leading: CircleAvatar(
                backgroundColor:
                    Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Text(
                  name.characters.first.toUpperCase(),
                  style: const TextStyle(fontSize: 16),
                ),
              ),
              title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                context.tr(
                  '{albums} 张专辑 · {tracks} 首 · 共 {duration}',
                  {
                    'albums': a.albumCount,
                    'tracks': a.trackCount,
                    'duration': formatDuration(a.durationMs),
                  },
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: YxColors.of(context).textSecondary),
              ),
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => ArtistDetailPage(artist: a),
              )),
            );
          },
        );
      },
    );
  }
}
