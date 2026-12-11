import CoreImage.CIFilterBuiltins
import CryptoKit
import Network
import UIKit
import UniformTypeIdentifiers
import WebKit

// 局域网服务：小应用申请后在手机上开一个 HTTP 端口，同一个 Wi-Fi 里的电脑、平板用浏览器打开就能用这个小应用。
// 路由和 aether-app:// 一样（先找静态文件，再交给后端），另外 /__aether/files/ 存放互传的文件（流式读写，不经过后端，大文件也行）。
// 电脑要先输入手机上显示的 6 位配对码（扫码自带），之后凭 Cookie 访问；连续输错 5 次换一个配对码。
// 同一时间只给一个小应用开，开它的页面关掉就停。iOS 会挂起后台的 App，所以只在 Aether 开在前台时可用。
// /__aether/ws 是 WebSocket：连接、消息、断开都作为 aetherlan 事件交给开服务的页面，页面用 lan.send 回复或广播
// （多人游戏、遥控器这类实时应用由手机页面当主机，状态都在页面里）

final class LANServer {
    static let shared = LANServer()
    static let port: UInt16 = 18766
    nonisolated static let filesPath = "/__aether/files/"
    private static let cookie = "aether_lan"
    /// 后端请求（非文件）的消息体上限
    private nonisolated static let bodyLimit = 32 * 1024 * 1024

    private(set) var app: MiniApp?
    /// 开服务的页面：它关掉或离开这个小应用时停止（Agent 开的没有页面，要手动停）
    private weak var owner: WKWebView?
    private var ownedByPage = false
    private var listener: NWListener?
    private(set) var isRunning = false
    private(set) var error: String?
    private(set) var pin = ""
    private var failures = 0
    /// Cookie 令牌 → 小应用 id
    private var sessions: [String: String] = [:]
    /// 最近访问过的设备（IP → 时间、浏览器）
    private var clients: [String: (seen: Date, agent: String)] = [:]
    /// 本次运行里用户同意过开放的小应用
    private var approved: Set<String> = []
    private var watchdog: Timer?
    /// WebSocket 连接（id → 连接、来源）
    private var sockets: [String: (conn: Conn, ip: String, agent: String, url: String)] = [:]
    static let wsPath = "/__aether/ws"
    private nonisolated static let wsMessageLimit = 1024 * 1024
    private nonisolated let queue = DispatchQueue(label: "aether.lan")

    private init() {}

    // MARK: - 开关

