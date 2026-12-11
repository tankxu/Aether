import UIKit
import UniformTypeIdentifiers
import WebKit

/// 小应用的 manifest.json
struct MiniAppManifest: Codable {
    var id: String
    var name: String
    /// 其他语言的名字（语言代码 → 名字）
    var names: [String: String]?
    var description: String?
    var version: Int?
    var icon: Icon?
    var permissions: [String]?

    struct Icon: Codable {
        /// SF Symbol 名字
        var symbol: String
        /// 渐变底色（从上到下），#RRGGBB
        var colors: [String]
    }
}

/// 一个小应用：一个目录（index.html + 资源），用 aether-app://<id>/ 打开。
/// 每个 id 是独立的源（origin），localStorage、Cookie 互不相通，也读不到任何网站的数据。
/// 目录里有 wrangler.jsonc 时按 Cloudflare Workers 项目处理：静态文件在 assets.directory，
/// main 是后端（在手机上本地运行，也能原样部署到 Cloudflare）
struct MiniApp {
    let manifest: MiniAppManifest
    let root: URL
    /// 随 App 提供的内置小应用（不能卸载，跟着 App 更新）
    let isBuiltIn: Bool
    let config: WranglerConfig?
    /// wrangler.jsonc 写错时的原因（这时按没有配置处理）
    let configError: String?

    init(manifest: MiniAppManifest, root: URL, isBuiltIn: Bool) {
        self.manifest = manifest
        self.root = root
        self.isBuiltIn = isBuiltIn
        do {
            config = try WranglerConfig.load(in: root)
            configError = nil
        } catch {
            config = nil
            configError = error.localizedDescription
        }
    }

    /// 静态文件目录：没有 wrangler.jsonc 时是整个目录；有配置但没写 assets 时没有静态文件
    var assetRoot: URL? {
        guard let config else { return root }
        guard let dir = config.assetsDirectory else { return nil }
        return MiniAppStore.resolve(dir, in: root) ?? (dir.trimmingCharacters(in: CharacterSet(charactersIn: "./")).isEmpty ? root : nil)
    }

    var hasBackend: Bool { config?.hasBackend == true }

    var id: String { manifest.id }
    var url: URL { URL(string: "\(MiniAppStore.scheme)://\(id)/")! }
    var permissions: Set<Permission> { Set((manifest.permissions ?? []).compactMap(Permission.init(rawValue:))) }

    var name: String {
        let lang = AppLanguage.current
        if let names = manifest.names {
            if let n = names[lang] { return n }
            if let n = names.first(where: { lang.hasPrefix($0.key) })?.value { return n }
        }
        return manifest.name
    }

    var info: [String: Any] {
        [
            "id": id, "name": name, "url": url.absoluteString, "builtIn": isBuiltIn,
            "description": manifest.description ?? "", "version": manifest.version ?? 1,
            "permissions": (manifest.permissions ?? []).sorted(),
            "icon": ["symbol": manifest.icon?.symbol ?? "app", "colors": manifest.icon?.colors ?? []],
            "backend": hasBackend, "configError": configError ?? NSNull(),
        ]
    }

    /// 后端配置摘要（开发工具用）
    var backendInfo: [String: Any] {
        guard let config else { return ["config": NSNull(), "configError": configError ?? NSNull()] }
        return [
            "name": config.name ?? NSNull(), "main": config.main ?? NSNull(), "assets": config.assetsDirectory ?? NSNull(),
            "notFoundHandling": config.notFoundHandling ?? NSNull(), "runWorkerFirst": config.runWorkerFirst,
            "d1": config.d1.map { ["binding": $0.binding, "database_name": $0.databaseName, "migrations_dir": $0.migrationsDir] },
            "kv": config.kv, "vars": Array(config.vars.keys).sorted(), "running": AppBackend.shared.running(id),
        ]
    }
}

final class MiniAppStore {
    static let shared = MiniAppStore()
    static let scheme = "aether-app"
    /// 所有小应用都能用的公共资源（样式、组件）：aether-app://<id>/_aether/…
    static let sharedPath = "_aether"

    private(set) var apps: [String: MiniApp] = [:]
    private var icons: [String: UIImage] = [:]

    private static var bundledRoot: URL? { Bundle.main.url(forResource: "MiniApps", withExtension: nil) }

