// design.md §24.4 / §24.10：静态网页端（GitHub Pages + Google Drive）的音频代理与本地缓存 SW。
//
// 作用：
//   1. 拦截同源的 `/drive-audio/<fileId>[.<ext>]?mime=...&size=...` 请求（路径带扩展名
//      以兼容 iOS Safari / AppleCoreMedia 容器嗅探）；
//   2. 先查浏览器 Cache Storage（`yinxia-drive-audio-v1`）：命中则直接按 Range 切出
//      206 / 200 响应秒播（0 流量、0 延迟，未登录 / 断网也能播已缓存的歌）；
//   3. 未命中时使用持久化保存的 Google access_token（防 iOS 回收 SW 进程丢内存变量）
//      补上 Authorization 与 Range 头向 Google Drive 取音频：
//      · 对小区间 Range（含 iOS Safari 的 `Range: bytes=0-1` 探测）先实体化 ArrayBuffer
//        再返回精确 206 Partial Content，避免 WebKit 对跨源 ReadableStream 206 拒播；
//      · 顺手把完整音频写入 Cache Storage（优先复用完整流 clone，校验字节数完整才落盘）。
const AUDIO_CACHE_NAME = 'yinxia-drive-audio-v1';
const META_CACHE_NAME = 'yinxia-sw-meta-v1';
const CACHE_KEY_PREFIX = 'https://yinxia.cache/drive-audio/';
const TOKEN_CACHE_KEY = 'https://yinxia.cache/meta/token';
const SMALL_RANGE_MATERIALIZE_BYTES = 512 * 1024;

let driveAccessToken = '';
let audioCacheEnabled = true;
let audioCacheMaxFileBytes = 10 * 1024 * 1024 * 1024; // 主页面启动后按设备形态同步覆盖（手机 2 GB / PC 10 GB）
const inFlightCacheJobs = new Map();

self.addEventListener('install', (event) => {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim());
});

async function persistToken(token) {
  try {
    const cache = await caches.open(META_CACHE_NAME);
    if (!token) {
      await cache.delete(TOKEN_CACHE_KEY);
    } else {
      await cache.put(
        TOKEN_CACHE_KEY,
        new Response(token, {
          status: 200,
          headers: { 'Content-Type': 'text/plain; charset=utf-8' },
        })
      );
    }
  } catch (_) {
    // 忽略受限环境下的存储失败。
  }
}

async function loadPersistedToken() {
  if (driveAccessToken) return driveAccessToken;
  try {
    const cache = await caches.open(META_CACHE_NAME);
    const resp = await cache.match(TOKEN_CACHE_KEY);
    if (resp) {
      const text = (await resp.text()).trim();
      if (text) {
        driveAccessToken = text;
        return text;
      }
    }
  } catch (_) {
    // ignore
  }
  return '';
}

self.addEventListener('message', (event) => {
  const data = event.data;
  if (!data || typeof data !== 'object') return;
  if (data.type === 'setToken' && typeof data.token === 'string') {
    driveAccessToken = data.token;
    const done = persistToken(data.token).then(() => {
      if (event.ports && event.ports[0]) {
        event.ports[0].postMessage({ ok: true });
      }
    });
    event.waitUntil(done);
  } else if (data.type === 'setCacheConfig') {
    if (typeof data.enabled === 'boolean') {
      audioCacheEnabled = data.enabled;
    }
    if (typeof data.maxFileBytes === 'number' && data.maxFileBytes >= 0) {
      audioCacheMaxFileBytes = data.maxFileBytes;
    }
    if (event.ports && event.ports[0]) {
      event.ports[0].postMessage({ ok: true });
    }
  }
});

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url);
  const marker = '/drive-audio/';
  const idx = url.pathname.indexOf(marker);
  if (idx < 0) return;

  const rawSegment = url.pathname.slice(idx + marker.length);
  if (!rawSegment || rawSegment.includes('/')) return;

  // 兼容 `/drive-audio/<fileId>.flac`（给 iOS AppleCoreMedia 识别容器后缀）与旧路径。
  const encodedId = stripAudioExtension(rawSegment);
  if (!encodedId) return;

  const hintMime = url.searchParams.get('mime') || mimeFromPathExt(rawSegment);
  const hintSize = parseInt(url.searchParams.get('size') || '0', 10) || 0;
  event.respondWith(
    proxyDriveAudio(event, encodedId, hintMime, hintSize)
  );
});

function stripAudioExtension(segment) {
  const dot = segment.lastIndexOf('.');
  if (dot <= 0) return segment;
  const ext = segment.slice(dot + 1).toLowerCase();
  if (
    ext === 'flac' ||
    ext === 'mp3' ||
    ext === 'm4a' ||
    ext === 'mp4' ||
    ext === 'aac' ||
    ext === 'wav' ||
    ext === 'ogg' ||
    ext === 'opus' ||
    ext === 'webm'
  ) {
    return segment.slice(0, dot);
  }
  return segment;
}

