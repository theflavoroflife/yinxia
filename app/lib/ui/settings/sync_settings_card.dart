// 设置页的多端同步卡（design.md §6.7、§6.8、§19.14）。
//
// 三种模式（§19.2 #24）：关闭 / 网盘同步（投递箱）/ 自建 yinxiad 服务器。
// 网盘同步：没加入同步库 → 「启用同步」向导（sync_wizard.dart）；已加入 →
// 本机名称、上次同步、各同步位置的状态、设备列表、播放记录开关、退出 / 重新创建 /
// 清理旧同步数据（mailbox_cleanup.dart）；退出之后留下的目录在这里清理。
// yinxiad 的配对 UI 收在「高级」里（展开后是原来的那一套）：卡顶上只有「关闭 /
// 网盘同步」两档，在「高级」里配对上了就按 yinxiad 走（§19.16 阶段 6）。
// AppConfig 是可变对象、provider 不会自己重建，所以配对 / 解除 / 切模式 / 创建、
// 加入或退出同步库之后都要 invalidate（providers.dart 文件头）；本卡自己
// setState 刷新。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart';
import '../../core/models/sync.dart' show SyncPeer;
import '../../features/sources/remote_scan_scheduler_provider.dart'
    show remoteScanSchedulerProvider;
import '../../features/sync/data/sync_server.dart';
import '../../features/sync/mailbox_cleanup.dart';
import '../../features/sync/mailbox_engine.dart';
import '../../features/sync/mailbox_locations.dart';
import '../../features/sync/mailbox_peer_hint.dart';
import '../../features/sync/mdns_discovery.dart';
import '../../features/sync/providers.dart';
import '../theme/theme.dart';
import 'sync_wizard.dart';

/// 「多端同步」卡。
class SyncSettingsCard extends ConsumerStatefulWidget {
  const SyncSettingsCard({super.key, this.onOpenSources});

  /// 向导里一个存储账号都没有时，用户点「去连接存储账号」：设置页切到音乐源页。
  /// 为 null（单独 pump 这张卡的用例）时什么也不做。
  final VoidCallback? onOpenSources;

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
  // 网盘模式那一半的「本机名称」，和配对那行各用一个，免得两个 TextField 共用控制器。
  late final TextEditingController _mailboxName;
  late final ExpansibleController _advanced;
  // ExpansionTile 只在第一次 build 时读 initiallyExpanded，所以存成 final。
  late final bool _advancedInitiallyExpanded;
  bool _busy = false;

  /// mDNS 发现（design.md §6.8）：没配对时自动找一轮，也可以手动刷新。
  List<DiscoveredServer>? _found;
  bool _discovering = false;

  /// 正在监听 rounds 的引擎（引擎随配置失效重建，监听要跟着换）。
  MailboxEngine? _listened;

  /// 设备列表里被隐藏的那些默认不显示。
  bool _showHiddenPeers = false;

  /// 「高级」里面的内容自己的页存储（原因见 [_advancedSection]）。
  final _advancedBodyStorage = PageStorageBucket();

