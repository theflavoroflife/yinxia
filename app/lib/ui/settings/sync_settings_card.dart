// 设置页的多端同步卡（design.md §6.7、§6.8）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart';
import '../../features/sync/data/sync_server.dart';
import '../../features/sync/mdns_discovery.dart';
import '../../features/sync/providers.dart';
import '../theme/theme.dart';

/// 「同步」（design.md §6.7）：收藏 / 歌单经局域网里的 yinxiad 在各设备间同步。
/// 没配对时：服务器地址 + 配对码 + 设备名；配对后：状态行 + 立即同步 / 解除配对。
/// AppConfig 是可变对象、provider 不会自己重建，所以配对 / 解除之后要
/// invalidate（providers.dart 文件头）；本卡自己 setState 刷新。
class SyncSettingsCard extends ConsumerStatefulWidget {
  const SyncSettingsCard({super.key});

  @override
  ConsumerState<SyncSettingsCard> createState() => _SyncSettingsCardState();
}

class _SyncSettingsCardState extends ConsumerState<SyncSettingsCard> {
  // 在 initState 里建，不用 late final 的惰性初始化：配对态下设备名那个框
  // 根本不 build，惰性字段到 dispose 时才第一次求值，那时 ref 已经不能用了
  // （设置页用例里炸过 "Cannot use ref after the widget was disposed"）。
  late final TextEditingController _server;
  late final TextEditingController _code;
  late final TextEditingController _deviceName;
  bool _busy = false;

  /// mDNS 发现（design.md §6.8）：没配对时自动找一轮，也可以手动刷新。
  List<DiscoveredServer>? _found;
  bool _discovering = false;

  Future<void> _discover() async {
    setState(() {
      _discovering = true;
      _found = null;
    });
    List<DiscoveredServer> found;
    try {
      found = await ref.read(syncDiscoveryProvider)();
    } on Object {
      // 没有多播路由 / 权限：当成没找到，手填地址照旧。
      found = const [];
    }
    if (!mounted) return;
    setState(() {
      _discovering = false;
      _found = found;
    });
  }