function mimeFromPathExt(segment) {
  const dot = segment.lastIndexOf('.');
  if (dot <= 0) return '';
  switch (segment.slice(dot + 1).toLowerCase()) {
    case 'flac':
      return 'audio/flac';
    case 'mp3':
      return 'audio/mpeg';
    case 'm4a':
    case 'mp4':
    case 'aac':
      return 'audio/mp4';
    case 'wav':
      return 'audio/wav';
    case 'ogg':
    case 'opus':
      return 'audio/ogg';
    case 'webm':
      return 'audio/webm';
    default:
      return '';
  }
}

function cacheKeyFor(encodedId) {
  return CACHE_KEY_PREFIX + encodedId;
}

function safeDecodeId(encodedId) {
  try {
    return decodeURIComponent(encodedId);
  } catch (_) {
    return encodedId;
  }
}

async function notifyClients(payload) {
  try {
    const list = await self.clients.matchAll({
      type: 'window',
      includeUncontrolled: true,
    });
    for (const client of list) {
      client.postMessage(payload);
    }
  } catch (_) {
    // 忽略通知异常，不影响播放。
  }
}

function parseRange(rangeHeader, totalSize) {
  if (!rangeHeader || totalSize <= 0) return null;
  const m = /^bytes=(\d*)-(\d*)$/i.exec(rangeHeader.trim());
  if (!m) return null;
  let start = m[1] === '' ? null : parseInt(m[1], 10);
  let end = m[2] === '' ? null : parseInt(m[2], 10);
  if (start === null && end !== null) {
    // suffix-byte-range: bytes=-500
    start = Math.max(0, totalSize - end);
    end = totalSize - 1;
  } else if (start !== null) {
    if (end === null || end >= totalSize) end = totalSize - 1;
  } else {
    return null;
  }
  if (start > end || start < 0) return null;
  return { start, end, length: end - start + 1 };
}

function parseExplicitRangeBounds(rangeHeader) {
  if (!rangeHeader) return null;
  const m = /^bytes=(\d+)-(\d+)$/i.exec(rangeHeader.trim());
  if (!m) return null;
  const start = parseInt(m[1], 10);
  const end = parseInt(m[2], 10);
  if (isNaN(start) || isNaN(end) || end < start) return null;
  return { start, end, length: end - start + 1 };
}

async function matchAudioCache(encodedId) {
  try {
    const cache = await caches.open(AUDIO_CACHE_NAME);
    return await cache.match(cacheKeyFor(encodedId));
  } catch (_) {
    return null;
  }
}

async function serveFromCache(cachedResponse, request, hintMime) {
  const blob = await cachedResponse.blob();
  const total = blob.size;
  const ct =
    cachedResponse.headers.get('content-type') ||
    hintMime ||
    'application/octet-stream';
  const range = request.headers.get('Range');
  const isHead = request.method === 'HEAD';

  if (range) {
    const parsed = parseRange(range, total);
    if (!parsed) {
      return new Response(null, {
        status: 416,
        statusText: 'Range Not Satisfiable',
        headers: {
          'Content-Range': 'bytes */' + total,
        },
      });
    }
    const slice = isHead ? null : blob.slice(parsed.start, parsed.end + 1);
    // 对小区间（如 Safari 的 bytes=0-1 探测）直接转 ArrayBuffer，WebKit 兼容性最佳。
    const body =
      slice && parsed.length <= SMALL_RANGE_MATERIALIZE_BYTES
        ? await slice.arrayBuffer()
        : slice;
    return new Response(body, {
      status: 206,
      statusText: 'Partial Content',
      headers: {
        'Content-Type': ct,
        'Content-Length': String(parsed.length),
        'Content-Range':
          'bytes ' + parsed.start + '-' + parsed.end + '/' + total,
        'Accept-Ranges': 'bytes',
        'X-Yinxia-Cache': 'HIT',
      },
    });
  }

  return new Response(isHead ? null : blob, {
    status: 200,
    statusText: 'OK',
    headers: {
      'Content-Type': ct,
      'Content-Length': String(total),
      'Accept-Ranges': 'bytes',
      'X-Yinxia-Cache': 'HIT',
    },
  });
}

