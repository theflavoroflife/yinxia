// design.md §4.2 方法表的 Dart 侧常量。
//
// 存在的理由只有一个：裸字符串方法名散落在业务代码里时，打错一个字母要等到
// 运行期才报 `method_not_found`，而且只在那条代码路径真被走到的时候报。集中
// 成常量之后，拼写错误变成编译错误，而且 [kAllMethods] 让测试能把 Dart 这边
// 的名单和核心 dispatch 表对齐（见 test/core/ffi/core_methods_test.dart）。
//
// 这里只列**已经实现**的方法。核心还没落地的方法先不写——
// 写了就等于对调用方承诺它能用。
abstract final class CoreMethods {
  // —— app ——
  static const appInfo = 'app.info';
  static const accountList = 'account.list';
  static const accountUpsert = 'account.upsert';
  static const accountRemove = 'account.remove';
  static const libraryUpdateRoot = 'library.updateRoot';
  static const libraryScanExtensions = 'library.scan.extensions';
  static const libraryRemoteBegin = 'library.scan.remote.begin';
  static const libraryRemoteDiff = 'library.scan.remote.diff';
  static const libraryRemoteParse = 'library.scan.remote.parse';
  static const libraryRemoteFolderCover = 'library.scan.remote.folderCover';
  static const libraryRemoteFinish = 'library.scan.remote.finish';
  static const libraryRemoteImportCatalog = 'library.remote.importCatalog';

  // —— library（§4.2 M2）——
  static const libraryAddRoot = 'library.addRoot';
  static const libraryRemoveRoot = 'library.removeRoot';

  /// design.md §20.5：{from, to} -> {roots, downloads}。iOS 重装后容器换目录名，
  /// 启动时把库里的绝对路径搬到新容器下；别的平台不调。
  static const libraryRebasePaths = 'library.rebasePaths';
  static const libraryRoots = 'library.roots';
  static const libraryStats = 'library.stats';
  static const libraryTracksGet = 'library.tracks.get';
  static const libraryTracksGetMany = 'library.tracks.getMany';
  static const libraryTracksAlternates = 'library.tracks.alternates';
  static const cachePut = 'cache.put';
  static const cacheTouch = 'cache.touch';
  static const cacheRemove = 'cache.remove';
  static const cacheList = 'cache.list';
  static const cacheStats = 'cache.stats';
  static const cachePin = 'cache.pin';
  static const cacheClearUnpinned = 'cache.clearUnpinned';
  static const cacheTrim = 'cache.trim';

  /// FR-1.9 手动编辑标签：`{ids, title?/artist?/album?/…, writeFile?}` ->
  /// `{ok, items:[{id, fileWritten}]}`。只改给出的键；空串 / null = 清掉。
  static const libraryTracksUpdateTags = 'library.tracks.updateTags';
  static const libraryTracksQuery = 'library.tracks.query';
  static const libraryAlbumsQuery = 'library.albums.query';
  static const libraryArtistsQuery = 'library.artists.query';
  static const libraryFoldersQuery = 'library.folders.query';
  static const libraryScanStart = 'library.scan.start';
  static const libraryScanCancel = 'library.scan.cancel';
  static const libraryScanStatus = 'library.scan.status';

  // —— cover（§6.2）——
  static const coverGet = 'cover.get';

  // —— lyrics（§6.2）——
  static const lyricsGet = 'lyrics.get';

  /// `{text, translation?, transliteration?}` -> `{synced, lines}`。在线歌词
  /// provider 取回的 LRC 文本交给核心解析（§6.2「在线歌词」），和 `lyrics.get`
  /// 同一个解析器。§4.2 的表里没有这一行，是在线歌词落地时补的。
  static const lyricsParse = 'lyrics.parse';

  // —— playlist / favorite（§4.2 M4）——
  static const playlistList = 'playlist.list';
  static const playlistCreate = 'playlist.create';
  static const playlistRename = 'playlist.rename';
  static const playlistDelete = 'playlist.delete';
  static const playlistItems = 'playlist.items';
  static const playlistAddItems = 'playlist.addItems';
  static const playlistRemoveItems = 'playlist.removeItems';
  static const playlistMoveItem = 'playlist.moveItem';

