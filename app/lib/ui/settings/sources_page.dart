// design.md §19.15：连接音乐源、选目录加入曲库并管理远程扫描。
// Google Drive 的入口三个平台都有：Windows 选 OAuth JSON 走浏览器授权，iOS 选
// 同一份 JSON、授权页由系统授权窗口弹（design.md §20.4 落地注），Android 由
// Google Play 服务弹授权页（§19.6）。页面按 AccountRepository.onDeviceGoogle /
// inAppGoogle 分叉；没有 Google Play 服务的机型不显示入口（googleDriveSupportedProvider）。
// 百度网盘（§19.5.3 落地注）两个平台同一条路：设备码授权，对话框里显示用户码、
// 系统浏览器打开授权页；应用配置（AppKey / SecretKey / 应用名）来自构建期，
// 没带的构建入口禁用并说明「此构建未配置」（§19.2 #25）。
// 网络代理（design.md §19.2 #23，FR-7.7）：页尾的「网络代理」卡片三选一，账号
// 的「⋯」菜单里有每个账号的「走代理」开关；连不上 Google 时在错误后面接一句
// 代理方面的说明。怎么判、提示怎么说都在 core/net/proxy.dart。
import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../core/models/account.dart';
import '../../core/models/library.dart';
import '../../core/net/proxy.dart';
import '../../features/library/providers.dart';
import '../../features/sources/account_repository.dart';
import '../../features/sources/gdrive_provider.dart';
import '../../features/sources/google_auth.dart';
import '../../features/sources/icloud_provider.dart';
import '../../features/sources/providers.dart';
import '../../features/sources/remote_scan_scheduler_provider.dart'
    show remoteScanSchedulerProvider;
import '../../features/sources/storage_provider.dart';
import '../../features/sources/stream_variant_auto.dart'
    show maybeAutoBuildStreamVariants;
import '../../features/sync/providers.dart';
import '../../platform/desktop_host.dart';
import '../../platform/yx_platform.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class SourcesPage extends ConsumerStatefulWidget {
  const SourcesPage({super.key, required this.onBack});

  final VoidCallback onBack;
  @override
  ConsumerState<SourcesPage> createState() => _SourcesPageState();
}

class _SourcesPageState extends ConsumerState<SourcesPage> {
  String? _scanning;
  String? _scanMessage;
  bool _googleBusy = false;
  String? _googleError;
  bool _baiduBusy = false;

  void _notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// 连不上时的错误说明（FR-7.7）：Google 的连接在网络层面失败（offline /
  /// protocol）时，在后面接一句代理方面的说明——没开「走代理」、代理地址填错、
  /// 或者已经经过代理了还连不上。授权类的失败和代理无关，原样返回。
  /// [useProxy] 是这个账号有没有开「走代理」（新连接的账号按缺省算：走）。
  String _describe(Object error, {bool google = false, bool useProxy = true}) {
    final message = '$error';
    if (!google || error is! StorageException) return message;
    if (error.code != StorageErrorCode.offline &&
        error.code != StorageErrorCode.protocol) {
      return message;
    }
    final hint = ref
        .read(accountRepositoryProvider)
        .googleOfflineHint(useProxy: useProxy);
    return hint == null ? message : '$message\n$hint';
  }

  /// Google Drive 的入口在 Windows / Android / iOS 均露出（统一走桌面 OAuth JSON +
  /// PKCE，Android 走系统浏览器，不再依赖 Google Play 服务）。
  bool _googleSupported() =>
      ref.watch(googleDriveSupportedProvider).valueOrNull ??
      (YxPlatform.isWindows || YxPlatform.isAndroid || YxPlatform.isIOS);

  Future<void> _connect() async {
    final repo = ref.read(accountRepositoryProvider);
    final saved = await showDialog<bool>(
        context: context, builder: (_) => _ConnectDialog(repo));
    if (saved == true && mounted) ref.invalidate(storageAccountsProvider);
  }

  Future<void> _connectSynology() async {
    final repo = ref.read(accountRepositoryProvider);
    final saved = await showDialog<bool>(
        context: context, builder: (_) => _SynologyConnectDialog(repo));
    if (saved == true && mounted) {
      ref.invalidate(storageAccountsProvider);
      _notice(context.tr('群晖 NAS 已连接，可以添加音乐文件夹'));
    }
  }

  Future<void> _connectICloud() async {
    final repo = ref.read(accountRepositoryProvider);
    try {
      final picked = await ICloudDriveProvider.pickFolder();
      if (picked == null || !mounted) return;
      final added = await repo.addICloudFolder(
        bookmarkId: picked.id,
        displayName: picked.name,
      );
      if (!mounted) return;
      ref.invalidate(storageAccountsProvider);
      ref.invalidate(libraryRootsProvider);
      _notice(context.tr('已添加 iCloud Drive 文件夹，正在准备扫描'));
      final roots = await ref.read(libraryRootsProvider.future);
      final root = roots.where((r) => r.id == added.rootId).firstOrNull;
      if (root != null && mounted) {
        await _scan(root);
      }
    } on Object catch (e) {
      if (mounted) _notice('$e');
    }
  }

  Future<void> _connectGoogle([StorageAccount? account]) async {
    if (_googleBusy) return;
    final repo = ref.read(accountRepositoryProvider);
    setState(() {
      _googleBusy = true;
      _googleError = null;
    });
    var step = context.tr('读取授权文件');
    Future<void> openBrowser(Uri uri) async {
      if (YxPlatform.isAndroid) {
        final opened = await ref.read(desktopHostProvider).openUrl(uri);
        if (!opened) {
          throw StorageException(
            StorageErrorCode.authRequired,
            yxTr('无法打开系统浏览器，请确认设备已安装浏览器'),
          );
        }
        return;
      }
      try {
        await const MethodChannel('yinxia/desktop')
            .invokeMethod<void>('openGoogleAuthorization', {'url': '$uri'});
      } on PlatformException catch (error) {
        final code = int.tryParse(error.message ?? '');
        throw StorageException(
            StorageErrorCode.authRequired,
            code == null
                ? yxTr('Windows 无法打开默认浏览器')
                : yxTr('Windows 无法打开默认浏览器（错误 {code}）', {'code': code}));
      }
    }

    // 授权页在 App 里的那两个平台（iOS 的系统授权窗口，或旧 GMS 模式）提示一样；
    // Windows / Android 开的是系统浏览器。
    final String notice = repo.onDeviceGoogle || repo.inAppGoogle
        ? context.tr('请在弹出的 Google 窗口中完成授权')
        : context.tr('请在浏览器中完成 Google 授权');
    try {
      if (repo.onDeviceGoogle) {
        // 兼容显式注入 GooglePlayAuth 的场景（测试或可选 GMS 路径）。
        step = account == null ? context.tr('Google 授权') : context.tr('重新授权');
        _notice(context.tr('请在弹出的 Google 窗口中完成授权'));
        await repo.connectGoogleOnDevice(reconnect: account);
      } else if (account != null &&
          await repo.hasDesktopGoogleClient(account.id)) {
        step = yxTr('重新授权');
        _notice(notice);
        await repo.reconnectGoogle(account, openBrowser);
      } else if (repo.builtInGoogleClient case final builtIn?) {
        // 构建期已通过 GitHub Secrets / dart_defines.local.json 注入桌面 OAuth
        // 客户端：直接一步拉起 Google 登录页，无需挑选或传输 .json 文件。
        step = account == null ? yxTr('Google 授权') : yxTr('重新授权');
        _notice(notice);
        await repo.connectGoogle(builtIn, openBrowser, reconnect: account);
      } else {
        if (!mounted) return;
        // 未内置客户端的开源自建包：弹出清晰引导，支持选择 JSON 文件或直接粘贴内容。
        final client = await showDialog<GoogleClient>(
          context: context,
          builder: (_) => const _GoogleOAuthClientDialog(),
        );
        if (client == null || !mounted) return;
        step = account == null ? yxTr('Google 授权') : yxTr('重新授权');
        _notice(notice);
        await repo.connectGoogle(client, openBrowser, reconnect: account);
      }
      if (mounted) {
        ref.invalidate(storageAccountsProvider);
        _notice(context.tr('Google Drive 已连接，可以添加音乐文件夹'));
      }
    } on Object catch (error) {
      final message = switch (error) {
        StorageException() =>
          _describe(error, google: true, useProxy: account?.useProxy ?? true),
        FileSystemException() => yxTr('无法读取授权文件，请检查文件是否可访问'),
        MissingPluginException() => yxTr('{step}失败（系统接口不可用）', {'step': step}),
        _ =>
          yxTr('{step}失败（{type}）', {'step': step, 'type': error.runtimeType}),
      };
      if (mounted) setState(() => _googleError = message);
      _notice(message);
    } finally {
      if (mounted) setState(() => _googleBusy = false);
    }
  }

