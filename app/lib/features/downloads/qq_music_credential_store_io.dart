// QQ 音乐本机 Cookie 存储（只留本机，不进 config.json 导出、不进同步投递箱）。
library;

import 'dart:convert';
import 'dart:io';

import '../../core/atomic_file.dart';
import '../../platform/yx_platform.dart';
import 'qq_music_sign.dart';

class QqMusicCredentialStore {
  QqMusicCredentialStore({required String dataDir})
      : _file = File(
            '${Directory(dataDir).absolute.path}${YxPlatform.pathSeparator}qq_music_cookie.json');

  final File _file;

  Future<String> load() async {
    try {
      if (await _file.exists()) {
        final raw = await _file.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded['cookie'] is String) {
          final cleaned = cleanQqCookie(decoded['cookie'] as String);
          if (cleaned.isNotEmpty) return cleaned;
        }
      }
    } on Object {
      // 损坏时忽略并视作未登录。
    }
    // 兼容 Windows 旧版随包下载器：若曾在其配置目录保存过 Cookie，首次自动尝试读取。
    final legacy = await _tryImportLegacyWindowsCookie();
    if (legacy != null && legacy.isNotEmpty) {
      await save(legacy);
      return legacy;
    }
    return '';
  }

  Future<void> save(String cookie) async {
    final cleaned = cleanQqCookie(cookie);
    if (cleaned.isEmpty) {
      await clear();
      return;
    }
    await _file.parent.create(recursive: true);
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(jsonEncode({
      'cookie': cleaned,
      'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
    }));
    await renameOver(tmp, _file);
  }

  Future<void> clear() async {
    try {
      if (await _file.exists()) await _file.delete();
    } on Object {
      // 忽略删除失败。
    }
  }

  Future<String?> _tryImportLegacyWindowsCookie() async {
    if (!YxPlatform.isWindows) return null;
    try {
      final home = YxPlatform.environment['USERPROFILE'] ?? '';
      if (home.isEmpty) return null;
      final candidates = [
        File('$home\\.qqmusicdownloader\\cookie.txt'),
        File('$home\\AppData\\Local\\Yinxia\\qqmusic_cookie.txt'),
      ];
      for (final f in candidates) {
        if (await f.exists()) {
          final text = cleanQqCookie(await f.readAsString());
          if (hasQqLoginCredential(text)) return text;
        }
      }
    } on Object {
      // 尽力而为。
    }
    return null;
  }
}
