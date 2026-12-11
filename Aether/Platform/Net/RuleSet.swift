import Foundation

// 插件文本 → 规则。兼容 Surge 模块（.sgmodule）、Quantumult X 片段（.snippet / rewrite_local）和 Loon 插件（.plugin）的常见写法：
//   · URL 重写：reject 系列、302 / 307 重定向、header（改网址继续请求）
//   · 头字段改写：header-add / header-del / header-replace / header-replace-regex，QX 的 request-header / response-header 正则
//   · 内容改写：Surge [Body Rewrite]，QX 的 request-body / response-body 正则
//   · 本地数据：Surge [Map Local]
//   · 脚本：http-request / http-response（Surge [Script]、Loon [Script]、QX script-*）
//   · 解密名单：hostname = a.com, *.b.com, -c.com
// 不认识的行不报错，记进 warnings 给用户看。

nonisolated enum RulePhase: String, Sendable {
    case request, response
}

nonisolated enum HeaderOp: Sendable {
    case add(String, String)
    case delete(String)
    case replace(String, String)
    case replaceRegex(String, NSRegularExpression, String)
}

nonisolated struct ScriptSpec: Sendable {
    let name: String
    let phase: RulePhase
    let code: String
    let requiresBody: Bool
    let binaryBody: Bool
    let maxSize: Int
    let timeout: Double
    let argument: String
    /// QX script-echo-response：请求阶段直接给出响应
    let echo: Bool
}

nonisolated enum RuleAction: Sendable {
    /// 状态码、类型、内容
    case respond(Int, [(String, String)], Data)
    case redirect(Int, String)
    case rewriteURL(String)
    case header(RulePhase, HeaderOp)
    /// QX：对整段头字段文本做正则替换
    case headerText(RulePhase, NSRegularExpression, String)
    case body(RulePhase, [(NSRegularExpression, String)])
    case script(ScriptSpec)

    var phase: RulePhase {
        switch self {
        case .respond, .redirect, .rewriteURL: .request
        case .header(let p, _), .headerText(let p, _, _), .body(let p, _): p
        case .script(let s): s.echo ? .request : s.phase
        }
    }

    /// 是否要完整内容
    var needsBody: Bool {
        switch self {
        case .body: true
        case .script(let s): s.requiresBody
        default: false
        }
    }

    /// 网址改写类（同一请求只生效第一条）
    var isURLRule: Bool {
        switch self {
        case .respond, .redirect, .rewriteURL: true
        default: false
        }
    }
}

nonisolated struct Rule: @unchecked Sendable {
    let pattern: NSRegularExpression
    let action: RuleAction
    /// 请求记录里显示：插件名 · 规则类型
    let label: String

    func matches(_ url: String) -> Bool {
        pattern.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
    }

    /// 用 $1 这类引用把网址展开成目标
    func expand(_ url: String, _ template: String) -> String {
        pattern.stringByReplacingMatches(in: url, range: NSRange(url.startIndex..., in: url), withTemplate: template)
    }
}

