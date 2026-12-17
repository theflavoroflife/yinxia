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
