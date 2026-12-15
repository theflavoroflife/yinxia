// design.md §24.4：静态网页端（GitHub Pages + Google Drive）的极薄音频代理 Service Worker。
//
// 作用：`<audio src="drive-audio/<fileId>?mime=audio/flac&size=12345">` 发出的请求无法携带
// `Authorization: Bearer`，这里拦截同源的 `/drive-audio/<fileId>`，补上主页面经
// MessageChannel 同步过来的 Google access_token 和原始 Range 请求头，向 Google Drive
// API v3 流式取音频并透传 206 / 200 响应。
//
// 两个浏览器实测坑：
//   1. `Content-Range` 不在 CORS 安全列表里，跨域 fetch 时 `upstream.headers.get('content-range')`
//      可能读到 null，导致回给 `<audio>` 的 206 缺 Content-Range 而无法播放。用查询参数 `size`
//      + 请求头的 `Range` 还原标准 `Content-Range` 和 `Content-Length`；
//   2. Drive 对 FLAC 有时回 `application/octet-stream` / `audio/x-flac`，用 `mime` 参数兜底。
let driveAccessToken = '';

self.addEventListener('install', (event) => {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener('message', (event) => {
  const data = event.data;
  if (data && data.type === 'setToken' && typeof data.token === 'string') {
    driveAccessToken = data.token;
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
    proxyDriveAudio(event.request, encodedId, hintMime, hintSize)
  );
});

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

async function proxyDriveAudio(request, encodedId, hintMime, hintSize) {
  if (!driveAccessToken) {
    console.error('[Yinxia SW] missing Drive access token for', encodedId);
    return new Response('Google Drive 登录已失效，请重新授权', { status: 401 });
  }
  const driveUrl =
    'https://www.googleapis.com/drive/v3/files/' +
    encodedId +
    '?alt=media&supportsAllDrives=true';
  const headers = new Headers();
  headers.set('Authorization', 'Bearer ' + driveAccessToken);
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
    if (status === 206 && !outHeaders.has('content-range')) {
      const parsed = parseRange(range, hintSize);
      if (parsed) {
        outHeaders.set(
          'content-range',
          'bytes ' + parsed.start + '-' + parsed.end + '/' + hintSize
        );
        if (!outHeaders.has('content-length')) {
          outHeaders.set('content-length', String(parsed.length));
        }
      } else {
        // 无法还原 Content-Range 时退回 200，避免浏览器因缺头直接拒播。
        status = 200;
      }
    }

    console.log(
      '[Yinxia SW] stream',
      status,
      outHeaders.get('content-type'),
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