  @override
  void initState() {
    super.initState();
    final config = ref.read(appConfigProvider);
    _server = TextEditingController(text: config.syncServer);
    _code = TextEditingController();
    _deviceName = TextEditingController(text: config.syncDeviceName);
    _mailboxName = TextEditingController(text: config.syncDeviceName);
    _mailboxName.addListener(_onNameChanged);
    // 已配对 yinxiad 的直接展开「高级」；其余收着。
    _advanced = ExpansibleController();
    _advancedInitiallyExpanded =
        config.syncMode == SyncMode.yinxiad || config.syncToken.isNotEmpty;
    // 没配对、而且「高级」是展开的，先找一轮（2 秒窗口，不挡界面）。
    if (config.syncToken.isEmpty && _advancedInitiallyExpanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _discover();
      });
    }
  }

  @override
  void dispose() {
    _listened?.rounds.removeListener(_onRound);
    _server.dispose();
    _code.dispose();
    _deviceName.dispose();
    _mailboxName.removeListener(_onNameChanged);
    _mailboxName.dispose();
    _advanced.dispose();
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
      _toast(yxTr('同步失败：{error}', {'error': e}));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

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
            Text(
                _discovering
                    ? context.tr('正在局域网里找服务器…')
                    : context.tr('发现的同步服务器'),
                style: secondary),
            const Spacer(),
            IconButton(
              icon: _discovering
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh, size: 18),
              tooltip: context.tr('重新找'),
              onPressed: _discovering ? null : _discover,
            ),
          ],
        ),
        if (found != null && found.isEmpty)
          Text(context.tr('没找到。确认 NAS 上的 yinxiad 在跑（没加 --no-mdns），或者手填地址。'),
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
                s.tls ? 'HTTPS' : context.tr('HTTP（明文）'),
                if (s.fingerprint.isNotEmpty)
                  // 指纹只露前三组，够和 NAS 终端上的对一眼。
                  context.tr('指纹 {fp}…',
                      {'fp': s.fingerprint.split(':').take(3).join(':')}),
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

  // —— 切模式 / 让同步相关的 provider 重建 ——

  /// 配对 / 解除配对 / 切模式 / 创建、加入或退出同步库之后调：AppConfig 是
  /// 可变对象，盯着它的 provider 不会自己重建。
  void _refreshConnection() {
    final container = ProviderScope.containerOf(context, listen: false);
    container.invalidate(syncServerProvider);
    container.invalidate(syncEngineProvider);
    container.invalidate(mailboxEngineProvider);
    container.invalidate(mailboxPeersProvider);
    container.invalidate(mailboxAllLocationsProvider);
    container.invalidate(mailboxSetUpProvider);
    container.invalidate(mailboxLeftBehindProvider);
    container.invalidate(syncSchedulerProvider);
  }

  Future<void> _setMode(SyncMode next) async {
    final config = _config;
    if (next == config.syncMode) return;
    config.syncMode = next;
    await config.save();
    _refreshConnection();
    // 改用自建的 yinxiad 服务器（入口在「高级」里，两档选择里没有它）：把那一套展开。
    if (next == SyncMode.yinxiad && !_advanced.isExpanded) _advanced.expand();
    if (mounted) setState(() {});
  }

  // —— yinxiad 配对（原设置卡的那一套）——

  Future<void> _saveServer() async {
    final config = _config;
    await _run(() async {
      config.syncServer = _server.text.trim();
      config.syncDeviceName = _deviceName.text.trim();
      await config.save();
      _refreshConnection();
      _toast(yxTr('已保存'));
    });
  }

  Future<void> _pair() async {
    final code = _code.text.trim();
    if (code.isEmpty) {
      _toast(context.tr('先填 NAS 上显示的 6 位配对码'));
      return;
    }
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
      // 配对上了就按 yinxiad 走（从「网盘同步」点进「高级」来配对的也算）。
      if (config.syncMode != SyncMode.yinxiad) {
        config.syncMode = SyncMode.yinxiad;
      }
      await config.save();
      _refreshConnection();
      if (!mounted) return;
      _code.clear();
      setState(() {});
      _toast(context.tr('已配对。点「立即同步」把收藏和歌单同步过来。'));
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
    final config = _config;
    await _run(() async {
      await engine?.unpair();
      if (config.syncMode == SyncMode.yinxiad) config.syncMode = SyncMode.off;
      await config.save();
      _refreshConnection();
      if (!mounted) return;
      setState(() {});
      _toast(context.tr('已解除配对。本机的收藏和歌单保留。'));
    });
  }

  /// 已配对、模式却是关闭或网盘同步时，「改用这台服务器同步」。
  Future<void> _useServer() => _setMode(SyncMode.yinxiad);

  // —— 网盘同步 ——

  Future<void> _startWizard({bool recreate = false}) async {
    final result = await showDialog<SyncWizardResult>(
      context: context,
      builder: (_) => SyncWizard(recreate: recreate),
    );
    if (!mounted || result == null) return;
    if (result.openSources) {
      widget.onOpenSources?.call();
      return;
    }
    if (!result.done) return;
    _refreshConnection();
    setState(() {});
    _toast(result.note ??
        (recreate
            ? context.tr('已重新创建同步库。以前那个同步库的数据还留在同步位置上，要删就用「清理旧同步数据」。')
            : context.tr('同步已启用，5 秒后做第一轮同步。')));
  }

  // —— 清理旧同步数据（design.md §19.10.3 / §19.14）——

  /// 扫一遍 → 列给用户看 → 确认后删。「清理旧同步数据」（已加入）和「清理本机
  /// 留下的同步数据」（退出之后）走的是同一条。只有扫描和删除期间显示忙：
  /// 对话框开着的时候不占着忙状态（不然卡片上的转圈在对话框后面一直转）。
  Future<void> _cleanupOld() async {
    if (_busy) return;
    setState(() => _busy = true);
    final CleanupPlan plan;
    try {
      plan = await ref.read(mailboxCleanupProvider).scan();
    } on Object catch (e) {
      _toast(yxTr('清理失败：{error}', {'error': e}));
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    if (plan.isEmpty) {
      // 各处都检查过了、确实没有：退出同步留下的那点东西不用再提。
      await _run(() async {
        if (plan.skipped.isEmpty) {
          await _markLeftoverCleaned();
          _refreshConnection();
        }
        _toast(plan.skipped.isEmpty
            ? yxTr('没有找到可以清理的旧同步数据')
            : yxTr('没有找到可以清理的旧同步数据；{skipped}', {
                'skipped': plan.skipped.map((s) => s.text).join(yxTr('，')),
              }));
      });
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => _cleanupDialog(plan, dialogContext),
    );
    if (confirmed != true) return;
    await _run(() async {
      final report = await ref.read(mailboxCleanupProvider).run(plan);
      // 有位置没检查到的先不记「清理过」：本机的目录可能就在那里。
      if (report.clean && plan.skipped.isEmpty) await _markLeftoverCleaned();
      _refreshConnection();
      if (!mounted) return;
      setState(() {});
      _toast(_cleanupSummary(report, plan));
    });
  }

  Future<void> _markLeftoverCleaned() async {
    if (_config.syncLeftoverCleaned) return;
    _config.syncLeftoverCleaned = true;
    await _config.save();
  }

  Widget _cleanupDialog(CleanupPlan plan, BuildContext dialogContext) {
    final colors = YxColors.of(dialogContext);
    final secondary = TextStyle(color: colors.textSecondary);
    // 一个同步位置一行。
    final byLocation = <String, List<CleanupTarget>>{};
    for (final t in plan.targets) {
      byLocation.putIfAbsent(t.displayName, () => []).add(t);
    }
    String line(String name, List<CleanupTarget> targets) {
      final old =
          targets.where((t) => t.kind == CleanupTargetKind.oldLibrary).toList();
      final own = targets
          .where((t) => t.kind == CleanupTargetKind.ownDeviceDirs)
          .length;
      final devices = old.fold(0, (n, t) => n + t.deviceCount);
      final parts = [
        if (old.isNotEmpty)
          old.length > 1
              ? dialogContext.tr('以前的同步库 {count} 个（{devices} 台设备的数据）',
                  {'count': old.length, 'devices': devices})
              : dialogContext
                  .tr('以前的同步库（{devices} 台设备的数据）', {'devices': devices}),
        if (own > 0)
          own > 1
              ? dialogContext.tr('本机自己的目录 {count} 个', {'count': own})
              : dialogContext.tr('本机自己的目录'),
      ];
      return dialogContext.tr('「{name}」：{detail}', {
        'name': name,
        'detail': parts.join(dialogContext.tr('，')),
      });
    }

    return AlertDialog(
      title: Text(dialogContext.tr('清理旧同步数据？')),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(dialogContext.tr('下面这些会从同步位置上删掉，删了没法恢复。')),
              const SizedBox(height: 8),
              for (final e in byLocation.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(line(e.key, e.value), style: secondary),
                ),
              for (final s in plan.skipped) Text(s.text, style: secondary),
              if (plan.targets
                  .any((t) => t.kind == CleanupTargetKind.oldLibrary)) ...[
                const SizedBox(height: 8),
                Text(dialogContext.tr('还在用以前那个同步库的设备要重新加入现在的同步库。'),
                    style: TextStyle(color: colors.danger)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: Text(dialogContext.tr('取消')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(dialogContext.tr('清理')),
        ),
      ],
    );
  }

  String _cleanupSummary(CleanupReport report, CleanupPlan plan) => [
        report.deleted > 0
            ? context.tr('已删掉 {count} 个目录', {'count': report.deleted})
            : context.tr('没有删掉任何目录'),
        for (final f in report.failed) f.text,
        for (final s in plan.skipped) s.text,
      ].join(context.tr('；'));

  Future<void> _mailboxSyncNow() async {
    final engine = ref.read(mailboxEngineProvider);
    if (engine == null) return;
    await _run(() async {
      final report = await engine.syncOnce();
      if (!mounted) return;
      setState(() {});
      _toast(report.summary());
    });
  }

  Future<void> _saveMailboxName() async {
    final config = _config;
    config.syncDeviceName = _mailboxName.text;
    await config.save();
    if (mounted) setState(() {});
  }

  void _onNameChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _hidePeer(SyncPeer peer, bool hidden) async {
    await ref.read(mailboxRepositoryProvider).hidePeer(peer.deviceId, hidden);
    ref.invalidate(mailboxPeersProvider);
  }

  Future<void> _removePeerCloud(SyncPeer peer) async {
    final label = peer.name.isEmpty ? context.tr('未命名设备') : peer.name;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(dialogContext.tr('清理旧设备数据？')),
        content: Text(dialogContext.tr(
          '将从同步位置删除「{name}」的同步目录，并在本机隐藏该设备。已同步到本机的收藏与歌单不受影响；若该设备仍在使用，下次同步会自动重建。',
          {'name': label},
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(dialogContext.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(dialogContext.tr('删除')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(() async {
      final report =
          await ref.read(mailboxCleanupProvider).removePeer(peer.deviceId);
      ref.invalidate(mailboxPeersProvider);
      if (!mounted) return;
      _toast(report.failed.isEmpty
          ? context.tr('已清理「{name}」的云端同步目录', {'name': label})
          : _cleanupSummary(
              report, const CleanupPlan(targets: [], skipped: [])));
    });
  }

  Future<void> _leave() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(dialogContext.tr('退出同步？')),
        content: Text(dialogContext
            .tr('本机不再和这个同步库交换数据。收藏、歌单和播放记录都留在本机；同步位置上的文件不动，其他设备照常用。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(dialogContext.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(dialogContext.tr('退出')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _run(() async {
      await ref.read(mailboxSetupProvider).leave();
      _refreshConnection();
      if (!mounted) return;
      setState(() {});
      _toast(context.tr('已退出同步'));
    });
  }

  Future<void> _setShareHistory(bool value) async {
    _config.syncShareHistory = value;
    await _config.save();
    // 下一轮按新开关发布；有要发的东西就 10 秒内跑一轮。
    ref.read(syncTriggerProvider).bump();
    if (mounted) setState(() {});
  }

  /// 引擎每跑完一轮：刷新「上次同步 / 各位置状态」，顺便重取设备列表。
  /// 定时跑的那几轮卡片本来不会重建，所以要监听。
  void _trackEngine(MailboxEngine? engine) {
    if (identical(engine, _listened)) return;
    _listened?.rounds.removeListener(_onRound);
    _listened = engine;
    engine?.rounds.addListener(_onRound);
  }

  void _onRound() {
    if (!mounted) return;
    setState(() {});
    ref.invalidate(mailboxPeersProvider);
    // 账号可能在别的页面上增删过：位置读得到读不到要按现状算。
    ref.invalidate(mailboxAllLocationsProvider);
  }

  // —— 自动同步（两种模式共用）——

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

  Future<void> _setRemoteAutoScan(bool value) async {
    _config.remoteAutoScan = value;
    await _config.save();
    ref.invalidate(remoteScanSchedulerProvider);
    if (mounted) setState(() {});
  }

  Future<void> _setRemoteAutoScanMinutes(int? value) async {
    if (value == null) return;
    _config.remoteAutoScanMinutes = value;
    await _config.save();
    ref.invalidate(remoteScanSchedulerProvider);
    if (mounted) setState(() {});
  }

  Future<void> _scanRemoteNow() async {
    final scheduler = ref.read(remoteScanSchedulerProvider);
    if (scheduler == null) return;
    if (scheduler.isScanning) {
      _toast(context.tr('正在扫描远程文件夹，请稍候…'));
      return;
    }
    await _run(() async {
      final summary = await scheduler.tick();
      if (!mounted) return;
      setState(() {});
      if (summary.skipped) {
        _toast(context.tr('还没有可扫描的远程文件夹，请先在「音乐源」里添加文件夹'));
      } else if (summary.scannedRoots == 0 && summary.failedRoots > 0) {
        _toast(context.tr('远程扫描失败，请到「音乐源」检查网络或授权状态'));
      } else {
        _toast(context.tr(
          '已扫描 {roots} 个远程目录：新增 {added} 首，更新 {updated} 首',
          {
            'roots': summary.scannedRoots,
            'added': summary.added,
            'updated': summary.updated,
          },
        ));
      }
    });
  }

  /// 指纹只露前 4 组，够和 NAS 终端上的那串对一眼。
  String _shortFingerprint(String fp) {
    final groups = fp.split(':');
    return groups.length <= 4 ? fp : '${groups.take(4).join(':')}…';
  }

  String _lastSyncText(int ms) {
    if (ms == 0) return context.tr('从未同步');
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final sameDay =
        t.year == now.year && t.month == now.month && t.day == now.day;
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    return sameDay
        ? context.tr('今天 {time}', {'time': '$hh:$mm'})
        : '${t.year}-${t.month}-${t.day} $hh:$mm';
  }

  static String _platformLabel(BuildContext context, String platform) =>
      switch (platform) {
        'windows' => 'Windows',
        'android' => 'Android',
        'linux' => 'Linux',
        'macos' => 'macOS',
        'ios' => 'iOS',
        '' => context.tr('未知平台'),
        _ => platform,
      };

  static IconData _platformIcon(String platform) => switch (platform) {
        'android' || 'ios' => Icons.smartphone_outlined,
        _ => Icons.desktop_windows_outlined,
      };

  @override
  Widget build(BuildContext context) {
    // 壳已经 watch 着它；这里再 watch 一次是为了用例只 pump 这张卡时调度器
    // 也能起来（test/ui/settings_page_test.dart 的自动同步那条）。
    ref.watch(syncSchedulerProvider);
    final config = _config;
    final mode = config.syncMode;
    _trackEngine(ref.watch(mailboxEngineProvider));
    final setUp = ref.watch(mailboxSetUpProvider);
    final colors = YxColors.of(context);
    final secondary = TextStyle(color: colors.textSecondary);
    final yellow = _listened?.unreachable == true;
    return Card(
      // 所有同步位置连着几轮都连不上：整卡变黄（§19.2 的黄色状态）。
      color: yellow ? colors.warning.withValues(alpha: 0.14) : null,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.tr('多端同步'),
                style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              switch (mode) {
                SyncMode.off => context.tr(
                    '收藏、歌单和播放记录可以在各设备间保持一致。用「网盘同步」放在自己的 NAS / 网盘上，不经过第三方服务器；自建了 yinxiad 的在「高级」里配对。'),
                SyncMode.mailbox =>
                  context.tr('加密的同步数据放在你勾选的网盘 / NAS 上，各设备经它交换。'),
                SyncMode.yinxiad =>
                  context.tr('正在经自建的 yinxiad 服务器同步。地址、配对和「立即同步」都在下面「高级」里。'),
              },
              style: secondary,
            ),
            const SizedBox(height: 12),
            SegmentedButton<SyncMode>(
              // 只有「关闭」和「网盘同步」两档：自建的 yinxiad 服务器收在下面的
              // 「高级」里，配对上了就是它，这时两档都不选中。
              segments: [
                ButtonSegment(
                    value: SyncMode.off, label: Text(context.tr('关闭'))),
                ButtonSegment(
                    value: SyncMode.mailbox,
                    label: Text(context.tr('网盘同步')),
                    icon: const Icon(Icons.cloud_outlined, size: 18)),
              ],
              selected: mode == SyncMode.yinxiad ? const <SyncMode>{} : {mode},
              emptySelectionAllowed: true,
              // 再点一下已经选中的那一档会报「空选」：模式不变。
              onSelectionChanged: (selection) =>
                  _setMode(selection.isEmpty ? mode : selection.first),
            ),
            const SizedBox(height: 12),
            if (mode == SyncMode.mailbox)
              if (setUp.isLoading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: LinearProgressIndicator(minHeight: 2),
                )
              else
                _mailboxBody(setUp.valueOrNull ?? false, secondary),
            // 没在同步库里（关着，或者网盘模式还没加入）：本机退出时留下的目录
            // 在这里给清理的入口。
            if (!(mode == SyncMode.mailbox && setUp.valueOrNull == true))
              _leftBehindSection(secondary),
            _advancedSection(secondary),
          ],
        ),
      ),
    );
  }

  /// 退出同步之后，本机在各同步位置上还留着自己的目录（不删的话其他设备的
  /// 列表里会一直列着本机）：一句说明 + 清理的入口。
  Widget _leftBehindSection(TextStyle secondary) {
    final leftBehind =
        ref.watch(mailboxLeftBehindProvider).valueOrNull ?? false;
    if (!leftBehind) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(context.tr('本机在同步位置上还留着自己的同步数据，其他设备的列表里还会显示本机。'),
              style: secondary),
          TextButton.icon(
            style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            onPressed: _busy ? null : _cleanupOld,
            icon: const Icon(Icons.delete_sweep_outlined, size: 18),
            label: Text(context.tr('清理本机留下的同步数据')),
          ),
        ],
      ),
    );
  }

  /// 网盘模式那一半：没加入同步库 → 一句说明 + 「启用同步」；已加入 → 状态。
  Widget _mailboxBody(bool setUp, TextStyle secondary) {
    final config = _config;
    final colors = YxColors.of(context);
    if (!setUp) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(context.tr('选一处或几处网盘 / NAS 放同步数据；每台设备用同一个口令加入。'),
              style: secondary),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _busy ? null : () => _startWizard(),
            icon: const Icon(Icons.cloud_sync_outlined, size: 18),
            label: Text(context.tr('启用同步')),
          ),
        ],
      );
    }
    final engine = _listened;
    final report = engine?.lastReport;
    final nameDirty = _mailboxName.text.trim() != config.syncDeviceName &&
        _mailboxName.text.trim().isNotEmpty;
    Widget buildSyncControls(String? stage) {
      final syncing = _busy || stage != null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 200,
                    child: TextField(
                      controller: _mailboxName,
                      enabled: !syncing,
                      decoration: InputDecoration(
                          labelText: context.tr('本机名称'), isDense: true),
                      onSubmitted: (_) {
                        if (nameDirty) _saveMailboxName();
                      },
                    ),
                  ),
                  if (nameDirty) ...[
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: syncing ? null : _saveMailboxName,
                      child: Text(context.tr('保存')),
                    ),
                  ],
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                      context.tr('上次同步：{time}',
                          {'time': _lastSyncText(config.syncLastSyncAt)}),
                      style: secondary),
                  FilledButton.icon(
                    onPressed: syncing ? null : _mailboxSyncNow,
                    icon: syncing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.sync, size: 18),
                    label: Text(context.tr('立即同步')),
                  ),
                ],
              ),
            ],
          ),
          if (stage != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(stage, style: TextStyle(color: colors.link)),
            ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (engine != null)
          ValueListenableBuilder<String?>(
            valueListenable: engine.progress,
            builder: (context, stage, _) => buildSyncControls(stage),
          )
        else
          buildSyncControls(null),
        const SizedBox(height: 8),
        if (engine?.unreachable == true)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(context.tr('所有同步位置都连不上好几轮了。检查网络，或到「音乐源」里看看账号是否需要重新授权。'),
                style: TextStyle(color: colors.danger)),
          ),
        if (report == null)
          Text(context.tr('还没同步过。开着自动同步的话，启动后 5 秒跑第一轮。'), style: secondary)
        else if (report.locations.isEmpty)
          Text(context.tr('还没有同步位置。到「音乐源」里把一个账号设为「用作同步位置」。'), style: secondary)
        else
          for (final loc in report.locations)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                        loc.ok
                            ? Icons.check_circle_outline
                            : Icons.error_outline,
                        size: 16,
                        color: loc.ok ? colors.link : colors.danger),
                  ),
                  const SizedBox(width: 6),
                  Text(loc.displayName),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      loc.ok
                          ? context.tr('正常')
                          : context
                              .tr('连不上：{error}', {'error': loc.error ?? ''}),
                      style: secondary,
                    ),
                  ),
                ],
              ),
            ),
        const SizedBox(height: 4),
        _peersSection(secondary),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text(context.tr('本机播放记录不上传')),
          subtitle:
              Text(context.tr('关着时播放历史和进度也会同步到其他设备；本机照常记。'), style: secondary),
          value: !config.syncShareHistory,
          onChanged: _setShareHistory,
        ),
        _autoSyncRow(),
        _remoteAutoScanRow(secondary),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (ref.watch(remoteScanSchedulerProvider) != null)
              OutlinedButton.icon(
                onPressed: _busy ? null : _scanRemoteNow,
                icon: const Icon(Icons.refresh, size: 17),
                label: Text(context.tr('扫描云端新歌')),
              ),
            OutlinedButton(
              onPressed: _busy ? null : () => _startWizard(),
              child: Text(context.tr('同步位置…')),
            ),
            TextButton(
              onPressed: _busy ? null : () => _startWizard(recreate: true),
              child: Text(context.tr('重新创建同步库')),
            ),
            TextButton(
              onPressed: _busy ? null : _cleanupOld,
              child: Text(context.tr('清理旧同步数据')),
            ),
            TextButton(
              onPressed: _busy ? null : _leave,
              child: Text(context.tr('退出同步')),
            ),
          ],
        ),
      ],
    );
  }

  /// 同步库里的其他设备（`sync.peers.list`）：名称 / 平台 / 上次出现；可以隐藏
  /// 不想再看到的（换掉的旧设备）。隐藏的收在「显示已隐藏的设备」后面。
  ///
  /// 设备只在别的同步位置上时这里给两句提醒（mailbox_peer_hint.dart，§19.14）：
  /// 某台设备所在的位置本机现在全都读不到 → 写在它那一行下面；两台设备各用
  /// 各的位置、没有交集 → 写在列表前面。
  Widget _peersSection(TextStyle secondary) {
    final colors = YxColors.of(context);
    // 「这个位置本机现在读得到吗」要看账号的现状和上一轮的账；账号还没取到时
    // 先不提示。
    final accounts = ref.watch(mailboxAllLocationsProvider).valueOrNull ??
        const <SyncLocation>[];
    final report = _listened?.lastReport;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    return ref.watch(mailboxPeersProvider).when(
          data: (peers) {
            final hidden = peers.where((p) => p.hidden).toList();
            final visible = peers.where((p) => !p.hidden).toList();
            final showHidden = _showHiddenPeers ? hidden : const <SyncPeer>[];
            final split =
                splitLocationsHint(peers, accounts: accounts, nowMs: nowMs);
            final warning = TextStyle(color: colors.warning);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(context.tr('其他设备'),
                    style: Theme.of(context).textTheme.bodySmall),
                if (peers.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                        context.tr('还没有看到其他设备。在另一台设备上用同一个同步库启用同步后，这里会列出来。'),
                        style: secondary),
                  ),
                if (split != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(split, style: warning),
                  ),
                for (final p in [...visible, ...showHidden])
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(_platformIcon(p.platform),
                        size: 18, color: colors.textSecondary),
                    title: Text(p.name.isEmpty ? context.tr('未命名设备') : p.name),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          p.hidden
                              ? context.tr('{platform} · 上次出现 {seen} · 已隐藏', {
                                  'platform':
                                      _platformLabel(context, p.platform),
                                  'seen': p.lastSeenAt == 0
                                      ? context.tr('还没出现过')
                                      : _lastSyncText(p.lastSeenAt),
                                })
                              : context.tr('{platform} · 上次出现 {seen}', {
                                  'platform':
                                      _platformLabel(context, p.platform),
                                  'seen': p.lastSeenAt == 0
                                      ? context.tr('还没出现过')
                                      : _lastSyncText(p.lastSeenAt),
                                }),
                          style: secondary,
                        ),
                        if (peerLocationHint(p,
                                accounts: accounts,
                                lastReport: report,
                                nowMs: nowMs)
                            case final hint?)
                          Text(hint, style: warning),
                      ],
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: p.hidden
                              ? context.tr('取消隐藏')
                              : context.tr('不再显示这台设备'),
                          icon: Icon(
                              p.hidden
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                              size: 18),
                          onPressed:
                              _busy ? null : () => _hidePeer(p, !p.hidden),
                        ),
                        IconButton(
                          tooltip: context.tr('清理云端同步目录'),
                          icon: const Icon(Icons.delete_outline, size: 18),
                          onPressed: _busy ? null : () => _removePeerCloud(p),
                        ),
                      ],
                    ),
                  ),
                if (hidden.isNotEmpty)
                  TextButton(
                    style: TextButton.styleFrom(
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    onPressed: () =>
                        setState(() => _showHiddenPeers = !_showHiddenPeers),
                    child: Text(_showHiddenPeers
                        ? context.tr('收起已隐藏的设备')
                        : context
                            .tr('显示已隐藏的设备（{count}）', {'count': hidden.length})),
                  ),
              ],
            );
          },
          loading: () => const SizedBox.shrink(),
          error: (_, __) => Text(context.tr('设备列表读取失败'),
              style: TextStyle(color: colors.danger)),
        );
  }

  Widget _autoSyncRow() {
    final config = _config;
    // 当前值不在常用档里（老配置 / 夹过的）也要有一项，不然 Dropdown 会断言。
    final items = {
      ...const [5, 15, 30, 60, 180, 1440],
      config.syncAutoSyncMinutes
    }.toList()
      ..sort();
    String labelFor(int m) {
      if (m == 1440) return context.tr('每天一次');
      if (m >= 60 && m % 60 == 0) {
        return context.tr('每 {hours} 小时', {'hours': m ~/ 60});
      }
      return context.tr('每 {minutes} 分钟', {'minutes': m});
    }

    return Row(
      children: [
        Expanded(
          child: Text(
            context.tr('自动同步'),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 8),
        DropdownButton<int>(
          value: config.syncAutoSyncMinutes,
          onChanged: _busy ? null : _setAutoSyncMinutes,
          items: [
            for (final m in items)
              DropdownMenuItem(value: m, child: Text(labelFor(m))),
          ],
        ),
        const SizedBox(width: 8),
        Switch(
          value: config.syncAutoSync,
          onChanged: _busy ? null : _setAutoSync,
        ),
      ],
    );
  }

  Widget _remoteAutoScanRow(TextStyle secondary) {
    final config = _config;
    final items = {
      ...const [30, 60, 180, 360, 720, 1440],
      config.remoteAutoScanMinutes,
    }.toList()
      ..sort();
    String labelFor(int m) {
      if (m == 1440) return context.tr('每天一次');
      if (m >= 60 && m % 60 == 0) {
        return context.tr('每 {hours} 小时', {'hours': m ~/ 60});
      }
      return context.tr('每 {minutes} 分钟', {'minutes': m});
    }

    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.tr('自动扫描云端新增歌曲'),
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  context.tr('定期增量扫描 Google Drive 等远程文件夹（仅拉取标签，不下载音频）'),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: secondary.color),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          DropdownButton<int>(
            value: config.remoteAutoScanMinutes,
            onChanged: _busy ? null : _setRemoteAutoScanMinutes,
            items: [
              for (final m in items)
                DropdownMenuItem(value: m, child: Text(labelFor(m))),
            ],
          ),
          const SizedBox(width: 8),
          Switch(
            value: config.remoteAutoScan,
            onChanged: _busy ? null : _setRemoteAutoScan,
          ),
        ],
      ),
    );
  }

  /// 「高级（自建 yinxiad 服务器）」：展开后是原来的配对 UI（§6.7 / §6.8）。
  Widget _advancedSection(TextStyle secondary) {
    final config = _config;
    final paired = config.syncToken.isNotEmpty;
    final body = <Widget>[
      Row(
        children: [
          Expanded(
            child: TextField(
              controller: _server,
              enabled: !paired && !_busy,
              decoration: InputDecoration(
                labelText: context.tr('服务器地址（如 http://nas:8720）'),
                isDense: true,
              ),
            ),
          ),
          if (!paired) ...[
            const SizedBox(width: 8),
            FilledButton(
              onPressed: _busy ? null : _saveServer,
              child: Text(context.tr('保存')),
            ),
          ],
        ],
      ),
      if (!paired) ...[
        const SizedBox(height: 12),
        _discoveryList(secondary),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 120,
              child: TextField(
                controller: _code,
                enabled: !_busy,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                    labelText: context.tr('配对码'), isDense: true),
              ),
            ),
            SizedBox(
              width: 160,
              child: TextField(
                controller: _deviceName,
                enabled: !_busy,
                decoration: InputDecoration(
                    labelText: context.tr('本机名称'), isDense: true),
              ),
            ),
            FilledButton.icon(
              onPressed: _busy ? null : _pair,
              icon: const Icon(Icons.link, size: 18),
              label: Text(context.tr('配对')),
            ),
          ],
        ),
      ] else ...[
        const SizedBox(height: 12),
        // 配对还在、但模式不是 yinxiad（在两档里选了别的）：说明现状，给一个改回来的
        // 入口——不然只能解除配对再配一次。
        if (config.syncMode != SyncMode.yinxiad) ...[
          Text(context.tr('已经和这台服务器配对，但现在没有经它同步。'), style: secondary),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              onPressed: _busy ? null : _useServer,
              child: Text(context.tr('改用这台服务器同步')),
            ),
          ),
          const SizedBox(height: 12),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _busy ? null : _syncNow,
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync, size: 18),
              label: Text(context.tr('立即同步')),
            ),
            OutlinedButton(
              onPressed: _busy ? null : _unpair,
              child: Text(context.tr('解除配对')),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _autoSyncRow(),
      ],
    ];
    return ExpansionTile(
      // Expansible 会把「展没展开」按「到 PageStorage 为止的 key 链」写进页存储，
      // 而设置页的 ListView 带 PageStorageKey('settings-overview')，链永远非空：
      // 展开一次之后，同一条链上的输入框（里面每个 TextField 的内部滚动条）会把
      // 这个 bool 当滚动位置读出来直接崩（settings_page_test 的配对用例抓到的）。
      // 所以这里给折叠块自己的 key，并让里面的内容用独立的页存储。
      key: const PageStorageKey('sync-advanced'),
      controller: _advanced,
      initiallyExpanded: _advancedInitiallyExpanded,
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(top: 4),
      shape: const Border(),
      collapsedShape: const Border(),
      onExpansionChanged: (open) {
        // 展开时没配对就找一轮服务器。
        if (open && _found == null && !paired) _discover();
      },
      title: Text(context.tr('高级（自建 yinxiad 服务器）'),
          style: Theme.of(context).textTheme.bodyMedium),
      subtitle: paired
          ? Text([
              config.syncMode == SyncMode.yinxiad
                  ? context.tr('已配对 · 上次同步：{time}',
                      {'time': _lastSyncText(config.syncLastSyncAt)})
                  : context.tr('已配对，当前没有经它同步 · 上次同步：{time}',
                      {'time': _lastSyncText(config.syncLastSyncAt)}),
              if (config.syncFingerprint.isNotEmpty)
                context.tr('证书指纹 {fp}（和 NAS 终端打的对得上就对）',
                    {'fp': _shortFingerprint(config.syncFingerprint)}),
            ].join('\n'))
          : Text(context.tr('自己搭了 yinxiad 的在这里配对；没有服务器用上面的「网盘同步」。'),
              style: secondary),
      children: [
        PageStorage(
          bucket: _advancedBodyStorage,
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch, children: body),
        ),
      ],
    );
  }
}
