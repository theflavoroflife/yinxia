// ignore_for_file: avoid_print
// 一次性探针：对着正在跑的 yinxiad 用真的 mDNS 发现查一轮。
// 跑法（app/ 下）：dart run tool/mdns_probe.dart
import 'package:yinxia/features/sync/mdns_discovery.dart';

Future<void> main() async {
  final found = await discoverSyncServers(timeout: const Duration(seconds: 3));
  print('found ${found.length}');
  for (final s in found) {
    print(
        '  ${s.label}  v${s.version}  tls=${s.tls}  ${s.baseUrl}  fp=${s.fingerprint.substring(0, s.fingerprint.length < 23 ? s.fingerprint.length : 23)}');
  }
}
