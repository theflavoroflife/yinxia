// 音匣（Yinxia）静态网页端 Google OAuth 自动续期 Cloudflare Worker（design.md §24.8）。
//
// 作用：解决纯前端 GIS 令牌 1 小时过期且刷新需重登的问题。
//   · 只代理 OAuth 授权码换令牌与 refresh_token 静默续期（每次 < 2 KB），音频流仍然由浏览器直连 Google Drive；
//   · 不依赖任何第三方 Cookie（规避 iOS Safari ITP 拦截）：refresh_token 由 Worker 用 SESSION_SECRET
//     经 AES-256-GCM 加密成不透明票据（ticket）交给前端存 localStorage，浏览器无法解出 refresh_token 或 client_secret；
//   · 零外部依赖，可直接用 `wrangler deploy` 部署，也可整文件粘贴进 Cloudflare Dashboard 编辑器运行。
//
// 必需环境变量（Worker Settings -> Variables and Secrets）：
//   GOOGLE_CLIENT_ID      Google Cloud「Web 应用」OAuth 客户端 ID
//   GOOGLE_CLIENT_SECRET  对应的客户端密钥（Secret）
//   SESSION_SECRET        任意 32 字节以上随机字符串，用于加密 ticket 与签发 state（Secret）
//   ALLOWED_ORIGIN        允许回跳与调用的网页源，如 https://theflavoroflife.github.io（多个用逗号分隔）

const GOOGLE_AUTH_URL = 'https://accounts.google.com/o/oauth2/v2/auth';
const GOOGLE_TOKEN_URL = 'https://oauth2.googleapis.com/token';
const GOOGLE_REVOKE_URL = 'https://oauth2.googleapis.com/revoke';
const DRIVE_SCOPES = [
  'https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/drive.appdata',
].join(' ');

const STATE_TTL_MS = 10 * 60 * 1000; // OAuth 登录态 10 分钟有效
const enc = new TextEncoder();
const dec = new TextDecoder();

export default {
  async fetch(request, env) {
    try {
      return await handleRequest(request, env);
    } catch (err) {
      return jsonResponse(
        { error: 'internal_error', message: String(err?.message || err) },
        500,
        corsHeaders(request, env),
      );
    }
  },
};

export async function handleRequest(request, env, fetchImpl = fetch) {
  const url = new URL(request.url);
  const path = url.pathname.replace(/\/+$/, '') || '/';

  if (request.method === 'OPTIONS') {
    const cors = corsHeaders(request, env);
    if (!cors['Access-Control-Allow-Origin']) {
      return new Response('Forbidden origin', { status: 403 });
    }
    return new Response(null, { status: 204, headers: cors });
  }

  if (request.method === 'GET' && path === '/health') {
    return jsonResponse({ ok: true, service: 'yinxia-oauth-worker' }, 200, corsHeaders(request, env));
  }

  if (request.method === 'GET' && path === '/oauth/login') {
    return handleLogin(url, env);
  }

  if (request.method === 'GET' && path === '/oauth/callback') {
    return handleCallback(url, env, fetchImpl);
  }

  if (request.method === 'POST' && path === '/oauth/refresh') {
    return handleRefresh(request, env, fetchImpl);
  }

  if (request.method === 'POST' && path === '/oauth/revoke') {
    return handleRevoke(request, env, fetchImpl);
  }

  if (request.method === 'GET' && path === '/lyrics/qq') {
    return handleQqLyrics(request, url, env, fetchImpl);
  }

  if (request.method === 'GET' && path === '/aggregator/search') {
    return handleAggregatorSearch(request, url, env, fetchImpl);
  }

  if (request.method === 'GET' && path === '/aggregator/resolve') {
    return handleAggregatorResolve(request, url, env, fetchImpl);
  }

  return jsonResponse({ error: 'not_found' }, 404, corsHeaders(request, env));
}

function allowedOrigins(env) {
  return String(env?.ALLOWED_ORIGIN || '')
    .split(',')
    .map((s) => s.trim().replace(/\/+$/, ''))
    .filter(Boolean);
}

function isOriginAllowed(origin, env) {
  if (!origin) return false;
  const clean = origin.replace(/\/+$/, '');
  return allowedOrigins(env).includes(clean);
}

function corsHeaders(request, env) {
  const origin = request.headers.get('Origin') || '';
  const headers = {
    Vary: 'Origin',
    'Cache-Control': 'no-store',
  };
  if (isOriginAllowed(origin, env)) {
    headers['Access-Control-Allow-Origin'] = origin;
    headers['Access-Control-Allow-Methods'] = 'GET, POST, OPTIONS';
    headers['Access-Control-Allow-Headers'] = 'Content-Type';
    headers['Access-Control-Max-Age'] = '86400';
  }
  return headers;
}

function requireEnv(env, keys) {
  for (const key of keys) {
    if (!env || !env[key] || !String(env[key]).trim()) {
      throw new Error(`Worker 缺少环境变量：${key}`);
    }
  }
}

