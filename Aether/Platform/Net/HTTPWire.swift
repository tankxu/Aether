import Compression
import Foundation
import Network

// 代理的底层：NWConnection 的 async 包装，和 HTTP/1.1 的报文头、消息体分帧。
// 只做转发需要的那部分 HTTP：不理解的东西一律原样搬运。

/// 一条连接 + 读缓冲。同一时刻只由一个任务读（转发是串行的），写可以来自任何地方
nonisolated final class Conn: @unchecked Sendable {
    let connection: NWConnection
    private(set) var buffer = Data()
    private(set) var eof = false

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// 启动并等到可用（连接失败、没有网络都抛错）
    func open(on queue: DispatchQueue) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                case .cancelled: once.run { continuation.resume(throwing: NWError.posix(.ECANCELED)) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// 再读一些进缓冲；对方关闭时返回 false
    @discardableResult
    func fill() async throws -> Bool {
        guard !eof else { return false }
        let data: Data? = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                if let error { return continuation.resume(throwing: error) }
                if let data, !data.isEmpty { return continuation.resume(returning: data) }
                continuation.resume(returning: isComplete ? nil : Data())
            }
        }
        guard let data else {
            eof = true
            return false
        }
        buffer.append(data)
        return true
    }

    /// 读到空行为止的报文头（含结尾的 \r\n\r\n）。连接在两个报文之间正常关闭时返回 nil
    func readHead(limit: Int = 64 * 1024) async throws -> Data? {
        while true {
            if let r = buffer.range(of: Self.blankLine) {
                return take(r.upperBound - buffer.startIndex)
            }
            guard buffer.count < limit else { throw ProxyError.headerTooLarge }
            guard try await fill() else {
                if buffer.isEmpty { return nil }
                throw ProxyError.truncated
            }
        }
    }

    /// 一行（不含 \r\n）
    func readLine() async throws -> Data {
        while true {
            if let r = buffer.range(of: Self.crlf) {
                let line = take(r.lowerBound - buffer.startIndex)
                _ = take(2)
                return line
            }
            guard try await fill() else { throw ProxyError.truncated }
        }
    }

    /// 正好 n 字节
    func read(_ n: Int) async throws -> Data {
        while buffer.count < n {
            guard try await fill() else { throw ProxyError.truncated }
        }
        return take(n)
    }

    /// 缓冲里有的先给，没有就读一次；对方关闭时返回 nil
    func readSome(max: Int = 256 * 1024) async throws -> Data? {
        if buffer.isEmpty, try await !fill() { return nil }
        return take(min(max, buffer.count))
    }

    func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// 发完已发的数据后关闭写方向
    func finish() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    func cancel() {
        connection.cancel()
    }

    private func take(_ n: Int) -> Data {
        let chunk = Data(buffer.prefix(n))
        buffer.removeFirst(n)
        return chunk
    }

    static let crlf = Data("\r\n".utf8)
    static let blankLine = Data("\r\n\r\n".utf8)
}

/// continuation 只能 resume 一次
nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        body()
    }
}

nonisolated enum ProxyError: Error {
    case headerTooLarge, truncated, badMessage, badChunk
}

// MARK: - 报文头

