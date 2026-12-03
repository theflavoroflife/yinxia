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

  // —— library（§4.2 M2）——
  static const libraryAddRoot = 'library.addRoot';
  static const libraryRemoveRoot = 'library.removeRoot';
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
    libraryAddRoot,
    libraryRemoveRoot,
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
    favoriteSet,
    favoriteList,
    historyRecord,
    historyList,
    historyClear,
    playstateGet,
    playstateSet,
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