  /// 百度网盘：弹对话框显示用户码，同时申请设备码、打开授权页、轮询到用户
  /// 确认为止（都在 _BaiduCodeDialog 里）。[account] 非空是「重新授权」。
  Future<void> _connectBaidu([StorageAccount? account]) async {
    if (_baiduBusy) return;
    final repo = ref.read(accountRepositoryProvider);
    final host = ref.read(desktopHostProvider);
    setState(() => _baiduBusy = true);
    // 失败 / 取消的提示都在对话框里，关掉就算了；只有连上了才刷新列表。
    final saved = await showDialog<bool>(
        context: context,
        builder: (_) => _BaiduCodeDialog(repo,
            reconnect: account, openBrowser: host.openUrl));
    if (!mounted) return;
    setState(() => _baiduBusy = false);
    if (saved == true) {
      ref.invalidate(storageAccountsProvider);
      _notice(context.tr('百度网盘已连接，可以添加音乐文件夹'));
    }
  }

  /// 远程根扫描 / 添加失败时的说明：Google Drive 的根在网络层面失败时带上
  /// 代理方面的提示（按它所属账号的「走代理」开关）。
  String _describeRoot(Object error, LibraryRoot root) {
    final account = ref
        .read(storageAccountsProvider)
        .valueOrNull
        ?.where((a) => a.id == root.accountId)
        .firstOrNull;
    return _describe(error,
        google: root.kind == 'gdrive', useProxy: account?.useProxy ?? true);
  }

  Future<void> _addFolder(StorageAccount account) async {
    final accounts = ref.read(accountRepositoryProvider);
    final library = ref.read(libraryRepositoryProvider);
    try {
      final provider = await accounts.providerFor(account.id);
      if (!mounted) return;
      final folder = await showDialog<({String path, String? locator})>(
          context: context,
          builder: (_) => _FolderDialog(provider,
              appName: account.kind == 'baidu'
                  ? account.config['appName'] as String?
                  : null));
      if (folder == null || !mounted) return;
      final id = await accounts.addFolder(account, folder.path,
          locator: folder.locator);
      if (!mounted) return;
      ref.invalidate(libraryRootsProvider);
      final root = (await library.roots()).firstWhere((root) => root.id == id);
      if (mounted) await _scan(root);
    } on Object catch (e) {
      final message = e is StorageException &&
              e.code == StorageErrorCode.notFound &&
              account.kind == 'gdrive'
          ? yxTr('此 Google 账号无法打开该文件夹，请确认链接指向文件夹且该账号有访问权限')
          : yxTr('添加文件夹失败：{error}', {
              'error': _describe(e,
                  google: account.kind == 'gdrive', useProxy: account.useProxy),
            });
      if (mounted) setState(() => _scanMessage = message);
      _notice(message);
    }
  }

  Future<void> _scan(LibraryRoot root) async {
    final account = root.accountId;
    if (account == null || _scanning != null) return;
    final scheduler = ref.read(remoteScanSchedulerProvider);
    if (scheduler != null && scheduler.isScanning) {
      _notice(context.tr('正在后台自动扫描远程文件夹，请稍候再试'));
      return;
    }
    Future<void> run() => _scanSingleRoot(root, account);
    if (scheduler != null) {
      final ran = await scheduler.runExclusive(() async {
        await run();
        return true;
      });
      if (ran == null) {
        _notice(yxTr('正在后台自动扫描远程文件夹，请稍候再试'));
      }
    } else {
      await run();
    }
  }

  Future<void> _scanAll(List<LibraryRoot> roots) async {
    if (_scanning != null) return;
    final targets = roots
        .where((r) =>
            r.isRemote &&
            r.enabled &&
            r.state == 'ready' &&
            r.accountId != null)
        .toList(growable: false);
    if (targets.isEmpty) return;
    final scheduler = ref.read(remoteScanSchedulerProvider);
    if (scheduler != null && scheduler.isScanning) {
      _notice(context.tr('正在后台自动扫描远程文件夹，请稍候再试'));
      return;
    }
    Future<void> run() async {
      for (final root in targets) {
        if (!mounted) break;
        await _scanSingleRoot(root, root.accountId!);
      }
    }

    if (scheduler != null) {
      final ran = await scheduler.runExclusive(() async {
        await run();
        return true;
      });
      if (ran == null) {
        _notice(yxTr('正在后台自动扫描远程文件夹，请稍候再试'));
      }
    } else {
      await run();
    }
  }

