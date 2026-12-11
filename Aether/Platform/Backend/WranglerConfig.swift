import Foundation

/// 小应用目录里的 wrangler.jsonc / wrangler.json：和 Cloudflare Workers 同一份配置，
/// 同一个目录既能在 Aether 里本地运行，也能直接 `wrangler deploy` 到 Cloudflare。
/// 只读 Aether 用得到的字段，其余原样忽略（不支持 wrangler.toml）
nonisolated struct WranglerConfig {
    struct D1: Equatable {
        let binding: String
        let databaseName: String
        let migrationsDir: String
    }

    var name: String?
    /// 后端入口（ES module，export default { fetch }）
    var main: String?
    /// 静态文件目录（相对小应用目录）；没写时没有静态文件
    var assetsDirectory: String?
    /// env 里访问静态文件的绑定名（assets.binding）
    var assetsBinding: String?
    /// 找不到静态文件时："single-page-application" 返回 index.html，"404-page" 返回最近的 404.html
    var notFoundHandling: String?
    /// 先交给后端，后端再用 env.ASSETS 取静态文件
    var runWorkerFirst = false
    var d1: [D1] = []
    var kv: [String] = []
    var vars: [String: Any] = [:]

    static let fileNames = ["wrangler.jsonc", "wrangler.json"]

    /// 读小应用目录下的配置；没有配置文件返回 nil，格式不对抛错
    static func load(in root: URL) throws -> WranglerConfig? {
        for name in fileNames {
            let url = root.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { continue }
            return try parse(data, file: name)
        }
        return nil
    }

    static func parse(_ data: Data, file: String = "wrangler.jsonc") throws -> WranglerConfig {
        let text = String(decoding: data, as: UTF8.self)
        guard let json = try? JSONSerialization.jsonObject(with: Data(stripJSONC(text).utf8)) as? [String: Any] else {
            throw CapabilityError("\(file) 不是合法的 JSON（允许注释和结尾逗号）")
        }
        var config = WranglerConfig()
        config.name = json["name"] as? String
        config.main = json["main"] as? String
        if let assets = json["assets"] as? [String: Any] {
            config.assetsDirectory = assets["directory"] as? String
            config.assetsBinding = assets["binding"] as? String
            config.notFoundHandling = assets["not_found_handling"] as? String
            config.runWorkerFirst = assets["run_worker_first"] as? Bool ?? false
        }
        for item in json["d1_databases"] as? [[String: Any]] ?? [] {
            guard let binding = item["binding"] as? String else { continue }
            config.d1.append(D1(binding: binding, databaseName: item["database_name"] as? String ?? binding,
                                migrationsDir: item["migrations_dir"] as? String ?? "migrations"))
        }
        config.kv = (json["kv_namespaces"] as? [[String: Any]] ?? []).compactMap { $0["binding"] as? String }
        config.vars = json["vars"] as? [String: Any] ?? [:]
        return config
    }

    var hasBackend: Bool { main != nil }

    /// 去掉 JSONC 的 // 和 /* */ 注释、结尾多余的逗号（字符串里的不动）
    static func stripJSONC(_ text: String) -> String {
        var out = ""
        var chars = Array(text)[...]
        var inString = false
        while let c = chars.popFirst() {
            if inString {
                out.append(c)
                if c == "\\", let next = chars.popFirst() { out.append(next) } else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case "\"":
                inString = true
                out.append(c)
            case "/" where chars.first == "/":
                while let n = chars.first, n != "\n" { chars.removeFirst() }
            case "/" where chars.first == "*":
                chars.removeFirst()
                while let n = chars.popFirst() {
                    if n == "*", chars.first == "/" { chars.removeFirst(); break }
                }
            case "}", "]":
                // 结尾逗号：回退掉最后一个非空白的逗号
                if let i = out.lastIndex(where: { !$0.isWhitespace }), out[i] == "," { out.remove(at: i) }
                out.append(c)
            default:
                out.append(c)
            }
        }
        return out
    }
}
