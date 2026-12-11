import Foundation

// 连到 Aether 的 Agent 各自一个授权：令牌 + 能做什么。
// 局域网直连（DevServer）和经 Aether 服务器中转（DeviceLink）共用这一套，检查都在手机上做，
// 服务器只转发，拿不到比授权更大的权限。

struct DevGrant: Codable, Identifiable, Equatable {
    enum Level: String, Codable, CaseIterable {
        /// 只能开发小应用：写文件、看日志、调后端、查库，以及操作这些小应用所在的标签页
        case apps
        /// 完全控制：Aether 的全部能力，包括浏览记录、任意网页、设置
        case full

        var title: String {
            switch self {
            case .apps: L("只能开发小应用")
            case .full: L("完全控制")
            }
        }
    }

    var id = UUID()
    var name: String
    var token: String
    var level: Level
    /// 只能碰通过这个授权新建的小应用（Aether Studio 用）；关掉时能改所有自己安装的小应用
    var ownAppsOnly: Bool
    /// 通过这个授权新建的小应用
    var apps: [String] = []
    /// 允许经 Aether 服务器中转连接（不在同一个 Wi-Fi 也能用）
    var remote: Bool
    var created = Date()
    var lastUsed: Date?

    /// Aether Studio 专用的授权（服务器上的编程 Agent 用，不走令牌）
    static let studioName = "Aether Studio"
    var isStudio: Bool { token.hasPrefix("studio-") }

    static func newToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }
}

final class DevGrants: ObservableObject {
    static let shared = DevGrants()
    private static let key = "dev.grants"
    /// 旧版本只有一个令牌、全部权限：迁移成一个“完全控制、只限局域网”的授权
    private static let legacyTokenKey = "dev.mcp.token"

    @Published private(set) var grants: [DevGrant] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key), let list = try? JSONDecoder().decode([DevGrant].self, from: data) {
            grants = list
        } else if let token = UserDefaults.standard.string(forKey: Self.legacyTokenKey), !token.isEmpty {
            grants = [DevGrant(name: L("局域网 Agent"), token: token, level: .full, ownAppsOnly: false, remote: false)]
            save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(grants) { UserDefaults.standard.set(data, forKey: Self.key) }
        // 有没有授权需要经服务器连接可能变了
        DispatchQueue.main.async { DeviceLink.shared.refresh() }
    }

    #if DEBUG
    /// 真机测试：-AetherDevServer <令牌> 保证有一个用这个令牌的完全控制授权
    func debugEnsure(token: String) {
        guard grant(token: token) == nil else { return }
        grants.append(DevGrant(name: "Debug", token: token, level: .full, ownAppsOnly: false, remote: false))
        save()
    }
    #endif

    func grant(token: String) -> DevGrant? {
        guard !token.isEmpty else { return nil }
        return grants.first { !$0.isStudio && $0.token == token }
    }

    var studio: DevGrant? { grants.first(where: \.isStudio) }

    @discardableResult
    func add(name: String, level: DevGrant.Level, ownAppsOnly: Bool, remote: Bool) -> DevGrant {
        let g = DevGrant(name: name, token: DevGrant.newToken(), level: level, ownAppsOnly: ownAppsOnly, remote: remote)
        grants.append(g)
        save()
        return g
    }

    /// 打开 / 关闭“允许 Aether Studio 在这台手机上开发”
    func setStudio(_ on: Bool) {
        if on, studio == nil {
            grants.insert(DevGrant(name: DevGrant.studioName, token: "studio-" + DevGrant.newToken(), level: .apps, ownAppsOnly: true, remote: true), at: 0)
        } else if !on {
            grants.removeAll(where: \.isStudio)
        }
        save()
    }

    func update(_ grant: DevGrant) {
        guard let i = grants.firstIndex(where: { $0.id == grant.id }) else { return }
        grants[i] = grant
        save()
    }

    func remove(_ id: UUID) {
        grants.removeAll { $0.id == id }
        save()
    }

    func regenerateToken(_ id: UUID) {
        guard let i = grants.firstIndex(where: { $0.id == id }), !grants[i].isStudio else { return }
        grants[i].token = DevGrant.newToken()
        save()
    }

    func touch(_ id: UUID) {
        guard let i = grants.firstIndex(where: { $0.id == id }) else { return }
        // 一分钟记一次就够了，免得每个调用都写 UserDefaults、刷新设置页
        if let last = grants[i].lastUsed, Date().timeIntervalSince(last) < 60 { return }
        grants[i].lastUsed = Date()
        save()
    }

    func recordApp(_ appID: String, for id: UUID) {
        guard let i = grants.firstIndex(where: { $0.id == id }), !grants[i].apps.contains(appID) else { return }
        grants[i].apps.append(appID)
        save()
    }
}

// MARK: - 检查

/// “只能开发小应用”这一级能调的能力，以及每个能力要检查什么
enum DevGate {
    private enum Rule {
        /// 不涉及具体小应用
        case free
        /// 参数 id 指向的小应用要在范围内；write 允许新建
        case app(write: Bool, readBuiltIn: Bool)
        /// 作用在标签页上：标签页要显示着范围内的小应用
        case tab
        /// 打开网址：只能是范围内小应用的 aether-app:// 地址
        case navigate
    }

