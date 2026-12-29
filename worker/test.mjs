// 零依赖 Node.js 自测：验 worker/src/index.js 的 state 签名、Origin 白名单、
// 授权码换令牌 + AES-GCM ticket 封装、以及 /oauth/refresh 与 /oauth/revoke。
import assert from 'node:assert/strict';
import { handleRequest } from './src/index.js';

const env = {
  GOOGLE_CLIENT_ID: 'test-client-id.apps.googleusercontent.com',
  GOOGLE_CLIENT_SECRET: 'test-client-secret',
  SESSION_SECRET: 'super-secret-key-at-least-32-chars-long-123456',
  ALLOWED_ORIGIN: 'https://theflavoroflife.github.io',
};

// 1. /health
{
  const res = await handleRequest(new Request('https://w.example.workers.dev/health'), env);
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.ok, true);
}

// 2. /oauth/login 拒绝非白名单 return_to
{
  const res = await handleRequest(
    new Request('https://w.example.workers.dev/oauth/login?return_to=https://evil.example/&state=abc'),
    env,
  );
  assert.equal(res.status, 403);
}

// 3. /oauth/login -> /oauth/callback -> /oauth/refresh -> /oauth/revoke 全链路
let capturedTicket = '';
{
  const loginRes = await handleRequest(
    new Request(
      'https://w.example.workers.dev/oauth/login?return_to=https%3A%2F%2Ftheflavoroflife.github.io%2Fyinxia%2F&state=nonce-42',
    ),
    env,
  );
  assert.equal(loginRes.status, 302);
  const googleAuthLoc = new URL(loginRes.headers.get('Location'));
  assert.equal(googleAuthLoc.origin, 'https://accounts.google.com');
  assert.equal(googleAuthLoc.searchParams.get('access_type'), 'offline');
  assert.equal(googleAuthLoc.searchParams.get('client_id'), env.GOOGLE_CLIENT_ID);
  const signedState = googleAuthLoc.searchParams.get('state');
  assert.ok(signedState && signedState.includes('.'));

  // 模拟 Google 回调并换取 token
  const fakeFetch = async (url, init) => {
    assert.equal(url, 'https://oauth2.googleapis.com/token');
    assert.equal(init.method, 'POST');
    const params = new URLSearchParams(init.body);
    assert.equal(params.get('grant_type'), 'authorization_code');
    assert.equal(params.get('code'), 'auth-code-xyz');
    assert.equal(params.get('client_secret'), env.GOOGLE_CLIENT_SECRET);
    return new Response(
      JSON.stringify({
        access_token: 'ya29.initial-token',
        expires_in: 3599,
        refresh_token: '1//mock-refresh-token',
      }),
      { status: 200, headers: { 'Content-Type': 'application/json' } },
    );
  };

  const cbRes = await handleRequest(
    new Request(
      `https://w.example.workers.dev/oauth/callback?code=auth-code-xyz&state=${encodeURIComponent(signedState)}`,
    ),
    env,
    fakeFetch,
  );
  assert.equal(cbRes.status, 302);
  const backUrl = new URL(cbRes.headers.get('Location'));
  assert.equal(backUrl.origin, 'https://theflavoroflife.github.io');
  assert.equal(backUrl.pathname, '/yinxia/');
  assert.ok(backUrl.hash.startsWith('#yinxia_auth='));
  const encoded = backUrl.hash.slice('#yinxia_auth='.length);
  const padded = encoded.replace(/-/g, '+').replace(/_/g, '/');
  const payload = JSON.parse(Buffer.from(padded, 'base64').toString('utf8'));
  assert.equal(payload.state, 'nonce-42');
  assert.equal(payload.access_token, 'ya29.initial-token');
  assert.equal(payload.expires_in, 3599);
  assert.ok(payload.ticket.startsWith('v1.'));
  // 确保明文 refresh_token 没泄漏在 ticket 里
  assert.ok(!payload.ticket.includes('mock-refresh-token'));
  capturedTicket = payload.ticket;
}