async function handleLogin(url, env) {
  requireEnv(env, ['GOOGLE_CLIENT_ID', 'SESSION_SECRET', 'ALLOWED_ORIGIN']);
  const returnToRaw = url.searchParams.get('return_to') || '';
  const clientState = url.searchParams.get('state') || '';
  if (!returnToRaw || !clientState || clientState.length > 128) {
    return jsonResponse({ error: 'invalid_request', message: '缺少 return_to 或 state' }, 400);
  }
  let returnUrl;
  try {
    returnUrl = new URL(returnToRaw);
  } catch {
    return jsonResponse({ error: 'invalid_return_to' }, 400);
  }
  if (!isOriginAllowed(returnUrl.origin, env)) {
    return jsonResponse(
      { error: 'origin_not_allowed', message: `回跳来源不在 ALLOWED_ORIGIN 白名单内：${returnUrl.origin}` },
      403,
    );
  }

  // 去掉原 URL 里的 fragment，避免拼出双 #。
  returnUrl.hash = '';
  const statePayload = {
    s: clientState,
    r: returnUrl.toString(),
    e: Date.now() + STATE_TTL_MS,
  };
  const signedState = await signState(statePayload, env.SESSION_SECRET);
  const callbackUri = `${url.origin}/oauth/callback`;

  const authUrl = new URL(GOOGLE_AUTH_URL);
  authUrl.searchParams.set('client_id', env.GOOGLE_CLIENT_ID.trim());
  authUrl.searchParams.set('redirect_uri', callbackUri);
  authUrl.searchParams.set('response_type', 'code');
  authUrl.searchParams.set('scope', DRIVE_SCOPES);
  authUrl.searchParams.set('access_type', 'offline');
  authUrl.searchParams.set('include_granted_scopes', 'true');
  authUrl.searchParams.set('prompt', 'consent select_account');
  authUrl.searchParams.set('state', signedState);

  return Response.redirect(authUrl.toString(), 302);
}

async function handleCallback(url, env, fetchImpl) {
  requireEnv(env, ['GOOGLE_CLIENT_ID', 'GOOGLE_CLIENT_SECRET', 'SESSION_SECRET', 'ALLOWED_ORIGIN']);
  const signedState = url.searchParams.get('state') || '';
  const stateData = await verifyState(signedState, env.SESSION_SECRET);
  if (!stateData || !stateData.r || !stateData.s) {
    return new Response('登录状态无效或已过期，请返回音匣重新点击登录。', {
      status: 400,
      headers: { 'Content-Type': 'text/plain; charset=UTF-8' },
    });
  }
  let returnUrl;
  try {
    returnUrl = new URL(stateData.r);
  } catch {
    return new Response('回跳地址无效', { status: 400 });
  }
  if (!isOriginAllowed(returnUrl.origin, env)) {
    return new Response('回跳来源未授权', { status: 403 });
  }

  const oauthError = url.searchParams.get('error');
  if (oauthError) {
    const desc = url.searchParams.get('error_description') || oauthError;
    return redirectWithError(returnUrl, `Google 授权取消或失败：${desc}`);
  }

  const code = url.searchParams.get('code') || '';
  if (!code) {
    return redirectWithError(returnUrl, 'Google 未返回授权码');
  }

  const callbackUri = `${url.origin}/oauth/callback`;
  const form = new URLSearchParams({
    code,
    client_id: env.GOOGLE_CLIENT_ID.trim(),
    client_secret: env.GOOGLE_CLIENT_SECRET.trim(),
    redirect_uri: callbackUri,
    grant_type: 'authorization_code',
  });

  const tokenRes = await fetchImpl(GOOGLE_TOKEN_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: form.toString(),
  });
  const tokenJson = await safeJson(tokenRes);
  if (!tokenRes.ok || !tokenJson?.access_token) {
    const msg = tokenJson?.error_description || tokenJson?.error || `HTTP ${tokenRes.status}`;
    return redirectWithError(returnUrl, `换取访问令牌失败：${msg}`);
  }

  let ticket = '';
  if (tokenJson.refresh_token) {
    ticket = await sealTicket(
      { rt: tokenJson.refresh_token, iat: Date.now() },
      env.SESSION_SECRET,
    );
  }

  const payload = {
    state: stateData.s,
    access_token: tokenJson.access_token,
    expires_in: Number(tokenJson.expires_in) || 3600,
    ...(ticket ? { ticket } : {}),
  };
  const encoded = base64UrlEncode(enc.encode(JSON.stringify(payload)));
  returnUrl.hash = `yinxia_auth=${encoded}`;
  return Response.redirect(returnUrl.toString(), 302);
}