  /// `{id, localOnly}` -> `{id}`。打开「仅本机」后这个歌单不再同步；关掉时核心
  /// 会换一个新 id 整份重新发布，**返回值的 id 可能和入参不同**（design.md §19.11）。
  static const playlistSetLocalOnly = 'playlist.setLocalOnly';
  static const favoriteSet = 'favorite.set';
  static const favoriteList = 'favorite.list';

  // —— history / playstate（§4.2 M3）——
  static const historyRecord = 'history.record';
  static const historyList = 'history.list';

  /// `{before?}` -> `{ok, removed}`。§4.2 的表里没有这一行，是实现时补的：
  /// 没有它，"清空播放历史"就只能让 UI 去删数据库。
  static const historyClear = 'history.clear';

  static const playstateGet = 'playstate.get';
  static const playstateSet = 'playstate.set';

  // —— 跨设备播放接力（design.md §21.3）：本机「此刻在播什么」的那一行，随设备卡片
  // device.yxs 走，不进 change_log。这一组都不发事件。 ——
  /// `{trackId?, positionMs?, playing, ratePermille?, durationMs?, queueIds?}` ->
  /// `{ok, applied, capturedAt}`。不给 trackId 且 `playing:false` = 只把原来那一行
  /// 标成「没在播」；曲目在本机库里已经没有时 `ok:false`、行不动。`queueIds` 给了
  /// 才重建队列，没给沿用原来那份。
  static const nowPlayingSet = 'nowplaying.set';

  /// `{}` -> `{record}`：本机那一行（卡片里 `nowPlaying` 的那个对象），没有 = null。
  static const nowPlayingOwn = 'nowplaying.own';

  /// `{deviceId, name?, record?}` -> `{ok, applied}`。record 缺省 = 那台设备不再
  /// 上报，删掉它的行；比已有的行旧的不采纳。
  static const nowPlayingMerge = 'nowplaying.merge';

  /// `{}` -> `{now, items:[{deviceId, mine, hidden, name, trackId|null, …记录里的
  /// 字段}]}`。trackId 是记录里的曲目对本机库解析的结果，null = 本机没有这首。
  static const nowPlayingList = 'nowplaying.list';

  /// `{deviceId}` -> `{trackId|null, queueIds}`：那台设备的当前曲和队列对到本机库
  /// 的曲目 id，当前曲排第一。
  static const nowPlayingResolve = 'nowplaying.resolve';

  // —— download（§4.2 M5 / §6.5）——
  static const downloadEnqueue = 'download.enqueue';
  static const downloadPause = 'download.pause';
  static const downloadResume = 'download.resume';
  static const downloadCancel = 'download.cancel';
  static const downloadRemove = 'download.remove';

  /// `{artist, album}` -> `{ok, removed, filesDeleted, bytesFreed}`。§7.2 下载页
  /// 「按专辑删除」：整组连落盘文件一起清掉。键是 downloads 表里的原始字符串
  /// （空串 = 未知艺术家/未知专辑那组），和 album_groups.dart 的分组键同一份。
  static const downloadRemoveAlbum = 'download.removeAlbum';

  static const downloadList = 'download.list';

  /// `{dir?, concurrency?, maxBytesPerSecond?, userAgent?}` -> 实际生效的那份
  /// + `httpAvailable`。§4.2 的表里没有这一行，是实现时补的：落盘目录只有 App
  /// 知道（平台相关），而核心在被告知之前不敢让队列跑起来——跑了就会落到
  /// 默认的 `<dataDir>/downloads`。所以这个方法同时是"交设置"和"放行队列"。
  static const downloadConfigure = 'download.configure';

  // —— transcode（§4.2 M6 / §6.6）——
  // 核心内部直接调 transcode::run，不再去起 yinxia-convert 子进程，理由见
  // core/src/transcode/job_manager.h 的开头。命令行那个工具仍然存在，只是
  // App 这条路不经过它。
  static const transcodeStart = 'transcode.start';
  static const transcodeCancel = 'transcode.cancel';
  static const transcodeList = 'transcode.list';