async function saveBlobToCache(encodedId, blob, mime, expectedSize) {
  if (!audioCacheEnabled || audioCacheMaxFileBytes <= 0) return;
  if (!blob || blob.size <= 0) return;
  // 防止切歌导致流被截断后把半截残缺文件写进缓存。
  if (expectedSize > 0 && blob.size !== expectedSize) {
    console.warn(
      '[Yinxia SW] skip incomplete cache',
      encodedId,
      blob.size,
      '!=',
      expectedSize
    );
    return;
  }
  if (blob.size > audioCacheMaxFileBytes) return;
  try {
    const cache = await caches.open(AUDIO_CACHE_NAME);
    const resp = new Response(blob, {
      status: 200,
      statusText: 'OK',
      headers: {
        'Content-Type': mime || 'application/octet-stream',
        'Content-Length': String(blob.size),
        'Accept-Ranges': 'bytes',
      },
    });
    await cache.put(cacheKeyFor(encodedId), resp);
    const fileId = safeDecodeId(encodedId);
    console.log('[Yinxia SW] cached audio', fileId, blob.size, 'bytes');
    await notifyClients({
      type: 'audioCached',
      fileId,
      size: blob.size,
      mime: mime || 'application/octet-stream',
    });
  } catch (err) {
    console.warn('[Yinxia SW] cache put failed:', err);
  }
}

function scheduleBackgroundWholeFetch(event, encodedId, mime, hintSize, token) {
  if (!audioCacheEnabled || audioCacheMaxFileBytes <= 0) return;
  if (hintSize > 0 && hintSize > audioCacheMaxFileBytes) return;
  if (inFlightCacheJobs.has(encodedId)) return;

  const job = (async () => {
    try {
      const existing = await matchAudioCache(encodedId);
      if (existing) return;
      const driveUrl =
        'https://www.googleapis.com/drive/v3/files/' +
        encodedId +
        '?alt=media&supportsAllDrives=true';
      const resp = await fetch(driveUrl, {
        method: 'GET',
        headers: { Authorization: 'Bearer ' + token },
        mode: 'cors',
        credentials: 'omit',
        cache: 'no-store',
      });
      if (!resp.ok) return;
      const blob = await resp.blob();
      const ct =
        mime || resp.headers.get('content-type') || 'application/octet-stream';
      await saveBlobToCache(encodedId, blob, ct, hintSize);
    } catch (_) {
      // 后台缓存失败不影响前台流式播放。
    } finally {
      inFlightCacheJobs.delete(encodedId);
    }
  })();

  inFlightCacheJobs.set(encodedId, job);
  event.waitUntil(job);
}

