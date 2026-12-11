import Foundation

/// 把已启用插件的规则接到代理上。规则按插件顺序、插件内按书写顺序执行：
///   请求：网址规则（只生效第一条：拦截 / 重定向 / 本地数据 / 改网址）→ 头字段 → 内容 → 脚本
///   响应：头字段 → 内容 → 脚本
nonisolated final class RuleEngine: HTTPInterceptor, @unchecked Sendable {
    static let shared = RuleEngine()

    private let lock = NSLock()
    private var sets: [RuleSet] = []
    private var allRules: [Rule] = []

    func update(_ sets: [RuleSet]) {
        lock.lock()
        self.sets = sets
        allRules = sets.flatMap(\.rules)
        lock.unlock()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !allRules.isEmpty || sets.contains { !$0.hosts.include.isEmpty }
    }

    private var snapshot: ([RuleSet], [Rule]) {
        lock.lock()
        defer { lock.unlock() }
        return (sets, allRules)
    }

    /// 只有这些域名（含子域名）的流量需要经过代理；nil 表示名单里有没法换成域名的通配（比如 *、api*.x.com），只能全走代理。
    /// 只针对明文 http 的规则不在名单里的网站上不生效：为了几乎不存在的明文网站让所有流量绕道代理不划算
    var proxyDomains: [String]? {
        var domains = Set<String>()
        for pattern in snapshot.0.flatMap(\.hosts.include) {
            var p = pattern.lowercased()
            if p.hasPrefix("*.") { p.removeFirst(2) }
            guard !p.isEmpty, !p.contains("*"), !p.contains("?") else { return nil }
            domains.insert(p)
        }
        return domains.isEmpty ? nil : domains.sorted()
    }

    func shouldDecrypt(_ host: String) -> Bool {
        snapshot.0.contains { $0.hosts.matches(host) }
    }

    /// 地址栏用：这个网页是否被插件解密或命中规则
    func touches(_ url: URL) -> Bool {
        guard url.scheme == "https" || url.scheme == "http", let host = url.host(), HTTPProxy.shared.isRunning else { return false }
        let (sets, rules) = snapshot
        guard !sets.isEmpty else { return false }
        if url.scheme == "https", sets.contains(where: { $0.hosts.matches(host) }) { return true }
        let u = url.absoluteString
        return rules.contains { $0.matches(u) }
    }

    func plan(_ request: HTTPHead, url: URL) -> HTTPPlan? {
        let rules = snapshot.1
        let u = url.absoluteString
        guard rules.contains(where: { $0.matches(u) }) else { return nil }
        return RulePlan(rules: rules, url: u)
    }
}