  Future<void> _scanSingleRoot(LibraryRoot root, String account) async {
    final accounts = ref.read(accountRepositoryProvider);
    final scanner = ref.read(remoteScannerProvider.future);
    final name = root.displayName ?? root.path;
    setState(() {
      _scanning = root.id;
      _scanMessage = yxTr('正在扫描「{name}」：已发现 {audioFiles} 首音频（{folders} 个目录）…', {
        'name': name,
        'audioFiles': 0,
        'folders': 0,
      });
    });
    try {
      final provider = await accounts.providerFor(account);
      var lastPaint = DateTime.fromMillisecondsSinceEpoch(0);
      final result = await (await scanner).scan(
        root,
        provider,
        onProgress: (p) {
          if (!mounted) return;
          final now = DateTime.now();
          final isStageEnd = p.stage == 'probe' && p.parsed == p.totalToParse;
          if (!isStageEnd &&
              now.difference(lastPaint) < const Duration(milliseconds: 120)) {
            return;
          }
          lastPaint = now;
          final text = switch (p.stage) {
            'probe' => yxTr('正在解析「{name}」：{parsed}/{total} 首…', {
                'name': name,
                'parsed': p.parsed,
                'total': p.totalToParse,
              }),
            'covers' => yxTr('正在拉取「{name}」目录封面…', {'name': name}),
            _ => yxTr('正在扫描「{name}」：已发现 {audioFiles} 首音频（{folders} 个目录）…', {
                'name': name,
                'audioFiles': p.audioFiles,
                'folders': p.folders,
              }),
          };
          setState(() => _scanMessage = text);
        },
      );
      if (result['state'] == 'done') {
        final config = ref.read(appConfigProvider);
        config.remoteLastAutoScanAt = DateTime.now().millisecondsSinceEpoch;
        unawaited(config.save().catchError((Object _) {}));
        final added = (result['added'] as num?)?.toInt() ?? 0;
        final updated = (result['updated'] as num?)?.toInt() ?? 0;
        final removed = (result['removed'] as num?)?.toInt() ?? 0;
        if (added > 0 || updated > 0 || removed > 0) {
          ref.read(syncTriggerProvider).bump();
        }
        if (root.kind == 'gdrive' && mounted) {
          final container = ProviderScope.containerOf(context, listen: false);
          unawaited(maybeAutoBuildStreamVariants(container, account));
        }
      }
      final message = switch (result['state']) {
        'cancelled' => yxTr('扫描已取消'),
        'done' when result['audioFiles'] == 0 => yxTr(
            '「{name}」扫描完成，浏览了 {folders} 个子目录、{files} 个文件，没有找到支持的音频文件',
            {
              'name': name,
              'folders': result['folders'],
              'files': result['files'],
            },
          ),
        'done' => yxTr(
            '「{name}」扫描完成，找到 {audioFiles} 个音频文件，新增 {added} 首，更新 {updated} 首',
            {
              'name': name,
              'audioFiles': result['audioFiles'],
              'added': result['added'],
              'updated': result['updated'],
            },
          ),
        _ => yxTr('扫描未完成，可重新扫描'),
      };
      // 百度网盘的下载接口对非会员限速（design.md §19.5.3）：直接播放大概率
      // 卡，先说一声，让人走「缓存到本机」。
      final hint = root.kind == 'baidu' &&
              result['state'] == 'done' &&
              result['audioFiles'] != 0
          ? yxTr('。百度网盘非会员下载限速，直接播放可能卡顿，建议先缓存到本机')
          : '';
      if (mounted) setState(() => _scanMessage = '$message$hint');
      _notice('$message$hint');
    } on Object catch (e) {
      final message = yxTr('扫描失败：{error}', {'error': _describeRoot(e, root)});
      if (mounted) setState(() => _scanMessage = message);
      _notice(message);
    } finally {
      if (mounted) {
        setState(() => _scanning = null);
        ref.invalidate(libraryRootsProvider);
      }
    }
  }

