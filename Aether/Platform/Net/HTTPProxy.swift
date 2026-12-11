import Foundation
import Network
import Security
import WebKit

/// 改写规则的接入点（RuleEngine 实现它）。所有方法在代理的工作线程上调用
nonisolated protocol HTTPInterceptor: AnyObject, Sendable {
    /// 这个网站要不要解密（不解密的 https 原样直通，规则碰不到）
    func shouldDecrypt(_ host: String) -> Bool
    /// 这个请求有没有要处理的规则；nil 表示原样转发
    func plan(_ request: HTTPHead, url: URL) -> HTTPPlan?
}

/// 一个请求上要执行的规则
nonisolated protocol HTTPPlan: AnyObject {
    /// 改请求要不要完整的请求体
    var needsRequestBody: Bool { get }
    /// 改请求（url 可以改，改到别的网站也行）；返回非 nil 时直接用它回应，不发往网站。
    /// body 只在 needsRequestBody 时是完整的请求体
    func request(_ head: inout HTTPHead, body: inout Data, url: inout URL) async -> (HTTPHead, Data)?
    /// 请求改完以后：响应要不要拿到完整内容来改。要的话请求会去掉 Accept-Encoding
    func needsResponseBody(_ request: HTTPHead, url: URL) -> Bool
    /// 改响应。body 为 nil 表示流式转发（只能改头）
    func response(_ head: inout HTTPHead, body: inout Data?, request: HTTPHead, url: URL) async
    /// 实际生效的规则（请求记录里显示）
    var applied: [String] { get }
}

/// 一条请求记录（插件管理页的“请求记录”）
nonisolated struct ProxyRecord: Sendable {
    let time: Date
    let method: String
    let url: String
    let status: Int
    /// rewritten / streamed / rule / upgrade / tunnel
    let mode: String
    let size: Int
    let ms: Int
    let rules: [String]

    var info: [String: Any] {
        ["time": Int(time.timeIntervalSince1970 * 1000), "method": method, "url": url, "status": status, "mode": mode,
         "size": size, "ms": ms, "rules": rules]
    }
}