    /// 第一次给某个小应用开时弹窗确认
    func start(_ app: MiniApp, owner: WKWebView?, host: BrowserHost) async throws {
        if self.app?.id != app.id {
            if owner != nil, !approved.contains(app.id) {
                let ok = await Capabilities.confirm(host, title: L("在局域网开放“%@”？", app.name),
                                                    message: L("同一个 Wi-Fi 里的设备输入配对码后，可以用浏览器访问这个小应用和它的文件。离开这个页面就会停止。"),
                                                    ok: L("开放"))
                guard ok else { throw CapabilityError("用户没有同意") }
                approved.insert(app.id)
            }
            stop()
            self.app = app
            pin = Self.newPIN()
            failures = 0
        }
        self.owner = owner
        ownedByPage = owner != nil
        listen()
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { LANServer.shared.check() }
        }
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        app = nil
        owner = nil
        clients = [:]
        closeSockets(nil)
        UIApplication.shared.isIdleTimerDisabled = DevServer.shared.isEnabled
    }

    /// 回到前台：系统可能在后台时关掉了监听
    func resume() {
        guard app != nil, !isRunning || listener == nil else { return }
        listener?.cancel()
        listener = nil
        listen()
    }

    private func listen() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: Self.port)!)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.update(state, listener) }
            }
            let queue = queue
            listener.newConnectionHandler = { connection in
                Self.serve(connection, queue: queue)
            }
            listener.start(queue: queue)
            self.listener = listener
            UIApplication.shared.isIdleTimerDisabled = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func update(_ state: NWListener.State, _ source: NWListener) {
        guard source === listener else { return }
        switch state {
        case .ready:
            isRunning = true
            error = nil
        case .failed(let e):
            isRunning = false
            error = e.localizedDescription
            listener?.cancel()
            listener = nil
        case .cancelled:
            isRunning = false
        default:
            break
        }
    }

    /// 开服务的页面没了（关掉标签页、跳到别处）就停
    private func check() {
        guard let app, ownedByPage else { return }
        guard let owner, MiniAppStore.shared.app(for: owner.url)?.id == app.id else { return stop() }
    }

    private static func newPIN() -> String {
        String(format: "%06d", Int.random(in: 0..<1_000_000))
    }

    // MARK: - 状态

    func status(qr: Bool) -> [String: Any] {
        guard let app else { return ["running": false, "error": error ?? NSNull()] }
        let pin = pin
        let urls: [[String: Any]] = DevServer.shared.addresses.map { address in
            let url = "http://\(address.ip):\(Self.port)/"
            var item: [String: Any] = ["label": address.label, "url": url, "pairURL": url + "?pin=" + pin]
            if qr { item["qr"] = Self.qrCode(url + "?pin=" + pin) ?? NSNull() }
            return item
        }
        let devices = clients.sorted { $0.value.seen > $1.value.seen }.map {
            ["ip": $0.key, "lastSeen": Capabilities.ms($0.value.seen), "userAgent": $0.value.agent] as [String: Any]
        }
        let sockets = sockets.map { ["id": $0.key, "ip": $0.value.ip, "userAgent": $0.value.agent, "url": $0.value.url] }
        return ["running": isRunning, "app": app.id, "port": Int(Self.port), "pin": pin, "urls": urls,
                "clients": devices, "sockets": sockets, "error": error ?? NSNull()]
    }

    /// 二维码（data:image/png）
    private static func qrCode(_ text: String) -> String? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg).pngData().map { "data:image/png;base64," + $0.base64EncodedString() }
    }

    /// 给开服务的页面发事件：window.addEventListener('aetherlan', e => e.detail)
    private func notify(_ detail: [String: Any]) {
        guard let owner, let app, MiniAppStore.shared.app(for: owner.url)?.id == app.id,
              let data = try? JSONSerialization.data(withJSONObject: detail) else { return }
        owner.evaluateJavaScript("window.dispatchEvent(new CustomEvent('aetherlan', {detail: \(String(decoding: data, as: UTF8.self))}))")
    }

    // MARK: - 文件

    static func filesDirectory(_ id: String) -> URL {
        let url = AppBackend.dataDirectory(id).appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// /__aether/files/<名字> 里的名字：只能是一层，不能以 . 开头
    nonisolated static func fileName(_ path: String) -> String? {
        guard path.hasPrefix(filesPath) else { return nil }
        let name = String(path.dropFirst(filesPath.count))
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"), name.utf8.count <= 255,
              !name.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return nil }
        return name
    }

    static func listFiles(_ id: String) -> [[String: Any]] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: filesDirectory(id), includingPropertiesForKeys: keys)) ?? []
        return urls.compactMap { url -> (Date, [String: Any])? in
            guard !url.lastPathComponent.hasPrefix("."), let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
            let modified = v.contentModificationDate ?? .distantPast
            return (modified, ["name": url.lastPathComponent, "size": v.fileSize ?? 0, "modified": Capabilities.ms(modified),
                               "type": fileType(url).0])
        }.sorted { $0.0 > $1.0 }.map(\.1)
    }

    /// 文件的 Content-Type，以及要不要强制下载：网页、SVG、脚本一律当下载，免得别人传来的网页在小应用的源里运行
    nonisolated static func fileType(_ url: URL) -> (String, attachment: Bool) {
        let ext = url.pathExtension.lowercased()
        if ["html", "htm", "xhtml", "svg", "svgz", "xml", "xsl", "js", "mjs"].contains(ext) { return ("application/octet-stream", true) }
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let inline = ["image/", "video/", "audio/", "text/plain", "application/pdf"].contains { mime.hasPrefix($0) }
        return (mime == "text/plain" ? "text/plain; charset=utf-8" : mime, !inline)
    }

    nonisolated static func fileHeaders(_ url: URL, size: Int, download: Bool) -> [(String, String)] {
        let (type, attachment) = fileType(url)
        var headers: [(String, String)] = [("Content-Type", type), ("Content-Length", "\(size)"), ("Cache-Control", "no-store"),
                                           ("X-Content-Type-Options", "nosniff"), ("Content-Security-Policy", "sandbox")]
        if attachment || download {
            let encoded = url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"
            headers.append(("Content-Disposition", "attachment; filename*=UTF-8''\(encoded)"))
        }
        return headers
    }

    /// 剩余空间够不够（留 200 MB 给系统）
    nonisolated static func hasRoom(for size: Int) -> Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        return Int64(size) + 200 * 1024 * 1024 < free
    }

    /// 写到临时文件，写完再挪过去（传一半断了不会留下残缺的文件）
    nonisolated static func receive(into target: URL, _ next: () async throws -> Data?) async throws -> Int {
        let part = target.deletingLastPathComponent().appendingPathComponent(".part-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: part.path, contents: nil)
        do {
            let handle = try FileHandle(forWritingTo: part)
            var total = 0
            do {
                while let chunk = try await next() {
                    try handle.write(contentsOf: chunk)
                    total += chunk.count
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            _ = try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: part, to: target)
            return total
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    // MARK: - HTTP

    private enum Outcome {
        case reply(HTTPHead, Data)
        case file(URL, download: Bool)
        case upload(URL, app: String)
    }

    private nonisolated static func serve(_ connection: NWConnection, queue: DispatchQueue) {
        Task.detached {
            let conn = Conn(connection)
            defer { conn.cancel() }
            let ip = remoteIP(connection)
            do {
                try await conn.open(on: queue)
                while let raw = try await conn.readHead(), let head = HTTPHead(raw) {
                    if head.method == "GET", head.has("Upgrade", token: "websocket") {
                        switch await LANServer.shared.upgrade(head, conn: conn, ip: ip) {
                        case .reply(let h, let b):
                            try await conn.send(h.data + b)
                        case .socket(let id, let accept):
                            var h = HTTPHead(startLine: "HTTP/1.1 101 Switching Protocols", fields: [])
                            h.add("Upgrade", "websocket")
                            h.add("Connection", "Upgrade")
                            h.add("Sec-WebSocket-Accept", accept)
                            try await conn.send(h.data)
                            do { try await socketLoop(conn, id: id) } catch {}
                            await LANServer.shared.socketClosed(id)
                        }
                        break
                    }
                    let isPut = head.method == "PUT" && fileName(path(head)) != nil
                    var outcome: Outcome
                    if isPut {
                        outcome = await LANServer.shared.prepareUpload(head, ip: ip)
                    } else {
                        if case .length(let n) = head.requestFraming, n > bodyLimit {
                            let (h, b) = HTTPHead.response(413, "Payload Too Large", body: Data("请求太大".utf8))
                            try await conn.send(h.data + b)
                            break
                        }
                        let body = try await HTTPBody.relay(head.requestFraming, from: conn, to: nil, collect: true, limit: bodyLimit)
                        outcome = await LANServer.shared.respond(head, body, ip: ip)
                    }
                    if case .upload(let target, let app) = outcome {
                        guard case .length(var left) = head.requestFraming else {
                            let (h, b) = HTTPHead.response(411, "Length Required")
                            try await conn.send(h.data + b)
                            break
                        }
                        guard hasRoom(for: left) else {
                            let (h, b) = HTTPHead.response(507, "Insufficient Storage", body: Data("手机空间不够".utf8))
                            try await conn.send(h.data + b)
                            break
                        }
                        let size = try await receive(into: target) {
                            guard left > 0 else { return nil }
                            guard let chunk = try await conn.readSome(max: min(left, 1024 * 1024)) else { throw ProxyError.truncated }
                            left -= chunk.count
                            return chunk
                        }
                        await LANServer.shared.uploaded(target.lastPathComponent, app: app, ip: ip)
                        let json = try JSONSerialization.data(withJSONObject: ["name": target.lastPathComponent, "size": size])
                        outcome = .reply(HTTPHead.response(201, "Created", body: json, type: "application/json").0, json)
                    }
                    switch outcome {
                    case .reply(let h, let b):
                        try await conn.send(h.data + (head.method == "HEAD" ? Data() : b))
                    case .file(let url, let download):
                        try await sendFile(url, download: download, head: head, conn: conn)
                    case .upload:
                        break
                    }
                    if head.value("Connection")?.lowercased() == "close" { break }
                }
                conn.finish()
            } catch {}
        }
    }

    // MARK: - WebSocket

    private enum Upgrade {
        case reply(HTTPHead, Data)
        case socket(String, accept: String)
    }

    private func upgrade(_ head: HTTPHead, conn: Conn, ip: String) -> Upgrade {
        if let denied = authorize(head, ip: ip) { return .reply(denied.0, denied.1) }
        // 别的网站的页面不能连（Cookie 本来也带不过来，这里再拦一道）
        if let origin = head.value("Origin"), URL(string: origin)?.host() != head.value("Host")?.split(separator: ":").first.map(String.init) {
            return .reply(HTTPHead.response(403, "Forbidden").0, Data())
        }
        guard Self.path(head) == Self.wsPath, let key = head.value("Sec-WebSocket-Key") else {
            return .reply(HTTPHead.response(400, "Bad Request").0, Data())
        }
        guard sockets.count < 64 else { return .reply(HTTPHead.response(503, "Service Unavailable", body: Data("连接太多".utf8)).0, Data()) }
        let id = "c" + UUID().uuidString.prefix(8).lowercased()
        sockets[id] = (conn, ip, head.value("User-Agent") ?? "", head.target)
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        notify(["type": "ws.open", "id": id, "ip": ip, "userAgent": head.value("User-Agent") ?? "", "url": head.target])
        return .socket(id, accept: accept)
    }

    private func socketMessage(_ id: String, _ text: String) {
        guard sockets[id] != nil else { return }
        notify(["type": "ws.message", "id": id, "data": text])
    }

    private func socketClosed(_ id: String) {
        guard sockets.removeValue(forKey: id) != nil else { return }
        notify(["type": "ws.close", "id": id])
    }

    /// 发给指定的连接（nil 是全部），返回发出去的个数。直接排进 NWConnection 的发送队列，保证顺序
    @discardableResult
    func send(_ text: String, to ids: [String]?) -> Int {
        let frame = Self.frame(0x1, Data(text.utf8))
        let targets = ids.map { $0.compactMap { sockets[$0]?.conn } } ?? sockets.values.map(\.conn)
        for conn in targets {
            conn.connection.send(content: frame, completion: .contentProcessed { _ in })
        }
        return targets.count
    }

    func closeSockets(_ ids: [String]?) {
        let targets = ids ?? Array(sockets.keys)
        for id in targets {
            guard let socket = sockets.removeValue(forKey: id) else { continue }
            socket.conn.connection.send(content: Self.frame(0x8, Data([0x03, 0xE8])), completion: .contentProcessed { _ in socket.conn.cancel() })
            notify(["type": "ws.close", "id": id])
        }
    }

    /// 收帧：只处理文本 / 二进制（当文本）、分片、ping、close。浏览器发来的帧一定带掩码
    private nonisolated static func socketLoop(_ conn: Conn, id: String) async throws {
        var message = Data()
        while true {
            let head = [UInt8](try await conn.read(2))
            let fin = head[0] & 0x80 != 0
            let op = head[0] & 0x0F
            guard head[1] & 0x80 != 0 else { throw ProxyError.badMessage }
            var length = Int(head[1] & 0x7F)
            if length == 126 {
                length = [UInt8](try await conn.read(2)).reduce(0) { $0 << 8 | Int($1) }
            } else if length == 127 {
                length = [UInt8](try await conn.read(8)).reduce(0) { $0 << 8 | Int($1) }
            }
            guard length <= wsMessageLimit, message.count + length <= wsMessageLimit else { throw ProxyError.headerTooLarge }
            let mask = [UInt8](try await conn.read(4))
            var payload = [UInt8](try await conn.read(length))
            for i in payload.indices { payload[i] ^= mask[i & 3] }
            switch op {
            case 0x8:
                conn.connection.send(content: frame(0x8, Data(payload.prefix(2))), completion: .contentProcessed { _ in })
                return
            case 0x9:
                conn.connection.send(content: frame(0xA, Data(payload)), completion: .contentProcessed { _ in })
            case 0x0, 0x1, 0x2:
                message.append(contentsOf: payload)
                if fin {
                    let text = String(decoding: message, as: UTF8.self)
                    message = Data()
                    await LANServer.shared.socketMessage(id, text)
                }
            default:
                break
            }
        }
    }

    private nonisolated static func frame(_ op: UInt8, _ payload: Data) -> Data {
        var data = Data([0x80 | op])
        if payload.count < 126 {
            data.append(UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            data.append(126)
            data.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        } else {
            data.append(127)
            data.append(contentsOf: (0..<8).reversed().map { UInt8((payload.count >> ($0 * 8)) & 0xFF) })
        }
        data.append(payload)
        return data
    }

    private nonisolated static func sendFile(_ url: URL, download: Bool, head: HTTPHead, conn: Conn) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        var response = HTTPHead(startLine: "HTTP/1.1 200 OK", fields: [])
        for (k, v) in fileHeaders(url, size: size, download: download) { response.add(k, v) }
        try await conn.send(response.data)
        guard head.method != "HEAD" else { return }
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try await conn.send(chunk)
        }
    }

    private nonisolated static func path(_ head: HTTPHead) -> String {
        let raw = head.target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        return raw.removingPercentEncoding ?? raw
    }

    private nonisolated static func remoteIP(_ connection: NWConnection) -> String {
        guard case .hostPort(let host, _) = connection.endpoint else { return "" }
        var text = "\(host)"
        if let i = text.firstIndex(of: "%") { text = String(text[..<i]) }
        if text.hasPrefix("::ffff:") { text.removeFirst(7) }
        return text
    }

    // MARK: 鉴权

    /// 只认 IP 地址或 .local 名字（防止别的网站通过 DNS 重绑定打到这里）
    private static func validHost(_ head: HTTPHead) -> Bool {
        guard var host = head.value("Host")?.lowercased() else { return false }
        if host.hasPrefix("[") { return host.contains("]") }
        if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        if host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }

    private func session(_ head: HTTPHead) -> Bool {
        guard let app, let cookies = head.value("Cookie") else { return false }
        for pair in cookies.split(separator: ";") {
            let kv = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == Self.cookie, sessions[String(kv[1])] == app.id { return true }
        }
        return false
    }

    /// 核对配对码；对了返回新的 Cookie 令牌
    private func pair(_ code: String, ip: String) -> String? {
        guard let app else { return nil }
        guard code.trimmingCharacters(in: .whitespaces) == pin else {
            failures += 1
            if failures >= 5 {
                pin = Self.newPIN()
                failures = 0
                notify(["type": "pin.changed"])
            }
            return nil
        }
        failures = 0
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        sessions[token] = app.id
        notify(["type": "paired", "ip": ip])
        return token
    }

    private func authorize(_ head: HTTPHead, ip: String) -> (HTTPHead, Data)? {
        guard app != nil, isRunning else { return HTTPHead.response(503, "Service Unavailable", body: Data(L("已停止开放").utf8)) }
        guard Self.validHost(head) else { return HTTPHead.response(403, "Forbidden", body: Data("Host not allowed".utf8)) }
        guard session(head) else {
            let wantsPage = head.method == "GET" && (head.value("Accept") ?? "").contains("text/html")
            if wantsPage { return pinPage(error: nil) }
            return HTTPHead.response(401, "Unauthorized", body: Data(#"{"error":"需要配对码"}"#.utf8), type: "application/json")
        }
        clients[ip] = (Date(), head.value("User-Agent") ?? "")
        return nil
    }

    // MARK: 路由

    private func prepareUpload(_ head: HTTPHead, ip: String) -> Outcome {
        if let denied = authorize(head, ip: ip) { return .reply(denied.0, denied.1) }
        guard let app, let name = Self.fileName(Self.path(head)) else { return .reply(HTTPHead.response(400, "Bad Request").0, Data()) }
        return .upload(Self.filesDirectory(app.id).appendingPathComponent(name), app: app.id)
    }

    private func uploaded(_ name: String, app id: String, ip: String) {
        guard app?.id == id else { return }
        notify(["type": "file.added", "name": name, "ip": ip])
    }

    private func respond(_ head: HTTPHead, _ body: Data, ip: String) async -> Outcome {
        let path = Self.path(head)
        let query = URLComponents(string: head.target)?.queryItems ?? []

        // 配对：扫码带 ?pin=，或者在配对页里提交
        let code = query.first { $0.name == "pin" }?.value
            ?? (path == "/__aether/pair" ? URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems?.first { $0.name == "pin" }?.value : nil)
        if let code, app != nil, isRunning, Self.validHost(head) {
            guard let token = pair(code, ip: ip) else {
                let page = pinPage(error: L("配对码不对"))
                return .reply(page.0, page.1)
            }
            var components = URLComponents(string: head.target)
            components?.queryItems = query.filter { $0.name != "pin" }
            if components?.queryItems?.isEmpty == true { components?.queryItems = nil }
            var location = path == "/__aether/pair" ? "/" : (components?.string ?? "/")
            if location.isEmpty { location = "/" }
            var r = HTTPHead.response(303, "See Other")
            r.0.set("Location", location)
            r.0.add("Set-Cookie", "\(Self.cookie)=\(token); Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000")
            clients[ip] = (Date(), head.value("User-Agent") ?? "")
            return .reply(r.0, r.1)
        }
        if let denied = authorize(head, ip: ip) { return .reply(denied.0, denied.1) }
        guard let app else { return .reply(HTTPHead.response(503, "Service Unavailable").0, Data()) }

        // 文件
        if path == Self.filesPath, head.method == "GET" || head.method == "HEAD" {
            let json = (try? JSONSerialization.data(withJSONObject: Self.listFiles(app.id))) ?? Data("[]".utf8)
            let r = HTTPHead.response(200, "OK", body: json, type: "application/json")
            return .reply(r.0, r.1)
        }
        if let name = Self.fileName(path) {
            let url = Self.filesDirectory(app.id).appendingPathComponent(name)
            switch head.method {
            case "GET", "HEAD":
                guard FileManager.default.fileExists(atPath: url.path) else { return .reply(HTTPHead.response(404, "Not Found").0, Data()) }
                return .file(url, download: query.contains { $0.name == "download" })
            case "DELETE":
                try? FileManager.default.removeItem(at: url)
                notify(["type": "file.removed", "name": name, "ip": ip])
                let r = HTTPHead.response(204, "No Content")
                return .reply(r.0, r.1)
            default:
                return .reply(HTTPHead.response(405, "Method Not Allowed").0, Data())
            }
        }

        // 和 aether-app:// 一样：先静态文件，再交给后端
        let workerFirst = app.hasBackend && app.config?.runWorkerFirst == true && MiniAppStore.shared.sharedFile(path) == nil
        if !workerFirst, head.method == "GET" || head.method == "HEAD", let response = MiniAppStore.shared.serveAsset(app, path: path) {
            return .reply(Self.head(response), response.body)
        }
        guard app.hasBackend else { return .reply(HTTPHead.response(404, "Not Found").0, Data()) }
        var headers = head.dictionary
        for key in headers.keys where ["cookie", "connection", "keep-alive", "transfer-encoding"].contains(key.lowercased()) {
            headers[key] = nil
        }
        // 和 Cloudflare 一样用 CF-Connecting-IP 告诉后端请求来自哪台设备（本机页面的请求没有这个头）
        headers["CF-Connecting-IP"] = ip
        let hostName = head.value("Host") ?? "localhost"
        let url = URL(string: "http://\(hostName)\(head.target)") ?? URL(string: "http://localhost/")!
        let response = await AppBackend.shared.handle(app, BackendRequest(url: url, method: head.method, headers: headers,
                                                                         body: body.isEmpty ? nil : body))
        if !["GET", "HEAD", "OPTIONS"].contains(head.method) {
            notify(["type": "request", "method": head.method, "path": path, "status": response.status, "ip": ip])
        }
        return .reply(Self.head(response), response.body)
    }

    private static func head(_ response: BackendResponse) -> HTTPHead {
        var head = HTTPHead(startLine: "HTTP/1.1 \(response.status) \(HTTPURLResponse.localizedString(forStatusCode: response.status).capitalized)", fields: [])
        for (k, v) in response.headers where !["content-length", "transfer-encoding", "connection"].contains(k.lowercased()) {
            head.add(k, v)
        }
        head.set("Content-Length", "\(response.body.count)")
        return head
    }

    private func pinPage(error: String?) -> (HTTPHead, Data) {
        let name = app?.name ?? "Aether"
        let escape = { (s: String) in s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") }
        let html = """
        <!doctype html><html lang="zh"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(escape(name))</title>
        <style>
        :root{color-scheme:light dark;--bg:#f4f4f7;--card:#fff;--text:#111;--sub:#6b6b75;--accent:#5b5bf0;--red:#d93636}
        @media(prefers-color-scheme:dark){:root{--bg:#0d0d12;--card:#1b1b22;--text:#f2f2f5;--sub:#9a9aa6;--accent:#8b8bff;--red:#ff6b6b}}
        body{margin:0;min-height:100vh;display:grid;place-items:center;background:var(--bg);color:var(--text);font:15px -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
        form{background:var(--card);padding:28px;border-radius:18px;width:min(340px,calc(100vw - 32px));box-sizing:border-box;box-shadow:0 8px 30px rgba(0,0,0,.08)}
        h1{font-size:20px;margin:0 0 6px}p{margin:0 0 18px;color:var(--sub);line-height:1.5}
        input{width:100%;box-sizing:border-box;font:600 28px ui-monospace,Menlo,Consolas,monospace;letter-spacing:.3em;text-align:center;padding:12px;border-radius:12px;border:1px solid color-mix(in srgb,var(--sub) 40%,transparent);background:transparent;color:inherit}
        button{margin-top:14px;width:100%;padding:12px;border:0;border-radius:12px;background:var(--accent);color:#fff;font:600 16px inherit;cursor:pointer}
        .err{color:var(--red);margin:10px 0 0;font-size:14px}
        </style>
        <form method="post" action="/__aether/pair">
        <h1>\(escape(name))</h1>
        <p>\(escape(L("输入手机上 Aether 显示的 6 位配对码。")))</p>
        <input name="pin" inputmode="numeric" autocomplete="one-time-code" maxlength="6" autofocus required>
        \(error.map { "<p class=\"err\">\(escape($0))</p>" } ?? "")
        <button>\(escape(L("连接")))</button>
        </form></html>
        """
        return HTTPHead.response(error == nil ? 200 : 401, error == nil ? "OK" : "Unauthorized", body: Data(html.utf8), type: "text/html; charset=utf-8")
    }
}