  Future<void> _remove(StorageAccount account) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.tr('移除「{name}」？', {'name': account.displayName})),
        content: Text(context.tr('已入库的曲目会保留。重新授权后可以恢复播放。')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.tr('移除'))),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(accountRepositoryProvider).remove(account.id);
    } on Object catch (e) {
      _notice(yxTr('移除失败：{error}', {'error': e}));
    } finally {
      if (mounted) {
        ref.invalidate(storageAccountsProvider);
        ref.invalidate(libraryRootsProvider);
      }
    }
  }

  /// 「用作同步位置」开关（design.md §19.14）。位置变了，引擎（它拿到的位置
  /// 列表是建的时候取的）要重建；新勾的位置要尽快发一轮。
  Future<void> _setUseForSync(StorageAccount account, bool value) async {
    try {
      await ref.read(accountRepositoryProvider).setUseForSync(account, value);
    } on Object catch (e) {
      _notice(yxTr('设置失败：{error}', {'error': e}));
      return;
    }
    if (!mounted) return;
    ref.invalidate(storageAccountsProvider);
    ref.invalidate(mailboxEngineProvider);
    ref.invalidate(mailboxPeersProvider);
    ref.invalidate(syncSchedulerProvider);
    if (value) ref.read(syncTriggerProvider).bump();
    _notice(value
        ? context.tr('「{name}」已设为同步位置', {'name': account.displayName})
        : context.tr('「{name}」不再用作同步位置', {'name': account.displayName}));
  }

  /// 「走代理」开关（design.md §19.2 #23，FR-7.7）：这个账号的连接走不走全局
  /// 设置里的代理。仓库丢掉这个账号缓存的连接池，之后新建的连接按新设置走；
  /// 正在进行的请求（比如正在播的这个账号上的歌）会断，和重新授权一样。
  /// 同步引擎手里可能还拿着旧的连接池，位置列表相关的几个 provider 一并重建。
  Future<void> _setUseProxy(StorageAccount account, bool value) async {
    try {
      await ref.read(accountRepositoryProvider).setUseProxy(account, value);
    } on Object catch (e) {
      _notice(yxTr('设置失败：{error}', {'error': e}));
      return;
    }
    if (!mounted) return;
    ref.invalidate(storageAccountsProvider);
    ref.invalidate(mailboxEngineProvider);
    ref.invalidate(mailboxPeersProvider);
    ref.invalidate(syncSchedulerProvider);
    _notice(value
        ? context.tr('「{name}」的连接将经过网络代理', {'name': account.displayName})
        : context.tr('「{name}」的连接不再经过网络代理', {'name': account.displayName}));
  }

  Future<void> _removeFolder(LibraryRoot root) async {
    final name = _folderName(context, root);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.tr('移除「{name}」？', {'name': name})),
        content: Text(context.tr('将此文件夹及其中的 {count} 首曲目移出音乐库。云端文件仍会保留。',
            {'count': root.trackCount})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.tr('移除文件夹'))),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref
          .read(libraryRepositoryProvider)
          .removeRoot(root.id, deleteTracks: true);
      if (mounted) ref.invalidate(libraryRootsProvider);
    } on Object catch (error) {
      _notice(yxTr('移除文件夹失败：{error}', {'error': error}));
    }
  }

  Future<void> _setRemoteAutoScan(bool value) async {
    final config = ref.read(appConfigProvider);
    config.remoteAutoScan = value;
    await config.save();
    ref.invalidate(remoteScanSchedulerProvider);
    if (mounted) setState(() {});
  }

  Future<void> _setRemoteAutoScanMinutes(int? value) async {
    if (value == null) return;
    final config = ref.read(appConfigProvider);
    config.remoteAutoScanMinutes = value;
    await config.save();
    ref.invalidate(remoteScanSchedulerProvider);
    if (mounted) setState(() {});
  }

  String _formatScanTime(int ms) {
    if (ms <= 0) return context.tr('尚未扫描');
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

  Widget _remoteAutoScanRow(List<LibraryRoot> remote, bool bgScanning) {
    final config = ref.read(appConfigProvider);
    final colors = YxColors.of(context);
    var latestMs = config.remoteLastAutoScanAt;
    for (final r in remote) {
      if (r.lastScanAt > latestMs) latestMs = r.lastScanAt;
    }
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
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(context.tr('自动扫描新增音乐')),
                const SizedBox(height: 2),
                Text(
                  bgScanning
                      ? context.tr('正在后台自动增量扫描远程文件夹…')
                      : context.tr(
                          '定期增量检查远程目录的新增与删除歌曲（仅拉取标签，不下载音频） · 上次扫描：{time}',
                          {'time': _formatScanTime(latestMs)},
                        ),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          DropdownButton<int>(
            value: config.remoteAutoScanMinutes,
            onChanged: _scanning != null ? null : _setRemoteAutoScanMinutes,
            items: [
              for (final m in items)
                DropdownMenuItem(value: m, child: Text(labelFor(m))),
            ],
          ),
          const SizedBox(width: 8),
          Switch(
            value: config.remoteAutoScan,
            onChanged: _scanning != null ? null : _setRemoteAutoScan,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final accounts = ref.watch(storageAccountsProvider);
    final roots = ref.watch(libraryRootsProvider);
    final baiduConfigured = ref.watch(baiduSupportedProvider);
    final scheduler = ref.watch(remoteScanSchedulerProvider);
    final colors = YxColors.of(context);
    final textTheme = Theme.of(context).textTheme;
    final linked = accounts.valueOrNull ?? const <StorageAccount>[];
    final remote = _dedupeRemoteRoots(
      (roots.valueOrNull ?? const <LibraryRoot>[])
          .where((root) => root.isRemote)
          .toList(growable: false),
    );
    final accountById = {for (final account in linked) account.id: account};
    return ListView(
      key: const PageStorageKey('settings-music-sources'),
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 28),
      children: [
        Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1080),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    IconButton(
                      tooltip: context.tr('返回设置'),
                      onPressed: widget.onBack,
                      icon: const Icon(Icons.arrow_back),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                        child: Text(context.tr('音乐源'),
                            style: textTheme.titleLarge)),
                  ],
                ),
                const SizedBox(height: 8),
                Text(context.tr('连接云盘或 NAS，把远程文件夹里的歌曲加入音乐库。'),
                    style: textTheme.bodyMedium
                        ?.copyWith(color: colors.textSecondary)),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    if (_googleSupported())
                      FilledButton.icon(
                        onPressed: _googleBusy ? null : () => _connectGoogle(),
                        icon: const Icon(Icons.cloud_outlined, size: 18),
                        label: Text(_googleBusy
                            ? context.tr('等待 Google 授权…')
                            : context.tr('连接 Google Drive')),
                      ),
                    OutlinedButton.icon(
                      onPressed: _connectSynology,
                      icon: const Icon(Icons.dns_rounded, size: 18),
                      label: Text(context.tr('连接群晖')),
                    ),
                    if (ICloudDriveProvider.supported)
                      OutlinedButton.icon(
                        onPressed: _connectICloud,
                        icon: const Icon(Icons.cloud_done_outlined, size: 18),
                        label: Text(context.tr('连接 iCloud Drive')),
                      ),
                    OutlinedButton.icon(
                      onPressed: _connect,
                      icon: const Icon(Icons.dns_outlined, size: 18),
                      label: Text(context.tr('连接 WebDAV')),
                    ),
                    OutlinedButton.icon(
                      onPressed: baiduConfigured && !_baiduBusy
                          ? () => _connectBaidu()
                          : null,
                      icon: const Icon(Icons.folder_special_outlined, size: 18),
                      label: Text(_baiduBusy
                          ? context.tr('等待百度网盘授权…')
                          : context.tr('连接百度网盘')),
                    ),
                  ],
                ),
                if (!baiduConfigured)
                  _SourceNotice(
                      message: context.tr(
                          '此构建未配置百度网盘应用（AppKey / SecretKey），无法连接百度网盘。构建时请带上 dart_defines.local.json。')),
                if (_googleError case final message?)
                  _SourceNotice(message: message, error: true),
                const SizedBox(height: 24),
                _SourceSection(
                  title: context.tr('存储账号'),
                  child: AsyncSectionView(
                    async: accounts,
                    onRetry: () => ref.invalidate(storageAccountsProvider),
                    data: (_) => linked.isEmpty
                        ? _SourceEmpty(
                            icon: Icons.cloud_outlined,
                            message: context.tr('还没有连接存储账号。'),
                          )
                        : Column(children: [
                            for (var i = 0; i < linked.length; i++) ...[
                              if (i > 0) const Divider(height: 1),
                              _accountRow(linked[i]),
                            ],
                          ]),
                  ),
                ),
                const SizedBox(height: 20),
                ValueListenableBuilder<bool>(
                  valueListenable: scheduler?.busy ?? _idleScanNotifier,
                  builder: (context, schedulerBusy, _) {
                    final bgScanning = schedulerBusy && _scanning == null;
                    final hasReadyRemote = remote.any((r) =>
                        r.enabled && r.state == 'ready' && r.accountId != null);
                    return _SourceSection(
                      title: context.tr('远程文件夹'),
                      trailing: hasReadyRemote
                          ? OutlinedButton.icon(
                              onPressed: _scanning == null && !bgScanning
                                  ? () => _scanAll(remote)
                                  : null,
                              icon: bgScanning
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2),
                                    )
                                  : const Icon(Icons.refresh, size: 17),
                              label: Text(bgScanning
                                  ? context.tr('正在自动扫描…')
                                  : context.tr('全部重新扫描')),
                            )
                          : null,
                      child: AsyncSectionView(
                        async: roots,
                        onRetry: () => ref.invalidate(libraryRootsProvider),
                        data: (_) => Column(
                          children: [
                            if (remote.isEmpty)
                              _SourceEmpty(
                                icon: Icons.folder_outlined,
                                message: context.tr('连接账号后，点「添加文件夹」选择要扫描的目录。'),
                              )
                            else
                              for (var i = 0; i < remote.length; i++) ...[
                                if (i > 0) const Divider(height: 1),
                                _folderRow(
                                  remote[i],
                                  accountById[remote[i].accountId],
                                  bgScanning: bgScanning,
                                ),
                              ],
                            if (remote.isNotEmpty) ...[
                              const Divider(height: 1),
                              _remoteAutoScanRow(remote, bgScanning),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
                if (_scanMessage case final message?)
                  _SourceNotice(message: message),
                const SizedBox(height: 20),
                _SourceSection(
                    title: context.tr('网络代理'),
                    child: const Padding(
                        padding: EdgeInsets.symmetric(vertical: 4),
                        child: _ProxySettings())),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _accountRow(StorageAccount account) {
    final google = account.kind == 'gdrive';
    final baidu = account.kind == 'baidu';
    final synology = account.kind == 'synology';
    final icloud = account.kind == 'icloud';
    // 百度账号能看的只有应用目录 /apps/<应用名>，当「地址」显示给用户。
    final endpoint = google
        ? account.identity
        : baidu
            ? '/apps/${account.config['appName']}'
            : synology
                ? '${account.config['qcId']}'
                : icloud
                    ? account.displayName
                    : account.config['baseUrl'] as String? ?? '';
    final enabled = _scanning == null && !_googleBusy && !_baiduBusy;
    return LayoutBuilder(builder: (context, constraints) {
      final add = enabled ? () => _addFolder(account) : null;
      return ListTile(
        leading: _SourceIcon(
            icon: google
                ? Icons.cloud_outlined
                : baidu
                    ? Icons.folder_special_outlined
                    : synology
                        ? Icons.dns_rounded
                        : icloud
                            ? Icons.cloud_done_outlined
                            : Icons.dns_outlined),
        title: Text(account.displayName,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
            [
              _sourceLabel(context, account.kind),
              if (endpoint.isNotEmpty) endpoint
            ].join(' · '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (constraints.maxWidth >= 530)
              OutlinedButton.icon(
                onPressed: add,
                icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                label: Text(context.tr('添加文件夹')),
              )
            else
              IconButton(
                tooltip: context.tr('添加文件夹'),
                onPressed: add,
                icon: const Icon(Icons.create_new_folder_outlined),
              ),
            PopupMenuButton<String>(
              tooltip: context.tr('账号操作'),
              enabled: enabled,
              onSelected: (value) {
                if (value == 'reauth') {
                  if (baidu) {
                    _connectBaidu(account);
                  } else {
                    _connectGoogle(account);
                  }
                } else if (value == 'remove') {
                  _remove(account);
                } else if (value == 'sync') {
                  _setUseForSync(account, !account.useForSync);
                } else if (value == 'proxy') {
                  _setUseProxy(account, !account.useProxy);
                }
              },
              itemBuilder: (menuContext) => [
                if ((_googleSupported() && google) || baidu)
                  PopupMenuItem(
                      value: 'reauth', child: Text(menuContext.tr('重新授权'))),
                // 「走代理」（design.md §19.2 #23，FR-7.7）：走不走按全局的
                // 「网络代理」设置；Google Drive 缺省走，其余缺省不走。
                PopupMenuItem(
                  value: 'proxy',
                  child: Text(account.useProxy
                      ? menuContext.tr('不经代理（直连）')
                      : menuContext.tr('走代理')),
                ),
                // 「用作同步位置」（design.md §19.14）。群晖 QuickConnect 是只读
                // 音乐源，iCloud 书签仅限本机 iOS，都不支持作为跨平台同步位置。
                if (!synology && !icloud)
                  PopupMenuItem(
                    value: 'sync',
                    child: Text(account.useForSync
                        ? menuContext.tr('不再用作同步位置')
                        : menuContext.tr('用作同步位置')),
                  ),
                PopupMenuItem(
                    value: 'remove', child: Text(menuContext.tr('移除账号'))),
              ],
            ),
          ],
        ),
      );
    });
  }

  Widget _folderRow(
    LibraryRoot root,
    StorageAccount? account, {
    bool bgScanning = false,
  }) {
    final scanning = _scanning == root.id;
    final busy = _scanning != null || bgScanning;
    final status = switch (root.state) {
      'needs_auth' => context.tr('待授权'),
      'removed_elsewhere' => context.tr('来源已移除'),
      _ when !root.enabled => context.tr('已停用'),
      _ when scanning => context.tr('正在扫描'),
      _ when root.lastScanAt == 0 => context.tr('尚未扫描'),
      _ => null,
    };
    final VoidCallback? onScanAction = scanning
        ? () => ref.read(libraryRepositoryProvider).cancelScan()
        : !busy && root.state == 'ready' && root.enabled
            ? () => _scan(root)
            : null;
    final scanLabel = scanning ? context.tr('取消扫描') : context.tr('重新扫描');
    final scanIcon = scanning ? Icons.stop_circle_outlined : Icons.refresh;
    return LayoutBuilder(builder: (context, constraints) {
      return ListTile(
        leading: const _SourceIcon(icon: Icons.folder_outlined),
        title: Text(_folderName(context, root),
            maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
            [
              _sourceLabel(context, root.kind),
              if (account != null) account.displayName,
              context.tr('{count} 首', {'count': root.trackCount}),
              if (status != null) status,
            ].join(' · '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (constraints.maxWidth >= 530)
              OutlinedButton.icon(
                onPressed: onScanAction,
                icon: Icon(scanIcon, size: 17),
                label: Text(scanLabel),
              )
            else
              IconButton(
                tooltip: scanLabel,
                icon: Icon(scanIcon),
                onPressed: onScanAction,
              ),
            PopupMenuButton<String>(
              tooltip: context.tr('文件夹操作'),
              enabled: !busy,
              onSelected: (_) => _removeFolder(root),
              itemBuilder: (menuContext) => [
                PopupMenuItem(
                    value: 'remove', child: Text(menuContext.tr('移除文件夹'))),
              ],
            ),
          ],
        ),
      );
    });
  }
}

final _idleScanNotifier = ValueNotifier<bool>(false);

String _sourceLabel(BuildContext context, String kind) => switch (kind) {
      'gdrive' => 'Google Drive',
      'webdav' => 'WebDAV',
      'synology' => context.tr('群晖 NAS'),
      'icloud' => 'iCloud Drive',
      'baidu' => context.tr('百度网盘'),
      _ => context.tr('远程音乐源'),
    };

String _folderName(BuildContext context, LibraryRoot root) {
  final name = root.displayName;
  if (name != null && name.isNotEmpty) return name;
  final locator = root.locator;
  return root.kind == 'webdav' && locator != null && locator.isNotEmpty
      ? locator.split('/').last
      : _sourceLabel(context, root.kind);
}

class _SourceSection extends StatelessWidget {
  const _SourceSection({
    required this.title,
    required this.child,
    this.trailing,
  });
  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(title,
                      style: Theme.of(context).textTheme.titleMedium),
                ),
                if (trailing != null) trailing!,
              ],
            ),
          ),
          Card(margin: EdgeInsets.zero, child: child),
        ],
      );
}