/// App 内的 HTTP 代理：WKWebView 的全部流量经 proxyConfigurations 先到这里。
///   · 要解密的网站：在本机用 Aether 根证书签发的证书终止 TLS，逐个请求转发并交给 HTTPInterceptor 改写
///   · 其他网站：原样转发字节，不解密、不看内容
/// 只有 Aether 自己的网页信任这个根证书（见 evaluate），系统和其他 App 不受影响
nonisolated final class HTTPProxy: @unchecked Sendable {
    static let shared = HTTPProxy()

    private let queue = DispatchQueue(label: "aether.proxy")
    private var listener: NWListener?
    private var port: UInt16?
    private var tlsListeners: [String: NWListener] = [:]
    private var tlsPorts: [String: UInt16] = [:]
    private var waiting: [String: [(UInt16?) -> Void]] = [:]

    private(set) var isRunning = false
    private var interceptor: HTTPInterceptor?
    private let recordLock = NSLock()
    private var records: [ProxyRecord] = []

    /// 启动（同步：等监听就绪后返回，之后就可以把 proxyConfiguration 设给网页）
    func start(interceptor: HTTPInterceptor) throws {
        guard !isRunning else { return }
        try CertificateAuthority.shared.prepare()
        self.interceptor = interceptor
        let listener = try NWListener(using: Self.loopback(.tcp), on: .any)
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                self?.port = listener?.port?.rawValue
                ready.signal()
            case .failed(let error):
                netLog("proxy failed: \(error)")
                self?.listenerDied()
                ready.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2)
        guard port != nil else { throw ProxyError.badMessage }
        self.listener = listener
        isRunning = true
        netLog("proxy on 127.0.0.1:\(port ?? 0)")
    }

    /// 回到前台时调用：App 挂起久了系统会收回监听端口，网页还连着旧端口就全都打不开（刷新也没用）。
    /// 挂掉的内层监听丢掉下次重开；外层挂了就重启代理，把新端口接到网页上
    func resume() {
        queue.async {
            for (key, listener) in self.tlsListeners where listener.state != .ready {
                listener.cancel()
                self.tlsListeners[key] = nil
                self.tlsPorts[key] = nil
            }
            if self.isRunning, self.listener?.state != .ready { self.listenerDied() }
        }
    }

    /// 在 queue 上调用：外层监听不能用了，连同内层监听一起丢掉，回主线程按插件状态重新启动
    private func listenerDied() {
        guard isRunning else { return }
        netLog("proxy listener gone, restarting")
        listener?.cancel()
        listener = nil
        port = nil
        tlsListeners.values.forEach { $0.cancel() }
        tlsListeners = [:]
        tlsPorts = [:]
        isRunning = false
        DispatchQueue.main.async { PluginStore.shared.activate() }
    }

    var proxyConfiguration: ProxyConfiguration? {
        guard let port, let p = NWEndpoint.Port(rawValue: port) else { return nil }
        return ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: p))
    }

    /// 网页证书校验：链条能验到 Aether 根证书就放行；其他交回系统。返回 nil 表示不归代理管
    func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)? {
        let space = challenge.protectionSpace
        guard isRunning, space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              CertificateAuthority.shared.signed(trust, host: space.host) else { return nil }
        return (.useCredential, URLCredential(trust: trust))
    }

    private static func loopback(_ params: NWParameters) -> NWParameters {
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        return params
    }

    // MARK: - CONNECT

    private func accept(_ connection: NWConnection) {
        let client = Conn(connection)
        Task {
            do {
                try await client.open(on: queue)
                guard let raw = try await client.readHead(), let head = HTTPHead(raw) else { return client.cancel() }
                if head.method != "CONNECT" {
                    // 绝对网址形式的明文请求（WebKit 一般都走 CONNECT，这里兜底）
                    guard let url = URL(string: head.target), let host = url.host() else { return client.cancel() }
                    await ProxySession(client: client, scheme: "http", host: host, port: UInt16(url.port ?? 80), proxy: self)
                        .run(first: head)
                    return
                }
                let target = head.target.split(separator: ":")
                let host = String(target.first ?? "").lowercased()
                let port = UInt16(target.count > 1 ? target[1] : "443") ?? 443
                try await client.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
                // 看第一个字节：TLS 握手（0x16）还是明文 HTTP。明文的总是逐个请求处理，规则不需要解密名单
                guard try await client.fill() else { return client.cancel() }
                guard client.buffer.first == 0x16 else {
                    return await ProxySession(client: client, scheme: "http", host: host, port: port, proxy: self).run()
                }
                guard interceptor?.shouldDecrypt(host) == true else {
                    record(ProxyRecord(time: Date(), method: "CONNECT", url: "https://\(host)\(port == 443 ? "" : ":\(port)")", status: 200,
                                       mode: "tunnel", size: 0, ms: 0, rules: []))
                    return await tunnel(client, host: host, port: port)
                }
                // 接到这个网站的内层 TLS 监听：解密后的连接由那边的 ProxySession 处理
                guard let tlsPort = await tlsPort(for: host, port: port) else { return client.cancel() }
                let inner = Conn(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: tlsPort)!, using: .tcp))
                try await inner.open(on: queue)
                await HTTPBody.splice(client, inner)
                client.cancel()
                inner.cancel()
            } catch {
                client.cancel()
            }
        }
    }

    /// 不解密：直接连目标网站，双向搬字节
    private func tunnel(_ client: Conn, host: String, port: UInt16) async {
        let upstream = Conn(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp))
        do {
            try await upstream.open(on: queue)
            await HTTPBody.splice(client, upstream)
        } catch {
            netLog("tunnel \(host):\(port) failed: \(error)")
        }
        client.cancel()
        upstream.cancel()
    }

    // MARK: - 每个网站的内层 TLS

    private func tlsPort(for host: String, port: UInt16) async -> UInt16? {
        await withCheckedContinuation { continuation in
            queue.async { self.tlsPort(for: host, port: port) { continuation.resume(returning: $0) } }
        }
    }

    /// 在 queue 上调用：第一次用到时签证书、开监听，就绪前的请求排队
    private func tlsPort(for host: String, port: UInt16, _ done: @escaping (UInt16?) -> Void) {
        let key = "\(host):\(port)"
        if let p = tlsPorts[key] { return done(p) }
        if waiting[key] != nil { waiting[key]?.append(done); return }
        waiting[key] = [done]
        do {
            let identity = try CertificateAuthority.shared.identity(for: host)
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity)!)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            // 浏览器到代理这一段只谈 HTTP/1.1（代理不解析 HTTP/2 帧）
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            let listener = try NWListener(using: Self.loopback(NWParameters(tls: tls, tcp: .init())), on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                let client = Conn(connection)
                Task {
                    do { try await client.open(on: self.queue) } catch { return client.cancel() }
                    await ProxySession(client: client, scheme: "https", host: host, port: port, proxy: self).run()
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let p = listener?.port?.rawValue
                    self.tlsPorts[key] = p
                    self.finishWaiting(key, p)
                case .failed(let error):
                    netLog("tls listener \(key) failed: \(error)")
                    // 端口也要忘掉，否则这个网站以后一直连到已经关掉的端口
                    self.tlsListeners[key] = nil
                    self.tlsPorts[key] = nil
                    self.finishWaiting(key, nil)
                default: break
                }
            }
            tlsListeners[key] = listener
            listener.start(queue: queue)
        } catch {
            netLog("certificate for \(host) failed: \(error.localizedDescription)")
            finishWaiting(key, nil)
        }
    }

    private func finishWaiting(_ key: String, _ port: UInt16?) {
        (waiting.removeValue(forKey: key) ?? []).forEach { $0(port) }
    }

    // MARK: - 请求记录

    fileprivate func record(_ r: ProxyRecord) {
        recordLock.lock()
        records.append(r)
        if records.count > 300 { records.removeFirst(records.count - 300) }
        recordLock.unlock()
    }

    /// 最近的请求，新的在前
    func recent(_ limit: Int) -> [ProxyRecord] {
        recordLock.lock()
        defer { recordLock.unlock() }
        return Array(records.suffix(limit).reversed())
    }

    func clearRecords() {
        recordLock.lock()
        records.removeAll()
        recordLock.unlock()
    }

    fileprivate var workQueue: DispatchQueue { queue }
    fileprivate var rules: HTTPInterceptor? { interceptor }
}