nonisolated private final class RulePlan: HTTPPlan {
    let rules: [Rule]
    let requestRules: [Rule]
    private(set) var applied: [String] = []
    private var responseRules: [Rule] = []

    init(rules: [Rule], url: String) {
        self.rules = rules
        requestRules = rules.filter { $0.action.phase == .request && $0.matches(url) }
    }

    var needsRequestBody: Bool { requestRules.contains { $0.action.needsBody } }

    func request(_ head: inout HTTPHead, body: inout Data, url: inout URL) async -> (HTTPHead, Data)? {
        var urlRuleUsed = false
        for rule in requestRules {
            let current = url.absoluteString
            // 前面的规则改了网址：后面的规则按新网址重新判断
            guard rule.matches(current) else { continue }
            switch rule.action {
            case .respond(let status, let headers, let data):
                guard !urlRuleUsed else { continue }
                applied.append(rule.label)
                var h = HTTPHead.response(status, "", body: data).0
                h.setStatus(status)
                for (k, v) in headers { h.set(k, v) }
                return (h, data)
            case .redirect(let status, let template):
                guard !urlRuleUsed else { continue }
                applied.append(rule.label)
                var h = HTTPHead.response(status, "").0
                h.setStatus(status)
                h.set("Location", rule.expand(current, template))
                return (h, Data())
            case .rewriteURL(let template):
                guard !urlRuleUsed, let target = URL(string: rule.expand(current, template)), target.host() != nil else { continue }
                urlRuleUsed = true
                applied.append(rule.label)
                url = target
            case .header(_, let op):
                applied.append(rule.label)
                Self.apply(op, to: &head)
            case .headerText(_, let regex, let template):
                applied.append(rule.label)
                Self.replaceText(regex, template, in: &head)
            case .body(_, let pairs):
                guard let text = String(data: body, encoding: .utf8) else { continue }
                applied.append(rule.label)
                body = Data(Self.replace(pairs, in: text).utf8)
            case .script(let spec):
                if spec.requiresBody, body.count > spec.maxSize { continue }
                applied.append(rule.label)
                let input = ScriptRuntime.Input(url: current, method: head.method, requestHeaders: head.dictionary,
                                                requestBody: spec.requiresBody ? body : nil)
                guard let out = await ScriptRuntime.shared.run(spec, input: input) else { continue }
                if let r = out.response {
                    var h = HTTPHead.response(r.status, "", body: r.body).0
                    h.setStatus(r.status)
                    h.merge(r.headers.merging(["Content-Length": "\(r.body.count)"]) { a, _ in a })
                    if r.headers.keys.contains(where: { $0.caseInsensitiveCompare("Content-Type") == .orderedSame }) == false {
                        h.set("Content-Type", "text/plain; charset=utf-8")
                    }
                    return (h, r.body)
                }
                if let headers = out.headers { head.merge(headers) }
                if let method = out.method { head.setTarget(method: method, path: head.target) }
                if let s = out.url, let target = URL(string: s), target.host() != nil { url = target }
                if let b = out.body, spec.requiresBody { body = b }
            default:
                continue
            }
        }
        return nil
    }

    func needsResponseBody(_ request: HTTPHead, url: URL) -> Bool {
        let u = url.absoluteString
        responseRules = rules.filter { $0.action.phase == .response && $0.matches(u) }
        return responseRules.contains { $0.action.needsBody }
    }

    func response(_ head: inout HTTPHead, body: inout Data?, request: HTTPHead, url: URL) async {
        for rule in responseRules {
            switch rule.action {
            case .header(_, let op):
                applied.append(rule.label)
                Self.apply(op, to: &head)
            case .headerText(_, let regex, let template):
                applied.append(rule.label)
                Self.replaceText(regex, template, in: &head)
            case .body(_, let pairs):
                guard let data = body, let text = String(data: data, encoding: .utf8) else { continue }
                applied.append(rule.label)
                body = Data(Self.replace(pairs, in: text).utf8)
            case .script(let spec):
                if spec.requiresBody, body == nil || body!.count > spec.maxSize { continue }
                applied.append(rule.label)
                let input = ScriptRuntime.Input(url: url.absoluteString, method: request.method, requestHeaders: request.dictionary,
                                                requestBody: nil, status: head.status, responseHeaders: head.dictionary,
                                                responseBody: spec.requiresBody ? body : nil)
                guard let out = await ScriptRuntime.shared.run(spec, input: input) else { continue }
                if let status = out.status, status != head.status { head.setStatus(status) }
                if let headers = out.headers { head.merge(headers) }
                if let b = out.body, spec.requiresBody { body = b }
            default:
                continue
            }
        }
    }

    // MARK: -

    private static func apply(_ op: HeaderOp, to head: inout HTTPHead) {
        switch op {
        case .add(let name, let value): head.add(name, value)
        case .delete(let name): head.remove(name)
        case .replace(let name, let value):
            if head.value(name) != nil { head.set(name, value) }
        case .replaceRegex(let name, let regex, let template):
            guard let value = head.value(name) else { return }
            head.set(name, regex.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: template))
        }
    }

    /// QX 的 request-header / response-header：把头字段当成一段文本（每行以 \r\n 结尾）做正则替换
    private static func replaceText(_ regex: NSRegularExpression, _ template: String, in head: inout HTTPHead) {
        let text = head.fields.map { "\($0.name): \($0.value)\r\n" }.joined()
        let replaced = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        guard replaced != text, let parsed = HTTPHead(Data((head.startLine + "\r\n" + replaced + "\r\n").utf8)) else { return }
        head.fields = parsed.fields
    }

    private static func replace(_ pairs: [(NSRegularExpression, String)], in text: String) -> String {
        pairs.reduce(text) { t, pair in
            pair.0.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: pair.1)
        }
    }
}
