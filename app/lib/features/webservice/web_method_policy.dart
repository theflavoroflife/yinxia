// design.md §23.2「白名单」：浏览器经 `/api/call` 能调哪些核心方法。
//
// 默认「不给」：核心方法总表（CoreMethods.kAllMethods）里的每一个方法都必须在
// 这里归过类——放行（读 / 写）或明确不给；没归类的新方法一律拒绝。有一条用例
// 盯着这件事：核心加了方法、这里没归类，用例就红（test/features/webservice/
// web_method_policy_test.dart）。
//
// 放行的只有「浏览、播放、歌单和收藏」（requirements D15）：曲源账号和凭据、
// 音乐目录、扫描、缓存、下载、转码、同步密钥、备份、接力——要么碰电脑上的
// 文件，要么碰凭据，浏览器那一端用不着，也不该碰到。
//
// 纯 Dart，不 import dart:io，也不 import Flutter。
import '../../core/ffi/core_methods.dart';

/// 一个核心方法对网页的态度。
enum WebMethodAccess {
  /// 只读：查询、取歌词、取封面。
  read,

  /// 会改库里的资料：歌单、收藏、历史、播放进度（design.md §23.2：
  /// 在网页上听过的歌、听到哪里，记在电脑上那份库里）。
  write,

  /// 不给。服务回 403，信封里的码是 CoreErrorCodes.methodNotAllowed。
  denied,
}

