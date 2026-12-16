// design.md §24.9：静态网页版（GitHub Pages）的云端连接状态与本机本地导入会话。
//
// 纯 Flutter + Riverpod，不 import package:web 也不 import dart:io，可在 Dart VM 单测
// 并与原生 / 电脑网页服务共用界面组件（其他模式下 [webCloudActionsProvider] 为 null，
// 界面完全不露出这些入口）。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/cloud/web_audio_cache_index.dart'
    show kDefaultWebAudioCacheLimitBytes;

/// Google Drive 云端连接状态。
enum WebCloudStatus {
  /// 未登录（可直接浏览本地缓存曲库，或导入本机音频免登录播放）。
  signedOut,

  /// 正在后台自动恢复会话或拉取云端同步库。
  connecting,

  /// 已完成 Google 登录，但尚未输入同步口令解锁曲库。
  needsPassphrase,

  /// 已登录并解锁 Google Drive 同步库，可随时播放云端音频与双向同步。
  connected,
}

class WebCloudSessionState {
  const WebCloudSessionState({
    this.status = WebCloudStatus.signedOut,
    this.hasCachedCloudTracks = false,
    this.localTrackCount = 0,
    this.syncing = false,
    this.scanningDrive = false,
    this.importingLocal = false,
    this.audioCacheLimitBytes = kDefaultWebAudioCacheLimitBytes,
    this.cachedAudioCount = 0,
    this.cachedAudioBytes = 0,
    this.browserQuotaBytes,
    this.lastError,
  });

  final WebCloudStatus status;
  final bool hasCachedCloudTracks;
  final int localTrackCount;
  final bool syncing;
  final bool scanningDrive;
  final bool importingLocal;
  final int audioCacheLimitBytes;
  final int cachedAudioCount;
  final int cachedAudioBytes;
  final int? browserQuotaBytes;
  final String? lastError;

  bool get isConnected => status == WebCloudStatus.connected;

  WebCloudSessionState copyWith({
    WebCloudStatus? status,
    bool? hasCachedCloudTracks,
    int? localTrackCount,
    bool? syncing,
    bool? scanningDrive,
    bool? importingLocal,
    int? audioCacheLimitBytes,
    int? cachedAudioCount,
    int? cachedAudioBytes,
    int? browserQuotaBytes,
    String? lastError,
    bool clearError = false,
  }) {
    return WebCloudSessionState(
      status: status ?? this.status,
      hasCachedCloudTracks: hasCachedCloudTracks ?? this.hasCachedCloudTracks,
      localTrackCount: localTrackCount ?? this.localTrackCount,
      syncing: syncing ?? this.syncing,
      scanningDrive: scanningDrive ?? this.scanningDrive,
      importingLocal: importingLocal ?? this.importingLocal,
      audioCacheLimitBytes: audioCacheLimitBytes ?? this.audioCacheLimitBytes,
      cachedAudioCount: cachedAudioCount ?? this.cachedAudioCount,
      cachedAudioBytes: cachedAudioBytes ?? this.cachedAudioBytes,
      browserQuotaBytes: browserQuotaBytes ?? this.browserQuotaBytes,
      lastError: clearError ? null : (lastError ?? this.lastError),
    );
  }
}

class WebCloudSessionController extends StateNotifier<WebCloudSessionState> {
  WebCloudSessionController([super.initial = const WebCloudSessionState()]);

  WebCloudSessionState get current => state;

  void update(
    WebCloudSessionState Function(WebCloudSessionState current) reducer,
  ) {
    state = reducer(state);
  }
}

/// 静态网页版注入给 UI 的动作集合（电脑网页服务与原生端为 null）。
class WebCloudActions {
  const WebCloudActions({
    required this.openSignInDialog,
    required this.pickLocalFolder,
    required this.pickLocalFiles,
    required this.clearLocalTracks,
    required this.syncNow,
    required this.signOut,
    this.scanDriveFolders,
    this.setAudioCacheLimit,
    this.clearAudioCache,
  });

  /// 弹出 Google Drive 登录 / 输入同步口令对话框。返回 true 表示最终已连接并解锁。
  final Future<bool> Function(BuildContext context, {String? reason})
      openSignInDialog;

  /// 选择本机音乐文件夹导入浏览器播放（返回本次导入的曲目数）。
  final Future<int> Function() pickLocalFolder;

  /// 选择一个或多个本机音频文件导入浏览器播放（返回本次导入的曲目数）。
  final Future<int> Function() pickLocalFiles;

  /// 清空本次会话导入的本机曲目并释放 ObjectURL。
  final Future<void> Function() clearLocalTracks;

  /// 手动立即与 Google Drive 同步并顺手增量扫描新歌（未登录时会先引导登录）。
  final Future<void> Function(BuildContext context) syncNow;

  /// 退出 Google Drive（清除令牌、同步密钥与云端缓存，保留主界面与本地曲目）。
  final Future<void> Function() signOut;

  /// 直接扫描 Google Drive 音乐文件夹发现新歌 / 清理已删歌曲，返回人类可读摘要。
  final Future<String?> Function(BuildContext context)? scanDriveFolders;

  /// 设置浏览器本地音频缓存上限（字节，0 表示关闭缓存）。
  final Future<void> Function(int limitBytes)? setAudioCacheLimit;

  /// 清空浏览器本地已缓存的所有云端音频。
  final Future<void> Function()? clearAudioCache;
}

final webCloudSessionProvider =
    StateNotifierProvider<WebCloudSessionController, WebCloudSessionState>(
  (ref) => WebCloudSessionController(),
);

/// 仅在静态网页云端模式（GitHub Pages / `?mode=drive`）下由 `web_main.dart` 注入。
/// 原生端与电脑网页服务模式下均为 null。
final webCloudActionsProvider = Provider<WebCloudActions?>((ref) => null);
