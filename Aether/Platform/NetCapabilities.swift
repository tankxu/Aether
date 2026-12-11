import Foundation

// MARK: - 网络改写插件

extension Capabilities {
    static let network: [Capability] = [
        Capability(name: "net.status", permission: .network, summary: "代理状态：是否在运行、正在解密的网站") { _ in
            let enabled = PluginStore.shared.plugins.filter(\.enabled)
            let hosts = enabled.flatMap { PluginStore.shared.ruleSet($0.id).hosts.include }
            return ["running": HTTPProxy.shared.isRunning, "active": RuleEngine.shared.isActive,
                    "plugins": PluginStore.shared.plugins.count, "enabled": enabled.count, "hostnames": Array(Set(hosts)).sorted()]
        },
        Capability(name: "net.plugins", permission: .network, summary: "已安装的改写插件和它们的规则概况") { _ in
            PluginStore.shared.plugins.map { PluginStore.shared.info($0) }
        },
        Capability(name: "net.plugin", permission: .network, summary: "一个插件的详情和原文",
                   params: [Param("id", "string", required: true, "插件 id")]) { ctx in
            let id = try ctx.args.string("id")
            guard let p = PluginStore.shared.plugin(id) else { throw CapabilityError("没有这个插件：\(id)") }
            return PluginStore.shared.info(p).merging(["text": PluginStore.shared.text(of: id) ?? ""]) { a, _ in a }
        },
        Capability(name: "net.parse", permission: .network, summary: "只解析不安装：看看一段插件文本能识别出哪些规则",
                   params: [Param("text", "string", "插件文本"), Param("url", "string", "或者插件网址")]) { ctx in
            let set = RuleSet.parse(try await pluginText(ctx.args).0)
            var info = set.summary
            info["name"] = set.name
            info["description"] = set.desc
            info["references"] = set.references
            return info
        },
        Capability(name: "net.install",
                   permission: .network,
                   summary: "安装（或更新同一网址的）插件：Surge 模块 / QX 片段 / Loon 插件。会弹窗请用户确认要解密的网站",
                   params: [Param("url", "string", "插件网址"), Param("text", "string", "或者直接给插件文本"),
                            Param("name", "string", "名字（默认取 #!name）"), Param("files", "object", "文本安装时引用的本地脚本：路径 → 内容")]) { ctx in
            let (text, source) = try await pluginText(ctx.args)
            var files: [String: Data] = [:]
            for (path, content) in ctx.args.dict("files") as? [String: String] ?? [:] { files[path] = Data(content.utf8) }
            let package = await PluginStore.shared.prepare(text: text, source: source, files: files)
            let set = package.set
            guard !set.rules.isEmpty || !set.hosts.include.isEmpty else {
                throw CapabilityError("没有识别出规则" + (set.warnings.isEmpty ? "" : "：" + set.warnings.prefix(3).joined(separator: "；")))
            }
            let name = ctx.args.optString("name") ?? (set.name.isEmpty ? (source?.deletingPathExtension().lastPathComponent ?? L("插件")) : set.name)
            let scripts = set.rules.filter { if case .script = $0.action { true } else { false } }.count
            var message = L("%d 条规则，其中 %d 个脚本。", set.rules.count, scripts)
            if !set.hosts.include.isEmpty {
                message += "\n\n" + L("它会解密并改写这些网站的流量（只对 Aether 里的网页生效）：") + "\n" + set.hosts.include.prefix(12).joined(separator: "\n")
                if set.hosts.include.count > 12 { message += "\n" + L("等 %d 个", set.hosts.include.count) }
            }
            if !set.warnings.isEmpty { message += "\n\n" + L("%d 行无法识别，会被忽略。", set.warnings.count) }
            let updating = source != nil && PluginStore.shared.plugins.contains { $0.source == source?.absoluteString }
            guard await confirm(ctx.host, title: updating ? L("更新插件“%@”？", name) : L("安装插件“%@”？", name),
                                message: message, ok: updating ? L("更新") : L("安装")) else {
                throw CapabilityError("用户取消了安装")
            }
            let plugin = try PluginStore.shared.install(package, name: ctx.args.optString("name"))
            return PluginStore.shared.info(plugin)
        },
        Capability(name: "net.update", permission: .network, summary: "从安装网址重新下载插件和它的脚本；新增要解密的网站时会弹窗确认",
                   params: [Param("id", "string", required: true, "插件 id")]) { ctx in
            let id = try ctx.args.string("id")
            guard let p = PluginStore.shared.plugin(id), let s = p.source, let source = URL(string: s) else {
                throw CapabilityError("这个插件不是从网址安装的，不能更新")
            }
            let package = await PluginStore.shared.prepare(text: try await PluginStore.shared.fetch(source), source: source)
            let added = Set(package.set.hosts.include).subtracting(PluginStore.shared.ruleSet(id).hosts.include)
            if !added.isEmpty {
                let message = L("新版本还要解密这些网站：") + "\n" + added.sorted().prefix(12).joined(separator: "\n")
                guard await confirm(ctx.host, title: L("更新插件“%@”？", p.name), message: message, ok: L("更新")) else {
                    throw CapabilityError("用户取消了更新")
                }
            }
            return PluginStore.shared.info(try PluginStore.shared.install(package, id: id, name: p.name))
        },
        Capability(name: "net.remove", permission: .network, summary: "删除插件，会弹窗确认",
                   params: [Param("id", "string", required: true, "插件 id")]) { ctx in
            let id = try ctx.args.string("id")
            guard let p = PluginStore.shared.plugin(id) else { throw CapabilityError("没有这个插件：\(id)") }
            guard await confirm(ctx.host, title: L("删除插件“%@”？", p.name), message: "", ok: L("删除")) else {
                throw CapabilityError("用户取消了删除")
            }
            PluginStore.shared.remove(id)
            return true
        },
        Capability(name: "net.enable", permission: .network, summary: "开关插件（已打开的网页要刷新才完全生效）",
                   params: [Param("id", "string", required: true, "插件 id"), Param("enabled", "bool", required: true, "开或关")]) { ctx in
            let id = try ctx.args.string("id")
            guard PluginStore.shared.plugin(id) != nil else { throw CapabilityError("没有这个插件：\(id)") }
            PluginStore.shared.setEnabled(id, ctx.args.bool("enabled", default: true))
            return PluginStore.shared.info(PluginStore.shared.plugin(id)!)
        },
        Capability(name: "net.log", permission: .network,
                   summary: "最近经过代理的请求（新的在前）：mode 为 rewritten / streamed / rule / upgrade / tunnel，rules 是生效的规则",
                   params: [Param("limit", "number", "默认 100"), Param("clear", "bool", "读完清空")]) { ctx in
            let records = HTTPProxy.shared.recent(ctx.args.int("limit", default: 100)).map(\.info)
            if ctx.args.bool("clear", default: false) { HTTPProxy.shared.clearRecords() }
            return records
        },
    ]

    /// 参数里的插件：url 或 text
    private static func pluginText(_ args: Args) async throws -> (String, URL?) {
        if let text = args.optString("text"), !text.isEmpty { return (text, nil) }
        let url = try args.url("url")
        return (try await PluginStore.shared.fetch(url), url)
    }
}