async function proxyDriveAudio(event, encodedId, hintMime, hintSize) {
  const request = event.request;
  // 1. 优先命中本地缓存：不需要登录态、0 流量秒播。
  const cached = await matchAudioCache(encodedId);
  if (cached) {
    const fileId = safeDecodeId(encodedId);
    console.log(
      '[Yinxia SW] cache HIT',
      fileId,
      request.headers.get('Range') || '(full)'
    );
    event.waitUntil(notifyClients({ type: 'audioCacheHit', fileId }));
    return serveFromCache(cached, request, hintMime);
  }

  // 2. 未命中缓存：恢复持久化令牌（防 iOS 回收 SW 后内存归零）并向 Google Drive 取流。
  const token = await loadPersistedToken();
  if (!token) {
    console.error('[Yinxia SW] missing Drive access token for', encodedId);
    const fileId = safeDecodeId(encodedId);
    event.waitUntil(
      notifyClients({
        type: 'audioError',
        fileId,
        status: 401,
        detail: 'missing_token',
      })
    );
    return new Response('Google Drive 登录已失效，请重新授权', { status: 401 });
  }
  const driveUrl =
    'https://www.googleapis.com/drive/v3/files/' +
    encodedId +
    '?alt=media&supportsAllDrives=true';
  const headers = new Headers();
  headers.set('Authorization', 'Bearer ' + token);
  const range = request.headers.get('Range');
  if (range) {
    headers.set('Range', range);
  }
  try {
    const upstream = await fetch(driveUrl, {
      method: request.method === 'HEAD' ? 'HEAD' : 'GET',
      headers,
      mode: 'cors',
      credentials: 'omit',
      cache: 'no-store',
    });
    if (!upstream.ok && upstream.status !== 206) {
      const fileId = safeDecodeId(encodedId);
      console.error(
        '[Yinxia SW] Drive upstream HTTP',
        upstream.status,
        encodedId
      );
      if (upstream.status === 401) {
        driveAccessToken = '';
        event.waitUntil(persistToken(''));
      }
      event.waitUntil(
        notifyClients({
          type: 'audioError',
          fileId,
          status: upstream.status,
          detail: upstream.statusText || '',
        })
      );
      return new Response(upstream.body, {
        status: upstream.status,
        statusText: upstream.statusText,
      });
    }

    const outHeaders = new Headers();
    for (const key of [
      'content-type',
      'content-length',
      'content-range',
      'accept-ranges',
      'etag',
    ]) {
      const value = upstream.headers.get(key);
      if (value) outHeaders.set(key, value);
    }

    const ct = (outHeaders.get('content-type') || '').toLowerCase();
    if (
      hintMime &&
      (!ct || ct.startsWith('application/octet-stream') || ct === 'audio/x-flac')
    ) {
      outHeaders.set('content-type', hintMime);
    }
    if (!outHeaders.has('accept-ranges')) {
      outHeaders.set('accept-ranges', 'bytes');
    }

    let status = upstream.status;
    let parsedRange = null;
    if (status === 206) {
      parsedRange = parseRange(range, hintSize);
      if (!outHeaders.has('content-range')) {
        if (parsedRange) {
          outHeaders.set(
            'content-range',
            'bytes ' +
              parsedRange.start +
              '-' +
              parsedRange.end +
              '/' +
              hintSize
          );
          outHeaders.set('content-length', String(parsedRange.length));
        } else {
          const explicit = parseExplicitRangeBounds(range);
          if (explicit) {
            outHeaders.set(
              'content-range',
              'bytes ' + explicit.start + '-' + explicit.end + '/*'
            );
            outHeaders.set('content-length', String(explicit.length));
          } else {
            status = 200;
          }
        }
      }
    }

    const finalMime =
      outHeaders.get('content-type') || hintMime || 'application/octet-stream';

    // 对 iOS Safari 的小 Range 探测（如 bytes=0-1）实体化为 ArrayBuffer 再回 206，
    // 避免 AppleCoreMedia 拒绝跨源 ReadableStream 206，且不在 2 字节探测阶段抢跑整首缓存。
    const isSmallRangeProbe =
      request.method === 'GET' &&
      status === 206 &&
      parsedRange !== null &&
      parsedRange.length <= SMALL_RANGE_MATERIALIZE_BYTES;

    if (isSmallRangeProbe) {
      const buf = await upstream.arrayBuffer();
      outHeaders.set('content-length', String(buf.byteLength));
      if (hintSize > 0) {
        const end = parsedRange.start + buf.byteLength - 1;
        outHeaders.set(
          'content-range',
          'bytes ' + parsedRange.start + '-' + end + '/' + hintSize
        );
      }
      outHeaders.set('X-Yinxia-Cache', 'MISS');
      // 仅对大于 2 字节的实际播放分段触发后台完整缓存，跳过 bytes=0-1 探测包。
      if (parsedRange.length > 2) {
        scheduleBackgroundWholeFetch(event, encodedId, finalMime, hintSize, token);
      }
      console.log(
        '[Yinxia SW] stream-buf',
        status,
        finalMime,
        outHeaders.get('content-range') || '(full)',
        encodedId
      );
      return new Response(buf, {
        status: 206,
        statusText: 'Partial Content',
        headers: outHeaders,
      });
    }

    // 3. 顺手写入本地缓存（不影响前台流式秒开）。
    if (
      request.method === 'GET' &&
      audioCacheEnabled &&
      audioCacheMaxFileBytes > 0 &&
      (hintSize <= 0 || hintSize <= audioCacheMaxFileBytes)
    ) {
      const isFullFileResponse =
        status === 200 ||
        (status === 206 &&
          parsedRange !== null &&
          parsedRange.start === 0 &&
          hintSize > 0 &&
          parsedRange.end === hintSize - 1);

      if (isFullFileResponse && !inFlightCacheJobs.has(encodedId)) {
        const bgClone = upstream.clone();
        const job = (async () => {
          try {
            const blob = await bgClone.blob();
            await saveBlobToCache(encodedId, blob, finalMime, hintSize);
          } catch (_) {
            // 如果前台流被中途取消导致 clone 中断，不写入半截数据。
          } finally {
            inFlightCacheJobs.delete(encodedId);
          }
        })();
        inFlightCacheJobs.set(encodedId, job);
        event.waitUntil(job);
      } else if (!isFullFileResponse) {
        scheduleBackgroundWholeFetch(event, encodedId, finalMime, hintSize, token);
      }
    }

    outHeaders.set('X-Yinxia-Cache', 'MISS');
    console.log(
      '[Yinxia SW] stream',
      status,
      finalMime,
      outHeaders.get('content-range') || '(full)',
      encodedId
    );

    return new Response(upstream.body, {
      status,
      statusText: status === 206 ? 'Partial Content' : 'OK',
      headers: outHeaders,
    });
  } catch (err) {
    console.error('[Yinxia SW] fetch failed:', err);
    event.waitUntil(
      notifyClients({
        type: 'audioError',
        fileId: safeDecodeId(encodedId),
        status: 502,
        detail: String(err),
      })
    );
    return new Response('无法从 Google Drive 读取音频：' + String(err), {
      status: 502,
    });
  }
}
