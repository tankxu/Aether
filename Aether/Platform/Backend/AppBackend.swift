import UIKit
import UniformTypeIdentifiers
import WebKit

// 小应用后端：wrangler.jsonc 里写了 main 的小应用，前端请求不到静态文件时交给后端处理（和 Cloudflare 的默认路由一样）。
// 后端跑在一个隐藏的网页里（有完整的 Web API 和 JIT），env.DB / env.KV 落到手机本地的 SQLite，
// 数据按个人资料分开，存在 Application Support/MiniAppData/<id><后缀>.backend/
//
// 不再加新的 Workers 绑定。要联网、多设备同步的后端放到 Aether Server（Server/，同样的 Workers 格式）；
// 这里留给只在本机和局域网里用的应用（LANServer 把局域网请求转到这里）

struct BackendRequest {
    var url: URL
    var method: String
    var headers: [String: String]
    var body: Data?
}

struct BackendResponse {
    var status: Int
    var headers: [(String, String)]
    var body: Data

    static func text(_ status: Int, _ text: String) -> BackendResponse {
        BackendResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")], body: Data(text.utf8))
    }
}

// MARK: - 日志

/// 小应用的控制台输出（前端页面 + 后端），给开发工具看。每个小应用保留最近 500 条
enum AppConsole {
    struct Line {
        let seq: Int
        let time: Date
        let source: String
        let level: String
        let text: String

        var info: [String: Any] {
            ["seq": seq, "time": Capabilities.ms(time), "source": source, "level": level, "text": text]
        }
    }

    private static var lines: [String: [Line]] = [:]
    private static var seq = 0

    static func append(_ id: String, source: String, level: String, _ text: String) {
        seq += 1
        var list = lines[id] ?? []
        list.append(Line(seq: seq, time: Date(), source: source, level: level, text: String(text.prefix(4000))))
        if list.count > 500 { list.removeFirst(list.count - 500) }
        lines[id] = list
    }

    static func read(_ id: String, after: Int = 0) -> [Line] {
        (lines[id] ?? []).filter { $0.seq > after }
    }

    static func clear(_ id: String) {
        lines[id] = nil
    }
}

// MARK: - 管理

final class AppBackend {
    static let shared = AppBackend()
    /// 后端页面用的协议：只有后端网页能用，读小应用目录里的源码（前端的 aether-app:// 只能读静态文件目录）
    static let scheme = "aether-backend"

    private var hosts: [String: BackendHost] = [:]
    private var databases: [String: SQLiteDatabase] = [:]
    /// 已经跑过迁移的数据库文件
    private var migrated: Set<String> = []

    private init() {}

    /// 处理一个前端请求（或开发工具直接发的请求）
    func handle(_ app: MiniApp, _ request: BackendRequest) async -> BackendResponse {
        guard let config = app.config, let main = config.main else { return .text(404, "这个小应用没有后端（wrangler.jsonc 里没有 main）") }
        do {
            let host = try host(for: app, config: config, main: main)
            return try await host.handle(request)
        } catch {
            AppConsole.append(app.id, source: "backend", level: "error", error.localizedDescription)
            return .text(500, error.localizedDescription)
        }
    }

    private func host(for app: MiniApp, config: WranglerConfig, main: String) throws -> BackendHost {
        if let host = hosts[app.id], host.isAlive { return host }
        let host = BackendHost(app: app, config: config, main: main)
        hosts[app.id] = host
        return host
    }

    /// 文件改了：下次请求重新加载后端
    func reset(_ id: String) {
        hosts.removeValue(forKey: id)?.tearDown()
    }

    func running(_ id: String) -> Bool { hosts[id]?.isAlive == true }

    func idle(_ host: BackendHost) {
        if hosts[host.appID] === host { hosts[host.appID] = nil }
        host.tearDown()
    }

    // MARK: 数据