// 4. /oauth/refresh：非白名单 Origin 拒绝
{
  const res = await handleRequest(
    new Request('https://w.example.workers.dev/oauth/refresh', {
      method: 'POST',
      headers: { Origin: 'https://evil.example', 'Content-Type': 'application/json' },
      body: JSON.stringify({ ticket: capturedTicket }),
    }),
    env,
  );
  assert.equal(res.status, 403);
}

// 5. /oauth/refresh：合法 Origin 静默续期成功
{
  const fakeFetch = async (url, init) => {
    assert.equal(url, 'https://oauth2.googleapis.com/token');
    const params = new URLSearchParams(init.body);
    assert.equal(params.get('grant_type'), 'refresh_token');
    assert.equal(params.get('refresh_token'), '1//mock-refresh-token');
    return new Response(
      JSON.stringify({ access_token: 'ya29.refreshed-token', expires_in: 3600 }),
      { status: 200, headers: { 'Content-Type': 'application/json' } },
    );
  };
  const res = await handleRequest(
    new Request('https://w.example.workers.dev/oauth/refresh', {
      method: 'POST',
      headers: { Origin: 'https://theflavoroflife.github.io', 'Content-Type': 'application/json' },
      body: JSON.stringify({ ticket: capturedTicket }),
    }),
    env,
    fakeFetch,
  );
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('Access-Control-Allow-Origin'), 'https://theflavoroflife.github.io');
  const body = await res.json();
  assert.equal(body.access_token, 'ya29.refreshed-token');
  assert.equal(body.expires_in, 3600);
}

// 6. 篡改 ticket 返回 401
{
  const tampered = capturedTicket.slice(0, -4) + 'AAAA';
  const res = await handleRequest(
    new Request('https://w.example.workers.dev/oauth/refresh', {
      method: 'POST',
      headers: { Origin: 'https://theflavoroflife.github.io', 'Content-Type': 'application/json' },
      body: JSON.stringify({ ticket: tampered }),
    }),
    env,
  );
  assert.equal(res.status, 401);
}

// 7. /oauth/revoke
{
  let revokedToken = '';
  const fakeFetch = async (url, init) => {
    assert.equal(url, 'https://oauth2.googleapis.com/revoke');
    revokedToken = new URLSearchParams(init.body).get('token');
    return new Response('', { status: 200 });
  };
  const res = await handleRequest(
    new Request('https://w.example.workers.dev/oauth/revoke', {
      method: 'POST',
      headers: { Origin: 'https://theflavoroflife.github.io', 'Content-Type': 'application/json' },
      body: JSON.stringify({ ticket: capturedTicket }),
    }),
    env,
    fakeFetch,
  );
  assert.equal(res.status, 200);
  assert.equal(revokedToken, '1//mock-refresh-token');
}

// 8. /lyrics/qq：原名无命中时用 cleanTitle 回退搜 QQ 音乐并返回歌词
{
  const seenUrls = [];
  const fakeFetch = async (url) => {
    seenUrls.push(url);
    if (url.includes('client_search_cp')) {
      const u = new URL(url);
      const w = u.searchParams.get('w');
      const list = w === '暗涌 王菲'
        ? [{ songmid: 'MID_ANYONG', songname: '暗涌', singer: [{ name: '王菲' }], interval: 256 }]
        : [];
      return new Response(JSON.stringify({ code: 0, data: { song: { list } } }), { status: 200 });
    }
    if (url.includes('fcg_query_lyric_new.fcg')) {
      return new Response(
        JSON.stringify({ code: 0, lyric: '[00:10.00]害怕悲剧重演', trans: '' }),
        { status: 200 },
      );
    }
    return new Response('', { status: 404 });
  };
  const res = await handleRequest(
    new Request(
      'https://w.example.workers.dev/lyrics/qq?title=%E6%9A%97%E6%B6%8C%20MTV%E7%89%88&cleanTitle=%E6%9A%97%E6%B6%8C&artist=%E7%8E%8B%E8%8F%B2&durationMs=278000',
      { method: 'GET', headers: { Origin: 'https://theflavoroflife.github.io' } },
    ),
    env,
    fakeFetch,
  );
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('Access-Control-Allow-Origin'), 'https://theflavoroflife.github.io');
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.equal(body.provider, 'qq');
  assert.equal(body.lyric, '[00:10.00]害怕悲剧重演');
  assert.equal(seenUrls.length, 3);
}

