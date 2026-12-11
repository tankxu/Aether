import CryptoKit
import Foundation
import WebKit

/// 一个已安装的改写插件（Surge 模块 / QX 片段 / Loon 插件）
struct Plugin: Codable {
    let id: String
    var name: String
    var desc: String
    /// 安装来源网址（从文本安装的为空），用来更新和解析相对路径
    var source: String?
    var enabled: Bool
    var installed: Date
    var updated: Date
}

/// 插件的安装、开关和生效。文件放在 Application Support/plugins/<id>/：
///   module.txt  原文
///   res/<sha>   引用到的脚本和数据文件（安装时下载，之后离线可用）
/// 开着的插件编译成规则交给 RuleEngine；有规则时才启动代理、接到网页的数据存储上
@MainActor
final class PluginStore {
    static let shared = PluginStore()

    private(set) var plugins: [Plugin] = []
    private var compiled: [String: RuleSet] = [:]
    private let root: URL

    private init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "plugins")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: root.appending(path: "index.json")),
           let saved = try? JSONDecoder().decode([Plugin].self, from: data) {
            plugins = saved
        }
    }

    func plugin(_ id: String) -> Plugin? { plugins.first { $0.id == id } }

    func text(of id: String) -> String? {
        try? String(contentsOf: dir(id).appending(path: "module.txt"), encoding: .utf8)
    }

    func ruleSet(_ id: String) -> RuleSet {
        if let set = compiled[id] { return set }
        let set = RuleSet.parse(text(of: id) ?? "") { [dir = dir(id)] ref in
            try? Data(contentsOf: dir.appending(path: "res").appending(path: Self.key(ref)))
        }
        compiled[id] = set
        return set
    }

    func info(_ p: Plugin) -> [String: Any] {
        let set = ruleSet(p.id)
        return ["id": p.id, "name": p.name, "description": p.desc, "source": p.source ?? NSNull(), "enabled": p.enabled,
                "installed": Capabilities.ms(p.installed), "updated": Capabilities.ms(p.updated)].merging(set.summary) { a, _ in a }
    }

    // MARK: - 安装

    /// 准备好的安装包：原文 + 下载好的引用文件
    struct Package {
        var text: String
        var source: URL?
        var files: [String: Data]
        var set: RuleSet
    }

    /// 下载插件原文
    func fetch(_ url: URL) async throws -> String {
        let data = try await Self.download(url)
        guard let text = String(data: data, encoding: .utf8) else { throw CapabilityError("不是文本：\(url.absoluteString)") }
        return text
    }

    /// 解析并下载引用到的脚本、数据文件（还没安装）。files 是调用方直接给的文件（引用 → 内容）
    func prepare(text: String, source: URL?, files: [String: Data] = [:]) async -> Package {
        var files = files
        for ref in RuleSet.parse(text).references where files[ref] == nil {
            let target: URL? = if ref.hasPrefix("http://") || ref.hasPrefix("https://") {
                URL(string: ref)
            } else if let source {
                URL(string: ref, relativeTo: source)?.absoluteURL
            } else {
                nil
            }
            guard let target, let data = try? await Self.download(target) else { continue }
            files[ref] = data
        }
        let set = RuleSet.parse(text) { files[$0] }
        return Package(text: text, source: source, files: files, set: set)
    }

    @discardableResult
    func install(_ package: Package, id: String? = nil, name: String? = nil) throws -> Plugin {
        let id = id ?? plugins.first { $0.source != nil && $0.source == package.source?.absoluteString }?.id ?? UUID().uuidString
        let d = dir(id)
        try? FileManager.default.removeItem(at: d)
        try FileManager.default.createDirectory(at: d.appending(path: "res"), withIntermediateDirectories: true)
        try Data(package.text.utf8).write(to: d.appending(path: "module.txt"))
        for (ref, data) in package.files { try data.write(to: d.appending(path: "res").appending(path: Self.key(ref))) }
        let fallback = package.source.map { $0.deletingPathExtension().lastPathComponent } ?? L("插件")
        let title = name ?? (package.set.name.isEmpty ? fallback : package.set.name)
        let now = Date()
        var plugin = Plugin(id: id, name: title, desc: package.set.desc, source: package.source?.absoluteString, enabled: true,
                            installed: now, updated: now)
        if let i = plugins.firstIndex(where: { $0.id == id }) {
            plugin.installed = plugins[i].installed
            plugin.enabled = plugins[i].enabled
            plugins[i] = plugin
        } else {
            plugins.append(plugin)
        }
        compiled[id] = nil
        save()
        activate()
        return plugin
    }

    func remove(_ id: String) {
        plugins.removeAll { $0.id == id }
        compiled[id] = nil
        try? FileManager.default.removeItem(at: dir(id))
        save()
        activate()
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let i = plugins.firstIndex(where: { $0.id == id }) else { return }
        plugins[i].enabled = enabled
        save()
        activate()
    }

    // MARK: - 生效

    /// 编译开着的插件交给代理；有规则时启动代理并接到网页上，没有时网页直连
    func activate() {
        RuleEngine.shared.update(plugins.filter(\.enabled).map { ruleSet($0.id) })
        if RuleEngine.shared.isActive, !HTTPProxy.shared.isRunning {
            do {
                try HTTPProxy.shared.start(interceptor: RuleEngine.shared)
            } catch {
                DebugLog.log("proxy start failed: \(error.localizedDescription)")
            }
        }
        WebEnvironment.applyProxy()
    }

    /// 网页现在要不要走代理
    var proxyConfigurations: [ProxyConfiguration] {
        guard RuleEngine.shared.isActive, var proxy = HTTPProxy.shared.proxyConfiguration else { return [] }
        // 只让插件要处理的网站走代理，其他网站直连：代理在 App 进程里，App 挂起后它的连接会卡住，
        // 全走代理的话 YouTube 这类和插件无关的网站也会回来后打不开
        if let domains = RuleEngine.shared.proxyDomains { proxy.matchDomains = domains }
        // 代理连不上时直接连网站，网页照样能打开（只是这次不改写）
        proxy.allowFailover = true
        return [proxy]
    }

    // MARK: -

    private func dir(_ id: String) -> URL { root.appending(path: id) }

    private func save() {
        if let data = try? JSONEncoder().encode(plugins) { try? data.write(to: root.appending(path: "index.json")) }
    }

    private static func key(_ ref: String) -> String {
        SHA256.hash(data: Data(ref.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func download(_ url: URL) async throws -> Data {
        guard url.scheme == "https" || url.scheme == "http" else { throw CapabilityError("只支持 http(s) 网址：\(url.absoluteString)") }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CapabilityError("下载失败（\(http.statusCode)）：\(url.absoluteString)")
        }
        return data
    }
}
