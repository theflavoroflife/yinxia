// 接力控制器的网页那一支（design.md §23.4）：网页上不做接力，恒为空。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'relay_controller.dart';

final relayControllerProvider =
    ChangeNotifierProvider<RelayController?>((ref) => null);