/// 请求行 / 状态行 + 头字段。头字段保持原样顺序和大小写，同名的（多条 Set-Cookie）各自保留
nonisolated struct HTTPHead {
    var startLine: String
    var fields: [(name: String, value: String)]

    init(startLine: String, fields: [(name: String, value: String)]) {
        self.startLine = startLine
        self.fields = fields
    }

    init?(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { return nil }
        startLine = lines.removeFirst()
        fields = lines.compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
    }

    var data: Data {
        var text = startLine + "\r\n"
        for f in fields { text += "\(f.name): \(f.value)\r\n" }
        return Data((text + "\r\n").utf8)
    }

    private var parts: [Substring] { startLine.split(separator: " ", maxSplits: 2) }
    /// 请求
    var method: String { parts.first.map(String.init) ?? "" }
    var target: String { parts.count > 1 ? String(parts[1]) : "" }
    /// 响应
    var status: Int { parts.count > 1 ? Int(parts[1]) ?? 0 : 0 }

    func value(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func has(_ name: String, token: String) -> Bool {
        fields.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame
            && $0.value.lowercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == token } }
    }

    mutating func remove(_ name: String) {
        fields.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    mutating func set(_ name: String, _ value: String) {
        remove(name)
        fields.append((name, value))
    }

    mutating func add(_ name: String, _ value: String) {
        fields.append((name, value))
    }

    /// 给脚本看的头字段：同名的用 ", " 合并，名字保持第一次出现时的写法
    var dictionary: [String: String] {
        var result: [String: String] = [:]
        var names: [String: String] = [:]
        for f in fields {
            let key = names[f.name.lowercased()] ?? f.name
            names[f.name.lowercased()] = key
            result[key] = result[key].map { $0 + ", " + f.value } ?? f.value
        }
        return result
    }

    /// 脚本改过的头字段写回：值没变的字段原样保留（多条 Set-Cookie 不会被合并），没了的删掉，新的追加
    mutating func merge(_ updated: [String: String]) {
        let before = dictionary
        func lookup(_ dict: [String: String], _ name: String) -> String? {
            dict.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        for (name, value) in before {
            guard let new = lookup(updated, name) else { remove(name); continue }
            if new != value { set(name, new) }
        }
        for (name, value) in updated where lookup(before, name) == nil { add(name, value) }
    }

    /// 改响应状态码
    mutating func setStatus(_ status: Int) {
        let version = startLine.split(separator: " ").first.map(String.init) ?? "HTTP/1.1"
        startLine = "\(version) \(status) \(HTTPURLResponse.localizedString(forStatusCode: status).capitalized)"
    }

    /// 改请求的方法和路径
    mutating func setTarget(method: String? = nil, path: String) {
        let version = startLine.split(separator: " ").last.map(String.init) ?? "HTTP/1.1"
        startLine = "\(method ?? self.method) \(path) \(version)"
    }

    // MARK: 分帧

    enum Framing: Equatable {
        case none, length(Int), chunked, untilClose
    }

    var requestFraming: Framing {
        if has("Transfer-Encoding", token: "chunked") { return .chunked }
        if let n = value("Content-Length").flatMap(Int.init), n > 0 { return .length(n) }
        return .none
    }

    func responseFraming(forMethod method: String) -> Framing {
        if method == "HEAD" || (100..<200).contains(status) || status == 204 || status == 304 { return .none }
        if has("Transfer-Encoding", token: "chunked") { return .chunked }
        if let n = value("Content-Length").flatMap(Int.init) { return n > 0 ? .length(n) : .none }
        return .untilClose
    }

    static func response(_ status: Int, _ reason: String, body: Data = Data(), type: String = "text/plain; charset=utf-8") -> (HTTPHead, Data) {
        (HTTPHead(startLine: "HTTP/1.1 \(status) \(reason)", fields: [("Content-Type", type), ("Content-Length", "\(body.count)")]), body)
    }
}

// MARK: - 消息体

nonisolated enum HTTPBody {
    /// 按分帧把消息体从 from 搬到 to（原样字节，包括 chunked 的分块格式）。
    /// collect 时同时返回解码后的完整内容（to 为 nil 表示只收集不转发，用于要改写的响应）
    @discardableResult
    static func relay(_ framing: HTTPHead.Framing, from: Conn, to: Conn?, collect: Bool, limit: Int = 32 * 1024 * 1024) async throws -> Data {
        var collected = Data()
        func emit(_ raw: Data, _ payload: Data) async throws {
            if let to { try await to.send(raw) }
            if collect {
                collected.append(payload)
                if collected.count > limit { throw ProxyError.headerTooLarge }
            }
        }
        switch framing {
        case .none:
            break
        case .length(let n):
            var left = n
            while left > 0 {
                guard let chunk = try await from.readSome(max: left) else { throw ProxyError.truncated }
                left -= chunk.count
                try await emit(chunk, chunk)
            }
        case .chunked:
            while true {
                let line = try await from.readLine()
                let sizeText = String(decoding: line, as: UTF8.self).split(separator: ";").first.map(String.init) ?? ""
                guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { throw ProxyError.badChunk }
                if size == 0 {
                    // 尾部字段直到空行
                    var trailer = line + Conn.crlf
                    while true {
                        let t = try await from.readLine()
                        trailer += t + Conn.crlf
                        if t.isEmpty { break }
                    }
                    try await emit(trailer, Data())
                    break
                }
                let payload = try await from.read(size)
                _ = try await from.read(2)
                try await emit(line + Conn.crlf + payload + Conn.crlf, payload)
            }
        case .untilClose:
            while let chunk = try await from.readSome() {
                try await emit(chunk, chunk)
            }
        }
        return collected
    }

    /// 按 Content-Encoding 解压（要改写的响应：网站不一定理会去掉的 Accept-Encoding）。不认识的编码返回 nil
    static func decode(_ data: Data, encoding: String?) -> Data? {
        switch encoding?.lowercased().trimmingCharacters(in: .whitespaces) ?? "" {
        case "", "identity": return data
        case "gzip", "x-gzip":
            guard let start = gzipPayloadStart(data) else { return nil }
            return inflate(data.subdata(in: data.startIndex + start..<data.endIndex), COMPRESSION_ZLIB)
        case "deflate":
            // 一般带 zlib 外壳（2 字节头），少数网站发裸 deflate
            if data.count > 2, (Int(data[data.startIndex]) * 256 + Int(data[data.startIndex + 1])) % 31 == 0, data[data.startIndex] & 0x0f == 8 {
                return inflate(data.dropFirst(2), COMPRESSION_ZLIB)
            }
            return inflate(data, COMPRESSION_ZLIB)
        case "br": return inflate(data, COMPRESSION_BROTLI)
        default: return nil
        }
    }

    /// gzip 头之后 deflate 数据的起点
    private static func gzipPayloadStart(_ data: Data) -> Int? {
        let b = [UInt8](data.prefix(64 * 1024))
        guard b.count > 10, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let flags = b[3]
        var i = 10
        if flags & 4 != 0 {
            guard i + 2 <= b.count else { return nil }
            i += 2 + Int(b[i]) + Int(b[i + 1]) << 8
        }
        for bit: UInt8 in [8, 16] where flags & bit != 0 {
            while i < b.count, b[i] != 0 { i += 1 }
            i += 1
        }
        if flags & 2 != 0 { i += 2 }
        return i < b.count ? i : nil
    }

    private static func inflate(_ data: Data, _ algorithm: compression_algorithm) -> Data? {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(stream) }
        let capacity = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        var output = Data()
        let source = Data(data)
        return source.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data? in
            stream.pointee.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            stream.pointee.src_size = raw.count
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = capacity
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                output.append(buffer, count: capacity - stream.pointee.dst_size)
                switch status {
                case COMPRESSION_STATUS_OK:
                    if output.count > 64 * 1024 * 1024 { return nil }
                case COMPRESSION_STATUS_END: return output
                default: return nil
                }
            }
        }
    }

    /// 两条连接之间原样双向搬运，直到任一方关闭（WebSocket 升级后、直通的隧道）
    static func splice(_ a: Conn, _ b: Conn) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await pump(a, b) }
            group.addTask { await pump(b, a) }
        }
    }

    private static func pump(_ from: Conn, _ to: Conn) async {
        do {
            while let chunk = try await from.readSome() {
                try await to.send(chunk)
            }
        } catch {}
        to.finish()
    }
}