// 9. /aggregator/search 拒绝非白名单 Origin
{
  const res = await handleRequest(
    new Request('https://w.example.workers.dev/aggregator/search?q=稻香', {
      method: 'GET',
      headers: { Origin: 'https://evil.example' },
    }),
    env,
  );
  assert.equal(res.status, 403);
}

// 10. /aggregator/search 并发返回网易云 + QQ + 酷狗结果
{
  const fakeFetch = async (url) => {
    if (url.includes('music.163.com/api/search/get/web')) {
      return new Response(
        JSON.stringify({
          code: 200,
          result: {
            songs: [
              { id: 1001, name: '稻香', artists: [{ name: '周杰伦' }], album: { name: '魔杰座' }, duration: 223000 },
            ],
          },
        }),
        { status: 200 },
      );
    }
    if (url.includes('c.y.qq.com/soso/fcgi-bin/client_search_cp')) {
      return new Response(
        JSON.stringify({
          code: 0,
          data: {
            song: {
              list: [
                { songmid: '003aAYrm3GE0Ac', songname: '稻香', singer: [{ name: '周杰伦' }], albumname: '魔杰座', albummid: 'abc', interval: 223, sizeflac: 20000000 },
              ],
            },
          },
        }),
        { status: 200 },
      );
    }
    if (url.includes('mobilecdn.kugou.com')) {
      return new Response(
        JSON.stringify({
          data: {
            info: [
              { hash: 'h128', songname: '稻香', singername: '周杰伦', album_name: '魔杰座', duration: 223, filesize: 3000000, pay_type: 0, price: 0, privilege: 0 },
            ],
          },
        }),
        { status: 200 },
      );
    }
    return new Response('', { status: 404 });
  };
  const res = await handleRequest(
    new Request('https://w.example.workers.dev/aggregator/search?q=%E7%A8%BB%E9%A6%99&sources=netease,qq,kugou', {
      method: 'GET',
      headers: { Origin: 'https://theflavoroflife.github.io' },
    }),
    env,
    fakeFetch,
  );
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.equal(body.tracks.length, 3);
  assert.deepEqual(
    body.tracks.map((t) => t.source),
    ['netease', 'qq', 'kugou'],
  );
}

// 11. /aggregator/resolve 网易云自动升级 HTTPS + 酷狗带 MD5 key
{
  let seenKugouKey = '';
  const fakeFetch = async (url) => {
    if (url.includes('dm.jfjt.cc/Song_V1')) {
      return new Response(
        JSON.stringify({
          status: 200,
          data: { url: 'http://m701.music.126.net/test/song.flac', size: '25.5MB' },
        }),
        { status: 200 },
      );
    }
    if (url.includes('trackercdn.kugou.com/i/v2/')) {
      seenKugouKey = new URL(url).searchParams.get('key') || '';
      return new Response(
        JSON.stringify({ status: 1, mp3Url: ['https://fspc.kugou.com/demo.flac'] }),
        { status: 200 },
      );
    }
    return new Response('', { status: 404 });
  };

  const wyRes = await handleRequest(
    new Request('https://w.example.workers.dev/aggregator/resolve?source=netease&id=1001', {
      method: 'GET',
      headers: { Origin: 'https://theflavoroflife.github.io' },
    }),
    env,
    fakeFetch,
  );
  assert.equal(wyRes.status, 200);
  const wyBody = await wyRes.json();
  assert.equal(wyBody.url, 'https://m701.music.126.net/test/song.flac');
  assert.equal(wyBody.ext, 'flac');

  const kgRes = await handleRequest(
    new Request('https://w.example.workers.dev/aggregator/resolve?source=kugou&id=ABC123', {
      method: 'GET',
      headers: { Origin: 'https://theflavoroflife.github.io' },
    }),
    env,
    fakeFetch,
  );
  assert.equal(kgRes.status, 200);
  assert.equal(seenKugouKey.length, 32);
  const kgBody = await kgRes.json();
  assert.equal(kgBody.via, 'kugou-cdn');
}

console.log('worker/test.mjs: all 11 assertions passed!');
