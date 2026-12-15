// design.md §24.4：静态网页端（GitHub Pages + Google Drive）的极薄音频代理 Service Worker。
//
// 只在云端模式下由 browser_google_auth.dart 主动注册（电脑网页服务模式不会注册它）。
// 作用：`<audio src="drive-audio/<fileId>">` 发出的请求无法携带 `Authorization: Bearer`，
// 这里拦截同源的 `/drive-audio/<fileId>`，补上主页面同步过来的 Google access_token 和
// 原始 Range 请求头，向 Google Drive API v3 流式取音频并原样透传 206 / 200 响应。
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

  event.respondWith(proxyDriveAudio(event.request, encodedId));
});

async function proxyDriveAudio(request, encodedId) {
  if (!driveAccessToken) {
    return new Response('Google Drive 登录已失效，请重新授权', { status: 401 });
  }
  const driveUrl =
    'https://www.googleapis.com/drive/v3/files/' + encodedId + '?alt=media';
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
    if (!outHeaders.has('accept-ranges')) {
      outHeaders.set('accept-ranges', 'bytes');
    }
    return new Response(upstream.body, {
      status: upstream.status,
      statusText: upstream.statusText,
      headers: outHeaders,
    });
  } catch (err) {
    return new Response('无法从 Google Drive 读取音频：' + String(err), {
      status: 502,
    });
  }
}