    private static var dataRoot: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiniAppData", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func dataDirectory(_ id: String) -> URL {
        let url = dataRoot.appendingPathComponent("\(id)\(ProfileStore.shared.current.suffix).backend", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// env.<binding> 对应的 D1 数据库（第一次用时执行 migrations/ 里的迁移）
    func d1(_ app: MiniApp, binding: String) async throws -> SQLiteDatabase {
        guard let d1 = app.config?.d1.first(where: { $0.binding == binding }) else {
            throw CapabilityError("wrangler.jsonc 的 d1_databases 里没有 \(binding)")
        }
        let path = Self.dataDirectory(app.id).appendingPathComponent("d1-\(d1.databaseName).sqlite").path
        let db = try open(path)
        if !migrated.contains(path) {
            migrated.insert(path)
            let dir = app.root.appendingPathComponent(d1.migrationsDir, isDirectory: true)
            do {
                let applied = try await db.run { try LocalD1.migrate($0, directory: dir) }
                if !applied.isEmpty {
                    AppConsole.append(app.id, source: "backend", level: "info", "\(binding)：执行了迁移 \(applied.joined(separator: ", "))")
                }
            } catch {
                migrated.remove(path)
                throw error
            }
        }
        return db
    }

    func kv(_ app: MiniApp) async throws -> SQLiteDatabase {
        let path = Self.dataDirectory(app.id).appendingPathComponent("kv.sqlite").path
        let isNew = databases[path] == nil
        let db = try open(path)
        if isNew { try await db.run { try LocalKV.setUp($0) } }
        return db
    }

    private func open(_ path: String) throws -> SQLiteDatabase {
        if let db = databases[path] { return db }
        let db = try SQLiteDatabase(path: path)
        databases[path] = db
        return db
    }

    /// 卸载时删掉所有个人资料下的后端数据
    func deleteData(_ id: String) {
        reset(id)
        for path in databases.keys where path.contains("/\(id).backend/") || path.contains("/\(id)-") {
            databases[path] = nil
            migrated.remove(path)
        }
        let dirs = (try? FileManager.default.contentsOfDirectory(at: Self.dataRoot, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs where MiniAppStorage.belongs(dir.lastPathComponent, to: id, ext: "backend") {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// 清空数据库（开发时重来一遍迁移）
    func resetData(_ id: String) {
        reset(id)
        let dir = Self.dataDirectory(id)
        for path in databases.keys where path.hasPrefix(dir.path) {
            databases[path] = nil
            migrated.remove(path)
        }
        try? FileManager.default.removeItem(at: dir)
    }
}

// MARK: - 后端网页

final class BackendHost: NSObject, WKNavigationDelegate {
    let appID: String
    private let app: MiniApp
    private let config: WranglerConfig
    private let main: String
    private var webView: WKWebView?
    private var ready: Task<Void, Error>?
    private var loaded: CheckedContinuation<Void, Error>?
    private var idleTimer: Timer?
    /// 消息处理器只被弱引用，由这里持有
    private var bridge: BackendBridge?
    private(set) var isAlive = true

    init(app: MiniApp, config: WranglerConfig, main: String) {
        self.app = app
        appID = app.id
        self.config = config
        self.main = main
        super.init()
        start()
    }

    private func start() {
        let controller = WKUserContentController()
        if let url = Bundle.main.url(forResource: "aether-backend", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        let bridge = BackendBridge(host: self, app: app)
        self.bridge = bridge
        controller.addScriptMessageHandler(WeakReplyHandler(bridge), contentWorld: .page, name: "aetherBackend")
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(BackendSourceHandler(root: app.root), forURLScheme: AppBackend.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        webView.navigationDelegate = self
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.01
        // 挂在窗口上，不然 WebKit 会把它当成后台网页降速
        if let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
            window.insertSubview(webView, at: 0)
        }
        #if DEBUG
        webView.isInspectable = true
        #endif
        self.webView = webView

        let main = main.hasPrefix("/") ? main : "/" + main.replacingOccurrences(of: "./", with: "", options: .anchored)
        let bindings: [String: Any] = [
            "vars": config.vars, "d1": config.d1.map(\.binding), "kv": config.kv, "assets": config.assetsBinding ?? NSNull(),
        ]
        ready = Task { @MainActor [weak self] in
            guard let self else { return }
            try await withCheckedThrowingContinuation { continuation in
                self.loaded = continuation
                webView.load(URLRequest(url: URL(string: "\(AppBackend.scheme)://\(self.appID)/__aether/backend.html")!))
            }
            _ = try await webView.callAsyncJavaScript("return await __aetherBackend.load(main, config)",
                                                      arguments: ["main": "\(AppBackend.scheme)://\(self.appID)\(main)", "config": bindings],
                                                      in: nil, contentWorld: .page)
            AppConsole.append(self.appID, source: "backend", level: "info", "后端已启动（\(main)）")
        }
    }

    func handle(_ request: BackendRequest) async throws -> BackendResponse {
        idleTimer?.invalidate()
        defer { scheduleIdle() }
        do {
            try await ready?.value
        } catch {
            isAlive = false
            throw CapabilityError("后端加载失败：\(Self.describe(error))")
        }
        guard let webView, isAlive else { throw CapabilityError("后端已停止") }
        let req: [String: Any] = [
            "url": request.url.absoluteString, "method": request.method,
            "headers": request.headers.map { [$0.key, $0.value] },
            "body": request.body.map { $0.base64EncodedString() } ?? NSNull(),
        ]
        let arguments = Unchecked(["req": req] as [String: Any])
        // 60 秒没有响应算超时（后端卡死时前端的请求不会一直挂着）
        let raw = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Unchecked<Any?>, Error>) in
            let once = Once()
            Task { @MainActor in
                do {
                    let value = try await webView.callAsyncJavaScript("return await __aetherBackend.handle(req)", arguments: arguments.value,
                                                                      in: nil, contentWorld: .page)
                    once.run { continuation.resume(returning: Unchecked(value)) }
                } catch {
                    once.run { continuation.resume(throwing: CapabilityError(Self.describe(error))) }
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(60))
                once.run { continuation.resume(throwing: CapabilityError("后端 60 秒没有响应")) }
            }
        }.value
        guard let result = raw as? [String: Any], let status = (result["status"] as? NSNumber)?.intValue else {
            throw CapabilityError("后端没有返回响应")
        }
        let headers = (result["headers"] as? [[String]] ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        let body = (result["body"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        return BackendResponse(status: status, headers: headers, body: body)
    }

    /// 5 分钟没有请求就停掉（下次请求再启动）
    private func scheduleIdle() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                AppBackend.shared.idle(self)
            }
        }
    }

    func tearDown() {
        isAlive = false
        idleTimer?.invalidate()
        ready?.cancel()
        loaded?.resume(throwing: CapabilityError("后端已停止"))
        loaded = nil
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView?.removeFromSuperview()
        webView = nil
        bridge = nil
    }

    /// JS 异常里带着文件和行号
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var text = (ns.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? error.localizedDescription
        if let url = ns.userInfo["WKJavaScriptExceptionSourceURL"] as? URL {
            text += "（\(url.path())"
            if let line = ns.userInfo["WKJavaScriptExceptionLineNumber"] as? NSNumber { text += ":\(line)" }
            text += "）"
        }
        return text
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        AppConsole.append(appID, source: "backend", level: "error", "后端进程意外退出，下次请求会重新启动")
        AppBackend.shared.idle(self)
    }
}

/// aether-backend://<id>/… → 小应用目录里的文件（后端源码、模块）
final class BackendSourceHandler: NSObject, WKURLSchemeHandler {
    private let root: URL

    init(root: URL) {
        self.root = root
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let path = url.path(percentEncoded: false)
        if path == "/__aether/backend.html" {
            let html = Data("<!doctype html><meta charset=utf-8><title>backend</title>".utf8)
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                            headerFields: ["Content-Type": "text/html; charset=utf-8"])!)
            task.didReceive(html)
            task.didFinish()
            return
        }
        guard let file = MiniAppStore.resolve(path, in: root), let data = try? Data(contentsOf: file) else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!)
            task.didFinish()
            return
        }
        let ext = file.pathExtension.lowercased()
        let mime = ["js", "mjs"].contains(ext) ? "text/javascript"
            : UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": mime.hasPrefix("text/") || mime.hasSuffix("json") ? "\(mime); charset=utf-8" : mime,
            "Cache-Control": "no-store",
        ])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