  // —— sync（§4.2 / §6.7 L1 同步）：本机库那一半，HTTP 在 features/sync ——
  /// `{afterSeq?, limit?, entities?, excludeDevice?}` -> `{changes, nextSeq, latestSeq}`。
  /// 本机 change_log 里 push 游标之后的变更（客户端当推送队列用）。
  static const syncChanges = 'sync.changes';

  /// `{changes:[Change], cursor?, echo?}` -> `{applied, stale, duplicate,
  /// unresolved, failed, results, cursor}`。把拉下来的变更按 LWW 合进本机库；
  /// `echo` 只有充当 hub 的桌面端才开（design.md §8.1）。
  static const syncApply = 'sync.apply';
  static const syncMarkPushed = 'sync.markPushed';
  static const syncStatus = 'sync.status';
  static const syncRetryPending = 'sync.retryPending';
  static const syncReset = 'sync.reset';

  // —— 投递箱同步（design.md §19.12，阶段 4）：核心只管加解密、合并和游标，
  // 读写哪个同步位置、列目录、删旧文件在 features/sync/mailbox_engine.dart。
  // 这一组都不发事件，和上面 sync.* 一样。没设密钥时 mailbox.* 报 invalid_arg。 ——
  /// `{passphrase}` -> `{libraryJson, libraryId, key}`（§19.10.3）。key 是 32 字节
  /// 密钥的 base64，之后原样交给 [syncKeySet]；核心不落盘。
  static const syncLibraryCreate = 'sync.library.create';

  /// `{libraryJson, passphrase}` -> `{ok, key, libraryId}`。口令错是 `ok:false`，不抛。
  static const syncLibraryUnlock = 'sync.library.unlock';

  /// `{key, libraryId, appVersion?}` -> `{ok, libraryId}`。库换了时核心会清掉全部
  /// 发布进度和对端台账。
  static const syncKeySet = 'sync.key.set';

  /// `{}` -> `{ok}`。只清内存里的密钥，meta 里的 libraryId 不动。
  static const syncKeyClear = 'sync.key.clear';

  /// `{afterSeq, limit?, excludeEntities?}` -> `{name, data, from, to, count}`。
  /// 没有可发的行时 name / data 为 null（§19.10.5）。
  static const syncMailboxBuild = 'sync.mailbox.build';

  /// `{upTo?, excludeEntities?}` -> `{name, data, upTo, count}`（§19.10.8）。
  static const syncMailboxSnapshot = 'sync.mailbox.snapshot';

  /// `{author, name, data}` -> 账 `{applied, stale, ...}` 外加 `from / to /
  /// total / skipped`。failed > 0 表示整份已回滚、游标没动（§19.10.6）。
  static const syncMailboxIngest = 'sync.mailbox.ingest';

  /// `{name, body}` -> `{data}`；name 只认 device.yxs / cursors.yxs。
  static const syncMailboxSealMeta = 'sync.mailbox.sealMeta';

  /// `{author, name, data}` -> `{body}`。
  static const syncMailboxOpenMeta = 'sync.mailbox.openMeta';

  /// `{accountId}` -> `{seq, latestSeq, logRows}`：发到这个位置的最大 seq。
  static const syncPubCursor = 'sync.pubCursor';

  /// `{accountId, seq}` -> `{ok, seq}`。只增不减由调用方保证。
  static const syncPubCursorSet = 'sync.pubCursor.set';

  /// `{}` -> `{removed}`。
  static const syncPubCursorClear = 'sync.pubCursor.clear';

  /// `{}` -> `{items:[{deviceId, name, platform, lastSeq, ackedSeq, lastSeenAt,
  /// hidden, locations:[accountId…]}]}`。locations = 本机在哪些同步位置上见过它。
  static const syncPeersList = 'sync.peers.list';

  /// `{deviceId, name?, platform?, lastSeenAt?, ackedSeq?, locations?}` -> `{ok}`。
  /// 有则更新给了值的字段，没有则建一行；不动 last_seq。locations 给了就整份
  /// 替换（空数组 = 清掉）。
  static const syncPeersTouch = 'sync.peers.touch';

  /// `{deviceId, hidden}` -> `{ok}`。只是不在列表里显示，目录不删。
  static const syncPeersHide = 'sync.peers.hide';