async function handleRefresh(request, env, fetchImpl) {
  const cors = corsHeaders(request, env);
  if (!cors['Access-Control-Allow-Origin']) {
    return jsonResponse({ error: 'origin_not_allowed' }, 403, cors);
  }
  requireEnv(env, ['GOOGLE_CLIENT_ID', 'GOOGLE_CLIENT_SECRET', 'SESSION_SECRET']);

  const body = await safeJson(request);
  const ticket = typeof body?.ticket === 'string' ? body.ticket.trim() : '';
  if (!ticket) {
    return jsonResponse({ error: 'missing_ticket', message: '缺少续期票据' }, 400, cors);
  }

  const opened = await openTicket(ticket, env.SESSION_SECRET);
  if (!opened || typeof opened.rt !== 'string' || !opened.rt) {
    return jsonResponse({ error: 'invalid_ticket', message: '续期票据无效，请重新登录' }, 401, cors);
  }

  const form = new URLSearchParams({
    client_id: env.GOOGLE_CLIENT_ID.trim(),
    client_secret: env.GOOGLE_CLIENT_SECRET.trim(),
    refresh_token: opened.rt,
    grant_type: 'refresh_token',
  });
  const tokenRes = await fetchImpl(GOOGLE_TOKEN_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: form.toString(),
  });
  const tokenJson = await safeJson(tokenRes);
  if (!tokenRes.ok || !tokenJson?.access_token) {
    const errCode = tokenJson?.error || 'refresh_failed';
    const status = errCode === 'invalid_grant' ? 401 : 502;
    return jsonResponse(
      {
        error: errCode,
        message: tokenJson?.error_description || 'Google 刷新令牌已失效，请重新登录',
      },
      status,
      cors,
    );
  }

  const out = {
    access_token: tokenJson.access_token,
    expires_in: Number(tokenJson.expires_in) || 3600,
  };
  if (tokenJson.refresh_token && tokenJson.refresh_token !== opened.rt) {
    out.ticket = await sealTicket(
      { rt: tokenJson.refresh_token, iat: Date.now() },
      env.SESSION_SECRET,
    );
  }
  return jsonResponse(out, 200, cors);
}

async function handleRevoke(request, env, fetchImpl) {
  const cors = corsHeaders(request, env);
  if (!cors['Access-Control-Allow-Origin']) {
    return jsonResponse({ error: 'origin_not_allowed' }, 403, cors);
  }
  requireEnv(env, ['SESSION_SECRET']);

  const body = await safeJson(request);
  const ticket = typeof body?.ticket === 'string' ? body.ticket.trim() : '';
  if (ticket) {
    const opened = await openTicket(ticket, env.SESSION_SECRET);
    if (opened?.rt) {
      await fetchImpl(GOOGLE_REVOKE_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({ token: opened.rt }).toString(),
      }).catch(() => {});
    }
  }
  return jsonResponse({ ok: true }, 200, cors);
}

function redirectWithError(returnUrl, message) {
  const target = new URL(returnUrl.toString());
  target.hash = `yinxia_auth_error=${encodeURIComponent(message)}`;
  return Response.redirect(target.toString(), 302);
}

async function safeJson(resOrReq) {
  try {
    return await resOrReq.json();
  } catch {
    return null;
  }
}

function jsonResponse(data, status, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=UTF-8',
      'Cache-Control': 'no-store',
      ...extraHeaders,
    },
  });
}

// —— Web Crypto：HMAC-SHA256 签发 state + AES-256-GCM 封装 refresh_token ——

async function deriveKeyBytes(secret, purpose) {
  const hash = await crypto.subtle.digest('SHA-256', enc.encode(`${purpose}\n${secret}`));
  return new Uint8Array(hash);
}

async function signState(payload, secret) {
  const body = base64UrlEncode(enc.encode(JSON.stringify(payload)));
  const keyBytes = await deriveKeyBytes(secret, 'yinxia-oauth-state-v1');
  const key = await crypto.subtle.importKey(
    'raw',
    keyBytes,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign('HMAC', key, enc.encode(body));
  return `${body}.${base64UrlEncode(new Uint8Array(sig))}`;
}

async function verifyState(token, secret) {
  const parts = String(token || '').split('.');
  if (parts.length !== 2) return null;
  const [body, sigB64] = parts;
  const sigBytes = base64UrlDecode(sigB64);
  if (!sigBytes) return null;
  const keyBytes = await deriveKeyBytes(secret, 'yinxia-oauth-state-v1');
  const key = await crypto.subtle.importKey(
    'raw',
    keyBytes,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['verify'],
  );
  const ok = await crypto.subtle.verify('HMAC', key, sigBytes, enc.encode(body));
  if (!ok) return null;
  try {
    const parsed = JSON.parse(dec.decode(base64UrlDecode(body)));
    if (!parsed || typeof parsed.e !== 'number' || Date.now() > parsed.e) return null;
    return parsed;
  } catch {
    return null;
  }
}

async function sealTicket(payload, secret) {
  const keyBytes = await deriveKeyBytes(secret, 'yinxia-oauth-ticket-v1');
  const key = await crypto.subtle.importKey('raw', keyBytes, 'AES-GCM', false, ['encrypt']);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const plain = enc.encode(JSON.stringify(payload));
  const cipher = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv, additionalData: enc.encode('yinxia-ticket-v1') },
    key,
    plain,
  );
  return `v1.${base64UrlEncode(iv)}.${base64UrlEncode(new Uint8Array(cipher))}`;
}

async function openTicket(ticket, secret) {
  const parts = String(ticket || '').split('.');
  if (parts.length !== 3 || parts[0] !== 'v1') return null;
  const iv = base64UrlDecode(parts[1]);
  const cipher = base64UrlDecode(parts[2]);
  if (!iv || iv.length !== 12 || !cipher || cipher.length < 17) return null;
  const keyBytes = await deriveKeyBytes(secret, 'yinxia-oauth-ticket-v1');
  const key = await crypto.subtle.importKey('raw', keyBytes, 'AES-GCM', false, ['decrypt']);
  try {
    const plain = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv, additionalData: enc.encode('yinxia-ticket-v1') },
      key,
      cipher,
    );
    return JSON.parse(dec.decode(plain));
  } catch {
    return null;
  }
}

