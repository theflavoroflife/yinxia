// 「随身携带」开关的网页那一支（design.md §23.4）：网页上不做，恒为一个不占
// 地方的白块。
import 'package:flutter/widgets.dart'
    show BuildContext, SizedBox, StatelessWidget, Widget;

import '../../features/playlist/providers.dart' show PlaylistTrackRow;

class CarryButton extends StatelessWidget {
  const CarryButton({
    super.key,
    required this.playlistId,
    required this.rows,
    required this.remote,
  });

  final String playlistId;
  final List<PlaylistTrackRow> rows;
  final bool remote;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