  /// `{deviceId}` -> `{ok}`。从本机对端台账里彻底删除这一行（清理云端目录成功后）。
  static const syncPeersRemove = 'sync.peers.remove';

  /// `{}` -> `{deviceId, previous}`。本机库从旧备份还原、seq 倒退了的时候用
  /// （§19.10.5）：换一个设备 id，发布进度清零。
  static const syncRotateDeviceId = 'sync.rotateDeviceId';

  // —— 备份 / 恢复（FR-6.5，design.md §6.9）：核心收发 JSON 对象，文件在 Dart 侧 ——
  /// `{}` -> 备份对象（Dart 原样 jsonEncode 落盘）。
  static const backupExport = 'backup.export';

  /// `{backup}` -> 账（favorites / playlists / items / history / playStates +
  /// applied / stale / duplicate / unresolved / failed / historyAdded / playStatesApplied）。
  static const backupImport = 'backup.import';

  /// 核心 dispatch 表应当恰好包含这些方法，不多不少。
  static const List<String> kAllMethods = [
    appInfo,
    accountList,
    accountUpsert,
    accountRemove,
    libraryUpdateRoot,
    libraryScanExtensions,
    libraryRemoteBegin,
    libraryRemoteDiff,
    libraryRemoteParse,
    libraryRemoteFolderCover,
    libraryRemoteFinish,
    libraryRemoteImportCatalog,
    libraryAddRoot,
    libraryRemoveRoot,
    libraryRebasePaths,
    libraryRoots,
    libraryStats,
    libraryTracksGet,
    libraryTracksGetMany,
    libraryTracksAlternates,
    cachePut,
    cacheTouch,
    cacheRemove,
    cacheList,
    cacheStats,
    cachePin,
    cacheClearUnpinned,
    cacheTrim,
    libraryTracksUpdateTags,
    libraryTracksQuery,
    libraryAlbumsQuery,
    libraryArtistsQuery,
    libraryFoldersQuery,
    libraryScanStart,
    libraryScanCancel,
    libraryScanStatus,
    coverGet,
    lyricsGet,
    lyricsParse,
    playlistList,
    playlistCreate,
    playlistRename,
    playlistDelete,
    playlistItems,
    playlistAddItems,
    playlistRemoveItems,
    playlistMoveItem,
    playlistSetLocalOnly,
    favoriteSet,
    favoriteList,
    historyRecord,
    historyList,
    historyClear,
    playstateGet,
    playstateSet,
    nowPlayingSet,
    nowPlayingOwn,
    nowPlayingMerge,
    nowPlayingList,
    nowPlayingResolve,
    downloadEnqueue,
    downloadPause,
    downloadResume,
    downloadCancel,
    downloadRemove,
    downloadRemoveAlbum,
    downloadList,
    downloadConfigure,
    transcodeStart,
    transcodeCancel,
    transcodeList,
    syncChanges,
    syncApply,
    syncMarkPushed,
    syncStatus,
    syncRetryPending,
    syncReset,
    syncLibraryCreate,
    syncLibraryUnlock,
    syncKeySet,
    syncKeyClear,
    syncMailboxBuild,
    syncMailboxSnapshot,
    syncMailboxIngest,
    syncMailboxSealMeta,
    syncMailboxOpenMeta,
    syncPubCursor,
    syncPubCursorSet,
    syncPubCursorClear,
    syncPeersList,
    syncPeersTouch,
    syncPeersHide,
    syncPeersRemove,
    syncRotateDeviceId,
    backupExport,
    backupImport,
  ];
}

/// design.md §4.3 的事件 `type`。同样是为了把拼写错误提前到编译期——
/// 订阅一个名字写错的事件不会报错，只会**永远收不到**，那是最难查的一类 bug。
abstract final class CoreEvents {
  static const scanProgress = 'scan.progress';
  static const scanDone = 'scan.done';
  static const libraryChanged = 'library.changed';
  static const downloadProgress = 'download.progress';
  static const downloadDone = 'download.done';
  static const downloadError = 'download.error';
  static const transcodeProgress = 'transcode.progress';
  static const transcodeDone = 'transcode.done';
  static const syncStatus = 'sync.status';
}