class _SourceIcon extends StatelessWidget {
  const _SourceIcon({required this.icon});
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.fill,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SizedBox.square(
        dimension: 38,
        child: Icon(icon, color: colors.textSecondary, size: 20),
      ),
    );
  }
}

class _SourceEmpty extends StatelessWidget {
  const _SourceEmpty({required this.icon, required this.message});
  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: _SourceIcon(icon: icon),
        title: Text(message),
      );
}

class _SourceNotice extends StatelessWidget {
  const _SourceNotice({required this.message, this.error = false});
  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(error ? Icons.error_outline : Icons.info_outline,
              size: 18, color: error ? colors.danger : colors.textSecondary),
          const SizedBox(width: 8),
          Expanded(child: SelectableText(message)),
        ],
      ),
    );
  }
}

/// 「网络代理」卡片（design.md §19.2 #23，FR-7.7）：三选一，手动模式下多一个
/// 地址和「保存」。AppConfig 是可变对象、appConfigProvider 不会因为改了它而
/// 重建（见 settings_page.dart 文件头），所以改完自己 setState。
///
/// 地址框是明文：里面可能有代理的用户名密码，但遮起来就没法改，和「连接
/// WebDAV」对话框的服务器地址一样处理。
class _ProxySettings extends ConsumerStatefulWidget {
  const _ProxySettings();

  @override
  ConsumerState<_ProxySettings> createState() => _ProxySettingsState();
}

class _ProxySettingsState extends ConsumerState<_ProxySettings> {
  /// 协议名 → （标题，说明）。「跟随系统」只有 Windows 上真读得到系统代理。
  (String, String) _modeLabel(BuildContext context, ProxyMode mode) =>
      switch (mode) {
        ProxyMode.system => (
            context.tr('跟随系统'),
            YxPlatform.isWindows
                ? context.tr('用 Windows「设置 → 网络和 Internet → 代理」里的那个；系统代理没打开时直连')
                : context.tr('这台设备读不到系统代理，选它等于直连'),
          ),
        ProxyMode.manual => (
            context.tr('手动填写'),
            context.tr('填一个 HTTP 代理的主机和端口'),
          ),
        ProxyMode.none => (
            context.tr('不使用代理'),
            context.tr('所有音乐源都直连'),
          ),
      };

  // 在 initState 里建好：dispose 一定要用到它，而 late 字段拖到第一次用时才
  // 初始化——卡片从没进过「手动填写」就被销毁时，dispose 里那次初始化会在
  // widget 已经销毁之后才碰 ref，直接抛。
  late final TextEditingController _address;
  String? _addressError;

