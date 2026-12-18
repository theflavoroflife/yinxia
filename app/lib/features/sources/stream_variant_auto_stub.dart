import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/app_config.dart';
import '../../core/core_client.dart';

/// 网页端不转码，空操作。
Future<void> maybeAutoBuildStreamVariants(
  ProviderContainer container,
  String accountId,
) async {}

Future<void> maybeAutoBuildStreamVariantsDirect({
  required CoreClient core,
  required Object accounts,
  required AppConfig config,
  required String dataDir,
  required String accountId,
}) async {}