function base64UrlEncode(bytes) {
  let bin = '';
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function base64UrlDecode(str) {
  if (!str || typeof str !== 'string') return null;
  const norm = str.replace(/-/g, '+').replace(/_/g, '/');
  const pad = norm.length % 4 === 0 ? '' : '='.repeat(4 - (norm.length % 4));
  try {
    const bin = atob(norm + pad);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) {
      out[i] = bin.charCodeAt(i);
    }
    return out;
  } catch {
    return null;
  }
}

const QQ_SEARCH_URL = 'https://c.y.qq.com/soso/fcgi-bin/client_search_cp';
const QQ_LYRIC_URL = 'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg';
const QQ_HEADERS = {
  'User-Agent': 'Yinxia-Worker/1.0',
  Referer: 'https://y.qq.com/',
};

function normalizeLyricText(s) {
  return String(s || '')
    .normalize('NFKC')
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, '');
}

function stripLyricBrackets(s) {
  let out = String(s || '');
  let prev;
  do {
    prev = out;
    out = out.replace(/[(\[（【][^)\]）】]*[)\]）】]/g, ' ');
  } while (out !== prev);
  return out.trim();
}

function scoreQqSong(song, query) {
  const ct = normalizeLyricText(song.songname);
  const cCore = normalizeLyricText(stripLyricBrackets(song.songname));
  if (!ct) return null;
  let titleScore = null;
  if (ct === query.qt) {
    titleScore = 1;
  } else if (query.qCore && (cCore === query.qCore || ct === query.qCore)) {
    titleScore = 0.8;
  } else {
    return null;
  }

  const candArtists = Array.isArray(song.singer)
    ? song.singer.map((x) => normalizeLyricText(x?.name)).filter(Boolean)
    : [];
  let artistScore = 0.5;
  if (query.artists.length > 0) {
    if (candArtists.length === 0) return null;
    let best = 0;
    for (const qa of query.artists) {
      for (const ca of candArtists) {
        if (qa === ca) best = 1;
        else if (qa.length >= 2 && ca.length >= 2 && (qa.includes(ca) || ca.includes(qa)) && best < 0.5) {
          best = 0.5;
        }
      }
    }
    if (best === 0) return null;
    artistScore = best;
  }

  const durMs = Number(song.interval || 0) * 1000;
  let durScore = 0;
  if (query.durationMs > 0 && durMs > 0) {
    const diff = Math.abs(query.durationMs - durMs);
    if (diff <= 2000) durScore = 1;
    else if (diff <= 5000) durScore = 0.5;
    else if (diff <= query.maxDurDiff) durScore = 0;
    else return null;
  } else if (query.artists.length === 0) {
    return null;
  }

  const cRaw = String(song.songname || '').toLowerCase();
  if ((cRaw.includes('伴奏') || /\b(instrumental|karaoke)\b/.test(cRaw)) && !query.qRaw.includes('伴奏')) {
    return null;
  }
  return titleScore * 4 + artistScore * 2 + durScore * 2;
}

async function searchQqSongs(keyword, fetchImpl) {
  const u = new URL(QQ_SEARCH_URL);
  u.searchParams.set('cr', '1');
  u.searchParams.set('format', 'json');
  u.searchParams.set('p', '1');
  u.searchParams.set('n', '10');
  u.searchParams.set('w', keyword);
  u.searchParams.set('grzhcmd', '4');
  const res = await fetchImpl(u.toString(), { headers: QQ_HEADERS });
  if (!res.ok) return [];
  const data = await res.json().catch(() => null);
  if (!data || data.code !== 0) return [];
  const list = data?.data?.song?.list;
  return Array.isArray(list) ? list : [];
}