  @override
  void initState() {
    super.initState();
    _address = TextEditingController(
        text: ref.read(appConfigProvider).proxySettings.url);
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _setMode(ProxyMode mode) async {
    final config = ref.read(appConfigProvider);
    // 地址留着：切走再切回来不用重填。
    config.proxySettings =
        ProxySettings(mode: mode, url: config.proxySettings.url);
    await _persist();
  }

  Future<void> _saveAddress() async {
    final text = _address.text.trim();
    try {
      // 先验一遍，填错的地址不落盘。
      parseProxyAddress(text);
    } on FormatException catch (e) {
      setState(() => _addressError = e.message);
      return;
    }
    ref.read(appConfigProvider).proxySettings =
        ProxySettings(mode: ProxyMode.manual, url: text);
    await _persist(saved: true);
  }

  Future<void> _persist({bool saved = false}) async {
    try {
      await ref.read(appConfigProvider).save();
    } on Object catch (e) {
      _notice(yxTr('保存失败：{error}', {'error': e}));
      return;
    }
    if (!mounted) return;
    setState(() => _addressError = null);
    if (saved) _notice(context.tr('已保存'));
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(appConfigProvider).proxySettings;
    final status = ref.watch(accountRepositoryProvider).proxyStatus();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RadioGroup<ProxyMode>(
          groupValue: settings.mode,
          // 3.50 起 RadioListTile 的 groupValue/onChanged 弃用，改用 RadioGroup
          // 祖先统一管组（同 settings_page.dart 的 _QualityTierCard）。
          onChanged: (mode) {
            if (mode != null) _setMode(mode);
          },
          child: Column(
            children: [
              for (final mode in ProxyMode.values)
                RadioListTile<ProxyMode>(
                  value: mode,
                  title: Text(_modeLabel(context, mode).$1),
                  subtitle: Text(_modeLabel(context, mode).$2),
                  dense: true,
                ),
            ],
          ),
        ),
        if (settings.mode == ProxyMode.manual)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    controller: _address,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: context.tr('代理地址'),
                      hintText:
                          context.tr('127.0.0.1:7890 或 http://127.0.0.1:7890'),
                      helperText: context
                          .tr('只支持 HTTP 代理；可以带用户名密码（http://用户名:密码@主机:端口）'),
                      helperMaxLines: 3,
                      errorText: _addressError,
                      errorMaxLines: 3,
                    ),
                    onSubmitted: (_) => _saveAddress(),
                  ),
                ),
                const SizedBox(width: 12),
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: FilledButton(
                      onPressed: _saveAddress, child: Text(context.tr('保存'))),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: _SourceNotice(
              message: context.tr(
                  '{status}\n只对 Google 登录、Google Drive 和在账号的「⋯」菜单里打开了「走代理」的账号生效；在线歌词、发现页的音乐源和设备间同步不经过这里。',
                  {'status': status})),
        ),
      ],
    );
  }
}

class _ConnectDialog extends StatefulWidget {
  const _ConnectDialog(this.repo);
  final AccountRepository repo;
  @override
  State<_ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<_ConnectDialog> {
  final _address = TextEditingController();
  final _name = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _cleartext = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final controller in [_address, _name, _username, _password]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repo.connect(
          address: _address.text,
          name: _name.text,
          credential: (username: _username.text, password: _password.text),
          allowCleartext: _cleartext);
      if (mounted) Navigator.pop(context, true);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = context.tr('连接失败：{error}', {'error': e});
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_busy,
        child: AlertDialog(
          title: Text(context.tr('连接 WebDAV')),
          content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                  child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                      controller: _address,
                      enabled: !_busy,
                      keyboardType: TextInputType.url,
                      decoration:
                          InputDecoration(labelText: context.tr('服务器地址'))),
                  TextField(
                      controller: _name,
                      enabled: !_busy,
                      decoration:
                          InputDecoration(labelText: context.tr('名称（可选）'))),
                  TextField(
                      controller: _username,
                      enabled: !_busy,
                      decoration:
                          InputDecoration(labelText: context.tr('用户名'))),
                  TextField(
                      controller: _password,
                      enabled: !_busy,
                      obscureText: true,
                      decoration: InputDecoration(labelText: context.tr('密码'))),
                  CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _cleartext,
                      onChanged: _busy
                          ? null
                          : (value) =>
                              setState(() => _cleartext = value ?? false),
                      title: Text(context.tr('允许明文 HTTP（仅在可信网络使用）'))),
                  if (_error != null) Text(_error!),
                ],
              ))),
          actions: [
            TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: Text(context.tr('取消'))),
            FilledButton(
                onPressed: _busy ? null : _save,
                child: Text(_busy ? context.tr('正在连接…') : context.tr('连接'))),
          ],
        ),
      );
}

class _SynologyConnectDialog extends StatefulWidget {
  const _SynologyConnectDialog(this.repo);
  final AccountRepository repo;
  @override
  State<_SynologyConnectDialog> createState() => _SynologyConnectDialogState();
}

class _SynologyConnectDialogState extends State<_SynologyConnectDialog> {
  final _qcId = TextEditingController();
  final _name = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final controller in [_qcId, _name, _username, _password]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repo.connectSynology(
        quickConnectId: _qcId.text,
        displayName: _name.text,
        credential: (username: _username.text, password: _password.text),
      );
      if (mounted) Navigator.pop(context, true);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = context.tr('连接失败：{error}', {'error': e});
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_busy,
        child: AlertDialog(
          title: Text(context.tr('连接群晖')),
          content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                  child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                      controller: _qcId,
                      enabled: !_busy,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: context.tr('QuickConnect ID'),
                        hintText: context
                            .tr('例如 mynas 或 https://mynas.quickconnect.to'),
                      )),
                  TextField(
                      controller: _name,
                      enabled: !_busy,
                      decoration:
                          InputDecoration(labelText: context.tr('名称（可选）'))),
                  TextField(
                      controller: _username,
                      enabled: !_busy,
                      autocorrect: false,
                      decoration:
                          InputDecoration(labelText: context.tr('用户名'))),
                  TextField(
                      controller: _password,
                      enabled: !_busy,
                      obscureText: true,
                      onSubmitted: (_) => _busy ? null : _save(),
                      decoration: InputDecoration(labelText: context.tr('密码'))),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      context.tr('只读浏览与播放 NAS 上的音乐，不写入或修改文件。'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _error!,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error),
                      ),
                    ),
                  ],
                ],
              ))),
          actions: [
            TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: Text(context.tr('取消'))),
            FilledButton(
                onPressed: _busy ? null : _save,
                child: Text(_busy ? context.tr('正在连接…') : context.tr('连接'))),
          ],
        ),
      );
}

class _FolderDialog extends StatefulWidget {
  const _FolderDialog(this.provider, {this.appName});
  final StorageProvider provider;

  /// 百度网盘：应用目录名，用来显示路径的起点（账号根就是 /apps/<应用名>）。
  final String? appName;
  @override
  State<_FolderDialog> createState() => _FolderDialogState();
}

class _FolderDialogState extends State<_FolderDialog> {
  final _trail = <RemoteEntry>[];
  final _search = TextEditingController();
  Timer? _debounce;
  String _query = '';
  bool _fromExternalRoot = false;
  String get _path => _trail.lastOrNull?.path ?? '';
  String? get _locator => _trail.lastOrNull?.locator;
  GoogleDriveProvider? get _gdrive => widget.provider is GoogleDriveProvider
      ? widget.provider as GoogleDriveProvider
      : null;

  late Future<List<RemoteEntry>> _entries;
  Future<List<RemoteEntry>>? _otherRoots;
  Future<List<RemoteEntry>>? _searchResults;

