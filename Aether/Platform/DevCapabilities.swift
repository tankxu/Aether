import Foundation

/// 开发小应用用的能力：增量写文件、看日志、直接调后端、查数据库。
/// 局域网 MCP（DevServer）把它们和其他能力一起暴露给电脑上的编程 Agent
extension Capabilities {
    static let dev: [Capability] = [
        Capability(name: "miniapps.write", permission: .appsManage,
                   summary: "写入 / 删除小应用的部分文件（不存在时新建），写完自动刷新打开着的页面。"
                       + "可以是普通小应用（index.html 在根目录），也可以是 Cloudflare Workers 项目（wrangler.jsonc + 静态文件目录 + main 后端）",
                   params: [Param("id", "string", required: true, "小写字母、数字、-"),
                            Param("files", "object", "路径 → 文本内容"), Param("base64", "object", "路径 → base64（图片等二进制文件）"),
                            Param("delete", "array", "要删除的路径"),
                            Param("name", "string", "名字（新建时必填）"), Param("description", "string", "简介"),
                            Param("icon", "object", "{symbol: SF Symbol 名, colors: [#RRGGBB, #RRGGBB]}"),
                            Param("permissions", "array", "申请的权限（新增权限会弹窗请用户确认）"),
                            Param("open", "bool", "没打开时新开标签页打开，默认 false")]) { ctx in
            let a = ctx.args
            let id = try a.string("id")
            let existing = MiniAppStore.shared.apps[id]
            var files: [String: Data] = [:]
            for (path, text) in a.dict("files") as? [String: String] ?? [:] { files[path] = Data(text.utf8) }
            for (path, b64) in a.dict("base64") as? [String: String] ?? [:] {
                guard let data = Data(base64Encoded: b64) else { throw CapabilityError("\(path) 不是合法的 base64") }
                files[path] = data
            }

            // manifest：直接写 manifest.json，或者用 name / description / icon / permissions 合并到现有的
            var manifest: MiniAppManifest?
            if let data = files["manifest.json"] {
                guard let m = try? JSONDecoder().decode(MiniAppManifest.self, from: data), m.id == id else {
                    throw CapabilityError("manifest.json 不对：要有 id（等于 \(id)）和 name")
                }
                manifest = m
            } else if existing == nil || a.has("name") || a.has("description") || a.has("icon") || a.has("permissions") {
                var m = existing?.manifest ?? MiniAppManifest(id: id, name: a.optString("name") ?? "", names: nil, description: nil,
                                                              version: nil, icon: nil, permissions: nil)
                if let name = a.optString("name") { m.name = name }
                guard !m.name.isEmpty else { throw CapabilityError("新建小应用要给 name") }
                if let d = a.optString("description") { m.description = d }
                if let icon = a.dict("icon") {
                    m.icon = MiniAppManifest.Icon(symbol: icon["symbol"] as? String ?? "app", colors: icon["colors"] as? [String] ?? [])
                }
                if let p = a.array("permissions") as? [String] { m.permissions = p }
                manifest = m
            }
            if var m = manifest {
                m.permissions = (m.permissions ?? []).filter { Permission(rawValue: $0) != nil && $0 != Permission.storage.rawValue }
                manifest = m
                if files["manifest.json"] != nil {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    files["manifest.json"] = try encoder.encode(m)
                }
                // 新增的权限要用户确认
                let added = Set(m.permissions ?? []).subtracting(existing?.manifest.permissions ?? [])
                if !added.isEmpty {
                    let list = added.sorted().compactMap(Permission.init(rawValue:)).map { "· " + $0.title }.joined(separator: "\n")
                    guard await confirm(ctx.host, title: L("允许“%@”使用新权限？", m.name), message: list, ok: L("允许")) else {
                        throw CapabilityError("用户没有同意新权限")
                    }
                }
            }

            let app = try MiniAppStore.shared.write(id, manifest: manifest, files: files, delete: a.array("delete") as? [String] ?? [])
            if !AppLibrary.shared.contains(url: app.url) { AppLibrary.shared.add(title: app.name, url: app.url) } else { AppLibrary.shared.changes.send() }
            AppIconStore.shared.invalidate()
            // 打开着的页面刷新
            var tabs = ctx.host.allTabs.filter { $0.isMiniApp && $0.url?.host() == id }
            for tab in tabs { tab.webView.reload() }
            if tabs.isEmpty, a.bool("open", default: false) {
                tabs = [ctx.host.openTab(url: app.url, incognito: false, select: true)]
                await PageDriver.waitForLoad(tabs[0].webView)
            }
            var info = app.info
            info["written"] = files.keys.sorted()
            info["reloadedTabs"] = tabs.map { $0.id.uuidString }
            return info
        },
        Capability(name: "miniapps.files", permission: .appsManage, summary: "小应用目录里的全部文件（路径、大小）",
                   params: [Param("id", "string", required: true, "小应用 id")]) { ctx in
            MiniAppStore.shared.files(of: try devApp(ctx))
        },
        Capability(name: "miniapps.read", permission: .appsManage, summary: "读小应用的一个文件（文本直接返回，二进制返回 base64）",
                   params: [Param("id", "string", required: true, "小应用 id"), Param("path", "string", required: true, "相对路径")]) { ctx in
            let app = try devApp(ctx)
            let path = try ctx.args.string("path")
            guard let file = MiniAppStore.resolve(path, in: app.root), let data = try? Data(contentsOf: file) else {
                throw CapabilityError("没有这个文件：\(path)")
            }
            if let text = String(data: data, encoding: .utf8) { return ["path": path, "text": text] }
            return ["path": path, "base64": data.base64EncodedString()]
        },
        Capability(name: "miniapps.logs", permission: .appsManage,
                   summary: "小应用的控制台输出和报错（页面 source=page，后端 source=backend），after 传上次返回的 last 只看新的",
                   params: [Param("id", "string", required: true, "小应用 id"), Param("after", "number", "只返回 seq 大于它的"),
                            Param("clear", "bool", "读完清空")]) { ctx in
            let id = try ctx.args.string("id")
            let lines = AppConsole.read(id, after: ctx.args.int("after", default: 0))
            if ctx.args.bool("clear", default: false) { AppConsole.clear(id) }
            return ["lines": lines.map(\.info), "last": lines.last?.seq ?? ctx.args.int("after", default: 0)]
        },
        Capability(name: "miniapps.request", permission: .appsManage,
                   summary: "像前端一样请求小应用（先静态文件，再后端），返回状态、头和内容",
                   params: [Param("id", "string", required: true, "小应用 id"), Param("path", "string", required: true, "如 /api/todos?x=1"),
                            Param("method", "string", "默认 GET"), Param("headers", "object", "请求头"),
                            Param("body", "string", "请求体文本"), Param("json", "any", "请求体 JSON（自动加 Content-Type）")]) { ctx in
            let a = ctx.args
            let app = try devApp(ctx)
            var path = try a.string("path")
            if !path.hasPrefix("/") { path = "/" + path }
            guard let url = URL(string: "\(MiniAppStore.scheme)://\(app.id)\(path)") else { throw CapabilityError("路径不合法：\(path)") }
            var headers = a.dict("headers") as? [String: String] ?? [:]
            var body = a.optString("body").map { Data($0.utf8) }
            if a.has("json"), let value = a.raw["json"] {
                body = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
                headers["Content-Type"] = headers["Content-Type"] ?? "application/json"
            }
            let method = a.optString("method")?.uppercased() ?? (body == nil ? "GET" : "POST")
            var response: BackendResponse
            if !(app.hasBackend && app.config?.runWorkerFirst == true), let asset = MiniAppStore.shared.serveAsset(app, path: url.path(percentEncoded: false)) {
                response = asset
            } else if app.hasBackend {
                response = await AppBackend.shared.handle(app, BackendRequest(url: url, method: method, headers: headers, body: body))
            } else {
                response = .text(404, "Not found: \(path)")
            }
            var result: [String: Any] = ["status": response.status, "headers": Dictionary(response.headers, uniquingKeysWith: { "\($0), \($1)" })]
            if let text = String(data: response.body, encoding: .utf8) {
                result["body"] = text.count > 100_000 ? String(text.prefix(100_000)) + "…（截断）" : text
            } else {
                result["base64"] = response.body.base64EncodedString()
            }
            return result
        },
        Capability(name: "miniapps.sql", permission: .appsManage, summary: "直接在小应用的 D1 数据库（手机本地）上执行一条 SQL",
                   params: [Param("id", "string", required: true, "小应用 id"), Param("sql", "string", required: true, "SQL"),
                            Param("params", "array", "绑定参数"), Param("binding", "string", "数据库绑定名，默认第一个")]) { ctx in
            let app = try devApp(ctx)
            guard let binding = ctx.args.optString("binding") ?? app.config?.d1.first?.binding else {
                throw CapabilityError("这个小应用没有 D1 数据库（wrangler.jsonc 的 d1_databases）")
            }
            let db = try await AppBackend.shared.d1(app, binding: binding)
            let sql = try ctx.args.string("sql")
            let params = ctx.args.array("params") ?? []
            return try await db.run { try LocalD1.query($0, sql: sql, params: params, mode: "all") }
        },
        Capability(name: "miniapps.backend", permission: .appsManage,
                   summary: "后端状态：配置、绑定、是否在运行。restart 重启后端，resetData 清空本地数据库和 KV（会重新执行迁移）",
                   params: [Param("id", "string", required: true, "小应用 id"), Param("restart", "bool", "重启"),
                            Param("resetData", "bool", "清空数据（会弹窗确认）")]) { ctx in
            let app = try devApp(ctx)
            if ctx.args.bool("resetData", default: false) {
                guard await confirm(ctx.host, title: L("清空“%@”的数据？", app.name), message: L("数据库和 KV 里的数据都会删除。"), ok: L("清空")) else {
                    throw CapabilityError("用户取消了")
                }
                AppBackend.shared.resetData(app.id)
            } else if ctx.args.bool("restart", default: false) {
                AppBackend.shared.reset(app.id)
            }
            return app.backendInfo
        },
    ]

    /// 开发工具操作的小应用（内置的只能读）
    private static func devApp(_ ctx: CallContext) throws -> MiniApp {
        let id = try ctx.args.string("id")
        guard let app = MiniAppStore.shared.apps[id] else { throw CapabilityError("没有这个小应用：\(id)") }
        return app
    }
}