    private static var installedRoot: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiniApps", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private init() {
        reload()
    }

    func reload() {
        apps = [:]
        icons = [:]
        if let root = Self.bundledRoot { scan(root, builtIn: true) }
        scan(Self.installedRoot, builtIn: false)
    }

    private func scan(_ root: URL, builtIn: Bool) {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs where dir.lastPathComponent != Self.sharedPath {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
                  let manifest = try? JSONDecoder().decode(MiniAppManifest.self, from: data),
                  manifest.id == dir.lastPathComponent else { continue }
            // 用户安装的不能顶替内置的
            if apps[manifest.id]?.isBuiltIn == true { continue }
            apps[manifest.id] = MiniApp(manifest: manifest, root: dir, isBuiltIn: builtIn)
        }
    }

    var builtIn: [MiniApp] { apps.values.filter(\.isBuiltIn).sorted { $0.id < $1.id } }

    func app(for url: URL?) -> MiniApp? {
        guard let url, url.scheme == Self.scheme, let host = url.host() else { return nil }
        return apps[host]
    }

    static func isValidID(_ id: String) -> Bool {
        id.range(of: "^[a-z0-9][a-z0-9-]{0,39}$", options: .regularExpression) != nil && id != sharedPath
    }

    /// 安装（或覆盖安装）一个小应用。files：相对路径 → 内容，必须有 index.html（或 wrangler.jsonc 里的后端入口）
    @discardableResult
    func install(_ manifest: MiniAppManifest, files: [String: Data]) throws -> MiniApp {
        guard Self.isValidID(manifest.id) else { throw CapabilityError("id 只能用小写字母、数字和 -，最长 40 个字符") }
        guard apps[manifest.id]?.isBuiltIn != true else { throw CapabilityError("\(manifest.id) 是内置小应用，不能覆盖") }
        let configName = WranglerConfig.fileNames.first { files[$0] != nil }
        let config = try configName.map { try WranglerConfig.parse(files[$0]!, file: $0) }
        let normalize = { (path: String) in path.split(separator: "/").filter { $0 != "." && !$0.isEmpty }.joined(separator: "/") }
        let index: String? = config == nil ? "index.html" : config?.assetsDirectory.map { normalize($0 + "/index.html") }
        let hasIndex = index.map { path in files.keys.contains { normalize($0) == path } } ?? false
        guard hasIndex || config?.main != nil else { throw CapabilityError("缺少 index.html") }
        let dir = Self.installedRoot.appendingPathComponent(manifest.id, isDirectory: true)
        let staging = Self.installedRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        for (path, data) in files {
            guard let target = Self.resolve(path, in: staging) else { throw CapabilityError("文件路径不合法：\(path)") }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: staging.appendingPathComponent("manifest.json"))
        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
        try fm.moveItem(at: staging, to: dir)
        let app = MiniApp(manifest: manifest, root: dir, isBuiltIn: false)
        apps[manifest.id] = app
        icons[manifest.id] = nil
        AppBackend.shared.reset(manifest.id)
        return app
    }

    /// 开发时增量修改：写入 / 删除部分文件，其余不动。小应用不存在时用 manifest 新建
    @discardableResult
    func write(_ id: String, manifest: MiniAppManifest?, files: [String: Data], delete: [String]) throws -> MiniApp {
        guard Self.isValidID(id) else { throw CapabilityError("id 只能用小写字母、数字和 -，最长 40 个字符") }
        guard apps[id]?.isBuiltIn != true else { throw CapabilityError("\(id) 是内置小应用，不能修改") }
        let fm = FileManager.default
        let dir = Self.installedRoot.appendingPathComponent(id, isDirectory: true)
        guard apps[id] != nil || manifest != nil else { throw CapabilityError("没有这个小应用：\(id)（新建时要给 name）") }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for path in delete {
            guard let target = Self.resolve(path, in: dir), path != "manifest.json" else { throw CapabilityError("文件路径不合法：\(path)") }
            try? fm.removeItem(at: target)
        }
        for (path, data) in files {
            guard let target = Self.resolve(path, in: dir) else { throw CapabilityError("文件路径不合法：\(path)") }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        }
        if let manifest, files["manifest.json"] == nil {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))
        }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let saved = try? JSONDecoder().decode(MiniAppManifest.self, from: data), saved.id == id else {
            throw CapabilityError("manifest.json 不对：要有 id（和小应用 id 一致）和 name")
        }
        let app = MiniApp(manifest: saved, root: dir, isBuiltIn: false)
        apps[id] = app
        icons[id] = nil
        AppBackend.shared.reset(id)
        return app
    }

    /// 小应用目录里的全部文件（相对路径、大小）
    func files(of app: MiniApp) -> [[String: Any]] {
        let root = app.root.standardizedFileURL
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return [] }
        var list: [[String: Any]] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let path = String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))
            list.append(["path": path, "size": (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0])
        }
        return list.sorted { ($0["path"] as! String) < ($1["path"] as! String) }
    }

    func uninstall(_ id: String) throws {
        guard let app = apps[id] else { throw CapabilityError("没有这个小应用：\(id)") }
        guard !app.isBuiltIn else { throw CapabilityError("内置小应用不能卸载") }
        try FileManager.default.removeItem(at: app.root)
        MiniAppStorage.deleteAll(scope: id)
        AppBackend.shared.deleteData(id)
        apps[id] = nil
        icons[id] = nil
    }

    /// root 下的相对路径；越界（../）返回 nil
    static func resolve(_ path: String, in root: URL) -> URL? {
        let clean = path.split(separator: "/").filter { !$0.isEmpty && $0 != "." }
        guard !clean.isEmpty, !clean.contains("..") else { return nil }
        let url = clean.reduce(root) { $0.appendingPathComponent(String($1)) }.standardizedFileURL
        return url.path.hasPrefix(root.standardizedFileURL.path + "/") ? url : nil
    }

    /// 公共资源 aether-app://<id>/_aether/…
    func sharedFile(_ path: String) -> URL? {
        let parts = path.split(separator: "/")
        guard parts.first.map(String.init) == Self.sharedPath, let root = Self.bundledRoot?.appendingPathComponent(Self.sharedPath) else { return nil }
        return Self.resolve(parts.dropFirst().joined(separator: "/"), in: root)
    }

    /// 静态文件，按 Cloudflare 的规则匹配：/a → a、a.html、a/index.html
    func assetFile(_ app: MiniApp, path: String) -> URL? {
        guard let root = app.assetRoot else { return nil }
        var path = path
        if path.isEmpty || path.hasSuffix("/") { path += "index.html" }
        let candidates = [path, path + ".html", path + "/index.html"]
        for candidate in candidates {
            if let url = Self.resolve(candidate, in: root), (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return url
            }
        }
        return nil
    }

    /// 静态文件的响应；找不到时按 not_found_handling 处理，仍然没有返回 nil
    func serveAsset(_ app: MiniApp, path: String) -> BackendResponse? {
        if let file = sharedFile(path) ?? assetFile(app, path: path), let data = try? Data(contentsOf: file) {
            return BackendResponse(status: 200, headers: Self.fileHeaders(file, size: data.count), body: data)
        }
        switch app.config?.notFoundHandling {
        case "single-page-application":
            if let file = assetFile(app, path: "/"), let data = try? Data(contentsOf: file) {
                return BackendResponse(status: 200, headers: Self.fileHeaders(file, size: data.count), body: data)
            }
        case "404-page":
            var dir = (path as NSString).deletingLastPathComponent
            while true {
                if let file = assetFile(app, path: (dir as NSString).appendingPathComponent("404.html")), let data = try? Data(contentsOf: file) {
                    return BackendResponse(status: 404, headers: Self.fileHeaders(file, size: data.count), body: data)
                }
                if dir == "/" || dir.isEmpty { break }
                dir = (dir as NSString).deletingLastPathComponent
            }
        default:
            break
        }
        return nil
    }

    static func fileHeaders(_ file: URL, size: Int) -> [(String, String)] {
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let type = mime.hasPrefix("text/") || mime.hasSuffix("javascript") || mime.hasSuffix("json") ? "\(mime); charset=utf-8" : mime
        return [("Content-Type", type), ("Content-Length", "\(size)"), ("Cache-Control", "no-cache")]
    }

    // MARK: - 图标

    func icon(for url: URL?) -> UIImage? {
        guard let app = app(for: url) else { return nil }
        if let icon = icons[app.id] { return icon }
        let colors = (app.manifest.icon?.colors ?? []).compactMap(UIColor.init(hex:))
        let icon = AppIconStore.symbolIcon(app.manifest.icon?.symbol ?? "app.dashed",
                                           colors: colors.isEmpty ? [.systemIndigo, .systemPurple] : colors)
        icons[app.id] = icon
        return icon
    }
}