abstract final class WebMethodPolicy {
  static const Map<String, WebMethodAccess> table = {
    // —— 放行（读）——
    CoreMethods.appInfo: WebMethodAccess.read,
    CoreMethods.libraryRoots: WebMethodAccess.read,
    CoreMethods.libraryStats: WebMethodAccess.read,
    CoreMethods.libraryTracksQuery: WebMethodAccess.read,
    CoreMethods.libraryTracksGet: WebMethodAccess.read,
    CoreMethods.libraryTracksGetMany: WebMethodAccess.read,
    CoreMethods.libraryTracksAlternates: WebMethodAccess.read,
    CoreMethods.libraryAlbumsQuery: WebMethodAccess.read,
    CoreMethods.libraryArtistsQuery: WebMethodAccess.read,
    CoreMethods.libraryScanStatus: WebMethodAccess.read,
    CoreMethods.coverGet: WebMethodAccess.read,
    CoreMethods.lyricsGet: WebMethodAccess.read,
    CoreMethods.lyricsParse: WebMethodAccess.read,
    CoreMethods.playlistList: WebMethodAccess.read,
    CoreMethods.playlistItems: WebMethodAccess.read,
    CoreMethods.favoriteList: WebMethodAccess.read,
    CoreMethods.historyList: WebMethodAccess.read,
    CoreMethods.playstateGet: WebMethodAccess.read,

    // —— 放行（写）——
    CoreMethods.playlistCreate: WebMethodAccess.write,
    CoreMethods.playlistRename: WebMethodAccess.write,
    CoreMethods.playlistDelete: WebMethodAccess.write,
    CoreMethods.playlistAddItems: WebMethodAccess.write,
    CoreMethods.playlistRemoveItems: WebMethodAccess.write,
    CoreMethods.playlistMoveItem: WebMethodAccess.write,
    CoreMethods.playlistSetLocalOnly: WebMethodAccess.write,
    CoreMethods.favoriteSet: WebMethodAccess.write,
    CoreMethods.historyRecord: WebMethodAccess.write,
    CoreMethods.historyClear: WebMethodAccess.write,
    CoreMethods.playstateSet: WebMethodAccess.write,

    // —— 不给：曲源账号和凭据 ——
    CoreMethods.accountList: WebMethodAccess.denied,
    CoreMethods.accountUpsert: WebMethodAccess.denied,
    CoreMethods.accountRemove: WebMethodAccess.denied,

    // —— 不给：音乐目录和扫描（扫描只由电脑上的 App 发起）——
    CoreMethods.libraryUpdateRoot: WebMethodAccess.denied,
    CoreMethods.libraryScanExtensions: WebMethodAccess.denied,
    CoreMethods.libraryRemoteBegin: WebMethodAccess.denied,
    CoreMethods.libraryRemoteDiff: WebMethodAccess.denied,
    CoreMethods.libraryRemoteParse: WebMethodAccess.denied,
    CoreMethods.libraryRemoteFolderCover: WebMethodAccess.denied,
    CoreMethods.libraryRemoteFinish: WebMethodAccess.denied,
    CoreMethods.libraryRemoteImportCatalog: WebMethodAccess.denied,
    CoreMethods.libraryAddRoot: WebMethodAccess.denied,
    CoreMethods.libraryRemoveRoot: WebMethodAccess.denied,
    CoreMethods.libraryRebasePaths: WebMethodAccess.denied,
    CoreMethods.libraryFoldersQuery: WebMethodAccess.denied,
    CoreMethods.libraryScanStart: WebMethodAccess.denied,
    CoreMethods.libraryScanCancel: WebMethodAccess.denied,

    // —— 不给：缓存、改标签 ——
    CoreMethods.cachePut: WebMethodAccess.denied,
    CoreMethods.cacheTouch: WebMethodAccess.denied,
    CoreMethods.cacheRemove: WebMethodAccess.denied,
    CoreMethods.cacheList: WebMethodAccess.denied,
    CoreMethods.cacheStats: WebMethodAccess.denied,
    CoreMethods.cachePin: WebMethodAccess.denied,
    CoreMethods.cacheClearUnpinned: WebMethodAccess.denied,
    CoreMethods.cacheTrim: WebMethodAccess.denied,
    CoreMethods.libraryTracksUpdateTags: WebMethodAccess.denied,

    // —— 不给：接力（第一版不上网页）——
    CoreMethods.nowPlayingSet: WebMethodAccess.denied,
    CoreMethods.nowPlayingOwn: WebMethodAccess.denied,
    CoreMethods.nowPlayingMerge: WebMethodAccess.denied,
    CoreMethods.nowPlayingList: WebMethodAccess.denied,
    CoreMethods.nowPlayingResolve: WebMethodAccess.denied,

    // —— 不给：下载、转码（D15：不在网页上做）——
    CoreMethods.downloadEnqueue: WebMethodAccess.denied,
    CoreMethods.downloadPause: WebMethodAccess.denied,
    CoreMethods.downloadResume: WebMethodAccess.denied,
    CoreMethods.downloadCancel: WebMethodAccess.denied,
    CoreMethods.downloadRemove: WebMethodAccess.denied,
    CoreMethods.downloadRemoveAlbum: WebMethodAccess.denied,
    CoreMethods.downloadList: WebMethodAccess.denied,
    CoreMethods.downloadConfigure: WebMethodAccess.denied,
    CoreMethods.transcodeStart: WebMethodAccess.denied,
    CoreMethods.transcodeCancel: WebMethodAccess.denied,
    CoreMethods.transcodeList: WebMethodAccess.denied,

    // —— 不给：同步（含同步密钥）和备份 ——
    CoreMethods.syncChanges: WebMethodAccess.denied,
    CoreMethods.syncApply: WebMethodAccess.denied,
    CoreMethods.syncMarkPushed: WebMethodAccess.denied,
    CoreMethods.syncStatus: WebMethodAccess.denied,
    CoreMethods.syncRetryPending: WebMethodAccess.denied,
    CoreMethods.syncReset: WebMethodAccess.denied,
    CoreMethods.syncLibraryCreate: WebMethodAccess.denied,
    CoreMethods.syncLibraryUnlock: WebMethodAccess.denied,
    CoreMethods.syncKeySet: WebMethodAccess.denied,
    CoreMethods.syncKeyClear: WebMethodAccess.denied,
    CoreMethods.syncMailboxBuild: WebMethodAccess.denied,
    CoreMethods.syncMailboxSnapshot: WebMethodAccess.denied,
    CoreMethods.syncMailboxIngest: WebMethodAccess.denied,
    CoreMethods.syncMailboxSealMeta: WebMethodAccess.denied,
    CoreMethods.syncMailboxOpenMeta: WebMethodAccess.denied,
    CoreMethods.syncPubCursor: WebMethodAccess.denied,
    CoreMethods.syncPubCursorSet: WebMethodAccess.denied,
    CoreMethods.syncPubCursorClear: WebMethodAccess.denied,
    CoreMethods.syncPeersList: WebMethodAccess.denied,
    CoreMethods.syncPeersTouch: WebMethodAccess.denied,
    CoreMethods.syncPeersHide: WebMethodAccess.denied,
    CoreMethods.syncPeersRemove: WebMethodAccess.denied,
    CoreMethods.syncRotateDeviceId: WebMethodAccess.denied,
    CoreMethods.backupExport: WebMethodAccess.denied,
    CoreMethods.backupImport: WebMethodAccess.denied,
  };

  /// [method] 对网页的态度。表里没有的一律不给。
  static WebMethodAccess accessOf(String method) =>
      table[method] ?? WebMethodAccess.denied;
}
