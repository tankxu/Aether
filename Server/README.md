# Aether Server

托管 Aether 小应用的服务端。小应用的格式和手机上一样：纯静态目录，或者 Cloudflare Workers 项目（`wrangler.jsonc` + `main` + `assets`，D1 / KV / vars）。同一个目录可以推到这里，也可以原样 `wrangler deploy` 到 Cloudflare。

- 运行时是 Miniflare（Cloudflare 开源的 workerd），每个应用一个进程，第一次访问时启动，空闲 15 分钟（`AETHER_IDLE_MINUTES`）后关掉
- D1 / KV 数据在 `/data/state/<id>/`，应用文件在 `/data/apps/<id>/`
- `migrations/*.sql` 每次部署后按文件名顺序自动执行，记录在 `d1_migrations` 表里（和 wrangler 一样）
- 后端只能访问公网（`outboundService` 限制为 public），碰不到 NAS 所在的内网
- 未捕获的异常记进日志，访客只看到 `500 Worker threw exception`

## 域名

| 地址 | 内容 |
| --- | --- |
| `https://aether.poplab.ai/mcp` | MCP（Bearer 令牌），部署和调试 |
| `https://<id>-app.poplab.ai/` | 小应用 |

## 写应用的 Agent（Aether Studio）

`https://aether.poplab.ai/` 是网页版工作台：说一句想要什么，Agent 直接在服务器上写好、测好，右边（手机上是“预览”标签）实时预览。
第一次打开输入令牌，或者用登录链接 `https://aether.poplab.ai/#token=<AETHER_TOKEN>`（令牌存在浏览器本地，地址栏里随即去掉）。

- 自己写的工具循环（`src/agent/`），不依赖 Agent 框架，一个进程跑所有会话
- 模型：Claude 走官方 SDK（流式、整段对话自动缓存、被安全分类器拒绝时服务端自动换模型重试），DeepSeek 等走 OpenAI 兼容接口；同一个会话中途可以换模型
- 工具：读写 / 局部修改文件、设置应用信息、请求应用接口、检查页面（资源能否加载、脚本语法）、看后端日志、查数据库
- 会话历史在 `/data/agent/<id>.json`；运行中的事件带序号，断线重连从断点续上
- 接口：`/api/models`、`/api/sessions`、`/api/sessions/:id/messages`、`/api/sessions/:id/events`（SSE）、`/api/sessions/:id/stop`

在 `.env` 里至少填一个模型 Key（`ANTHROPIC_API_KEY` / `DEEPSEEK_API_KEY`），`AETHER_DEFAULT_MODEL` 选默认模型。

## 账号

- 注册 / 登录：邮箱验证码（Resend 发信，`noreply@poplab.ai`）或 Google。同一个邮箱用两种方式登录是同一个账号
- 通行密钥：第一次登录后提示绑定；**只能登录已有账号，不能注册**（没绑定过的通行密钥直接拒绝）
  - rpId 是 `aether.poplab.ai`：用户应用都在 `*-app.poplab.ai` 下，拿不到这个域名的通行密钥；iOS App 的关联文件也放在这个域名
  - 只要设备证明为 none，验证自己实现（`src/auth/webauthn.js`，Node 自带 crypto），支持 ES256 / Ed25519 / RS256
- 会话：`__Host-` 前缀的 HttpOnly Cookie，只发给控制台域名，30 天滑动过期；改状态的请求校验 Origin（防 CSRF）
- 数据隔离：每个应用记在创建者名下，普通用户只能看到自己的；`AETHER_ADMIN_EMAILS` 里的账号和 `AETHER_TOKEN` 能看到全部
- 数据在 `/data/aether.db`（SQLite）：用户、第三方身份、验证码哈希、会话哈希、通行密钥、应用归属
- 接口：`/auth/me`、`/auth/email/start|verify`、`/auth/google/start|callback`、`/auth/passkey/login|register/options|verify`、`/auth/passkeys`、`/auth/logout`、`/auth/logout-others`

## 部署（NAS）

```bash
cp .env.example .env     # 填 AETHER_TOKEN（openssl rand -hex 24）和 TUNNEL_TOKEN
docker compose up -d --build
```

Cloudflare 隧道（Zero Trust → Networks → Tunnels，令牌模式）里加两条 Public Hostname，都指向 `http://aether:8080`：

- `aether.poplab.ai`
- `*.poplab.ai`（同时在 DNS 里加 `*` 的 CNAME 指向隧道；已有的具体记录不受影响）

## 连接编程 Agent

```bash
claude mcp add --transport http aether-server https://aether.poplab.ai/mcp \
  --header "Authorization: Bearer <AETHER_TOKEN>"
```

工具：`apps_list`、`apps_write`、`apps_files`、`apps_read`、`apps_logs`、`apps_request`、`apps_sql`、`apps_backend`、`apps_delete`。

## 本地开发

```bash
npm install --ignore-scripts
AETHER_TOKEN=testtoken1234567890 AETHER_DATA=./data PORT=18080 AETHER_PUBLIC_SCHEME=http \
  safe-build --loopback -- node src/server.js
curl -H "Host: todo-app.localhost" localhost:18080/api/todos
```