  @override
  void initState() {
    super.initState();
    _entries = widget.provider.list(_path, dirLocator: _locator);
    _loadOtherRoots();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _loadOtherRoots() {
    final gdrive = _gdrive;
    if (gdrive == null || _trail.isNotEmpty) {
      _otherRoots = null;
      return;
    }
    // 发现「Computers / 电脑」同步目录与「与我共享」顶层目录；失败时静默降级为空，不影响 My Drive。
    _otherRoots = gdrive
        .listOtherRootFolders()
        .catchError((Object _) => const <RemoteEntry>[]);
  }

  /// 路径栏最前面那一段：Drive 是「My Drive」，百度是「我的应用数据/<应用名>」
  /// （开放平台只让看这一层），WebDAV 是服务器根。
  String _origin(BuildContext context) => switch (widget.provider.kind) {
        'gdrive' => _fromExternalRoot ? '' : 'My Drive',
        'baidu' =>
          context.tr('我的应用数据/{appName}', {'appName': widget.appName ?? ''}),
        'synology' => context.tr('群晖共享文件夹'),
        _ => '',
      };

  void _browse(void Function() move) => setState(() {
        move();
        if (_trail.isEmpty) _fromExternalRoot = false;
        _entries = widget.provider.list(_path, dirLocator: _locator);
        _loadOtherRoots();
      });

  void _enterExternalFolder(RemoteEntry dir) => setState(() {
        _debounce?.cancel();
        _search.clear();
        _query = '';
        _searchResults = null;
        _fromExternalRoot = true;
        _trail
          ..clear()
          ..add(dir);
        _entries = widget.provider.list(_path, dirLocator: _locator);
        _otherRoots = null;
      });

  void _onSearchChanged(String raw) {
    final gdrive = _gdrive;
    if (gdrive == null) return;
    _debounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _query = '';
        _searchResults = null;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 320), () {
      if (!mounted) return;
      setState(() {
        _query = trimmed;
        _searchResults = gdrive.searchFolders(trimmed);
      });
    });
  }

  void _submitSearch(String raw) {
    final gdrive = _gdrive;
    if (gdrive == null) return;
    _debounce?.cancel();
    final trimmed = raw.trim();
    setState(() {
      _query = trimmed;
      _searchResults = trimmed.isEmpty ? null : gdrive.searchFolders(trimmed);
    });
  }

  Future<void> _pasteDriveLink() async {
    final id = await showDialog<String>(
        context: context, builder: (_) => const _DriveFolderLinkDialog());
    if (id != null && mounted) {
      Navigator.pop(context, (path: '', locator: id));
    }
  }

  Widget _buildSearchBody(BuildContext context) {
    return FutureBuilder<List<RemoteEntry>>(
      future: _searchResults,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: TextButton(
              onPressed: () => _submitSearch(_query),
              child: Text(context.tr('打不开文件夹，重试')),
            ),
          );
        }
        final dirs = snapshot.requireData;
        if (dirs.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                context.tr('没有找到包含「{query}」的文件夹', {'query': _query}),
                textAlign: TextAlign.center,
              ),
            ),
          );
        }
        return ListView.builder(
          itemCount: dirs.length,
          itemBuilder: (context, i) {
            final dir = dirs[i];
            return ListTile(
              leading: const Icon(Icons.folder_outlined),
              title:
                  Text(dir.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: IconButton(
                tooltip: context.tr('添加此文件夹'),
                icon: const Icon(Icons.add_circle_outline),
                onPressed: () => Navigator.pop(
                    context, (path: dir.path, locator: dir.locator)),
              ),
              onTap: () => _enterExternalFolder(dir),
            );
          },
        );
      },
    );
  }

  Widget _buildBrowseBody(BuildContext context) {
    final isDriveRoot = _gdrive != null && _trail.isEmpty;
    return FutureBuilder<List<RemoteEntry>>(
      future: _entries,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: TextButton(
                onPressed: () => _browse(() {}),
                child: Text(context.tr('打不开文件夹，重试'))),
          );
        }
        final dirs = snapshot.requireData.where((e) => e.isDir).toList();
        if (!isDriveRoot) {
          if (dirs.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  context.tr('此文件夹下没有子文件夹，可点下方按钮直接添加。'),
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          return ListView.builder(
              itemCount: dirs.length,
              itemBuilder: (context, i) {
                final dir = dirs[i];
                return ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(dir.name),
                    onTap: () => _browse(() => _trail.add(dir)));
              });
        }
        return FutureBuilder<List<RemoteEntry>>(
          future: _otherRoots,
          builder: (context, otherSnap) {
            final otherLoading =
                otherSnap.connectionState != ConnectionState.done;
            final otherDirs = otherSnap.data ?? const <RemoteEntry>[];
            if (dirs.isEmpty && otherDirs.isEmpty) {
              if (otherLoading) {
                return const Center(child: CircularProgressIndicator());
              }
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    context.tr('没有列出文件夹。如果音乐在「电脑」或「与我共享」中，请在上方搜索名称或点下方粘贴链接。'),
                    textAlign: TextAlign.center,
                  ),
                ),
              );
            }
            return ListView(
              children: [
                if (dirs.isNotEmpty) ...[
                  for (final dir in dirs)
                    ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(dir.name),
                      onTap: () => _browse(() => _trail.add(dir)),
                    ),
                ],
                if (otherDirs.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
                    child: Text(
                      context.tr('电脑同步 / 共享文件夹'),
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
                  for (final dir in otherDirs)
                    ListTile(
                      leading: const Icon(Icons.computer_outlined),
                      title: Text(dir.name),
                      onTap: () => _enterExternalFolder(dir),
                    ),
                ] else if (otherLoading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final origin = _origin(context);
    final trailText = _trail.map((dir) => dir.name).join('/');
    final breadcrumb = origin.isEmpty ? trailText : '$origin/$trailText';
    return AlertDialog(
      title: Text(context.tr('选择远程文件夹')),
      content: SizedBox(
          width: 420,
          height: 360,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_gdrive != null) ...[
                TextField(
                  controller: _search,
                  onChanged: _onSearchChanged,
                  onSubmitted: _submitSearch,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search, size: 18),
                    hintText: context.tr('搜索文件夹（含「电脑」/ 共享目录）'),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: () {
                              _search.clear();
                              _submitSearch('');
                            },
                          ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              if (_query.isEmpty) ...[
                Text(breadcrumb, maxLines: 2, overflow: TextOverflow.ellipsis),
                if (_trail.isNotEmpty)
                  TextButton.icon(
                      onPressed: () => _browse(_trail.removeLast),
                      icon: const Icon(Icons.arrow_upward),
                      label: Text(context.tr('上一级'))),
              ],
              Expanded(
                child: _query.isNotEmpty
                    ? _buildSearchBody(context)
                    : _buildBrowseBody(context),
              ),
            ],
          )),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.tr('取消'))),
        if (widget.provider.kind == 'gdrive')
          TextButton(
              onPressed: _pasteDriveLink,
              child: Text(context.tr('粘贴 Drive 文件夹链接'))),
        if (_query.isEmpty)
          FilledButton(
              onPressed: widget.provider.kind == 'synology' && _trail.isEmpty
                  ? null
                  : () =>
                      Navigator.pop(context, (path: _path, locator: _locator)),
              child: Text(switch (widget.provider.kind) {
                'gdrive' when _trail.isEmpty => context.tr('添加整个 My Drive'),
                'baidu' when _trail.isEmpty => context.tr('添加整个应用目录'),
                'synology' when _trail.isEmpty => context.tr('请先选择共享文件夹'),
                _ => context.tr('添加当前文件夹'),
              })),
      ],
    );
  }
}

/// 百度网盘的授权对话框（design.md §19.5.3 落地注）：打开就申请设备码，把
/// 用户码显示出来、用系统浏览器打开授权页，然后轮询到用户在网页上确认为止。
/// 关掉对话框 = 取消（仓库的轮询每轮问一次 cancelled）。出错时留在对话框里
/// 给出「重试」；浏览器打不开时提示手动打开的地址。
class _BaiduCodeDialog extends StatefulWidget {
  const _BaiduCodeDialog(this.repo,
      {required this.openBrowser, this.reconnect});
  final AccountRepository repo;
  final Future<bool> Function(Uri) openBrowser;
  final StorageAccount? reconnect;

  @override
  State<_BaiduCodeDialog> createState() => _BaiduCodeDialogState();
}

