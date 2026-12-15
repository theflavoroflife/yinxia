# 音匣 Cloudflare Worker（Google Drive 免重复登录与静默续期）

这个 Worker 只有 1 个零依赖的 JS 文件（`src/index.js`），只负责 Google OAuth 授权码换令牌与 `refresh_token` 静默续期（音频文件依然由浏览器直连 Google Drive，不走 Worker 流量）。

## 方式一：直接在 Cloudflare 网页后台部署（推荐，无需装任何命令行工具）

1. 登录 [Cloudflare Dashboard](https://dash.cloudflare.com/) → 左侧 **Workers & Pages** → **Create** → **Create Worker**。
2. 名称填 `yinxia-oauth`（或任意名字），点 **Deploy**，再点 **Edit code**。
3. 把本目录 `src/index.js` 的全部内容粘贴覆盖进去，点右上角 **Deploy**。
4. 记下页面上的 Worker 地址，形如 `https://yinxia-oauth.<你的子域>.workers.dev`。
5. 回到该 Worker 的 **Settings → Variables and Secrets**，添加以下 4 个变量（后两个选 **Secret**）：
   - `GOOGLE_CLIENT_ID`：你的 Google Cloud「Web 应用」OAuth 客户端 ID
   - `GOOGLE_CLIENT_SECRET`：同一个客户端的客户端密钥（Secret）
   - `SESSION_SECRET`：随便生成一串 32 位以上的随机字符串（Secret，例如用密码生成器生成）
   - `ALLOWED_ORIGIN`：`https://<你的GitHub用户名>.github.io`（注意末尾不要带 `/`）
6. 到 [Google Cloud 控制台](https://console.cloud.google.com/apis/credentials) 打开同一个「Web 应用」OAuth 客户端，在 **已获授权的重定向 URI** 里新增：
   ```text
   https://yinxia-oauth.<你的子域>.workers.dev/oauth/callback
   ```
   点保存（生效通常需 1–3 分钟）。
7. 把 Worker 地址填进音匣网页引导页的「免重复登录服务（Cloudflare Worker）」输入框（或写进 GitHub 仓库的 `Settings → Secrets and variables → Actions` 的 `YINXIA_AUTH_WORKER_URL` Secret，以后换设备也不用填）。

## 方式二：用 Wrangler CLI 部署

```bash
cd worker
npx wrangler deploy
npx wrangler secret put GOOGLE_CLIENT_ID
npx wrangler secret put GOOGLE_CLIENT_SECRET
npx wrangler secret put SESSION_SECRET
npx wrangler secret put ALLOWED_ORIGIN
```

## 说明

- 如果你的 Google Cloud OAuth 同意屏幕处于「测试中（Testing）」状态，Google 官方规定 `refresh_token` 7 天后过期，届时点一次登录即可；若改成「已发布（Production）」则可长期保持登录。
- 本机自测（无需联网、无需 npm 依赖）：
  ```bash
  node worker/test.mjs
  ```