    private static let rules: [String: Rule] = [
        "system.info": .free, "ui.toast": .free, "ui.haptic": .free,
        "miniapps.list": .free, "tabs.list": .free,
        "miniapps.write": .app(write: true, readBuiltIn: false),
        "miniapps.files": .app(write: false, readBuiltIn: true),
        "miniapps.read": .app(write: false, readBuiltIn: true),
        "miniapps.logs": .app(write: false, readBuiltIn: false),
        "miniapps.request": .app(write: false, readBuiltIn: false),
        "miniapps.sql": .app(write: false, readBuiltIn: false),
        "miniapps.backend": .app(write: false, readBuiltIn: false),
        "miniapps.open": .app(write: false, readBuiltIn: false),
        "page.info": .tab, "page.snapshot": .tab, "page.text": .tab, "page.query": .tab, "page.click": .tab,
        "page.type": .tab, "page.press": .tab, "page.select": .tab, "page.scroll": .tab, "page.waitFor": .tab,
        "page.check": .tab, "page.screenshot": .tab, "page.reload": .tab, "page.eval": .tab,
        "page.navigate": .navigate, "test.run": .navigate,
    ]

    static func allows(_ grant: DevGrant, _ capability: String) -> Bool {
        grant.level == .full || rules[capability] != nil
    }

    /// 能不能碰这个小应用
    static func inScope(_ grant: DevGrant, _ appID: String, readBuiltIn: Bool = false) -> Bool {
        if let app = MiniAppStore.shared.apps[appID], app.isBuiltIn { return readBuiltIn }
        return !grant.ownAppsOnly || grant.apps.contains(appID)
    }

    /// 调用前检查；返回可能补过参数的 arguments（比如替 Agent 选好标签页）
    @MainActor
    static func check(_ grant: DevGrant, _ capability: String, _ arguments: [String: Any]) throws -> [String: Any] {
        guard grant.level == .apps else { return arguments }
        guard let rule = rules[capability] else {
            throw CapabilityError("“\(grant.name)”只能开发小应用，不能用 \(capability)。需要的话在 Aether 设置 → 开发者连接里改成完全控制")
        }
        var args = arguments
        switch rule {
        case .free:
            break
        case .app(let write, let readBuiltIn):
            let id = (args["id"] as? String) ?? ""
            let exists = MiniAppStore.shared.apps[id] != nil
            if write && !exists {
                // 新建：Studio 这类只管自己应用的授权，新建的就记成它的
                return args
            }
            guard inScope(grant, id, readBuiltIn: readBuiltIn) else {
                throw CapabilityError("小应用 \(id) 不是“\(grant.name)”创建的，不能操作")
            }
        case .tab:
            args["tab"] = try tab(for: grant, given: args["tab"] as? String).id.uuidString
        case .navigate:
            if let s = args["url"] as? String {
                guard let url = URL(string: s), url.scheme == MiniAppStore.scheme, let host = url.host(), inScope(grant, host) else {
                    throw CapabilityError("“\(grant.name)”只能打开自己的小应用（aether-app://<id>/…）")
                }
            } else {
                args["tab"] = try tab(for: grant, given: args["tab"] as? String).id.uuidString
            }
        }
        return args
    }

    /// 调用后处理：新建的小应用记到授权名下；列表类结果只留范围内的
    @MainActor
    static func filter(_ grant: DevGrant, _ capability: String, _ arguments: [String: Any], _ result: Any?) -> Any? {
        if capability == "miniapps.write", let id = arguments["id"] as? String { DevGrants.shared.recordApp(id, for: grant.id) }
        guard grant.level == .apps else { return result }
        let current = DevGrants.shared.grants.first { $0.id == grant.id } ?? grant
        switch capability {
        case "miniapps.list":
            return (result as? [[String: Any]])?.filter { info in
                (info["builtIn"] as? Bool == true) || inScope(current, info["id"] as? String ?? "")
            }
        case "tabs.list":
            return (result as? [[String: Any]])?.filter { info in
                guard let id = info["app"] as? String else { return false }
                return inScope(current, id)
            }
        default:
            return result
        }
    }

    /// 要操作的标签页：给了 id 就检查它；没给就挑一个显示着范围内小应用的（优先当前标签页）
    @MainActor
    private static func tab(for grant: DevGrant, given: String?) throws -> Tab {
        guard let host = CapabilityRegistry.shared.host else { throw CapabilityError("浏览器还没准备好") }
        let ok = { (tab: Tab) -> Bool in
            guard !tab.isIncognito, tab.isMiniApp, let id = tab.url?.host() else { return false }
            return inScope(grant, id)
        }
        if let given {
            guard let tab = host.allTabs.first(where: { $0.id.uuidString == given }), ok(tab) else {
                throw CapabilityError("标签页 \(given) 没有显示“\(grant.name)”的小应用，不能操作")
            }
            return tab
        }
        if let tab = host.selectedTab, ok(tab) { return tab }
        guard let tab = host.allTabs.first(where: ok) else {
            throw CapabilityError("没有打开着的小应用标签页，先用 miniapps_open 打开")
        }
        return tab
    }
}
