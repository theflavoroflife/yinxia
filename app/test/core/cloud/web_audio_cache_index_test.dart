import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/web_audio_cache_index.dart';

void main() {
  test('默认上限为 2 GB 且字节格式化清晰准确', () {
    expect(kDefaultWebAudioCacheLimitBytes, 2 * kGiB);
    expect(kWebAudioCacheLimitPresets.first, 0);
    expect(kWebAudioCacheLimitPresets.last, 16 * kGiB);
    expect(formatCacheLimitLabel(0), '关闭');
    expect(formatCacheLimitLabel(500 * kMiB), '500 MB');
    expect(formatCacheLimitLabel(2 * kGiB), '2 GB');
    expect(formatCacheBytes(1536 * kMiB), '1.5 GB');
  });

  test('effectiveWebAudioCacheLimit 受浏览器配额 80% 安全护栏限制', () {
    expect(
      effectiveWebAudioCacheLimit(
        configuredLimitBytes: 0,
        browserQuotaBytes: 10 * kGiB,
      ),
      0,
    );
    expect(
      effectiveWebAudioCacheLimit(
        configuredLimitBytes: 2 * kGiB,
        browserQuotaBytes: 10 * kGiB,
      ),
      2 * kGiB,
    );
    expect(
      effectiveWebAudioCacheLimit(
        configuredLimitBytes: 16 * kGiB,
        browserQuotaBytes: 5 * kGiB,
      ),
      4 * kGiB, // 5 GB * 80% = 4 GB
    );
  });

  test('LRU 按最久未访问淘汰并保护当前正在播放曲目', () {
    final idx = WebAudioCacheIndex();
    idx.recordCached(fileId: 'f1', sizeBytes: 400, nowMs: 1000);
    idx.recordCached(fileId: 'f2', sizeBytes: 400, nowMs: 2000);
    idx.recordCached(fileId: 'f3', sizeBytes: 400, nowMs: 3000);

    // 命中 f1，使其成为最新访问
    expect(idx.touch('f1', nowMs: 4000), isTrue);

    // 上限 800，优先淘汰最旧的 f2；保留 keepFileId=f3
    final evicted = idx.evictToLimit(
      configuredLimitBytes: 800,
      keepFileId: 'f3',
    );
    expect(evicted, ['f2']);
    expect(idx.fileIds, {'f1', 'f3'});
    expect(idx.totalBytes, 800);

    // 设为 0（关闭）则清空全部
    final all = idx.evictToLimit(configuredLimitBytes: 0);
    expect(all.toSet(), {'f1', 'f3'});
    expect(idx.count, 0);
  });

  test('JSON 持久化往返与真实 Cache Storage 键对齐', () {
    final idx = WebAudioCacheIndex();
    idx.recordCached(
        fileId: 'a', sizeBytes: 1000, mime: 'audio/flac', nowMs: 10);
    idx.recordCached(
        fileId: 'b', sizeBytes: 2000, mime: 'audio/mpeg', nowMs: 20);
    final raw = idx.toJsonString();

    final restored = WebAudioCacheIndex()..loadJsonString(raw);
    expect(restored.count, 2);
    expect(restored.totalBytes, 3000);
    expect(restored.get('a')?.mime, 'audio/flac');

    // 模拟浏览器驱逐了 a、且 Cache 里多了一个索引未记的 c
    final changed = restored.reconcile({'b': 2000, 'c': 500}, nowMs: 30);
    expect(changed, isTrue);
    expect(restored.fileIds, {'b', 'c'});
    expect(restored.totalBytes, 2500);
  });
}