async function handleQqLyrics(request, url, env, fetchImpl) {
  const cors = corsHeaders(request, env);
  if (!cors['Access-Control-Allow-Origin']) {
    return jsonResponse({ error: 'forbidden_origin' }, 403, cors);
  }
  const title = (url.searchParams.get('title') || '').trim();
  const cleanTitle = (url.searchParams.get('cleanTitle') || title).trim() || title;
  const artist = (url.searchParams.get('artist') || '').trim();
  const durationMs = Math.max(0, Number(url.searchParams.get('durationMs') || 0) || 0);
  if (!title) {
    return jsonResponse({ error: 'invalid_request', message: '缺少 title' }, 400, cors);
  }

  const qRaw = title.toLowerCase();
  const query = {
    qRaw,
    qt: normalizeLyricText(title),
    qCore: normalizeLyricText(cleanTitle),
    artists: artist
      .split(/\s*[/、,;；&]\s*|\s+(?:feat\.?|ft\.?|featuring)\s+/i)
      .map(normalizeLyricText)
      .filter(Boolean),
    durationMs,
    maxDurDiff: /(mtv|mv|ktv|live|现场|剧场|电影)/i.test(qRaw) ? 35000 : 15000,
  };

  const primaryKw = artist ? `${title} ${artist}` : title;
  let songs = await searchQqSongs(primaryKw, fetchImpl);
  const pick = (items) => {
    let best = null;
    let bestScore = -Infinity;
    for (const s of items) {
      if (!s?.songmid) continue;
      const sc = scoreQqSong(s, query);
      if (sc !== null && sc > bestScore) {
        best = s;
        bestScore = sc;
      }
    }
    return best;
  };

  let best = pick(songs);
  if (!best && cleanTitle !== title) {
    const cleanKw = artist ? `${cleanTitle} ${artist}` : cleanTitle;
    songs = await searchQqSongs(cleanKw, fetchImpl);
    best = pick(songs);
  }
  if (!best) {
    return jsonResponse({ ok: false, error: 'not_found' }, 404, cors);
  }

  const lyricUrl = new URL(QQ_LYRIC_URL);
  lyricUrl.searchParams.set('format', 'json');
  lyricUrl.searchParams.set('nobase64', '1');
  lyricUrl.searchParams.set('songmid', best.songmid);
  const lyricRes = await fetchImpl(lyricUrl.toString(), { headers: QQ_HEADERS });
  if (!lyricRes.ok) {
    return jsonResponse({ ok: false, error: 'upstream_error' }, 502, cors);
  }
  const lyricData = await lyricRes.json().catch(() => null);
  const lyric = String(lyricData?.lyric || '').trim();
  if (!lyricData || lyricData.code !== 0 || !lyric) {
    return jsonResponse({ ok: false, error: 'not_found' }, 404, cors);
  }
  return jsonResponse(
    {
      ok: true,
      provider: 'qq',
      lyric,
      trans: String(lyricData.trans || '').trim(),
      title: String(best.songname || ''),
    },
    200,
    { ...cors, 'Cache-Control': 'public, max-age=3600' },
  );
}

// —— 免登录聚合搜歌代理（纯 JSON，不触碰任何账号凭证；音频流仍由浏览器直连 CDN） ——

const AGG_DESKTOP_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const AGG_KUWO_UA = 'okhttp/3.10.0';
const AGG_KUWO_SOURCES = [
  'kwplayerhd_ar_4.3.0.8_tianbao_T1A_qirui.apk',
  'kwplayercar_ar_6.0.0.9_B_jiakong_vh.apk',
  'kwplayercar_ar_6.0.1.0_apk_keluze.apk',
  'kwplayer_ar_4.4.2.7_B_nuoweida_vh.apk',
];
const AGG_PLAYABLE_EXTS = new Set(['flac', 'mp3', 'm4a', 'ogg', 'wav', 'ape']);

function aggExtFromUrl(raw) {
  const low = String(raw || '').toLowerCase().split('?')[0];
  for (const ext of AGG_PLAYABLE_EXTS) {
    if (low.endsWith(`.${ext}`)) return ext;
  }
  return '';
}

function aggParseSizeBytes(raw) {
  const s = String(raw || '').trim().toLowerCase();
  if (!s) return 0;
  let factor = 1;
  let num = s;
  if (s.endsWith('gb')) {
    factor = 1073741824;
    num = s.slice(0, -2);
  } else if (s.endsWith('mb')) {
    factor = 1048576;
    num = s.slice(0, -2);
  } else if (s.endsWith('kb')) {
    factor = 1024;
    num = s.slice(0, -2);
  } else if (s.endsWith('b')) {
    factor = 1;
    num = s.slice(0, -1);
  }
  const v = Number(num.trim());
  return Number.isFinite(v) && v > 0 ? Math.round(v * factor) : 0;
}

function aggPreferHttps(rawUrl) {
  const s = String(rawUrl || '').trim();
  if (!s.startsWith('http://')) return s;
  try {
    const u = new URL(s);
    if (u.hostname.endsWith('.music.126.net') || u.hostname.endsWith('.y.qq.com') || u.hostname.endsWith('.qqmusic.qq.com')) {
      u.protocol = 'https:';
      return u.toString();
    }
  } catch {
    return s;
  }
  return s;
}

function aggWithTimeout(promise, ms) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('timeout')), ms);
    promise.then(
      (v) => {
        clearTimeout(timer);
        resolve(v);
      },
      (e) => {
        clearTimeout(timer);
        reject(e);
      },
    );
  });
}

function aggMd5Hex(input) {
  const bytes = enc.encode(String(input));
  const len = bytes.length;
  const words = new Uint32Array((((len + 8) >>> 6) + 1) * 16);
  for (let i = 0; i < len; i++) words[i >> 2] |= bytes[i] << ((i % 4) * 8);
  words[len >> 2] |= 0x80 << ((len % 4) * 8);
  words[words.length - 2] = (len * 8) >>> 0;
  words[words.length - 1] = Math.floor((len * 8) / 0x100000000);

  const rol = (x, n) => (x << n) | (x >>> (32 - n));
  const s = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
  ];
  const k = new Uint32Array(64);
  for (let i = 0; i < 64; i++) k[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000) >>> 0;

  let a0 = 0x67452301;
  let b0 = 0xefcdab89;
  let c0 = 0x98badcfe;
  let d0 = 0x10325476;
  for (let i = 0; i < words.length; i += 16) {
    let a = a0;
    let b = b0;
    let c = c0;
    let d = d0;
    for (let j = 0; j < 64; j++) {
      let f = 0;
      let g = 0;
      if (j < 16) {
        f = (b & c) | (~b & d);
        g = j;
      } else if (j < 32) {
        f = (d & b) | (~d & c);
        g = (5 * j + 1) % 16;
      } else if (j < 48) {
        f = b ^ c ^ d;
        g = (3 * j + 5) % 16;
      } else {
        f = c ^ (b | ~d);
        g = (7 * j) % 16;
      }
      const tmp = d;
      d = c;
      c = b;
      const sum = (a + f + k[j] + words[i + g]) >>> 0;
      b = (b + rol(sum, s[j])) >>> 0;
      a = tmp;
    }
    a0 = (a0 + a) >>> 0;
    b0 = (b0 + b) >>> 0;
    c0 = (c0 + c) >>> 0;
    d0 = (d0 + d) >>> 0;
  }
  const toHex = (n) => {
    let out = '';
    for (let i = 0; i < 4; i++) out += ((n >>> (i * 8)) & 0xff).toString(16).padStart(2, '0');
    return out;
  };
  return toHex(a0) + toHex(b0) + toHex(c0) + toHex(d0);
}