class _BaiduCodeDialogState extends State<_BaiduCodeDialog> {
  String? _code;
  String? _error;
  bool _running = false;
  bool _browserFailed = false;

  static const _devicePage = 'https://openapi.baidu.com/device';

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    setState(() {
      _code = null;
      _error = null;
      _browserFailed = false;
      _running = true;
    });
    try {
      await widget.repo.connectBaidu(
        onCode: (code) {
          if (mounted) setState(() => _code = code.userCode);
        },
        openBrowser: (uri) async {
          if (!await widget.openBrowser(uri) && mounted) {
            setState(() => _browserFailed = true);
          }
        },
        cancelled: () => !mounted,
        reconnect: widget.reconnect,
      );
      if (mounted) Navigator.pop(context, true);
    } on Object catch (e) {
      // 用户关掉对话框后仓库抛的「已取消」：对话框已经没了，不用显示。
      if (!mounted) return;
      setState(() {
        _running = false;
        _error = e is StorageException
            ? e.message
            : context.tr('连接失败：{error}', {'error': e});
      });
    }
  }

  void _close() {
    Navigator.pop(context, false);
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final textTheme = Theme.of(context).textTheme;
    return AlertDialog(
      title: Text(widget.reconnect == null
          ? context.tr('连接百度网盘')
          : context.tr('重新授权百度网盘')),
      content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_code case final code?) ...[
                Text(context.tr('在打开的网页里登录百度网盘，输入下面的码并确认授权：')),
                const SizedBox(height: 12),
                Center(
                  child: SelectableText(code,
                      style: textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.bold, letterSpacing: 4)),
                ),
                const SizedBox(height: 4),
                Text(context.tr('授权码 5 分钟内有效'),
                    style: textTheme.bodySmall
                        ?.copyWith(color: colors.textSecondary)),
                if (_browserFailed)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                        context
                            .tr('没能自动打开浏览器，请手动打开 {url}', {'url': _devicePage}),
                        style: TextStyle(color: colors.danger)),
                  ),
              ] else
                Text(context.tr('正在向百度网盘申请授权码…')),
              if (_error case final message?)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(message,
                      style:
                          textTheme.bodyMedium?.copyWith(color: colors.danger)),
                ),
            ],
          )),
      actions: [
        TextButton(
            onPressed: _running ? _close : () => Navigator.pop(context),
            child: Text(_running ? context.tr('取消') : context.tr('关闭'))),
        if (!_running && _error != null)
          FilledButton(onPressed: _start, child: Text(context.tr('重试'))),
      ],
    );
  }
}

class _DriveFolderLinkDialog extends StatefulWidget {
  const _DriveFolderLinkDialog();

  @override
  State<_DriveFolderLinkDialog> createState() => _DriveFolderLinkDialogState();
}

class _DriveFolderLinkDialogState extends State<_DriveFolderLinkDialog> {
  String _link = '';
  String? _error;

  void _submit() {
    try {
      Navigator.pop(context, googleDriveFolderId(_link));
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(context.tr('从链接添加 Google Drive 文件夹')),
        content: SizedBox(
          width: 420,
          child: TextField(
            autofocus: true,
            keyboardType: TextInputType.url,
            onChanged: (value) => setState(() {
              _link = value;
              _error = null;
            }),
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: context.tr('文件夹链接'),
              hintText: 'https://drive.google.com/drive/folders/…',
              errorText: _error,
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.tr('取消'))),
          FilledButton(
              onPressed: _link.trim().isEmpty ? null : _submit,
              child: Text(context.tr('添加并扫描'))),
        ],
      );
}

/// 未内置构建期 Google OAuth 客户端时的导入对话框：支持选 `.json` 文件，或直接
/// 粘贴桌面应用 OAuth JSON 文本（手机上无需传输文件也能完成连接）。
class _GoogleOAuthClientDialog extends StatefulWidget {
  const _GoogleOAuthClientDialog();

  @override
  State<_GoogleOAuthClientDialog> createState() =>
      _GoogleOAuthClientDialogState();
}

class _GoogleOAuthClientDialogState extends State<_GoogleOAuthClientDialog> {
  String _rawJson = '';
  String? _error;
  bool _picking = false;

  Future<void> _pickFile() async {
    if (_picking) return;
    setState(() {
      _picking = true;
      _error = null;
    });
    try {
      // Android 旧机型/国产 ROM 在 EXTRA_MIME_TYPES 下常把 .json 置灰无法点选，
      // 放宽为 */*，选完后由 googleDesktopClient 严格校验内容。
      final file = await openFile(
        acceptedTypeGroups: YxPlatform.isAndroid
            ? const [
                XTypeGroup(label: 'JSON', mimeTypes: ['*/*'])
              ]
            : [googleOAuthJsonType],
      );
      if (file == null || !mounted) return;
      final content = await file.readAsString();
      if (!mounted) return;
      final client = googleDesktopClient(content);
      Navigator.pop(context, client);
    } on FormatException {
      if (mounted) {
        setState(() => _error = yxTr('请选择 Google Cloud 导出的桌面应用 OAuth JSON'));
      }
    } on FileSystemException {
      if (mounted) {
        setState(() => _error = yxTr('无法读取授权文件，请检查文件是否可访问'));
      }
    } on Object {
      if (mounted) {
        setState(() => _error = yxTr('无法读取授权文件，请检查文件是否可访问'));
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  void _submitText() {
    try {
      final client = googleDesktopClient(_rawJson.trim());
      Navigator.pop(context, client);
    } on FormatException {
      setState(() => _error = yxTr('请选择 Google Cloud 导出的桌面应用 OAuth JSON'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return AlertDialog(
      title: Text(context.tr('连接 Google Drive')),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                context.tr('导入 Google 桌面应用 OAuth JSON 文件，或直接粘贴其内容以继续授权。'),
                style: secondary,
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _picking ? null : _pickFile,
                icon: const Icon(Icons.upload_file_outlined, size: 18),
                label: Text(context.tr('选择 JSON 文件')),
              ),
              const SizedBox(height: 14),
              TextField(
                minLines: 3,
                maxLines: 6,
                onChanged: (v) => setState(() {
                  _rawJson = v;
                  _error = null;
                }),
                decoration: InputDecoration(
                  labelText: context.tr('或粘贴桌面应用 OAuth JSON 内容'),
                  hintText:
                      '{"installed":{"client_id":"…","client_secret":"…"}}',
                  errorText: _error,
                  alignLabelWithHint: true,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.tr('取消')),
        ),
        FilledButton(
          onPressed: _rawJson.trim().isEmpty ? null : _submitText,
          child: Text(context.tr('连接')),
        ),
      ],
    );
  }
}

/// 按「源类型 + 账号 + 归一化后的 locator/路径」合并重复添加的远程文件夹，仅保留一条显示。
List<LibraryRoot> _dedupeRemoteRoots(List<LibraryRoot> roots) {
  String norm(String s) {
    var t = s.trim();
    while (t.length > 1 && t.endsWith('/')) {
      t = t.substring(0, t.length - 1);
    }
    return t;
  }

  final byKey = <String, LibraryRoot>{};
  for (final root in roots) {
    final raw = (root.locator != null && root.locator!.trim().isNotEmpty)
        ? root.locator!
        : root.path;
    final key = '${root.kind}|${root.accountId ?? ''}|${norm(raw)}';
    final prev = byKey[key];
    if (prev == null || (!prev.enabled && root.enabled)) {
      byKey[key] = root;
    }
  }
  return byKey.values.toList(growable: false);
}
