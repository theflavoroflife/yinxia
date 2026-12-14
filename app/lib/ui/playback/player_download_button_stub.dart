// 网页那一支（design.md §23.4）：不下载，按钮不占地方。
import 'package:flutter/widgets.dart'
    show BuildContext, SizedBox, StatelessWidget, Widget;

import '../../core/models/track.dart';

class PlayerDownloadButton extends StatelessWidget {
  const PlayerDownloadButton({super.key, required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