async function aggSearchNetease(keyword, limit, fetchImpl) {
  const res = await fetchImpl('https://music.163.com/api/search/get/web', {
    method: 'POST',
    headers: {
      'User-Agent': AGG_DESKTOP_UA,
      Referer: 'https://music.163.com/',
      'Content-Type': 'application/x-www-form-urlencoded',
    },
    body: new URLSearchParams({ s: keyword, type: '1', offset: '0', limit: String(limit) }).toString(),
  });
  if (!res.ok) return [];
  const data = await res.json().catch(() => null);
  const songs = data?.code === 200 ? data?.result?.songs : null;
  if (!Array.isArray(songs)) return [];
  return songs
    .filter((s) => s && s.id && String(s.id) !== '0')
    .map((s) => {
      const artists = Array.isArray(s.artists || s.ar)
        ? (s.artists || s.ar).map((a) => String(a?.name || '').trim()).filter(Boolean).join(' / ')
        : '';
      const durMs = Number(s.duration || s.dt || 0) || 0;
      return {
        source: 'netease',
        id: String(s.id),
        title: String(s.name || '').trim(),
        artist: artists,
        album: String((s.album || s.al)?.name || '').trim(),
        durationSec: durMs > 0 ? Math.floor(durMs / 1000) : 0,
        ext: '',
        sizeBytes: 0,
        coverUrl: '',
      };
    });
}

async function aggSearchQq(keyword, limit, fetchImpl) {
  const u = new URL('https://c.y.qq.com/soso/fcgi-bin/client_search_cp');
  u.searchParams.set('format', 'json');
  u.searchParams.set('p', '1');
  u.searchParams.set('n', String(limit));
  u.searchParams.set('w', keyword);
  u.searchParams.set('grzhcmd', '4');
  const res = await fetchImpl(u.toString(), { headers: QQ_HEADERS });
  if (!res.ok) return [];
  const data = await res.json().catch(() => null);
  const list = data?.code === 0 ? data?.data?.song?.list : null;
  if (!Array.isArray(list)) return [];
  return list
    .filter((s) => s && s.songmid)
    .map((s) => {
      const singers = Array.isArray(s.singer)
        ? s.singer.map((x) => String(x?.name || '').trim()).filter(Boolean).join(' / ')
        : '';
      const albumMid = String(s.albummid || '').trim();
      const sizeFlac = Number(s.sizeflac || 0) || 0;
      const size320 = Number(s.size320 || 0) || 0;
      const size128 = Number(s.size128 || 0) || 0;
      return {
        source: 'qq',
        id: String(s.songmid).trim(),
        title: String(s.songname || '').trim(),
        artist: singers,
        album: String(s.albumname || '').trim(),
        durationSec: Number(s.interval || 0) || 0,
        ext: sizeFlac > 0 ? 'flac' : size320 > 0 ? 'mp3' : size128 > 0 ? 'm4a' : '',
        sizeBytes: sizeFlac > 0 ? sizeFlac : size320 > 0 ? size320 : size128,
        coverUrl: albumMid ? `https://y.gtimg.cn/music/photo_new/T002R300x300M000${albumMid}.jpg` : '',
      };
    });
}

function aggKugouTierOk(s, hashKey, sizeKey, payKey, priceKey, privKey) {
  const h = String(s[hashKey] || '').trim();
  if (!h) return false;
  if ((Number(s[sizeKey] || 0) || 0) <= 0) return false;
  if ((Number(s[payKey] || 0) || 0) !== 0) return false;
  if ((Number(s[priceKey] || 0) || 0) !== 0) return false;
  if ((Number(s[privKey] || 0) || 0) !== 0) return false;
  return true;
}