// MARK: - 后端网页 → 原生

final class BackendBridge: NSObject, WKScriptMessageHandlerWithReply {
    private weak var host: BackendHost?
    private let app: MiniApp

    init(host: BackendHost, app: MiniApp) {
        self.host = host
        self.app = app
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard host?.isAlive == true, let body = message.body as? [String: Any], let op = body["op"] as? String else {
            return (nil, "后端已停止")
        }
        do {
            return (try await run(op, body) ?? NSNull(), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func run(_ op: String, _ body: [String: Any]) async throws -> Any? {
        let a = Args(raw: body)
        switch op {
        case "console":
            AppConsole.append(app.id, source: "backend", level: a.optString("level") ?? "log", a.optString("text") ?? "")
            return nil

        case "d1":
            let db = try await AppBackend.shared.d1(app, binding: try a.string("db"))
            let sql = try a.string("sql")
            let params = Self.params(a.array("params"))
            let mode = a.optString("mode") ?? "all"
            return try await db.run { try LocalD1.query($0, sql: sql, params: params, mode: mode) }
        case "d1.batch":
            let db = try await AppBackend.shared.d1(app, binding: try a.string("db"))
            let statements = (a.array("statements") as? [[String: Any]] ?? []).map {
                ($0["sql"] as? String ?? "", Self.params($0["params"] as? [Any]))
            }
            return try await db.run { try LocalD1.batch($0, statements: statements) }
        case "d1.exec":
            let db = try await AppBackend.shared.d1(app, binding: try a.string("db"))
            let sql = try a.string("sql")
            let started = Date()
            let count = try await db.run { try $0.execSync(sql) }
            return ["count": count, "duration": Date().timeIntervalSince(started) * 1000]

        case "kv.get":
            let db = try await AppBackend.shared.kv(app)
            let (ns, key) = (try a.string("ns"), try a.string("key"))
            return try await db.run { try LocalKV.get($0, ns: ns, key: key) }
        case "kv.put":
            let db = try await AppBackend.shared.kv(app)
            let (ns, key) = (try a.string("ns"), try a.string("key"))
            let value = Data(base64Encoded: a.optString("value") ?? "") ?? Data()
            guard value.count <= 25 * 1024 * 1024 else { throw CapabilityError("KV 的值不能超过 25 MB") }
            let expiration = a.double("expiration").map { Int64($0) }
            let metadata = a.optString("metadata")
            try await db.run { try LocalKV.put($0, ns: ns, key: key, value: value, expiration: expiration, metadata: metadata) }
            return nil
        case "kv.delete":
            let db = try await AppBackend.shared.kv(app)
            let (ns, key) = (try a.string("ns"), try a.string("key"))
            try await db.run { try LocalKV.delete($0, ns: ns, key: key) }
            return nil
        case "kv.list":
            let db = try await AppBackend.shared.kv(app)
            let ns = try a.string("ns")
            let (prefix, limit, cursor) = (a.optString("prefix") ?? "", a.int("limit", default: 1000), a.optString("cursor"))
            return try await db.run { try LocalKV.list($0, ns: ns, prefix: prefix, limit: limit, cursor: cursor) }

        case "fetch":
            return try await Self.fetch(a)
        case "assets":
            let url = try a.url("url")
            let r = MiniAppStore.shared.serveAsset(app, path: url.path(percentEncoded: false))
                ?? .text(404, "Not found: \(url.path())")
            return ["status": r.status, "headers": r.headers.map { [$0.0, $0.1] }, "body": r.body.base64EncodedString()]
        default:
            throw CapabilityError("未知操作 \(op)")
        }
    }

    /// {$blob: base64} → Data，其余原样
    private static func params(_ raw: [Any]?) -> [Any] {
        (raw ?? []).map { value in
            if let dict = value as? [String: Any], let b64 = dict["$blob"] as? String { return Data(base64Encoded: b64) ?? Data() }
            return value
        }
    }

    /// 后端访问外部网站：不受网页的跨域限制（和 Workers 一样）
    private static func fetch(_ a: Args) async throws -> [String: Any] {
        let url = try a.url("url")
        guard url.scheme == "https" || url.scheme == "http" else { throw CapabilityError("只能访问 http / https：\(url)") }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = a.optString("method") ?? "GET"
        for pair in a.array("headers") as? [[String]] ?? [] where pair.count == 2 {
            request.addValue(pair[1], forHTTPHeaderField: pair[0])
        }
        if let b64 = a.optString("body") { request.httpBody = Data(base64Encoded: b64) }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        let headers = (http?.allHeaderFields ?? [:]).compactMap { k, v -> [String]? in
            guard let k = k as? String else { return nil }
            // URLSession 已经解压了内容
            if ["content-encoding", "content-length"].contains(k.lowercased()) { return nil }
            return [k, "\(v)"]
        }
        return ["status": status, "statusText": HTTPURLResponse.localizedString(forStatusCode: status), "headers": headers,
                "body": data.base64EncodedString(), "url": response.url?.absoluteString ?? url.absoluteString]
    }
}
