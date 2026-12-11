import Network
import UIKit

// 局域网开发服务：在手机上开一个 MCP 端点（Streamable HTTP，只用 JSON 响应），
// 电脑上的编程 Agent（Claude Code 等）连上来就能把小应用直接写进 Aether、看日志、截图、查数据库。
// 工具就是能力清单里的能力（名字里的 . 换成 _）。每个令牌对应一个授权（DevGrants），
// 决定能用哪些工具、能碰哪些小应用；经服务器中转来的调用（DeviceLink）也走这里的 handle。
// 只在 App 在前台时可用，开着时屏幕不自动锁定

final class DevServer: ObservableObject {
    static let shared = DevServer()
    static let port: UInt16 = 18765
    static let enabledKey = "dev.mcp.enabled"
    static let bonjourType = "_aether-mcp._tcp"

    @Published private(set) var isRunning = false
    @Published private(set) var error: String?
    /// 最近一次调用（设置页显示）
    @Published private(set) var lastCall: String?

    private var listener: NWListener?
    private nonisolated let queue = DispatchQueue(label: "aether.devserver")

    private init() {}

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            newValue ? start() : stop()
        }
    }

    func start() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: Self.port)!)
            listener.service = NWListener.Service(name: "Aether", type: Self.bonjourType)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.update(state) }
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

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// 回到前台：系统可能在后台时关掉了监听
    func resume() {
        guard isEnabled else { return }
        if listener == nil || !isRunning {
            stop()
            start()
        } else {
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    private func update(_ state: NWListener.State) {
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

    // MARK: - 地址

    struct Address: Hashable {
        let label: String
        let ip: String
        var url: String { "http://\(ip):\(DevServer.port)/mcp" }
    }

    /// 电脑能连的地址：Wi-Fi、个人热点、Tailscale
    var addresses: [Address] {
        var result: [Address] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  ifa.ifa_flags & UInt32(IFF_UP) != 0, ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: ifa.ifa_name)
            guard !ip.hasPrefix("169.254.") else { continue }
            let label: String
            if name.hasPrefix("utun"), ip.hasPrefix("100.") { label = "Tailscale" }
            else if name == "en0" { label = "Wi-Fi" }
            else if name.hasPrefix("bridge") { label = L("个人热点") }
            else if name.hasPrefix("en") { label = name }
            else { continue }
            result.append(Address(label: label, ip: ip))
        }
        return Array(Set(result)).sorted { $0.label < $1.label }
    }

    func claudeCommand(_ url: String, _ grant: DevGrant) -> String {
        "claude mcp add --transport http aether \(url) --header \"Authorization: Bearer \(grant.token)\""
    }

    // MARK: - HTTP

    private nonisolated static func serve(_ connection: NWConnection, queue: DispatchQueue) {
        Task.detached {
            let conn = Conn(connection)
            defer { conn.cancel() }
            do {
                try await conn.open(on: queue)
                while let raw = try await conn.readHead(), let head = HTTPHead(raw) {
                    let body = try await HTTPBody.relay(head.requestFraming, from: conn, to: nil, collect: true, limit: 32 * 1024 * 1024)
                    let (responseHead, responseBody) = await DevServer.shared.respond(head, body)
                    try await conn.send(responseHead.data + responseBody)
                    if head.value("Connection")?.lowercased() == "close" { break }
                }
                conn.finish()
            } catch {}
        }
    }

    private func respond(_ head: HTTPHead, _ body: Data) async -> (HTTPHead, Data) {
        let path = head.target.split(separator: "?").first.map(String.init) ?? ""
        let query = URLComponents(string: head.target)?.queryItems ?? []
        // 浏览器发来的请求一律拒绝（防止网页通过 DNS 重绑定打到这里）
        if head.value("Origin") != nil { return HTTPHead.response(403, "Forbidden", body: Data("Origin not allowed".utf8)) }
        let auth = head.value("Authorization").map { $0.replacingOccurrences(of: "Bearer ", with: "") } ?? query.first { $0.name == "token" }?.value
        guard let grant = DevGrants.shared.grant(token: auth ?? "") else {
            var r = HTTPHead.response(401, "Unauthorized", body: Data("需要令牌：在 Aether 设置 → 开发者连接里查看".utf8))
            r.0.set("WWW-Authenticate", "Bearer")
            return r
        }
        guard path == "/mcp" || path == "/" else { return HTTPHead.response(404, "Not Found") }
        switch head.method {
        case "POST":
            break
        case "DELETE":
            return HTTPHead.response(200, "OK")
        default:
            // 不提供服务器主动推送的 SSE 流
            var r = HTTPHead.response(405, "Method Not Allowed")
            r.0.set("Allow", "POST, DELETE")
            return r
        }
        guard let json = try? JSONSerialization.jsonObject(with: body) else {
            return Self.json(Self.rpcError(nil, -32700, "Parse error"))
        }
        var sessionID: String?
        if let batch = json as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for message in batch {
                if let reply = await handle(message, grant: grant, session: &sessionID) { replies.append(reply) }
            }
            return replies.isEmpty ? HTTPHead.response(202, "Accepted") : Self.json(replies, session: sessionID)
        }
        guard let message = json as? [String: Any] else { return Self.json(Self.rpcError(nil, -32600, "Invalid Request")) }
        guard let reply = await handle(message, grant: grant, session: &sessionID) else { return HTTPHead.response(202, "Accepted") }
        return Self.json(reply, session: sessionID)
    }

    private static func json(_ object: Any, session: String? = nil) -> (HTTPHead, Data) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        var r = HTTPHead.response(200, "OK", body: data, type: "application/json")
        if let session { r.0.set("Mcp-Session-Id", session) }
        return r
    }

    // MARK: - JSON-RPC / MCP

    private static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    /// 经服务器中转来的一条 JSON-RPC 消息（DeviceLink 调用）
    func handleRemote(_ message: [String: Any], grant: DevGrant) async -> [String: Any]? {
        var session: String?
        return await handle(message, grant: grant, session: &session)
    }

    /// 通知（没有 id）返回 nil
    private func handle(_ message: [String: Any], grant: DevGrant, session: inout String?) async -> [String: Any]? {
        let id = message["id"]
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        guard id != nil else { return nil }
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            session = UUID().uuidString
            return Self.result(id, [
                "protocolVersion": Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[1],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "aether", "title": "Aether", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"],
                "instructions": grant.level == .full ? Self.instructions : Self.appsInstructions + Self.instructions,
            ])
        case "ping":
            return Self.result(id, [:])
        case "tools/list":
            return Self.result(id, ["tools": tools(for: grant)])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            return Self.result(id, await callTool(name, arguments, grant: grant))
        case "resources/list", "prompts/list":
            return Self.result(id, [method.hasPrefix("resources") ? "resources" : "prompts": []])
        default:
            return Self.rpcError(id, -32601, "Method not found: \(method)")
        }
    }

    private static func result(_ id: Any?, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result]
    }

    private static func rpcError(_ id: Any?, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    private static func toolName(_ capability: String) -> String { capability.replacingOccurrences(of: ".", with: "_") }

    private func tools(for grant: DevGrant) -> [[String: Any]] {
        let registry = CapabilityRegistry.shared
        return registry.order.compactMap { registry.capabilities[$0] }.filter { DevGate.allows(grant, $0.name) }.map { capability in
            var properties: [String: Any] = [:]
            for p in capability.params {
                var schema: [String: Any] = ["description": p.summary]
                switch p.type {
                case "string": schema["type"] = "string"
                case "number": schema["type"] = "number"
                case "bool": schema["type"] = "boolean"
                case "array": schema["type"] = "array"
                case "object": schema["type"] = "object"
                default: break
                }
                properties[p.name] = schema
            }
            var input: [String: Any] = ["type": "object", "properties": properties]
            let required = capability.params.filter(\.required).map(\.name)
            if !required.isEmpty { input["required"] = required }
            return ["name": Self.toolName(capability.name), "description": capability.summary, "inputSchema": input]
        }
    }

    private func callTool(_ name: String, _ arguments: [String: Any], grant: DevGrant) async -> [String: Any] {
        let registry = CapabilityRegistry.shared
        guard let capability = registry.order.first(where: { Self.toolName($0) == name }), DevGate.allows(grant, capability) else {
            return ["content": [["type": "text", "text": "没有这个工具：\(name)"]], "isError": true]
        }
        lastCall = "\(grant.name) · \(capability)"
        DevGrants.shared.touch(grant.id)
        // 谁在操作这台手机，顶部胶囊里看得到
        CapabilityRegistry.shared.host?.automation.status(L("%@ 正在调试", grant.name))
        // 缺必填参数直接报错（有的能力缺参数时不会报错，Agent 会以为成功了）
        let missing = registry.capabilities[capability]?.params.filter { $0.required && (arguments[$0.name] == nil || arguments[$0.name] is NSNull) } ?? []
        if !missing.isEmpty {
            return ["content": [["type": "text", "text": "缺少必填参数：\(missing.map(\.name).joined(separator: ", "))"]], "isError": true]
        }
        do {
            let value = try await Self.withTimeout(90) {
                let args = try DevGate.check(grant, capability, arguments)
                let value = try await registry.call(capability, params: args, caller: .agent)
                return DevGate.filter(grant, capability, args, value)
            }
            var images: [String] = []
            let cleaned = Self.extractImages(value ?? NSNull(), into: &images)
            var content: [[String: Any]] = []
            if !(cleaned is NSNull) || images.isEmpty {
                let text = JSONSerialization.isValidJSONObject(cleaned)
                    ? (try? JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys, .withoutEscapingSlashes]))
                        .map { String(decoding: $0, as: UTF8.self) } ?? "\(cleaned)"
                    : (cleaned is NSNull ? "null" : "\(cleaned)")
                content.append(["type": "text", "text": text])
            }
            for image in images.prefix(6) {
                guard let comma = image.firstIndex(of: ",") else { continue }
                let mime = image.dropFirst(5).prefix { $0 != ";" }
                content.append(["type": "image", "mimeType": String(mime), "data": String(image[image.index(after: comma)...])])
            }
            return ["content": content]
        } catch {
            return ["content": [["type": "text", "text": error.localizedDescription]], "isError": true]
        }
    }

    /// 一次调用最多等这么久（网页弹出对话框时，页面里的操作会一直等用户）
    private static func withTimeout(_ seconds: Double, _ body: @escaping @MainActor () async throws -> Any?) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Unchecked<Any?>, Error>) in
            let once = Once()
            Task { @MainActor in
                do {
                    let value = try await body()
                    once.run { continuation.resume(returning: Unchecked(value)) }
                } catch {
                    once.run { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.run { continuation.resume(throwing: CapabilityError("\(Int(seconds)) 秒没有完成。页面可能弹出了对话框在等用户点，或者网页卡住了（miniapps_logs 能看到 alert）")) }
            }
        }.value
    }

    /// 结果里的 data:image/… 拿出来作为图片内容，原位置换成占位
    private static func extractImages(_ value: Any, into images: inout [String]) -> Any {
        switch value {
        case let s as String where s.hasPrefix("data:image/"):
            images.append(s)
            return "[图片 \(images.count)]"
        case let dict as [String: Any]:
            return dict.mapValues { extractImages($0, into: &images) }
        case let array as [Any]:
            return array.map { extractImages($0, into: &images) }
        default:
            return value
        }
    }

    // MARK: - 给 Agent 的说明

    /// “只能开发小应用”的授权多一段说明
    static let appsInstructions = """
    这个连接只能开发小应用：能新建小应用，改的只能是自己新建的（或用户允许的）小应用，网页操作只能作用在显示这些小应用的标签页上，
    看不到浏览记录、其他网页和设置。page_* 工具不给 tab 时自动选一个打开着的自己的小应用；没有就先 miniapps_open。
    下面说明里提到的其他能力这个连接用不了。

    """

    static let instructions = """
    你连接的是一台手机上的 Aether 浏览器。工具就是 Aether 的能力清单（标签页、网页操作、截图、浏览记录、设置等），你拥有 Agent 的全部权限。
    主要用途：在电脑上写“小应用”，直接推到手机里运行和调试。

    小应用是一个目录，用 aether-app://<id>/ 打开，有两种结构：
    1. 纯前端：根目录 index.html + 资源。manifest.json 由 miniapps_write 根据 name/description/icon/permissions 生成。
       页面里用 window.aether.<命名空间>.<方法>(参数) 调浏览器能力（await aether.describe() 列出全部），需要的权限写在 permissions 里。
       公共样式和组件：<link rel="stylesheet" href="_aether/ui.css"><script src="_aether/kit.js"></script>（可选）。
    2. 带后端（Cloudflare Workers 项目，同一个目录可以原样 wrangler deploy 到 Cloudflare）：
       wrangler.jsonc：{"name": "todo", "main": "src/worker.js", "compatibility_date": "2025-01-01",
         "assets": {"directory": "./public", "binding": "ASSETS"},
         "d1_databases": [{"binding": "DB", "database_name": "todo", "database_id": "<部署到 Cloudflare 时填>"}],
         "kv_namespaces": [{"binding": "KV", "id": "<部署时填>"}], "vars": {}}
       public/index.html 是前端，用相对路径 fetch('/api/…') 调后端；src/worker.js 是 ES module：
         export default { async fetch(request, env, ctx) { … return Response.json(…) } }
       env.DB 是 D1（prepare/bind/all/run/first/raw、batch、exec），env.KV 是 KV（get/put/delete/list、expirationTtl、metadata），
       env.ASSETS.fetch(request) 取静态文件，vars 直接在 env 上。数据在手机本地 SQLite 里。
       migrations/0001_xxx.sql 按文件名顺序自动执行（和 wrangler d1 migrations 一样）。
       路由和 Cloudflare 一样：先找静态文件，找不到交给 main；assets.not_found_handling 支持 single-page-application / 404-page。
       后端里 fetch 外部网站没有跨域限制。可以 import 同目录里的相对模块，但没有打包：不能 import npm 包。
       不支持：Durable Objects、Queues、Cron、流式响应。
    局域网开放（权限 lan，适合文件互传、剪贴板互传、遥控器这类要让电脑连到手机的应用）：
       手机页面调 aether.lan.start({qr: true}) → 返回 {pin, urls: [{url, pairURL, qr}]}，把二维码和配对码显示出来；
       电脑浏览器打开 pairURL（或 url 再输入配对码）后，拿到的就是同一个小应用：同样的静态文件、同样的后端和数据库。
       页面里用 location.protocol === 'aether-app:' 区分手机（有 window.aether）和电脑（没有，只能 fetch 后端）。
       后端从 request.headers.get('CF-Connecting-IP') 知道请求来自哪台电脑，手机页面的请求没有这个头。
       大文件不要经过后端：两边都用 /__aether/files/<名字>（PUT 上传、GET 下载、加 ?download=1 强制下载、DELETE 删除，
       GET /__aether/files/ 列出全部），手机上 aether.lan.save({name}) 弹分享面板存到相册或文件。
       手机页面 PUT 的请求体只能是 ArrayBuffer（WebKit 不把 Blob / File 交给 aether-app://），
       手机上选照片、视频、文件用 aether.lan.pick({source: 'photos' | 'files'})，原生直接写进 /__aether/files/，返回 [{name, original, size, type}]。
       电脑那头有新请求或新文件时，手机页面会收到 window 的 aetherlan 事件（e.detail.type：request / file.added / file.removed / paired）；
       实时应用（多人游戏、遥控器）用 WebSocket：电脑 / 其他手机的浏览器 new WebSocket(`ws://${location.host}/__aether/ws`)，
       连接、消息、断开会作为 aetherlan 事件（type: ws.open / ws.message / ws.close，带连接 id 和 data）交给手机页面，
       手机页面用 aether.lan.send({data, to}) 回复（to 不给就广播）、aether.lan.close({id}) 断开。状态放在手机页面里，它就是主机。
       例子：内置的 snake（多人贪吃蛇，主机每 50ms 广播一次局面）。
       aether.clipboard.read / write 读写手机剪贴板。
       只在 Aether 开在前台时可用，开它的页面关掉就停；电脑上不是安全上下文，复制要用 document.execCommand('copy')。
       例子：内置的 transfer（传输助手），miniapps_read 能看源码。
    手机上的界面细节（每个小应用都要做到，_aether/ui.css 已经包含其中的基础样式）：
       状态栏颜色：Aether 用页面最顶上露出来的颜色给状态栏上色。页面顶部用纯色，html 和 body 同样的背景色，
         写上一样的 <meta name="theme-color">（深色模式再写一个带 media="(prefers-color-scheme: dark)" 的）；不要让渐变、图片、半透明毛玻璃铺在最顶上。
       不要缩放：viewport 用 width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover；
         html 加 touch-action: manipulation（去掉双击放大）；input、textarea、select 字号至少 16px，否则聚焦时 iOS 会放大页面。
       不能横向溢出：box-sizing: border-box；媒体元素 max-width: 100%；flex / grid 里放文字的子元素 min-width: 0，grid 列用 minmax(0, 1fr)；
         长网址、编号 overflow-wrap: anywhere；表格、代码块放进自己的 overflow-x: auto 容器；不写死超过 320px 的宽度，不用 100vw 加 padding。
         写完用 page_screenshot 看一眼，再用 page_eval 确认 document.documentElement.scrollWidth <= innerWidth。
       控件不弹系统菜单：按钮、标签栏、卡片、图标加 user-select: none 和 -webkit-touch-callout: none，界面图片加 draggable="false"；
         要长按的控件在 contextmenu 事件里 preventDefault。正文、输入框、要让用户复制的内容保持可选中。
       整屏高度用 100dvh；底部固定栏加 padding-bottom: env(safe-area-inset-bottom)；点击反馈用 :active。
    蓝牙（BLE）：页面里直接用标准 Web Bluetooth（navigator.bluetooth），写法和 Chrome 一样，不需要声明权限。
       requestDevice 必须在点击事件里调用，会弹原生设备列表让用户选；要访问的服务都要写进 filters 的 services 或 optionalServices。
       支持连接 / 断开、getPrimaryService(s)、getCharacteristic(s)、readValue、writeValueWithResponse / WithoutResponse、
       startNotifications + characteristicvaluechanged、getDevices（允许过的设备，可直接重连）、forget；不支持描述符和广播监听。
       不带回复的写入超过 MTU 会报错并给出上限，按上限分包。Aether 切到后台蓝牙会断开，页面要监听 gattserverdisconnected 并能重连。
       例子：内置的 ble（蓝牙调试）。
    工作流程：
       miniapps_write（open: true 第一次打开）→ miniapps_logs 看页面和后端的 console 输出与报错 → page_screenshot（tab 参数用返回的标签页 id）看效果；
       miniapps_request 直接请求后端接口，miniapps_sql 查本地数据库，miniapps_backend 看状态 / 重启 / 清空数据。
       写文件后打开着的页面会自动刷新，后端会重新加载。page_eval、page_click 等可以在小应用页面里调试。
    部署到 Cloudflare：在电脑上同一个目录里 wrangler d1 create <name>，把 id 填进 wrangler.jsonc，
       wrangler d1 migrations apply <name> --remote，然后 wrangler deploy。manifest.json 不影响部署。
    """
}
