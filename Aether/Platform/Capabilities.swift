import UIKit
import WebKit

/// 浏览器开放的全部能力。新增能力只需要在这里加一项：小应用的 window.aether、Agent 的工具、能力控制台都会自动出现
enum Capabilities {
    static var all: [Capability] {
        system + storage + tabs + page + test + history + apps + settings + miniApps + dev + network + lan + clipboard + ui
    }

    // MARK: - 公共

    static func ms(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    /// 调用方能看到的标签页：小应用看不到无痕标签页
    static func visibleTabs(_ ctx: CallContext) -> [Tab] {
        ctx.caller.isAgent ? ctx.host.allTabs : ctx.host.allTabs.filter { !$0.isIncognito }
    }

    static func tabInfo(_ tab: Tab, _ host: BrowserHost) -> [String: Any] {
        [
            "id": tab.id.uuidString, "title": tab.title, "url": tab.url?.absoluteString ?? "",
            "incognito": tab.isIncognito, "selected": tab === host.selectedTab, "loading": tab.webView.isLoading,
            "home": tab.isBlank, "app": MiniAppStore.shared.app(for: tab.url)?.id ?? NSNull(),
        ]
    }

    /// 要操作的标签页：参数 tab（id），否则 Agent 是当前标签页，小应用是用户最近看的网页
    static func targetTab(_ ctx: CallContext) throws -> Tab {
        if let id = ctx.args.optString("tab") {
            guard let tab = visibleTabs(ctx).first(where: { $0.id.uuidString == id }) else { throw CapabilityError("没有这个标签页：\(id)") }
            return tab
        }
        let tab = ctx.caller.isAgent ? ctx.host.selectedTab : ctx.host.lastWebTab
        guard let tab, !tab.isBlank else { throw CapabilityError("没有可操作的网页标签页，先打开一个网页") }
        return tab
    }

    /// 恢复会话后还没加载的标签页先加载
    static func ready(_ tab: Tab) async -> WKWebView {
        if tab.webView.url == nil {
            tab.activate()
            await PageDriver.waitForLoad(tab.webView)
        }
        return tab.webView
    }

    /// 弹出确认框（盖在最上层的界面上）
    static func confirm(_ host: BrowserHost, title: String, message: String, ok: String) async -> Bool {
        var top = host.presenter
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let presenter = top
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L("取消"), style: .cancel) { _ in continuation.resume(returning: false) })
            alert.addAction(UIAlertAction(title: ok, style: .default) { _ in continuation.resume(returning: true) })
            presenter.present(alert, animated: true)
        }
    }

    // MARK: - 系统

    static let system: [Capability] = [
        Capability(name: "system.info", permission: .storage, summary: "App 版本、设备、语言、外观和当前个人资料") { ctx in
            let bundle = Bundle.main.infoDictionary ?? [:]
            let screen = ctx.host.presenter.view.window?.windowScene?.screen.bounds.size ?? .zero
            return [
                "app": "Aether", "version": bundle["CFBundleShortVersionString"] ?? "", "build": bundle["CFBundleVersion"] ?? "",
                "device": UIDevice.current.model, "system": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                "idiom": UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone",
                "language": AppLanguage.current,
                "appearance": ctx.host.presenter.traitCollection.userInterfaceStyle == .dark ? "dark" : "light",
                "screen": ["width": screen.width, "height": screen.height],
                "profile": ["id": ProfileStore.shared.current.id.uuidString, "name": ProfileStore.shared.current.name],
            ]
        },
        Capability(name: "app.self", permission: .storage, summary: "调用方自己：小应用的信息和所在标签页") { ctx in
            switch ctx.caller {
            case .agent: return ["agent": true]
            case .app(let app, let webView):
                var info = app.info
                info["tab"] = ctx.host.hostTab(for: webView)?.id.uuidString ?? NSNull()
                return info
            }
        },
    ]

    // MARK: - 存储

    /// 不推荐：小应用自己的 localStorage / IndexedDB 就够用（每个小应用是独立的源）。
    /// 留着给已安装的旧小应用，内置小应用已改用 localStorage（kit.store 第一次读时把旧数据搬过去）
    static let storage: [Capability] = [
        Capability(name: "storage.get", permission: .storage, summary: "不推荐，改用 localStorage。读取一个键（没有返回 null）",
                   params: [Param("key", "string", required: true, "键")]) { ctx in
            MiniAppStorage.all(ctx.caller.storageScope)[try ctx.args.string("key")] ?? NSNull()
        },
        Capability(name: "storage.set", permission: .storage, summary: "不推荐，改用 localStorage。保存一个键（任意 JSON 值），每个小应用最多 5 MB",
                   params: [Param("key", "string", required: true, "键"), Param("value", "any", required: true, "值")]) { ctx in
            var values = MiniAppStorage.all(ctx.caller.storageScope)
            values[try ctx.args.string("key")] = ctx.args.raw["value"] ?? NSNull()
            try MiniAppStorage.set(ctx.caller.storageScope, values)
            return true
        },
        Capability(name: "storage.remove", permission: .storage, summary: "不推荐，改用 localStorage。删除一个键",
                   params: [Param("key", "string", required: true, "键")]) { ctx in
            var values = MiniAppStorage.all(ctx.caller.storageScope)
            values[try ctx.args.string("key")] = nil
            try MiniAppStorage.set(ctx.caller.storageScope, values)
            return true
        },
        Capability(name: "storage.all", permission: .storage, summary: "不推荐，改用 localStorage。读取全部数据（键 → 值）") { ctx in
            MiniAppStorage.all(ctx.caller.storageScope)
        },
    ]

    // MARK: - 标签页

    static let tabs: [Capability] = [
        Capability(name: "tabs.list", permission: .browserRead, summary: "所有标签页（小应用看不到无痕标签页）") { ctx in
            visibleTabs(ctx).map { tabInfo($0, ctx.host) }
        },
        Capability(name: "tabs.current", permission: .browserRead, summary: "当前显示的标签页，以及默认操作的网页（target）") { ctx in
            [
                "selected": ctx.host.selectedTab.map { tabInfo($0, ctx.host) as Any } ?? NSNull(),
                "target": (try? targetTab(ctx)).map { tabInfo($0, ctx.host) as Any } ?? NSNull(),
            ]
        },
        Capability(name: "tabs.open", permission: .browserWrite, summary: "新开标签页打开网址，默认切过去并等加载完",
                   params: [Param("url", "string", required: true, "网址"), Param("select", "bool", "是否切过去，默认 true"),
                            Param("wait", "bool", "是否等加载完，默认 true"), Param("incognito", "bool", "无痕（仅 Agent）")]) { ctx in
            let incognito = ctx.caller.isAgent && ctx.args.bool("incognito", default: false)
            let tab = ctx.host.openTab(url: try ctx.args.url("url"), incognito: incognito, select: ctx.args.bool("select", default: true))
            if ctx.args.bool("wait", default: true) { await PageDriver.waitForLoad(tab.webView) }
            return tabInfo(tab, ctx.host)
        },
        Capability(name: "tabs.select", permission: .browserWrite, summary: "切换到某个标签页",
                   params: [Param("tab", "string", required: true, "标签页 id")]) { ctx in
            let tab = try targetTab(ctx)
            ctx.host.selectTab(tab)
            return tabInfo(tab, ctx.host)
        },
        Capability(name: "tabs.close", permission: .browserWrite, summary: "关闭标签页",
                   params: [Param("tab", "string", required: true, "标签页 id")]) { ctx in
            ctx.host.closeTab(try targetTab(ctx))
            return true
        },
    ]

    // MARK: - 网页

    static let tabParam = Param("tab", "string", "标签页 id，省略时为默认网页（见 tabs.current 的 target）")
    static let targetParams = [Param("ref", "number", "元素编号（来自 page.snapshot）"), Param("selector", "string", "CSS 选择器"),
                               Param("text", "string", "按可见文字找"), Param("role", "string", "配合 text 限定角色，如 button / link"), tabParam]

    /// 网页动作：在目标标签页里调驱动函数，状态胶囊显示在做什么，点击类动作画涟漪
    static func pageAction(_ name: String, _ function: String, summary: String, params: [Param],
                           args: @escaping @MainActor (Args) -> [Any], visual: Bool = false) -> Capability {
        Capability(name: name, permission: .pageControl, summary: summary, params: params) { ctx in
            let webView = await ready(try targetTab(ctx))
            if visual { ctx.host.automation.status(PageDriver.label(function, function == "type" ? ["value": ctx.args.raw["value"] ?? ""] : ctx.args.raw)) }
            let result = try await PageDriver.run(function, args(ctx.args), in: webView)
            if visual { await PageDriver.showAction(result, in: webView, overlay: ctx.host.automation) }
            return result
        }
    }

    static func target(_ a: Args) -> [String: Any] {
        a.raw.filter { ["ref", "selector", "text", "role"].contains($0.key) }
    }

    static let page: [Capability] = [
        Capability(name: "page.info", permission: .pageControl, summary: "网址、标题、加载状态、能否前进后退", params: [tabParam]) { ctx in
            let tab = try targetTab(ctx)
            var info = tabInfo(tab, ctx.host)
            info["canGoBack"] = tab.webView.canGoBack
            info["canGoForward"] = tab.webView.canGoForward
            info["progress"] = tab.webView.estimatedProgress
            return info
        },
        pageAction("page.snapshot", "snapshot",
                   summary: "网页结构快照：可交互元素（带编号 ref、角色、名字、位置）、标题层级。Agent 看网页主要靠它",
                   params: [Param("limit", "number", "最多返回多少个元素，默认 150"), Param("inViewOnly", "bool", "只要屏幕内的"), tabParam]) { a in
            [["limit": a.int("limit", default: 150), "inViewOnly": a.bool("inViewOnly", default: false)]]
        },
        pageAction("page.text", "text", summary: "网页正文文字",
                   params: [Param("max", "number", "最多字符数，默认 12000"), tabParam]) { a in
            [["max": a.int("max", default: 12000)]]
        },
        pageAction("page.query", "query", summary: "按 CSS 选择器取元素",
                   params: [Param("selector", "string", required: true, "CSS 选择器"), Param("limit", "number", "默认 50"), tabParam]) { a in
            [["selector": a.optString("selector") ?? "*", "limit": a.int("limit", default: 50)]]
        },
        pageAction("page.click", "click", summary: "模拟点击元素（指针、鼠标、click 事件完整序列）",
                   params: targetParams, args: { [target($0)] }, visual: true),
        pageAction("page.type", "type", summary: "在输入框里逐字输入（兼容 React 等框架）",
                   params: targetParams + [Param("value", "string", required: true, "要输入的文字"),
                                           Param("clear", "bool", "先清空，默认 true"), Param("submit", "bool", "输入完按回车")],
                   args: { a in [target(a), ["text": a.optString("value") ?? "", "clear": a.bool("clear", default: true),
                                              "submit": a.bool("submit", default: false)]] }, visual: true),
        pageAction("page.press", "press", summary: "在当前焦点上按键（Enter 会提交表单）",
                   params: [Param("key", "string", "键名，默认 Enter"), tabParam], args: { a in [["key": a.optString("key") ?? "Enter"]] }),
        pageAction("page.select", "select", summary: "下拉框选择一项（按值或文字）",
                   params: targetParams + [Param("value", "string", required: true, "选项的值或文字")],
                   args: { a in [target(a), ["value": a.optString("value") ?? ""]] }, visual: true),
        pageAction("page.scroll", "scroll", summary: "滚动：to=top/bottom、dy 像素，或滚到某个元素",
                   params: [Param("to", "string", "top / bottom"), Param("dy", "number", "滚动距离")] + targetParams,
                   args: { a in [a.raw] }),
        pageAction("page.waitFor", "waitFor", summary: "等到某段文字或元素出现（gone=true 等它消失）",
                   params: [Param("text", "string", "文字"), Param("selector", "string", "CSS 选择器"),
                            Param("gone", "bool", "等消失"), Param("timeout", "number", "毫秒，默认 8000"), tabParam],
                   args: { a in [a.raw] }),
        pageAction("page.check", "check", summary: "断言：有某段文字、元素数量、输入框的值、勾选状态，不满足时报错",
                   params: [Param("text", "string", "应该有的文字"), Param("notText", "string", "不应该有的文字"),
                            Param("selector", "string", "CSS 选择器"), Param("count", "number", "元素数量"),
                            Param("value", "string", "输入框的值"), Param("checked", "bool", "勾选状态"), tabParam],
                   args: { a in [a.raw] }),
        Capability(name: "page.screenshot", permission: .pageControl, summary: "截图（JPEG data URL），标签页需要在前台",
                   params: [Param("width", "number", "宽度，默认 390"), tabParam]) { ctx in
            let webView = await ready(try targetTab(ctx))
            return try await PageDriver.screenshot(webView, width: CGFloat(ctx.args.double("width") ?? 390))
        },
        Capability(name: "page.navigate", permission: .pageControl, summary: "在这个标签页里打开网址并等加载完",
                   params: [Param("url", "string", required: true, "网址"), tabParam]) { ctx in
            let tab = try targetTab(ctx)
            tab.load(try ctx.args.url("url"))
            await PageDriver.waitForLoad(tab.webView)
            return tabInfo(tab, ctx.host)
        },
        Capability(name: "page.back", permission: .pageControl, summary: "后退", params: [tabParam]) { ctx in
            let tab = try targetTab(ctx)
            guard tab.webView.canGoBack else { throw CapabilityError("没有可以后退的页面") }
            tab.webView.goBack()
            await PageDriver.waitForLoad(tab.webView)
            return tabInfo(tab, ctx.host)
        },
        Capability(name: "page.reload", permission: .pageControl, summary: "刷新", params: [tabParam]) { ctx in
            let tab = try targetTab(ctx)
            tab.webView.reload()
            await PageDriver.waitForLoad(tab.webView)
            return tabInfo(tab, ctx.host)
        },
        Capability(name: "page.eval", permission: .pageScript, summary: "在网页里执行一段脚本（函数体，可以 await、return）",
                   params: [Param("script", "string", required: true, "脚本"), tabParam]) { ctx in
            let webView = await ready(try targetTab(ctx))
            return try await PageDriver.evaluate(try ctx.args.string("script"), in: webView, world: .page) ?? NSNull()
        },
    ]

    // MARK: - UI 测试

    static let test: [Capability] = [
        Capability(name: "test.run", permission: .pageControl,
                   summary: "按步骤跑一遍 UI 测试，返回逐步报告（含截图）。步骤 do：open / click / type / press / select / scroll / waitFor / check / screenshot / wait / back",
                   params: [Param("steps", "array", required: true, "步骤，如 {do:\"click\", text:\"登录\"}"),
                            Param("url", "string", "新开标签页打开这个网址来测；省略时测 tab / 默认网页"),
                            Param("title", "string", "测试名"), Param("stopOnFailure", "bool", "失败就停，默认 true"),
                            Param("returnToCaller", "bool", "测完切回发起的标签页，默认 true"),
                            Param("closeTab", "bool", "测完关掉新开的标签页，默认 true"), tabParam]) { ctx in
            try await TestRunner.run(ctx)
        },
    ]

    // MARK: - 浏览记录

    static let history: [Capability] = [
        Capability(name: "history.list", permission: .browserRead, summary: "浏览记录（新的在前），可按关键字和时间过滤",
                   params: [Param("query", "string", "标题或网址包含"), Param("since", "number", "起始时间（毫秒时间戳）"),
                            Param("limit", "number", "默认 200，最多 3000")]) { ctx in
            let query = ctx.args.optString("query")?.lowercased()
            let since = ctx.args.double("since").map { Date(timeIntervalSince1970: $0 / 1000) }
            let limit = min(max(ctx.args.int("limit", default: 200), 1), 3000)
            var result: [[String: Any]] = []
            for e in HistoryStore.shared.entries {
                if let since, e.date < since { break }
                if let query, !e.title.lowercased().contains(query), !e.url.lowercased().contains(query) { continue }
                result.append(["id": e.id.uuidString, "url": e.url, "title": e.title, "time": ms(e.date)])
                if result.count >= limit { break }
            }
            return result
        },
        Capability(name: "history.delete", permission: .browserWrite, summary: "删除几条浏览记录",
                   params: [Param("ids", "array", required: true, "记录 id")]) { ctx in
            let ids = Set((ctx.args.array("ids") as? [String] ?? []).compactMap(UUID.init(uuidString:)))
            HistoryStore.shared.remove(ids)
            return ids.count
        },
    ]

    // MARK: - 收藏（主屏幕上的应用）

    static func appItem(_ app: WebApp, folder: String?) -> [String: Any] {
        ["id": app.id.uuidString, "title": app.title, "url": app.url, "folder": folder ?? NSNull(),
         "miniApp": MiniAppStore.shared.app(for: URL(string: app.url))?.id ?? NSNull()]
    }

    static let apps: [Capability] = [
        Capability(name: "apps.list", permission: .browserRead, summary: "主屏幕上收藏的网站和小应用（按屏、文件夹展开）") { _ in
            AppLibrary.shared.pages.enumerated().flatMap { page, items in
                items.flatMap { item -> [[String: Any]] in
                    switch item {
                    case .app(let a): [appItem(a, folder: nil).merging(["page": page]) { $1 }]
                    case .folder(let f): f.apps.map { appItem($0, folder: f.name).merging(["page": page]) { $1 } }
                    }
                }
            }
        },
        Capability(name: "apps.add", permission: .browserWrite, summary: "把网址加到主屏幕",
                   params: [Param("url", "string", required: true, "网址"), Param("title", "string", "名字")]) { ctx in
            let url = try ctx.args.url("url")
            return appItem(AppLibrary.shared.add(title: ctx.args.optString("title") ?? "", url: url), folder: nil)
        },
        Capability(name: "apps.remove", permission: .browserWrite, summary: "从主屏幕移除",
                   params: [Param("id", "string", required: true, "收藏 id")]) { ctx in
            guard let id = UUID(uuidString: try ctx.args.string("id")) else { throw CapabilityError("id 不对") }
            AppLibrary.shared.remove(id: id)
            return true
        },
    ]

    // MARK: - 设置

    struct Setting {
        let key: String
        let title: String
        let options: [String]?
        let get: () -> Any
        let set: (Any) throws -> Void

        static func bool(_ key: String, _ title: String) -> Setting {
            Setting(key: key, title: title, options: nil, get: { UserDefaults.standard.bool(forKey: key) }) { value in
                guard let b = value as? Bool ?? (value as? NSNumber)?.boolValue else { throw CapabilityError("\(key) 需要 true / false") }
                UserDefaults.standard.set(b, forKey: key)
            }
        }

        static func choice(_ key: String, _ title: String, _ options: [String], get: @escaping () -> String) -> Setting {
            Setting(key: key, title: title, options: options, get: get) { value in
                guard let s = value as? String, options.contains(s) else { throw CapabilityError("\(key) 只能是：\(options.joined(separator: " / "))") }
                UserDefaults.standard.set(s, forKey: key)
            }
        }

        var info: [String: Any] {
            let value = get()
            return ["key": key, "title": title, "value": value, "type": options != nil ? "choice" : (value is Bool ? "bool" : "string"),
                    "options": options ?? NSNull()]
        }
    }

    /// 开放的设置项。API Key 等密钥不在这里，谁都读不到
    static var settingItems: [Setting] {
        [
            .choice(SettingsKey.searchEngine, L("搜索引擎"), SearchEngine.allCases.map(\.rawValue)) { Settings.searchEngine.rawValue },
            .bool(SettingsKey.autoRotate, L("全屏时自动横屏")),
            .bool(SettingsKey.autoPiP, L("离开 App 时自动画中画")),
            .bool(SettingsKey.alwaysShowProgress, L("控件隐藏时保留细进度条")),
            .choice(SettingsKey.railSide, L("控制按钮位置"), ["left", "right"]) { Settings.railSide.rawValue },
            .choice(TranslationSettings.engineKey, L("翻译引擎"), TranslationEngine.allCases.map(\.rawValue)) { TranslationSettings.engine.rawValue },
            .choice(TranslationSettings.targetKey, L("翻译成"), TranslationSettings.targets.map(\.code)) { TranslationSettings.target },
            .choice(TranslationSettings.displayKey, L("显示方式"), TranslationDisplay.allCases.map(\.rawValue)) { TranslationSettings.display.rawValue },
            .bool(TranslationSettings.imagesKey, L("翻译图片里的文字")),
        ]
    }

    static let sitePolicies = ["appLinks", "popups", "autoTranslate"]

    static let settings: [Capability] = [
        Capability(name: "settings.list", permission: .settings, summary: "全部设置项：当前值、类型、可选值") { _ in
            settingItems.map(\.info)
        },
        Capability(name: "settings.set", permission: .settings, summary: "修改一项设置",
                   params: [Param("key", "string", required: true, "设置项"), Param("value", "any", required: true, "新值")]) { ctx in
            let key = try ctx.args.string("key")
            guard let item = settingItems.first(where: { $0.key == key }) else { throw CapabilityError("没有这个设置项：\(key)") }
            try item.set(ctx.args.raw["value"] ?? NSNull())
            return item.info
        },
        Capability(name: "sites.list", permission: .settings, summary: "按网站的设置：禁止跳转 App、禁止弹出新标签页、自动翻译") { _ in
            ["appLinks": AppLinkPolicy.blockedHosts, "popups": PopupPolicy.blockedHosts, "autoTranslate": AutoTranslatePolicy.hosts]
        },
        Capability(name: "sites.set", permission: .settings, summary: "给某个网站打开 / 关闭一项设置",
                   params: [Param("policy", "string", required: true, "appLinks / popups / autoTranslate"),
                            Param("host", "string", required: true, "域名"), Param("enabled", "bool", required: true, "开或关")]) { ctx in
            let host = try ctx.args.string("host")
            let on = ctx.args.bool("enabled", default: true)
            switch try ctx.args.string("policy") {
            case "appLinks": AppLinkPolicy.setBlocked(host, on)
            case "popups": PopupPolicy.setBlocked(host, on)
            case "autoTranslate": AutoTranslatePolicy.setEnabled(host, on)
            default: throw CapabilityError("policy 只能是 \(sitePolicies.joined(separator: " / "))")
            }
            return true
        },
    ]

    // MARK: - 小应用

    static let miniApps: [Capability] = [
        Capability(name: "miniapps.list", permission: .appsManage, summary: "已安装的小应用（内置 + 用户安装）") { _ in
            MiniAppStore.shared.apps.values.sorted { $0.id < $1.id }.map(\.info)
        },
        Capability(name: "miniapps.install", permission: .appsManage,
                   summary: "安装（或更新）一个小应用并放到主屏幕。会弹窗请用户确认它申请的权限",
                   params: [Param("id", "string", required: true, "小写字母、数字、-"), Param("name", "string", required: true, "名字"),
                            Param("html", "string", "index.html 的内容（单文件应用）"), Param("files", "object", "多文件：路径 → 文本内容"),
                            Param("permissions", "array", "申请的权限"), Param("icon", "object", "{symbol, colors}"),
                            Param("description", "string", "简介")]) { ctx in
            let a = ctx.args
            let id = try a.string("id")
            var files: [String: Data] = [:]
            for (path, text) in a.dict("files") as? [String: String] ?? [:] { files[path] = Data(text.utf8) }
            if let html = a.optString("html") { files["index.html"] = Data(html.utf8) }
            let permissions = (a.array("permissions") as? [String] ?? []).filter { Permission(rawValue: $0) != nil && $0 != Permission.storage.rawValue }
            let iconDict = a.dict("icon")
            let icon = iconDict.map { MiniAppManifest.Icon(symbol: $0["symbol"] as? String ?? "app", colors: $0["colors"] as? [String] ?? []) }
            let manifest = MiniAppManifest(id: id, name: try a.string("name"), names: nil, description: a.optString("description"),
                                           version: nil, icon: icon, permissions: permissions)
            let updating = MiniAppStore.shared.apps[id] != nil
            let list = permissions.compactMap(Permission.init(rawValue:)).map { "· " + $0.title }.joined(separator: "\n")
            let message = list.isEmpty ? L("它只会保存自己的数据。") : L("它申请以下权限：\n%@", list)
            guard await confirm(ctx.host, title: updating ? L("更新“%@”？", manifest.name) : L("安装“%@”？", manifest.name),
                                message: message, ok: updating ? L("更新") : L("安装")) else {
                throw CapabilityError("用户取消了安装")
            }
            let app = try MiniAppStore.shared.install(manifest, files: files)
            if !AppLibrary.shared.contains(url: app.url) { AppLibrary.shared.add(title: app.name, url: app.url) } else { AppLibrary.shared.changes.send() }
            AppIconStore.shared.invalidate()
            return app.info
        },
        Capability(name: "miniapps.uninstall", permission: .appsManage, summary: "卸载用户安装的小应用（连同它的数据），会弹窗确认",
                   params: [Param("id", "string", required: true, "小应用 id")]) { ctx in
            let id = try ctx.args.string("id")
            guard let app = MiniAppStore.shared.apps[id] else { throw CapabilityError("没有这个小应用：\(id)") }
            guard await confirm(ctx.host, title: L("卸载“%@”？", app.name), message: L("它保存的数据会一起删除。"), ok: L("卸载")) else {
                throw CapabilityError("用户取消了卸载")
            }
            try MiniAppStore.shared.uninstall(id)
            AppLibrary.shared.remove(url: app.url)
            for tab in ctx.host.allTabs where tab.url?.host() == id && tab.isMiniApp { ctx.host.closeTab(tab) }
            return true
        },
        Capability(name: "miniapps.open", permission: .appsManage, summary: "新开标签页打开小应用，等加载完",
                   params: [Param("id", "string", required: true, "小应用 id")]) { ctx in
            guard let app = MiniAppStore.shared.apps[try ctx.args.string("id")] else { throw CapabilityError("没有这个小应用") }
            let tab = ctx.host.openTab(url: app.url, incognito: false, select: true)
            await PageDriver.waitForLoad(tab.webView)
            return tabInfo(tab, ctx.host)
        },
    ]

    // MARK: - 界面

    static let ui: [Capability] = [
        Capability(name: "ui.toast", permission: .storage, summary: "底部短暂提示",
                   params: [Param("text", "string", required: true, "文字")]) { ctx in
            ctx.host.toast(try ctx.args.string("text"))
            return true
        },
        Capability(name: "ui.status", permission: .pageControl, summary: "顶部自动化状态胶囊（text 为空时隐藏）",
                   params: [Param("text", "string", "文字"), Param("hold", "bool", "一直显示直到下次更新")]) { ctx in
            ctx.host.automation.status(ctx.args.optString("text"), hold: ctx.args.bool("hold", default: false))
            return true
        },
        Capability(name: "ui.haptic", permission: .storage, summary: "触感反馈",
                   params: [Param("style", "string", "light / medium / heavy / success / warning / error")]) { ctx in
            switch ctx.args.optString("style") ?? "light" {
            case "success": UINotificationFeedbackGenerator().notificationOccurred(.success)
            case "warning": UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case "error": UINotificationFeedbackGenerator().notificationOccurred(.error)
            case "heavy": UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            case "medium": UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            default: UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            return true
        },
        Capability(name: "ui.confirm", permission: .storage, summary: "原生确认框，返回用户是否同意",
                   params: [Param("title", "string", required: true, "标题"), Param("message", "string", "说明"),
                            Param("ok", "string", "确认按钮文字")]) { ctx in
            await confirm(ctx.host, title: try ctx.args.string("title"), message: ctx.args.optString("message") ?? "",
                          ok: ctx.args.optString("ok") ?? L("好"))
        },
    ]
}