  /// 「发现的同步服务器」：一行刷新按钮 + 列表；点一条把地址填进上面的框。
  Widget _discoveryList(TextStyle secondary) {
    final found = _found;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(_discovering ? '正在局域网里找服务器…' : '发现的同步服务器', style: secondary),
            const Spacer(),
            IconButton(
              icon: _discovering
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh, size: 18),
              tooltip: '重新找',
              onPressed: _discovering ? null : _discover,
            ),
          ],
        ),
        if (found != null && found.isEmpty)
          Text('没找到。确认 NAS 上的 yinxiad 在跑（没加 --no-mdns），或者手填地址。',
              style: secondary),
        for (final s in found ?? const <DiscoveredServer>[])
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(s.tls ? Icons.lock_outline : Icons.lock_open_outlined,
                size: 18, color: YxColors.of(context).textSecondary),
            title: Text(s.label, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              [
                s.version.isEmpty ? '' : 'v${s.version}',
                s.tls ? 'HTTPS' : 'HTTP（明文）',
                if (s.fingerprint.isNotEmpty)
                  // 指纹只露前三组，够和 NAS 终端上的对一眼。
                  '指纹 ${s.fingerprint.split(':').take(3).join(':')}…',
              ].where((e) => e.isNotEmpty).join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: secondary,
            ),
            onTap: () => setState(() {
              _server.text = s.baseUrl;
            }),
          ),
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    final config = ref.read(appConfigProvider);
    _server = TextEditingController(text: config.syncServer);
    _code = TextEditingController();
    _deviceName = TextEditingController(text: config.syncDeviceName);
    // 没配对就先找一轮（2 秒窗口，不挡界面）。
    if (config.syncToken.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _discover();
      });
    }
  }

  @override
  void dispose() {
    _server.dispose();
    _code.dispose();
    _deviceName.dispose();
    super.dispose();
  }

  AppConfig get _config => ref.read(appConfigProvider);

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _run(Future<void> Function() op) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await op();
    } on SyncServerException catch (e) {
      _toast(e.message);
    } on Object catch (e) {
      _toast('同步失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveServer() async {
    final container = ProviderScope.containerOf(context, listen: false);
    final config = _config;
    await _run(() async {
      config.syncServer = _server.text.trim();
      config.syncDeviceName = _deviceName.text.trim();
      await config.save();
      _refreshConnection(container);
      _toast('已保存');
    });
  }

  Future<void> _pair() async {
    final code = _code.text.trim();
    if (code.isEmpty) {
      _toast('先填 NAS 上显示的 6 位配对码');
      return;
    }
    final container = ProviderScope.containerOf(context, listen: false);
    final config = _config;
    final url = _server.text.trim();
    final deviceName = _deviceName.text.trim();
    final serverFactory = ref.read(syncServerFactoryProvider);
    await _run(() async {
      final server = serverFactory(url);
      final PairingResult r;
      try {
        r = await server.pair(code, deviceName);
      } finally {
        if (server is HttpSyncServer) server.close();
      }
      config.syncServer = url;
      config.syncDeviceName = deviceName;
      config.syncToken = r.token;
      config.syncFingerprint = r.fingerprint;
      await config.save();
      _refreshConnection(container);
      if (!mounted) return;
      _code.clear();
      setState(() {});
      _toast('已配对。点「立即同步」把收藏和歌单同步过来。');
    });
  }

  Future<void> _syncNow() async {
    final engine = ref.read(syncEngineProvider);
    if (engine == null) return;
    await _run(() async {
      final report = await engine.syncOnce();
      if (!mounted) return;
      setState(() {});
      _toast(report.summary());
    });
  }

  Future<void> _unpair() async {
    final engine = ref.read(syncEngineProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    await _run(() async {
      await engine?.unpair();
      _refreshConnection(container);
      if (!mounted) return;
      setState(() {});
      _toast('已解除配对。本机的收藏和歌单保留。');
    });
  }

  void _refreshConnection(ProviderContainer container) {
    container.invalidate(syncServerProvider);
    container.invalidate(syncEngineProvider);
    container.invalidate(syncSchedulerProvider);
  }

  Future<void> _setAutoSync(bool value) async {
    _config.syncAutoSync = value;
    await _config.save();
    ref.invalidate(syncSchedulerProvider);
    if (mounted) setState(() {});
  }

  Future<void> _setAutoSyncMinutes(int? value) async {
    if (value == null) return;
    _config.syncAutoSyncMinutes = value;
    await _config.save();
    ref.invalidate(syncSchedulerProvider);
    if (mounted) setState(() {});
  }

  /// 指纹只露前 4 组，够和 NAS 终端上的那串对一眼。
  String _shortFingerprint(String fp) {
    final groups = fp.split(':');
    return groups.length <= 4 ? fp : '${groups.take(4).join(':')}…';
  }

  String _lastSyncText(int ms) {
    if (ms == 0) return '从未同步';
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final sameDay =
        t.year == now.year && t.month == now.month && t.day == now.day;
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    return sameDay ? '今天 $hh:$mm' : '${t.year}-${t.month}-${t.day} $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    // 壳已经 watch 着它；这里再 watch 一次是为了用例只 pump 这张卡时调度器
    // 也能起来（test/ui/settings_page_test.dart 的自动同步那条）。
    ref.watch(syncSchedulerProvider);
    final paired = _config.syncToken.isNotEmpty;
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('多端同步', style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              paired
                  ? '已配对 · 上次同步：${_lastSyncText(_config.syncLastSyncAt)}'
                      '${_config.syncFingerprint.isEmpty ? '' : '\n证书指纹 ${_shortFingerprint(_config.syncFingerprint)}（和 NAS 终端打的对得上就对）'}'
                  : '在 NAS 上运行 yinxiad，输入它显示的配对码。收藏、歌单会在'
                      '各设备间同步；只在局域网内，不走任何第三方服务器。',
              style: secondary,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _server,
                    enabled: !paired && !_busy,
                    decoration: const InputDecoration(
                      labelText: '服务器地址（如 http://nas:8720）',
                      isDense: true,
                    ),
                  ),
                ),
                if (!paired) ...[
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _busy ? null : _saveServer,
                    child: const Text('保存'),
                  ),
                ],
              ],
            ),
            if (!paired) ...[
              const SizedBox(height: 12),
              _discoveryList(secondary),
              const SizedBox(height: 12),
              Row(
                children: [
                  SizedBox(
                    width: 120,
                    child: TextField(
                      controller: _code,
                      enabled: !_busy,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                          labelText: '配对码', isDense: true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _deviceName,
                      enabled: !_busy,
                      decoration: const InputDecoration(
                          labelText: '本机名称', isDense: true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _busy ? null : _pair,
                    icon: const Icon(Icons.link, size: 18),
                    label: const Text('配对'),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  FilledButton.icon(
                    onPressed: _busy ? null : _syncNow,
                    icon: _busy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.sync, size: 18),
                    label: const Text('立即同步'),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: _busy ? null : _unpair,
                    child: const Text('解除配对'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              // 自动同步（§6.7 补遗）：开关 + 间隔。改完 invalidate 调度器。
              Row(
                children: [
                  const Text('自动同步'),
                  const Spacer(),
                  DropdownButton<int>(
                    value: _config.syncAutoSyncMinutes,
                    onChanged: _busy ? null : _setAutoSyncMinutes,
                    items: [
                      for (final m in const [15, 30, 60, 180])
                        DropdownMenuItem(value: m, child: Text('每 $m 分钟')),
                    ],
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: _config.syncAutoSync,
                    onChanged: _busy ? null : _setAutoSync,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
