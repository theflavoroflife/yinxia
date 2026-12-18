// 远程音乐源定时自动扫描的网页占位实现。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'remote_scan_scheduler.dart';

final remoteScanSchedulerProvider =
    Provider<RemoteScanScheduler?>((ref) => null);
