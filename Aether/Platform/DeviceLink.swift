import Foundation
import UIKit
import WebKit

// 经 Aether 服务器中转的开发连接：手机在家庭网络里，服务器连不进来，所以由手机主动长轮询服务器，
// 取回发给这台手机的 MCP 消息，交给 DevServer 按授权执行，再把结果交回去。
//   · Aether Studio 的编程 Agent：消息标记 from = "studio"，只用“Aether Studio”这个授权
//   · 用户自己的其他 Agent：请求 https://aether.<域名>/mcp/device/<设备 id>，带令牌；令牌在手机上核对，
//     只认打开了“允许经服务器连接”的授权
// 身份用网页里登录 Studio 留下的 Cookie（和“我的应用”同步一样）。只在 App 在前台、并且有授权需要时运行。

final class DeviceLink: ObservableObject {
    static let shared = DeviceLink()
    private static let deviceKey = "dev.link.device"

    enum State: Equatable {
        case off, connecting, online, signedOut
        case failed(String)
    }

    @Published private(set) var state: State = .off
    private var task: Task<Void, Never>?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 45
        return URLSession(configuration: c)
    }()

    /// 这台手机在服务器上的 id（随机，装机后不变）
    var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: Self.deviceKey) { return id }
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(16).description
        UserDefaults.standard.set(id, forKey: Self.deviceKey)
        return id
    }

    /// 其他 Agent 经服务器连这台手机用的地址
    var remoteURL: String { MyApps.studio.appending(path: "mcp/device/\(deviceID)").absoluteString }

    /// 有授权需要经服务器连接时才跑
    private var needed: Bool { DevGrants.shared.grants.contains(where: \.remote) }

    private init() {}

    /// 授权变了、回到前台时调用
    func refresh() {
        let active = UIApplication.shared.applicationState != .background
        if needed && active { start() } else { stop() }
    }

    func stop() {
        task?.cancel()
        task = nil
        state = .off
    }

    private func start() {
        guard task == nil else { return }
        state = .connecting
        task = Task { [weak self] in await self?.loop() }
    }

    // MARK: - 长轮询

    private func loop() async {
        var failures = 0
        var online = false
        while !Task.isCancelled {
            do {
                guard let cookies = await Self.cookies() else {
                    online = false
                    await set(.signedOut)
                    try await Task.sleep(for: .seconds(15))
                    continue
                }
                // 长轮询没消息时要挂 25 秒才返回：先用一个马上返回的请求确认登录，好立刻显示“已连接”
                if !online {
                    var check = URLRequest(url: MyApps.studio.appending(path: "api/devices"))
                    check.httpShouldHandleCookies = false
                    check.allHTTPHeaderFields = cookies
                    let (_, response) = try await session.data(for: check)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status == 401 {
                        await set(.signedOut)
                        try await Task.sleep(for: .seconds(15))
                        continue
                    }
                    guard status == 200 else { throw CapabilityError("服务器返回 \(status)") }
                    online = true
                    await set(.online)
                }
                var c = URLComponents(url: MyApps.studio.appending(path: "api/device/poll"), resolvingAgainstBaseURL: false)!
                c.queryItems = [URLQueryItem(name: "device", value: deviceID), URLQueryItem(name: "name", value: await UIDevice.current.name)]
                var request = URLRequest(url: c.url!)
                request.httpShouldHandleCookies = false
                request.allHTTPHeaderFields = cookies
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 {
                    online = false
                    await set(.signedOut)
                    try await Task.sleep(for: .seconds(15))
                    continue
                }
                guard status == 200 else { throw CapabilityError("服务器返回 \(status)") }
                failures = 0
                let requests = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["requests"] as? [[String: Any]] ?? []
                for r in requests {
                    Task { await self.handle(r, cookies: cookies) }
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                failures += 1
                online = false
                await set(.failed(error.localizedDescription))
                // 断网、服务器重启：逐渐拉长重试间隔，最多 30 秒
                try? await Task.sleep(for: .seconds(min(30, 2 * failures)))
            }
        }
    }

    @MainActor
    private func set(_ s: State) {
        if state != s { state = s }
    }

    private func handle(_ request: [String: Any], cookies: [String: String]) async {
        guard let rid = request["rid"] as? String, let message = request["message"] as? [String: Any] else { return }
        let grant: DevGrant? = await MainActor.run {
            if request["from"] as? String == "studio" { return DevGrants.shared.studio }
            guard let g = DevGrants.shared.grant(token: request["token"] as? String ?? ""), g.remote else { return nil }
            return g
        }
        let reply: [String: Any]?
        if let grant {
            reply = await DevServer.shared.handleRemote(message, grant: grant)
        } else {
            reply = ["jsonrpc": "2.0", "id": message["id"] ?? NSNull(),
                     "error": ["code": -32001, "message": "这台手机没有允许这个连接：在 Aether 设置 → 开发者连接里打开"]]
        }
        var post = URLRequest(url: MyApps.studio.appending(path: "api/device/reply"))
        post.httpMethod = "POST"
        post.httpShouldHandleCookies = false
        post.allHTTPHeaderFields = cookies.merging(["Content-Type": "application/json"]) { a, _ in a }
        post.httpBody = try? JSONSerialization.data(withJSONObject: ["device": deviceID, "rid": rid, "reply": reply.map { $0 as Any } ?? NSNull()])
        _ = try? await session.data(for: post)
    }

    /// 当前个人资料里 Studio 的登录 Cookie
    @MainActor
    private static func cookies() async -> [String: String]? {
        let host = MyApps.studio.host() ?? ""
        let cookies = await ProfileStore.shared.dataStore.httpCookieStore.allCookies().filter { c in
            let domain = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        return cookies.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: cookies)
    }
}