// MARK: - 一条解密后的连接

/// 浏览器 ↔ 代理 ↔ 网站：逐个请求转发（keep-alive）。不需要改的内容原样流式搬运，
/// 规则要改内容时才把整个响应读进来。升级连接（WebSocket）转成双向直通
private nonisolated final class ProxySession: @unchecked Sendable {
    let client: Conn
    let scheme: String
    let host: String
    let port: UInt16
    unowned let proxy: HTTPProxy
    private var upstream: Conn?

    init(client: Conn, scheme: String, host: String, port: UInt16, proxy: HTTPProxy) {
        self.client = client
        self.scheme = scheme
        self.host = host
        self.port = port
        self.proxy = proxy
    }

    func run(first: HTTPHead? = nil) async {
        var pending = first
        do {
            while true {
                let head: HTTPHead
                if let p = pending {
                    head = p
                    pending = nil
                } else {
                    guard let raw = try await client.readHead() else { break }
                    guard let h = HTTPHead(raw) else { throw ProxyError.badMessage }
                    head = h
                }
                guard try await exchange(head) else { break }
            }
        } catch {
            netLog("session \(host) ended: \(error)")
        }
        client.cancel()
        upstream?.cancel()
    }

    private static func open(scheme: String, host: String, port: UInt16, on queue: DispatchQueue) async throws -> Conn {
        let params: NWParameters
        if scheme == "https" {
            let tls = NWProtocolTLS.Options()
            // 代理到网站这一段照常校验网站证书（系统信任）
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            params = NWParameters(tls: tls, tcp: .init())
        } else {
            params = .tcp
        }
        let conn = Conn(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params))
        try await conn.open(on: queue)
        return conn
    }

    /// 发往这条连接本来的网站：复用 keep-alive 连接
    private func connectUpstream() async throws -> Conn {
        if let upstream, !upstream.eof { return upstream }
        upstream?.cancel()
        let conn = try await Self.open(scheme: scheme, host: host, port: port, on: proxy.workQueue)
        upstream = conn
        return conn
    }

    /// 处理一个请求；返回 false 表示这条连接到此结束
    private func exchange(_ original: HTTPHead) async throws -> Bool {
        let started = Date()
        var request = original
        // 绝对网址形式改成路径形式再发给网站
        var path = request.target
        if path.hasPrefix("http://") || path.hasPrefix("https://"), let u = URL(string: path) {
            path = Self.path(of: u)
            request.setTarget(path: path)
        }
        let portPart = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? "" : ":\(port)"
        let originalURL = URL(string: "\(scheme)://\(host)\(portPart)\(path)") ?? URL(string: "\(scheme)://\(host)/")!
        var url = originalURL
        request.remove("Proxy-Connection")
        request.remove("Proxy-Authorization")
        let requestFraming = request.requestFraming
        let plan = proxy.rules?.plan(request, url: url)
        func log(_ status: Int, _ mode: String, _ size: Int) {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            proxy.record(ProxyRecord(time: started, method: original.method, url: originalURL.absoluteString, status: status, mode: mode,
                                     size: size, ms: ms, rules: plan?.applied ?? []))
            netLog("\(original.method) \(originalURL.absoluteString) → \(status) \(mode) \(size)B \(ms)ms")
        }

        // 改请求；规则可以直接回应（拦截、重定向、本地数据、脚本）
        var requestBody: Data?
        if let plan {
            var body = Data()
            if plan.needsRequestBody {
                body = try await HTTPBody.relay(requestFraming, from: client, to: nil, collect: true)
            }
            if let (head, responseBody) = await plan.request(&request, body: &body, url: &url) {
                if !plan.needsRequestBody { try await HTTPBody.relay(requestFraming, from: client, to: nil, collect: false) }
                var h = head
                h.set("Content-Length", "\(responseBody.count)")
                // 跨域请求（fetch / XHR）要有 CORS 头才拿得到这个回应
                if let origin = request.value("Origin"), h.value("Access-Control-Allow-Origin") == nil {
                    h.set("Access-Control-Allow-Origin", origin)
                    h.set("Access-Control-Allow-Credentials", "true")
                }
                try await client.send(h.data + (original.method == "HEAD" ? Data() : responseBody))
                log(h.status, "rule", responseBody.count)
                return true
            }
            if plan.needsRequestBody {
                requestBody = body
                request.remove("Transfer-Encoding")
                if requestFraming != .none || !body.isEmpty { request.set("Content-Length", "\(body.count)") }
            }
        }

        // 规则把网址改到了别的网站：单独连一次，不复用
        let destScheme = url.scheme ?? scheme
        let destHost = url.host()?.lowercased() ?? host
        let destPort = UInt16(url.port ?? (destScheme == "https" ? 443 : 80))
        let elsewhere = destScheme != scheme || destHost != host || destPort != port
        if url != originalURL {
            request.setTarget(path: Self.path(of: url))
            if elsewhere {
                let defaultPort = (destScheme == "https" && destPort == 443) || (destScheme == "http" && destPort == 80)
                request.set("Host", defaultPort ? destHost : "\(destHost):\(destPort)")
            }
        }

        let upgrade = request.value("Upgrade") != nil
        let wantsBody = !upgrade && (plan?.needsResponseBody(request, url: url) ?? false)
        if wantsBody {
            // 要完整内容：不压缩，也不要 304（浏览器缓存里的是改写前的版本）
            request.remove("Accept-Encoding")
            request.remove("If-None-Match")
            request.remove("If-Modified-Since")
        }

        // 发请求（复用的连接可能已被网站关掉：请求体还在手里时重连重发一次）
        let canRetry = !elsewhere && (requestFraming == .none || requestBody != nil)
        var up = elsewhere ? try await Self.open(scheme: destScheme, host: destHost, port: destPort, on: proxy.workQueue)
                           : try await connectUpstream()
        defer { if elsewhere { up.cancel() } }
        func sendRequest(_ up: Conn) async throws {
            try await up.send(request.data)
            if let requestBody {
                try await up.send(requestBody)
            } else {
                try await HTTPBody.relay(requestFraming, from: client, to: up, collect: false)
            }
        }
        try await sendRequest(up)
        var raw = try await up.readHead()
        if raw == nil, canRetry {
            upstream = nil
            up = try await connectUpstream()
            try await sendRequest(up)
            raw = try await up.readHead()
        }
        // 1xx 中间响应（100 Continue 等）原样转发，继续等正式响应
        var response: HTTPHead
        while true {
            guard let r = raw, let h = HTTPHead(r) else { throw ProxyError.truncated }
            if (100..<200).contains(h.status), h.status != 101 {
                try await client.send(r)
                raw = try await up.readHead()
                continue
            }
            response = h
            break
        }

        // WebSocket 等升级：交出响应后两边直通
        if upgrade, response.status == 101 {
            var none: Data?
            await plan?.response(&response, body: &none, request: request, url: url)
            try await client.send(response.data)
            log(101, "upgrade", 0)
            await HTTPBody.splice(client, up)
            return false
        }

        let framing = response.responseFraming(forMethod: request.method)
        var size = 0
        var rewritten = false
        // 太大的响应（已知长度时）不收集，照常流式转发
        let tooLarge: Bool = if case .length(let n) = framing { n > Self.rewriteLimit } else { false }
        if let plan, wantsBody, framing != .none, !tooLarge {
            let raw = try await HTTPBody.relay(framing, from: up, to: nil, collect: true, limit: Self.rewriteLimit)
            response.remove("Transfer-Encoding")
            var body: Data?
            if let decoded = HTTPBody.decode(raw, encoding: response.value("Content-Encoding")) {
                response.remove("Content-Encoding")
                body = decoded
            }
            await plan.response(&response, body: &body, request: request, url: url)
            let out = body ?? raw
            response.set("Content-Length", "\(out.count)")
            try await client.send(response.data + out)
            size = out.count
            rewritten = true
        } else {
            var none: Data?
            await plan?.response(&response, body: &none, request: request, url: url)
            try await client.send(response.data)
            size = try await HTTPBody.relay(framing, from: up, to: client, collect: false).count
            if case .length(let n) = framing { size = n }
        }
        log(response.status, rewritten ? "rewritten" : "streamed", size)

        // 连接能不能继续用
        let closing = framing == .untilClose || response.has("Connection", token: "close") || original.has("Connection", token: "close")
        if !elsewhere, response.has("Connection", token: "close") || framing == .untilClose { upstream?.cancel(); upstream = nil }
        if closing { client.finish() }
        return !closing
    }

    static let rewriteLimit = 16 * 1024 * 1024

    private static func path(of url: URL) -> String {
        var path = url.path(percentEncoded: true)
        if path.isEmpty { path = "/" }
        if let q = url.query(percentEncoded: true) { path += "?" + q }
        return path
    }
}

/// 调试日志在主线程写
nonisolated func netLog(_ text: String) {
    Task { @MainActor in DebugLog.log("net " + text) }
}
