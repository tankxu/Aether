# Aether

[![License: AGPL-3.0](https://img.shields.io/github/license/tankxu/Aether?color=blue)](LICENSE)
![Platform](https://img.shields.io/badge/platform-iOS%2017%2B%20%C2%B7%20iPadOS-lightgrey?logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![Xcode 26+](https://img.shields.io/badge/Xcode-26%2B-147EFB?logo=xcode&logoColor=white)
![Dependencies](https://img.shields.io/badge/dependencies-none-brightgreen)
![Languages](https://img.shields.io/badge/i18n-7%20languages-informational)
![Cloudflare Workers](https://img.shields.io/badge/mini%20apps-Cloudflare%20Workers%20compatible-F38020?logo=cloudflare&logoColor=white)
![MCP](https://img.shields.io/badge/MCP-supported-8A2BE2)
[![Last commit](https://img.shields.io/github/last-commit/tankxu/Aether)](https://github.com/tankxu/Aether/commits/main)
[![Stars](https://img.shields.io/github/stars/tankxu/Aether?style=social)](https://github.com/tankxu/Aether/stargazers)

一个追求沉浸感的 iOS 浏览器：界面几乎不存在，内容铺满屏幕。支持 iPhone 和 iPad。

它也是一个在手机上 Vibe Coding 的工具：说一句想要什么，Agent 就把小工具、小游戏写好，装进 Aether 直接用。

电视版见 [Aether TV](https://github.com/tankxu/AetherTV)：在 Fire TV / Android TV 上用遥控器看 YouTube。

## 界面预览

以下为 iPhone 18 Pro 模拟器实拍。

| 首页 | 隐藏式快捷操作栏 | 网站收藏页 |
| --- | --- | --- |
| <img src="docs/screenshots/home.png" alt="Aether 星球首页与搜索入口" width="240"> | <img src="docs/screenshots/quick-actions.png" alt="网页上展开的液态玻璃快捷操作栏" width="240"> | <img src="docs/screenshots/favorites.png" alt="网站收藏页中的 Google、YouTube、Hacker News 和 Reddit" width="240"> |

首页提供实时星球背景和标准 / 无痕切换。快捷操作栏平时收起为屏幕边缘的细竖线，点击展开后可返回、刷新、回首页、新建或切换标签页；在首页向左翻页即可打开网站收藏。

**YouTube 全屏播放**：侧边播放控制与贴底进度条，画面上没有整块蒙版。

<img src="docs/screenshots/youtube-player.png" alt="Aether 播放 YouTube 视频：侧边控制与玻璃进度条" width="800">

**自动画中画设置**：在播放器的「⋯」菜单中切换，同时可设置常显进度条、旋转屏幕和播放速度。

<img src="docs/screenshots/pip-settings.png" alt="播放器菜单中的离开 App 时自动画中画选项" width="800">

此图展示画中画开关；本次模拟器环境未提供可用的 PiP 浮窗入口，未展示浮窗效果。实际可用性取决于设备与网站播放器。

**视频下载入口**：打开直链视频后，点击屏幕边缘的细竖线展开操作按钮，再在「⋯」菜单中选择「下载此文件」。

| 下载操作入口 | 视频下载完成 |
| --- | --- |
| <img src="docs/screenshots/download-entry.png" alt="视频文件的更多菜单中提供下载此文件操作" width="280"> | <img src="docs/screenshots/video-downloads.png" alt="视频下载列表与文件保存位置" width="280"> |

下载示例使用可直接访问的 MP4 文件，可在应用内预览、分享，或通过「文件」App 查看。此处演示的是直链视频下载。

### 网页翻译

以下为 iPad Pro 11 英寸真机实拍。Safari 自带的翻译经常漏掉点餐页这类动态网页；Aether 的翻译只要文字显示在屏幕上就翻：后插入的内容、原本隐藏后来展开的内容、Shadow DOM、iframe、输入框提示文字都包括在内，图片、canvas 和背景图里的字会先在本机识别，再把译文盖在原来的位置。

**点餐页（泰文 → 简体中文，ChatGPT）**：菜单、价格、按钮、促销信息和图片里的字一起翻好。

| 原文 | 翻译后 |
| --- | --- |
| <img src="docs/screenshots/ipad-translate-original.png" alt="泰文点餐页原文，含菜单、价格、按钮和带文字的图片" width="400"> | <img src="docs/screenshots/ipad-translate-chatgpt.png" alt="同一页面翻译成简体中文，图片和 canvas 里的文字也被译文覆盖" width="400"> |

**双语对照与长网页**：双语模式把译文放在原文下方；云端引擎只翻屏幕附近的内容，滚到哪翻到哪。

| 双语对照（系统翻译） | 泰文维基百科（Gemini） |
| --- | --- |
| <img src="docs/screenshots/ipad-translate-bilingual.png" alt="双语对照模式，泰文原文下方显示中文译文" width="400"> | <img src="docs/screenshots/ipad-translate-wikipedia.png" alt="泰文维基百科冬阴功条目翻译成简体中文" width="400"> |

在网页的「⋯」菜单里点「翻译网页」，或在网站设置里打开「自动翻译此网站」。引擎在「设置 → 网页翻译」里选：

| 引擎 | 特点 |
| --- | --- |
| 系统翻译（iOS 18+） | 免费，本机离线，最快；第一次翻译某种语言时提示下载语言包 |
| ChatGPT（默认 gpt-5.4-mini） | 译文更自然，首屏约 5–10 秒；接口地址可换成其他兼容 OpenAI 的服务 |
| Gemini（默认 gemini-flash-lite-latest） | 译文更自然，首屏约 5–10 秒；免费额度按每天请求次数计算 |

Safari 的图片翻译用的是 VisionKit 未公开的接口，第三方 App 用不了，所以图片文字用 Vision 识别后自己盖译文。

视频画面来自 Blender Foundation 的 [Big Buck Bunny](https://peach.blender.org/)；[YouTube 播放示例](https://www.youtube.com/watch?v=aqz-KE-bpKQ)，[W3C 托管的下载示例](https://media.w3.org/2010/05/bunny/trailer.mp4)。视频及站点标识归各自权利人所有。点餐页是自己写的测试页；维基百科截图来自泰文维基百科 [ต้มยำ](https://th.wikipedia.org/wiki/ต้มยำ) 条目，内容按 [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) 授权。

## 特性

- **单手操作友好**：常用操作集中在底部与屏幕侧边；边缘竖线可上下拖动、切换左右侧，视频播放控制列也可拖到另一侧，适应左右手握持。
- **沉浸浏览**：没有常驻工具栏，只在屏幕边缘留一根细竖线，点一下才展开 Safari 风格的液态玻璃工具栏；状态栏底色和 iOS 26 Safari 一样，采样页面顶部的实际颜色。
- **不挡画面的视频播放器**：网页视频全屏时不进系统播放器，而是在页面内铺满，由原生层画控件。
  - 贴近底边的细玻璃进度条，支持相对拖动（任意位置按下拖）和绝对定位（按住进度竖线或点击）
  - 快退 10 秒 / 播放暂停 / 快进 10 秒竖排在屏幕一侧，可以拖到另一侧，没有任何蒙版
  - 保留网页的字幕轨道、音轨，支持倍速、自动横屏
  - 支持跨域 iframe 里的播放器、MSE / HLS 视频
- **广告过滤**：
  - 订阅 EasyList、AdGuard 中文、uBlock filters 等规则，在本机转换成 WebKit 内容拦截规则（约 7.5 万条）
  - 网页内脚本引擎执行 uBO scriptlet 和过程式选择器（`:has-text`、`:upward` 等）
  - 手动屏蔽页面元素、按网站停用过滤
- **网页翻译**：
  - 文字显示出来就翻：动态插入、展开的内容、Shadow DOM、iframe、输入框提示文字
  - 图片、canvas、背景图里的文字在本机识别后，用同样的底色把译文盖在原位
  - 替换原文或双语对照；按网站自动翻译
  - 引擎可选系统翻译（离线免费）、ChatGPT、Gemini，API Key 只存在本机钥匙串
- **支持 iPad**：横竖屏、分屏、台前调度；首页收藏、搜索页收藏、标签页列表都按屏幕宽度增加列数，全屏播放不强制转屏
- **个人资料**：像 Chrome 的多用户，每个资料有独立的登录状态、Cookie、标签页、历史记录和收藏；广告过滤、翻译、下载等设置共用
- **网页蓝牙、语音输入和朗读**：
  - 标准 Web Bluetooth（`navigator.bluetooth`），规则和 Chrome 一样：原生设备列表里选中的设备才对该网站开放，只能访问声明过的服务
  - 标准 `SpeechRecognition`，每个网站第一次使用时询问
  - 接管 `speechSynthesis`，改用本机最好的语音（Premium > Enhanced > 默认）
- **网络插件**：兼容 Surge 模块、Quantumult X 片段和 Loon 插件的常见写法（URL 重写、头字段与内容改写、Map Local、`http-request` / `http-response` 脚本）
  - App 内代理 + Aether 自己的根证书，只在 Aether 的网页里被信任，不装进系统、不影响其他 App；根证书私钥只存本机钥匙串
  - 只有插件涉及的域名经过代理，其余流量直连
- **小应用**：在手机上做自己的小工具、小游戏，见下文[在手机上做自己的应用](#在手机上做自己的应用)
- **无痕模式**、**历史记录**（带网站图标）、**按网站禁止跳转 App**、**按网站禁止弹出新标签页**、**地区与语言**（让 Google、YouTube 等按指定地区显示）
- **首页**：Metal 实时渲染的星球、行星环和弯曲的时空网格

## 在手机上做自己的应用

做出来的东西不是 App，用起来像 App：不用折腾 PWA、添加到主屏幕，打开就是全屏的应用。能力也接近原生：连接蓝牙设备、给内网服务发 HTTP 请求、在手机上当局域网多人游戏的主机。

- **不需要服务器和域名**：应用默认就装在手机本地，平台关了也照样能用；要分享给别人时，可以托管到 Aether 云端
- **兼容 Cloudflare**：应用格式就是 Cloudflare Workers（静态文件 + 后端 + D1 / KV），同一个目录可以原样 `wrangler deploy`
- **从开发到日常使用都在手机上**：在 Aether Studio 里对话、预览、改版本，做好的应用出现在首页的 My Apps 里；也可以让电脑上的 Claude Code 等经 MCP 直接写进手机

以下为 iPhone 真机实拍。

**用 Aether Studio 做一个计数器**：一句话加上数据导出和三种自动计数（拍篮球听声音、跳绳用运动传感器、仰卧起坐用摄像头），右边是做好的应用。

| Studio 对话 | 做好的计数器 |
| --- | --- |
| <img src="docs/screenshots/studio-chat.jpg" alt="Aether Studio 对话界面：让 Agent 给计数器加数据导出和自动计数，模型为 Claude Opus 5.5" width="280"> | <img src="docs/screenshots/app-tally-counter.jpg" alt="拟物风格的数字计数器小应用，液晶屏显示计数和计时" width="280"> |

**更多案例**：

| 蓝牙调试 | 三星电视遥控 | 传输助手 |
| --- | --- | --- |
| <img src="docs/screenshots/app-ble-debug.jpg" alt="蓝牙调试小应用连接 WHOOP 手环，读取设备信息特征" width="240"> | <img src="docs/screenshots/app-tv-remote.jpg" alt="三星电视遥控小应用：方向键、音量、频道和常用应用" width="240"> | <img src="docs/screenshots/app-transfer.jpg" alt="传输助手：电脑扫码或输入地址和配对码，与手机互传文字和文件" width="240"> |
| 用标准 Web Bluetooth 连 BLE 设备，读写特征、看通知 | 在同一 Wi-Fi 里直接给电视发请求，不用官方 App | 手机开局域网服务，电脑浏览器打开就能互传文件，不经过云端 |

| 德州扑克 | 多人贪吃蛇 | 番茄钟 |
| --- | --- | --- |
| <img src="docs/screenshots/app-holdem.jpg" alt="德州扑克小应用：邀请朋友扫码入座的二维码和配对码" width="240"> | <img src="docs/screenshots/app-snake.jpg" alt="多人贪吃蛇小应用：8 条蛇同场的排行榜" width="240"> | <img src="docs/screenshots/app-pomodoro.jpg" alt="番茄钟小应用：25 分钟专注计时" width="240"> |
| 手机当主机，同一 Wi-Fi 的朋友扫码入座；人不够有机器人 | 手机开房间，朋友用浏览器扫码加入一起抢食物 | 日常小工具，几句话就做好 |

## 小应用与 Agent

小应用是一个目录：`index.html` 加 `manifest.json`（名字、图标、要用的权限），用 `aether-app://<id>/` 打开。每个小应用是独立的源，localStorage、Cookie 互不相通，也读不到任何网站的数据；权限在安装时由用户确认，小应用也看不到无痕标签页。

- **浏览器能力**：标签页、网页操作（点击、输入、读取页面）、浏览记录、收藏、剪贴板、照片与文件、局域网服务、网络插件等，全部登记在一份能力清单里（`Aether/Platform/Capabilities.swift`）。小应用的 `window.aether`、Agent 的工具、内置的“能力控制台”都从这份清单生成
- **后端**：目录里有 `wrangler.jsonc`（`main` + `assets`）时，请求不到静态文件就交给后端，和 Cloudflare 的默认路由一样。后端在手机上运行，`env.DB`（D1）和 `env.KV` 落到本机 SQLite，按个人资料分开存；同一个目录可以原样 `wrangler deploy` 到 Cloudflare
- **局域网服务**：小应用可以在手机上开一个 HTTP / WebSocket 端口，同一 Wi-Fi 的电脑、手机扫码并输入 6 位配对码后用浏览器访问。多人游戏、遥控器这类实时应用由手机页面当主机
- **Agent 操作的可见反馈**：Agent 或自动化测试操作网页时，顶部显示正在做什么，点击处画涟漪

内置小应用（`Aether/Resources/MiniApps/`）：

| 小应用 | 说明 |
| --- | --- |
| 能力控制台 | 浏览器开放给小应用和 Agent 的全部能力，逐个调用试试 |
| 小应用工坊 | 写一段 HTML，预览后安装成主屏幕上的小应用 |
| 网络插件 | 安装、开关改写插件 |
| UI 自动化实验室 | 模拟真实点击和输入跑 UI 测试，也能遥控正在看的网页 |
| 蓝牙调试 | 连接 BLE 设备，浏览服务和特征，读写数据、看通知 |
| 传输助手 | 和同一 Wi-Fi 下的电脑互传文字和文件，不经过云端 |
| 浏览足迹 | 读取浏览记录和收藏，画出上网习惯 |
| 德州扑克 / 多人贪吃蛇 | 局域网多人游戏：朋友用浏览器扫码加入 |

`Examples/` 里还有两个带后端的示例：`todo-d1`（D1 + KV 待办）和 `samsung-remote`（局域网遥控三星电视）。

### 连接编程 Agent

「设置 → 开发者连接」里给每个 Agent 建一个授权（令牌 + 能做什么）：

- **只能开发小应用**：写文件、看日志、调后端、查数据库，以及操作这些小应用所在的标签页
- **完全控制**：Aether 的全部能力，包括浏览记录、任意网页、设置

连接方式有两种，授权检查都在手机上做：

- **局域网 MCP**：手机上开一个 MCP 端点（Streamable HTTP），电脑上的 Claude Code 等直接连。只在 Aether 开在前台时可用
- **经服务器中转**：手机主动长轮询 Aether Server 取回发给自己的消息，适合不在同一网络时；服务器只转发，拿不到比授权更大的权限

### Aether Server 与 Studio

`Server/` 是托管小应用的服务端，应用格式和手机上一样（静态目录或 Workers 项目），用 Miniflare 运行。网页版工作台 Aether Studio 里说一句想要什么，Agent 在服务器上写好、测好并实时预览；做好的应用出现在首页收藏的 My Apps 文件夹里。账号、部署和接口见 [Server/README.md](Server/README.md)。

## 构建

需要 Xcode 26+ 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)，没有任何第三方依赖。

```bash
xcodegen generate
open Aether.xcodeproj
```

真机签名：新建 `Config/Local.xcconfig`（已在 .gitignore 里），写上自己的团队：

```
DEVELOPMENT_TEAM = XXXXXXXXXX
```

## 说明

- 广告规则列表在运行时从各自官方地址下载，版权归原作者所有，仓库里只有一份自己写的少量内置规则（`Aether/AdBlock/aether-builtin.txt`）。
- 选 ChatGPT 或 Gemini 翻译时，网页文字（包括图片里识别出的文字）会发送给对应服务，按各自的计费和隐私条款处理；系统翻译全程在本机完成。
- 拦截通用链接（禁止跳转 App）用的是 WebKit 未公开的导航策略取值，自用没问题，上架 App Store 前需要评估。
- 网络插件会解密插件涉及网站的 HTTPS 流量，只装自己信任的插件。
- 开发者连接的“完全控制”授权能读浏览记录、操作任意网页，令牌只发给自己的 Agent。

## 许可证

[GNU AGPL-3.0](https://www.gnu.org/licenses/agpl-3.0.html)，全文见 [LICENSE](LICENSE)：

- 可以自由使用、修改、分发，包括商用
- 分发修改后的版本（包括以网络服务形式提供）时，必须以 AGPL-3.0 公开完整源码
- 必须保留原作者的版权和许可证声明

Copyright (C) 2026 Tank Xu