/// 解密名单：支持 * ? 通配，-开头的排除
nonisolated struct HostList: Sendable {
    var include: [String] = []
    var exclude: [String] = []

    func matches(_ host: String) -> Bool {
        let host = host.lowercased()
        if exclude.contains(where: { Self.glob($0, host) }) { return false }
        return include.contains { Self.glob($0, host) }
    }

    static func glob(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi; mark = ti; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

nonisolated struct RuleSet: Sendable {
    var name = ""
    var desc = ""
    var icon: String?
    var hosts = HostList()
    var rules: [Rule] = []
    var warnings: [String] = []
    /// 引用到的脚本 / 数据文件（安装时下载）
    var references: [String] = []

    /// resolve：脚本、数据文件的引用 → 内容（安装时已下载到本地）。拿不到时规则跳过并记一条警告
    static func parse(_ source: String, resolve: (String) -> Data? = { _ in nil }) -> RuleSet {
        var set = RuleSet()
        var text = source.replacingOccurrences(of: "\r\n", with: "\n")
        // #!name=… 这类元信息；#!arguments 的默认值替换 {{{name}}}
        var arguments: [(String, String)] = []
        for line in text.split(separator: "\n") where line.hasPrefix("#!") {
            let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            switch kv[0].lowercased() {
            case "name": set.name = kv[1]
            case "desc": set.desc = kv[1]
            case "icon": set.icon = kv[1]
            case "arguments":
                for item in kv[1].split(separator: ",") {
                    let pair = item.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
                    guard let key = pair.first, !key.isEmpty else { continue }
                    arguments.append((key, pair.count > 1 ? unquote(pair[1]) : ""))
                }
            default: break
            }
        }
        for (key, value) in arguments { text = text.replacingOccurrences(of: "{{{\(key)}}}", with: value) }

        var section = "rewrite_local"
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") || line.hasPrefix("//") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.dropFirst().dropLast().lowercased().trimmingCharacters(in: .whitespaces)
                continue
            }
            if line.lowercased().hasPrefix("hostname") {
                let value = line.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
                if line.split(separator: "=", maxSplits: 1).count == 2 { set.addHosts(value); continue }
            }
            switch section {
            case "url rewrite", "rewrite", "rewrite_local", "url_rewrite":
                set.parseRewrite(line, resolve: resolve)
            case "header rewrite":
                set.parseHeaderRewrite(line)
            case "body rewrite":
                set.parseBodyRewrite(line)
            case "map local":
                set.parseMapLocal(line, resolve: resolve)
            case "script":
                set.parseScript(line, resolve: resolve)
            default:
                // [General]、[Rule]、[Proxy] 之类是 Surge 自己的配置，和网页改写无关
                break
            }
        }
        return set
    }

    var summary: [String: Any] {
        var counts: [String: Int] = [:]
        for r in rules {
            let kind: String = switch r.action {
            case .respond, .redirect, .rewriteURL: "url"
            case .header, .headerText: "header"
            case .body: "body"
            case .script: "script"
            }
            counts[kind, default: 0] += 1
        }
        return ["rules": rules.count, "counts": counts, "hostnames": hosts.include, "excluded": hosts.exclude, "warnings": warnings]
    }

    // MARK: - 各段

    private mutating func addHosts(_ value: String) {
        // Surge 的 %APPEND% / %INSERT% 前缀
        let list = value.replacingOccurrences(of: #"%[A-Za-z]+%"#, with: "", options: .regularExpression)
        for item in list.split(separator: ",") {
            var h = item.trimmingCharacters(in: .whitespaces).lowercased()
            if h.isEmpty { continue }
            // host:port 只取主机
            if let colon = h.lastIndex(of: ":"), !h.contains("]") { h = String(h[..<colon]) }
            if h.hasPrefix("-") { hosts.exclude.append(String(h.dropFirst())) } else { hosts.include.append(h) }
        }
    }

    private static let rejects: [String: (Int, String, Data)] = [
        "reject": (404, "text/plain", Data()),
        "reject-drop": (404, "text/plain", Data()),
        "reject-no-drop": (404, "text/plain", Data()),
        "reject-200": (200, "text/plain", Data()),
        "reject-img": (200, "image/gif", tinyGIF),
        "reject-tinygif": (200, "image/gif", tinyGIF),
        "reject-dict": (200, "application/json", Data("{}".utf8)),
        "reject-array": (200, "application/json", Data("[]".utf8)),
        "reject-video": (200, "video/mp4", Data()),
    ]

    static let tinyGIF = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!

    /// 三种写法：
    ///   Surge：^regex replacement type（type 在最后：header / 302 / 307 / reject…）
    ///   QX：   ^regex url type args…
    ///   Loon： ^regex type args…
    private mutating func parseRewrite(_ line: String, resolve: (String) -> Data?) {
        var t = Self.tokens(line)
        guard t.count >= 2, let regex = regex(t.removeFirst(), line) else { return }
        let kind: String
        var args: [String]
        let surgeTypes: Set<String> = Set(Self.rejects.keys).union(["header", "302", "307"])
        if t.first == "url" {
            t.removeFirst()
            guard !t.isEmpty else { return warn(line) }
            kind = t.removeFirst().lowercased()
            args = t
        } else if t.count >= 2, let last = t.last?.lowercased(), surgeTypes.contains(last) {
            kind = last
            args = [t[0]]
        } else {
            kind = t.removeFirst().lowercased()
            args = t
        }
        let label = name.isEmpty ? kind : "\(name) · \(kind)"
        func add(_ action: RuleAction) { rules.append(Rule(pattern: regex, action: action, label: label)) }

        if let r = Self.rejects[kind] { return add(.respond(r.0, [("Content-Type", r.1)], r.2)) }
        switch kind {
        case "302", "307":
            guard let target = args.first else { return warn(line) }
            add(.redirect(Int(kind)!, target))
        case "header":
            guard let target = args.first else { return warn(line) }
            add(.rewriteURL(target))
        case "request-header", "response-header", "request-body", "response-body":
            // QX：regex kind replacement（replacement 可能为空）
            guard let search = args.first, let re = self.regex(search, line) else { return warn(line) }
            let replacement = args.count >= 3 ? args[2...].joined(separator: " ") : ""
            let phase: RulePhase = kind.hasPrefix("request") ? .request : .response
            if kind.hasSuffix("header") { add(.headerText(phase, re, replacement)) } else { add(.body(phase, [(re, replacement)])) }
        case "script-request-header", "script-request-body", "script-response-header", "script-response-body",
             "script-echo-response", "script-analyze-echo-response":
            guard let path = args.first else { return warn(line) }
            references.append(path)
            guard let data = resolve(path), let code = String(data: data, encoding: .utf8) else {
                return warnings.append("脚本没下载到：\(path)")
            }
            let echo = kind.contains("echo")
            add(.script(ScriptSpec(name: Self.fileName(path), phase: kind.hasPrefix("script-request") || echo ? .request : .response,
                                   code: code, requiresBody: kind.hasSuffix("body") || echo, binaryBody: false,
                                   maxSize: Self.defaultMaxSize, timeout: 10, argument: "", echo: echo)))
        default:
            warn(line)
        }
    }

    /// Surge：[http-request|http-response] ^regex header-add Name Value
    private mutating func parseHeaderRewrite(_ line: String) {
        var t = Self.tokens(line)
        var phase = RulePhase.request
        if let first = t.first?.lowercased(), first == "http-request" || first == "http-response" {
            phase = first == "http-request" ? .request : .response
            t.removeFirst()
        }
        guard t.count >= 3, let re = regex(t[0], line) else { return warn(line) }
        let op = t[1].lowercased(), header = t[2]
        let value = t.count > 3 ? t[3...].joined(separator: " ") : ""
        let action: HeaderOp
        switch op {
        case "header-add": action = .add(header, value)
        case "header-del": action = .delete(header)
        case "header-replace": action = .replace(header, value)
        case "header-replace-regex":
            guard t.count >= 4, let inner = regex(t[3], line) else { return warn(line) }
            action = .replaceRegex(header, inner, t.count > 4 ? t[4...].joined(separator: " ") : "")
        default: return warn(line)
        }
        rules.append(Rule(pattern: re, action: .header(phase, action), label: name.isEmpty ? op : "\(name) · \(op)"))
    }

    /// Surge：http-request|http-response ^regex search replace [search replace …]
    private mutating func parseBodyRewrite(_ line: String) {
        let t = Self.tokens(line)
        guard t.count >= 3, let first = t.first?.lowercased(), first == "http-request" || first == "http-response",
              let re = regex(t[1], line) else { return warn(line) }
        var pairs: [(NSRegularExpression, String)] = []
        var i = 2
        while i < t.count {
            guard let search = regex(t[i], line) else { return }
            pairs.append((search, i + 1 < t.count ? t[i + 1] : ""))
            i += 2
        }
        rules.append(Rule(pattern: re, action: .body(first == "http-request" ? .request : .response, pairs),
                          label: name.isEmpty ? "body" : "\(name) · body"))
    }

    /// Surge：^regex data="…" data-type=text|base64|tiny-gif|file status-code=200 header="A:b|C:d"
    private mutating func parseMapLocal(_ line: String, resolve: (String) -> Data?) {
        var t = Self.tokens(line)
        guard !t.isEmpty, let re = regex(t.removeFirst(), line) else { return warn(line) }
        let kv = Self.keyValues(t.joined(separator: ", "))
        var status = Int(kv["status-code"] ?? "") ?? 200
        var headers: [(String, String)] = []
        for item in (kv["header"] ?? "").split(separator: "|") {
            let pair = item.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            if pair.count == 2 { headers.append((pair[0], pair[1])) }
        }
        let data = kv["data"] ?? ""
        var body = Data()
        var type = "text/plain; charset=utf-8"
        switch kv["data-type"]?.lowercased() {
        case "text": body = Data(data.utf8)
        case "base64": body = Data(base64Encoded: data) ?? Data()
        case "tiny-gif":
            body = Self.tinyGIF
            type = "image/gif"
        default:
            if data.isEmpty {
                status = kv["status-code"] == nil ? 200 : status
            } else {
                references.append(data)
                guard let d = resolve(data) else { return warnings.append("数据文件没下载到：\(data)") }
                body = d
                type = Self.mimeType(data)
            }
        }
        if !headers.contains(where: { $0.0.caseInsensitiveCompare("Content-Type") == .orderedSame }) { headers.append(("Content-Type", type)) }
        rules.append(Rule(pattern: re, action: .respond(status, headers, body), label: name.isEmpty ? "map-local" : "\(name) · map-local"))
    }

    /// Surge：Name = type=http-response, pattern=^…, requires-body=1, script-path=…, argument=…
    /// Loon： http-response ^regex script-path=…, requires-body=true, tag=Name
    private mutating func parseScript(_ line: String, resolve: (String) -> Data?) {
        var kv: [String: String]
        var scriptName: String
        let lower = line.lowercased()
        if lower.hasPrefix("http-request ") || lower.hasPrefix("http-response ") {
            let t = Self.tokens(line)
            guard t.count >= 3 else { return warn(line) }
            kv = Self.keyValues(t[2...].joined(separator: " "))
            kv["type"] = t[0].lowercased()
            kv["pattern"] = t[1]
            scriptName = kv["tag"] ?? ""
        } else {
            let parts = line.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { return warn(line) }
            scriptName = parts[0]
            kv = Self.keyValues(parts[1])
        }
        let type = kv["type"]?.lowercased() ?? ""
        guard type == "http-request" || type == "http-response" else {
            // cron / generic / event 之类在浏览器里没有意义
            return warnings.append(type.isEmpty ? "不支持的脚本：\(line)" : "不支持的脚本类型 \(type)：\(scriptName)")
        }
        guard let pattern = kv["pattern"], let re = regex(pattern, line), let path = kv["script-path"] else { return warn(line) }
        references.append(path)
        guard let data = resolve(path), let code = String(data: data, encoding: .utf8) else {
            return warnings.append("脚本没下载到：\(path)")
        }
        if scriptName.isEmpty { scriptName = Self.fileName(path) }
        let yes: (String?) -> Bool = { ["1", "true", "yes"].contains($0?.lowercased() ?? "") }
        let spec = ScriptSpec(name: scriptName, phase: type == "http-request" ? .request : .response, code: code,
                              requiresBody: yes(kv["requires-body"]), binaryBody: yes(kv["binary-body-mode"]),
                              maxSize: Int(kv["max-size"] ?? "") ?? Self.defaultMaxSize, timeout: Double(kv["timeout"] ?? "") ?? 10,
                              argument: kv["argument"] ?? "", echo: false)
        rules.append(Rule(pattern: re, action: .script(spec), label: name.isEmpty ? scriptName : "\(name) · \(scriptName)"))
    }

    // MARK: - 小工具

    static let defaultMaxSize = 4 * 1024 * 1024

    private mutating func warn(_ line: String) {
        warnings.append("看不懂：\(line)")
    }

    private mutating func regex(_ pattern: String, _ line: String) -> NSRegularExpression? {
        do {
            return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        } catch {
            warnings.append("正则有误：\(pattern)")
            return nil
        }
    }

    /// 按空白切分，双引号里的空白保留（引号本身去掉）
    static func tokens(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quoted = false
        var hasToken = false
        for c in line {
            if c == "\"" {
                quoted.toggle()
                hasToken = true
            } else if c.isWhitespace, !quoted {
                if hasToken { result.append(current) }
                current = ""
                hasToken = false
            } else {
                current.append(c)
                hasToken = true
            }
        }
        if hasToken { result.append(current) }
        return result
    }

    /// key=value, key=value（值里可以有逗号：只在“逗号 + key=”处切开）
    static func keyValues(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        let splitter = try! NSRegularExpression(pattern: #",\s*(?=[A-Za-z][\w-]*\s*=)"#)
        let ns = text as NSString
        var last = 0
        var pieces: [String] = []
        for m in splitter.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            pieces.append(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            last = m.range.location + m.range.length
        }
        pieces.append(ns.substring(from: last))
        for piece in pieces {
            let kv = piece.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            result[kv[0].lowercased()] = unquote(kv[1])
        }
        return result
    }

    private static func fileName(_ path: String) -> String {
        (path.split(separator: "/").last.map(String.init) ?? path).replacingOccurrences(of: ".js", with: "")
    }

    private static func mimeType(_ path: String) -> String {
        switch (path.split(separator: "?").first.map(String.init) ?? path).split(separator: ".").last?.lowercased() {
        case "json": "application/json"
        case "html", "htm": "text/html; charset=utf-8"
        case "js": "application/javascript"
        case "css": "text/css"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        default: "text/plain; charset=utf-8"
        }
    }
}

nonisolated private func unquote(_ s: String) -> String {
    if s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") { return String(s.dropFirst().dropLast()) }
    return s
}