async function aggSearchKugou(keyword, limit, fetchImpl) {
  const u = new URL('https://mobilecdn.kugou.com/api/v3/search/song');
  u.searchParams.set('format', 'json');
  u.searchParams.set('keyword', keyword);
  u.searchParams.set('page', '1');
  u.searchParams.set('pagesize', String(limit));
  u.searchParams.set('showtype', '1');
  const res = await fetchImpl(u.toString(), { headers: { 'User-Agent': AGG_DESKTOP_UA } });
  if (!res.ok) return [];
  const data = await res.json().catch(() => null);
  const info = data?.data?.info;
  if (!Array.isArray(info)) return [];
  return info
    .filter((s) => s && String(s.hash || '').trim())
    .map((s) => {
      let id = String(s.hash).trim();
      let ext = '';
      let sizeBytes = 0;
      if (aggKugouTierOk(s, 'sqhash', 'sqfilesize', 'pay_type_sq', 'price_sq', 'sqprivilege')) {
        id = String(s.sqhash).trim();
        ext = 'flac';
        sizeBytes = Number(s.sqfilesize || 0) || 0;
      } else if (aggKugouTierOk(s, '320hash', '320filesize', 'pay_type_320', 'price_320', '320privilege')) {
        id = String(s['320hash']).trim();
        ext = 'mp3';
        sizeBytes = Number(s['320filesize'] || 0) || 0;
      } else if (aggKugouTierOk(s, 'hash', 'filesize', 'pay_type', 'price', 'privilege')) {
        ext = 'mp3';
        sizeBytes = Number(s.filesize || 0) || 0;
      }
      return {
        source: 'kugou',
        id,
        title: String(s.songname || '').trim(),
        artist: String(s.singername || '').trim(),
        album: String(s.album_name || '').trim(),
        durationSec: Number(s.duration || 0) || 0,
        ext,
        sizeBytes,
        coverUrl: '',
      };
    });
}

async function aggSearchKuwo(keyword, limit, fetchImpl) {
  const u = new URL('http://www.kuwo.cn/search/searchMusicBykeyWord');
  u.searchParams.set('vipver', '1');
  u.searchParams.set('client', 'kt');
  u.searchParams.set('ft', 'music');
  u.searchParams.set('cluster', '0');
  u.searchParams.set('strategy', '2012');
  u.searchParams.set('encoding', 'utf8');
  u.searchParams.set('rformat', 'json');
  u.searchParams.set('mobi', '1');
  u.searchParams.set('issubtitle', '1');
  u.searchParams.set('show_copyright_off', '1');
  u.searchParams.set('pn', '0');
  u.searchParams.set('rn', String(limit));
  u.searchParams.set('all', keyword);
  const res = await fetchImpl(u.toString(), { headers: { 'User-Agent': AGG_DESKTOP_UA } });
  if (!res.ok) return [];
  const data = await res.json().catch(() => null);
  const list = data?.abslist;
  if (!Array.isArray(list)) return [];
  return list
    .map((s) => {
      const rid = String(s?.MUSICRID || '').replace('MUSIC_', '').trim();
      if (!rid) return null;
      let cover = String(s?.web_albumpic_short || '').trim();
      if (cover && !cover.startsWith('http')) {
        if (cover.startsWith('120/')) cover = `500/${cover.slice(4)}`;
        cover = `https://img2.kuwo.cn/star/albumcover/${cover}`;
      }
      return {
        source: 'kuwo',
        id: rid,
        title: String(s?.SONGNAME || '').trim(),
        artist: String(s?.ARTIST || '').trim(),
        album: String(s?.ALBUM || '').trim(),
        durationSec: Number(s?.DURATION || 0) || 0,
        ext: '',
        sizeBytes: 0,
        coverUrl: cover,
      };
    })
    .filter(Boolean);
}

async function handleAggregatorSearch(request, url, env, fetchImpl) {
  const cors = corsHeaders(request, env);
  if (!cors['Access-Control-Allow-Origin']) {
    return jsonResponse({ error: 'forbidden_origin' }, 403, cors);
  }
  const keyword = (url.searchParams.get('q') || '').trim();
  if (!keyword) {
    return jsonResponse({ error: 'invalid_request', message: '缺少 q' }, 400, cors);
  }
  const rawSources = (url.searchParams.get('sources') || 'netease,qq,kugou,kuwo')
    .split(',')
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
  const sourceSet = new Set(rawSources);
  const limit = Math.min(25, Math.max(1, Number(url.searchParams.get('limit') || 12) || 12));

  const tasks = [];
  if (sourceSet.has('netease')) tasks.push(aggWithTimeout(aggSearchNetease(keyword, limit, fetchImpl), 5500).catch(() => []));
  if (sourceSet.has('qq')) tasks.push(aggWithTimeout(aggSearchQq(keyword, limit, fetchImpl), 5500).catch(() => []));
  if (sourceSet.has('kugou')) tasks.push(aggWithTimeout(aggSearchKugou(keyword, limit, fetchImpl), 5500).catch(() => []));
  if (sourceSet.has('kuwo')) tasks.push(aggWithTimeout(aggSearchKuwo(keyword, limit, fetchImpl), 5500).catch(() => []));
  const batches = await Promise.all(tasks);
  const tracks = batches.flat();
  return jsonResponse({ ok: true, tracks }, 200, cors);
}

async function aggResolveNetease(songId, fetchImpl) {
  const res = await fetchImpl('https://dm.jfjt.cc/Song_V1', {
    method: 'POST',
    headers: {
      'User-Agent': AGG_DESKTOP_UA,
      Referer: 'https://dm.jfjt.cc/',
      'Content-Type': 'application/x-www-form-urlencoded',
    },
    body: new URLSearchParams({ url: songId, level: 'jymaster', type: 'json' }).toString(),
  });
  if (!res.ok) return null;
  const data = await res.json().catch(() => null);
  const rawUrl = Number(data?.status) === 200 ? String(data?.data?.url || '').trim() : '';
  if (!rawUrl.startsWith('http')) return null;
  const url = aggPreferHttps(rawUrl);
  const ext = aggExtFromUrl(url) || 'flac';
  return { url, ext, sizeBytes: aggParseSizeBytes(data?.data?.size), via: 'jfjt' };
}