// MARK: - aether-app:// 协议

/// 小应用的网址：先找静态文件，找不到（或配置了 run_worker_first）再交给后端。只读本地文件，不联网
final class MiniAppSchemeHandler: NSObject, WKURLSchemeHandler {
    static let shared = MiniAppSchemeHandler()
    /// 已被 WebKit 取消的请求：后端处理完后不能再回应（会崩溃）
    private var stopped: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        guard let app = MiniAppStore.shared.app(for: url) else {
            return reply(task, url, .text(404, "Not found: \(url.path())"))
        }
        let path = url.path(percentEncoded: false)
        if path.hasPrefix(LANServer.filesPath), app.permissions.contains(.lan) {
            return files(task, url, app: app, path: path)
        }
        let workerFirst = app.hasBackend && app.config?.runWorkerFirst == true && MiniAppStore.shared.sharedFile(path) == nil
        if !workerFirst, let response = MiniAppStore.shared.serveAsset(app, path: path) {
            return reply(task, url, response)
        }
        guard app.hasBackend else { return reply(task, url, .text(404, "Not found: \(url.path())")) }
        let request = BackendRequest(url: url, method: task.request.httpMethod ?? "GET",
                                     headers: task.request.allHTTPHeaderFields ?? [:], body: Self.body(of: task.request))
        let key = ObjectIdentifier(task)
        Task { @MainActor in
            let response = await AppBackend.shared.handle(app, request)
            guard stopped.remove(key) == nil else { return }
            reply(task, url, response)
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }

    /// 局域网互传的文件（和 LANServer 的 /__aether/files/ 是同一个目录）：GET 列表 / 文件，PUT 上传，DELETE 删除
    private func files(_ task: any WKURLSchemeTask, _ url: URL, app: MiniApp, path: String) {
        let dir = LANServer.filesDirectory(app.id)
        let method = task.request.httpMethod ?? "GET"
        if path == LANServer.filesPath {
            let json = (try? JSONSerialization.data(withJSONObject: LANServer.listFiles(app.id))) ?? Data("[]".utf8)
            return reply(task, url, BackendResponse(status: 200, headers: [("Content-Type", "application/json")], body: json))
        }
        guard let name = LANServer.fileName(path) else { return reply(task, url, .text(400, "文件名不合法")) }
        let file = dir.appendingPathComponent(name)
        switch method {
        case "GET", "HEAD":
            guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return reply(task, url, .text(404, "Not found")) }
            let download = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "download" } == true
            reply(task, url, BackendResponse(status: 200, headers: LANServer.fileHeaders(file, size: data.count, download: download), body: data))
        case "DELETE":
            try? FileManager.default.removeItem(at: file)
            reply(task, url, BackendResponse(status: 204, headers: [], body: Data()))
        case "PUT":
            // WebKit 不把 Blob / File 请求体交给自定义协议，只有 ArrayBuffer、字符串能到
            guard task.request.httpBody != nil || task.request.httpBodyStream != nil else {
                return reply(task, url, .text(400, "收不到内容：手机上要传 ArrayBuffer（await file.arrayBuffer()），大文件用 aether.lan.pick"))
            }
            let key = ObjectIdentifier(task)
            let body = Unchecked((task.request.httpBody, task.request.httpBodyStream))
            Task { @MainActor in
                let result = await Self.store(body, to: file)
                guard stopped.remove(key) == nil else { return }
                reply(task, url, result.json.map { BackendResponse(status: 201, headers: [("Content-Type", "application/json")], body: $0) }
                    ?? .text(500, result.error ?? ""))
            }
        default:
            reply(task, url, .text(405, "Method Not Allowed"))
        }
    }

    /// 上传的内容写进文件（在后台线程读流，大文件不卡界面）
    @concurrent
    private nonisolated static func store(_ body: Unchecked<(Data?, InputStream?)>, to file: URL) async -> (json: Data?, error: String?) {
        var data = body.value.0
        let stream = body.value.1
        stream?.open()
        defer { stream?.close() }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        do {
            let size = try await LANServer.receive(into: file) {
                if let d = data { data = nil; return d.isEmpty ? nil : d }
                guard let stream else { return nil }
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n < 0 { throw stream.streamError ?? ProxyError.truncated }
                return n == 0 ? nil : Data(buffer[0..<n])
            }
            return (try JSONSerialization.data(withJSONObject: ["name": file.lastPathComponent, "size": size]), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func reply(_ task: any WKURLSchemeTask, _ url: URL, _ response: BackendResponse) {
        var headers: [String: String] = [:]
        for (k, v) in response.headers { headers[k] = headers[k].map { "\($0), \(v)" } ?? v }
        task.didReceive(HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(response.body)
        task.didFinish()
    }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            guard n > 0 else { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

// MARK: - 数据存储

/// 每个小应用（和 Agent）一份键值存储，按个人资料分开，存在 Application Support/MiniAppData/<id><后缀>.json。
/// 放在原生一侧而不是 localStorage：清除网站数据不会丢，Agent 也能读到（排查、迁移）
/// 不推荐新小应用再用（见 Capabilities.storage），保留给已安装的旧小应用
enum MiniAppStorage {
    private static var cache: [String: [String: Any]] = [:]

    private static var directory: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiniAppData", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func fileURL(_ scope: String) -> URL {
        directory.appendingPathComponent("\(scope)\(ProfileStore.shared.current.suffix).json")
    }

    static func all(_ scope: String) -> [String: Any] {
        let file = fileURL(scope)
        if let cached = cache[file.path] { return cached }
        let loaded = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        cache[file.path] = loaded
        return loaded
    }

    static func set(_ scope: String, _ values: [String: Any]) throws {
        let file = fileURL(scope)
        guard JSONSerialization.isValidJSONObject(values) else { throw CapabilityError("只能保存 JSON 数据") }
        let data = try JSONSerialization.data(withJSONObject: values)
        guard data.count < 5_000_000 else { throw CapabilityError("数据超过 5 MB 上限") }
        try data.write(to: file, options: .atomic)
        cache[file.path] = values
    }

    static func deleteAll(scope: String) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where belongs(file.lastPathComponent, to: scope, ext: "json") {
            try? FileManager.default.removeItem(at: file)
            cache[file.path] = nil
        }
    }

    /// <scope>.<ext> 或 <scope>-<个人资料 UUID>.<ext>（id 本身可以带 -，所以要按 UUID 匹配，不能只看前缀）
    static func belongs(_ name: String, to scope: String, ext: String) -> Bool {
        guard name.hasPrefix(scope), name.hasSuffix("." + ext) else { return false }
        let middle = name.dropFirst(scope.count).dropLast(ext.count + 1)
        return middle.isEmpty || middle.first == "-" && UUID(uuidString: String(middle.dropFirst())) != nil
    }
}

// MARK: - 桥：window.aether → CapabilityRegistry

/// 只接受小应用主框架的调用：来源必须是 aether-app:// 并且是已安装的小应用。
/// 网站即使直接调用 webkit.messageHandlers 也会被拒绝；嵌在网站 iframe 里的小应用同样拿不到权限
final class MiniAppBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let messageName = "aetherAPI"
    static let shared = MiniAppBridge()

    let script: WKUserScript? = Bundle.main.url(forResource: "aether-bridge", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        .map { WKUserScript(source: $0, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page) }

    /// 脚本本身由 ContentBlocker 和其他基础脚本一起装（它切换过滤规则时会重装全部脚本）
    func register(_ controller: WKUserContentController) {
        controller.addScriptMessageHandler(WeakReplyHandler(self), contentWorld: .page, name: Self.messageName)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.protocol == MiniAppStore.scheme,
              let app = MiniAppStore.shared.apps[origin.host], let webView = message.webView else {
            return (nil, "这个页面不能使用 Aether 接口")
        }
        guard let body = message.body as? [String: Any], let method = body["method"] as? String else {
            return (nil, "消息格式不对")
        }
        // 页面的 console 输出，给开发工具看（miniapps.logs）
        if method == "__console" {
            let params = body["params"] as? [String: Any] ?? [:]
            AppConsole.append(app.id, source: "page", level: params["level"] as? String ?? "log", params["text"] as? String ?? "")
            return (NSNull(), nil)
        }
        do {
            let result = try await CapabilityRegistry.shared.call(method, params: body["params"] as? [String: Any] ?? [:],
                                                                  caller: .app(app, webView: webView))
            return (result ?? NSNull(), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }
}

extension UIColor {
    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}
