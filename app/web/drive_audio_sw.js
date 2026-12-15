// design.md §24.4 / §24.10：静态网页端（GitHub Pages + Google Drive）的音频代理与本地缓存 SW。
//
// 作用：
//   1. 拦截同源的 `/drive-audio/<fileId>?mime=...&size=...` 请求；
//   2. 先查浏览器 Cache Storage（`yinxia-drive-audio-v1`）：命中则直接按 Range 切出
//      206 / 200 响应秒播（0 流量、0 延迟，未登录 / 断网也能播已缓存的歌）；
//   3. 未命中时补上主页面经 MessageChannel 同步过来的 Google access_token 与 Range 头
//      向 Google Drive 流式取音频；若开启本地缓存且文件大小在有效上限内，顺手把完整
//      音频写进 Cache Storage（优先复用本次完整流的 clone，零重复流量），完成后通知
//      主页面更新 LRU 索引并按上限淘汰旧歌。
const AUDIO_CACHE_NAME = 'yinxia-drive-audio-v1';
const CACHE_KEY_PREFIX = 'https://yinxia.cache/drive-audio/';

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

self.addEventListener('message', (event) => {
  const data = event.data;
  if (!data || typeof data !== 'object') return;
  if (data.type === 'setToken' && typeof data.token === 'string') {
    driveAccessToken = data.token;
    if (event.ports && event.ports[0]) {
      event.ports[0].postMessage({ ok: true });
    }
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

  const encodedId = url.pathname.slice(idx + marker.length);
  if (!encodedId || encodedId.includes('/')) return;

  const hintMime = url.searchParams.get('mime') || '';
  const hintSize = parseInt(url.searchParams.get('size') || '0', 10) || 0;
  event.respondWith(
    proxyDriveAudio(event, encodedId, hintMime, hintSize)
  );
});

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
    if (parsed) {
      const slice = isHead ? null : blob.slice(parsed.start, parsed.end + 1);
      return new Response(slice, {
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
    console.log('[Yinxia SW] cache HIT', fileId, request.headers.get('Range') || '(full)');
    event.waitUntil(notifyClients({ type: 'audioCacheHit', fileId }));
    return serveFromCache(cached, request, hintMime);
  }

  // 2. 未命中缓存：校验登录令牌并从 Google Drive 流式透传。
  const token = driveAccessToken;
  if (!token) {
    console.error('[Yinxia SW] missing Drive access token for', encodedId);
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
      console.error(
        '[Yinxia SW] Drive upstream HTTP',
        upstream.status,
        encodedId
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
          if (!outHeaders.has('content-length')) {
            outHeaders.set('content-length', String(parsedRange.length));
          }
        } else {
          // 无法还原 Content-Range 时退回 200，避免浏览器因缺头直接拒播。
          status = 200;
        }
      }
    }

    const finalMime =
      outHeaders.get('content-type') || hintMime || 'application/octet-stream';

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
        // 浏览器发的是局部 Range 探测/跳转：不重复等，后台拉一份完整音频写进缓存。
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
    return new Response('无法从 Google Drive 读取音频：' + String(err), {
      status: 502,
    });
  }
}