async function aggResolveQq(mid, fetchImpl) {
  const u = new URL('http://music.xn--q35am7h.site/');
  u.searchParams.set('api', 'get_song_with_source');
  u.searchParams.set('id', mid);
  u.searchParams.set('source', 'QQ音乐');
  const res = await fetchImpl(u.toString(), { headers: { 'User-Agent': AGG_DESKTOP_UA } });
  if (!res.ok) return null;
  const data = await res.json().catch(() => null);
  const list = Array.isArray(data?.data) ? data.data : [];
  for (const raw of list) {
    const rawUrl = String(raw?.url || '').trim();
    if (!rawUrl.startsWith('http')) continue;
    const ext = aggExtFromUrl(rawUrl) || String(raw?.type || '').trim().toLowerCase();
    if (!AGG_PLAYABLE_EXTS.has(ext)) continue;
    return { url: aggPreferHttps(rawUrl), ext, sizeBytes: aggParseSizeBytes(raw?.size), via: 'qq-direct' };
  }
  return null;
}

async function aggResolveKugou(hash, fetchImpl) {
  const u = new URL('https://trackercdn.kugou.com/i/v2/');
  u.searchParams.set('cdnBackup', '1');
  u.searchParams.set('behavior', 'download');
  u.searchParams.set('pid', '1');
  u.searchParams.set('cmd', '21');
  u.searchParams.set('appid', '1001');
  u.searchParams.set('hash', hash);
  u.searchParams.set('key', aggMd5Hex(`${hash}kgcloudv2`));
  const res = await fetchImpl(u.toString(), { headers: { 'User-Agent': AGG_DESKTOP_UA } });
  if (!res.ok) return null;
  const data = await res.json().catch(() => null);
  const urls = Number(data?.status) === 1 && Array.isArray(data?.mp3Url) ? data.mp3Url : [];
  for (const raw of urls) {
    const rawUrl = String(raw || '').trim();
    if (!rawUrl.startsWith('http')) continue;
    const ext = aggExtFromUrl(rawUrl) || 'mp3';
    return { url: rawUrl, ext, sizeBytes: 0, via: 'kugou-cdn' };
  }
  return null;
}

async function aggResolveKuwo(rid, fetchImpl) {
  for (const br of ['2000kflac', '320kmp3', '128kmp3']) {
    for (const src of AGG_KUWO_SOURCES) {
      try {
        const u = new URL('http://nmobi.kuwo.cn/mobi.s');
        u.searchParams.set('f', 'web');
        u.searchParams.set('type', 'convert_url_with_sign');
        u.searchParams.set('source', src);
        u.searchParams.set('br', br);
        u.searchParams.set('rid', rid);
        const res = await aggWithTimeout(
          fetchImpl(u.toString(), { headers: { 'User-Agent': AGG_KUWO_UA } }),
          3000,
        );
        if (!res.ok) continue;
        const data = await res.json().catch(() => null);
        if (Number(data?.code) !== 200) continue;
        const rawUrl = String(data?.data?.url || '').trim();
        const bitrate = Number(data?.data?.bitrate || 0) || 0;
        if (!rawUrl.startsWith('http') || bitrate <= 1) continue;
        const ext = aggExtFromUrl(rawUrl) || String(data?.data?.format || '').trim().toLowerCase();
        if (!AGG_PLAYABLE_EXTS.has(ext)) continue;
        return { url: rawUrl, ext, sizeBytes: 0, via: 'kuwo' };
      } catch {
        continue;
      }
    }
  }
  return null;
}

async function handleAggregatorResolve(request, url, env, fetchImpl) {
  const cors = corsHeaders(request, env);
  if (!cors['Access-Control-Allow-Origin']) {
    return jsonResponse({ error: 'forbidden_origin' }, 403, cors);
  }
  const source = (url.searchParams.get('source') || '').trim().toLowerCase();
  const id = (url.searchParams.get('id') || '').trim();
  if (!source || !id) {
    return jsonResponse({ error: 'invalid_request', message: '缺少 source 或 id' }, 400, cors);
  }

  let hit = null;
  try {
    if (source === 'netease') {
      hit = await aggWithTimeout(aggResolveNetease(id, fetchImpl), 5500);
    } else if (source === 'qq') {
      hit = await aggWithTimeout(aggResolveQq(id, fetchImpl), 5500);
    } else if (source === 'kugou') {
      hit = await aggWithTimeout(aggResolveKugou(id, fetchImpl), 5500);
    } else if (source === 'kuwo') {
      hit = await aggResolveKuwo(id, fetchImpl);
    } else {
      return jsonResponse({ error: 'unsupported_source' }, 400, cors);
    }
  } catch {
    hit = null;
  }

  if (!hit) {
    return jsonResponse({ ok: false, error: 'not_found' }, 404, cors);
  }
  return jsonResponse({ ok: true, ...hit }, 200, cors);
}
