import Foundation
import WebKit

// Aether 平台层：浏览器对外开放的全部能力都登记在这里，是唯一的“能力清单”。
// 两类调用方共用同一套方法：
//   · 小应用（aether-app:// 页面）通过 window.aether 调用，只能用清单里声明过的权限
//   · 以后的 Agent 作为浏览器的最高层级直接调用，拥有全部权限（方法名、说明、参数就是它的工具定义）

/// 权限分组：小应用在 manifest.json 里声明，安装时由用户确认
enum Permission: String, CaseIterable, Codable {
    /// 自己的数据存储（所有小应用默认都有）
    case storage
    /// 读取浏览记录、收藏、标签页列表
    case browserRead = "browser.read"
    /// 打开 / 关闭 / 切换标签页，增删收藏和历史
    case browserWrite = "browser.write"
    /// 读取网页内容、模拟点击和输入、截图、跑 UI 测试
    case pageControl = "page.control"
    /// 在网页里执行任意脚本（最高风险，单独授权）
    case pageScript = "page.script"
    /// 读写浏览器设置和按网站的设置
    case settings
    /// 安装 / 卸载小应用
    case appsManage = "apps.manage"
    /// 安装和开关网络改写插件（可以解密并改写指定网站的流量）
    case network
    /// 在局域网里开一个端口，让同一 Wi-Fi 的电脑、平板用浏览器访问这个小应用和它的文件
    case lan

    var title: String {
        switch self {
        case .storage: L("保存自己的数据")
        case .browserRead: L("读取浏览记录、收藏和标签页")
        case .browserWrite: L("管理标签页、收藏和浏览记录")
        case .pageControl: L("读取网页内容并代你点击、输入")
        case .pageScript: L("在网页中运行脚本")
        case .settings: L("修改浏览器设置")
        case .appsManage: L("安装和卸载小应用")
        case .network: L("安装和管理网络改写插件")
        case .lan: L("在局域网里开放给其他设备访问")
        }
    }
}

/// 谁在调用
enum Caller {
    /// 小应用：只有声明过的权限；webView 是它自己所在的网页
    case app(MiniApp, webView: WKWebView)
    /// Agent：浏览器最高层级，全部权限，也能看到无痕标签页
    case agent

    func allows(_ permission: Permission) -> Bool {
        switch self {
        case .agent: true
        case .app(let app, _): permission == .storage || app.permissions.contains(permission)
        }
    }

    var isAgent: Bool {
        if case .agent = self { return true }
        return false
    }

    /// 数据存储的命名空间
    var storageScope: String {
        switch self {
        case .agent: "_agent"
        case .app(let app, _): app.id
        }
    }
}

struct CapabilityError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// 方法参数（JSON 对象）。取值失败直接抛出，错误信息原样返回给调用方
struct Args {
    let raw: [String: Any]

    func has(_ key: String) -> Bool { raw[key] != nil && !(raw[key] is NSNull) }

    func string(_ key: String) throws -> String {
        guard let s = optString(key) else { throw CapabilityError("缺少参数 \(key)（字符串）") }
        return s
    }

    func optString(_ key: String) -> String? {
        switch raw[key] {
        case let s as String: s
        case let n as NSNumber: n.stringValue
        default: nil
        }
    }

    func int(_ key: String, default value: Int) -> Int {
        (raw[key] as? NSNumber)?.intValue ?? optString(key).flatMap(Int.init) ?? value
    }

    func double(_ key: String) -> Double? { (raw[key] as? NSNumber)?.doubleValue }

    func bool(_ key: String, default value: Bool) -> Bool {
        (raw[key] as? NSNumber)?.boolValue ?? value
    }

    func url(_ key: String) throws -> URL {
        let s = try string(key).trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: s), url.scheme != nil else { throw CapabilityError("\(key) 不是有效的网址：\(s)") }
        return url
    }

    func dict(_ key: String) -> [String: Any]? { raw[key] as? [String: Any] }
    func array(_ key: String) -> [Any]? { raw[key] as? [Any] }
}

struct Param {
    let name: String
    let type: String
    let required: Bool
    let summary: String

    init(_ name: String, _ type: String, required: Bool = false, _ summary: String) {
        self.name = name
        self.type = type
        self.required = required
        self.summary = summary
    }
}

/// 调用时的上下文
struct CallContext {
    let caller: Caller
    let args: Args
    let host: BrowserHost
}

struct Capability {
    let name: String
    let permission: Permission
    let summary: String
    var params: [Param] = []
    /// 只有 Agent 能调用（例如能看到无痕数据的方法）
    var agentOnly = false
    let run: @MainActor (CallContext) async throws -> Any?

    /// 给小应用和 Agent 的自述：名字、权限、参数
    func describe(for caller: Caller) -> [String: Any] {
        [
            "name": name,
            "permission": permission.rawValue,
            "summary": summary,
            "granted": caller.allows(permission) && (!agentOnly || caller.isAgent),
            "params": params.map { ["name": $0.name, "type": $0.type, "required": $0.required, "summary": $0.summary] },
        ]
    }
}

/// 能力清单与调用入口
final class CapabilityRegistry {
    static let shared = CapabilityRegistry()

    weak var host: BrowserHost?
    private(set) var capabilities: [String: Capability] = [:]
    private(set) var order: [String] = []

    private init() {
        Capabilities.all.forEach(register)
        register(Capability(name: "aether.describe", permission: .storage,
                            summary: "列出全部能力：名字、说明、参数、调用方是否有权限") { [unowned self] ctx in
            order.compactMap { capabilities[$0]?.describe(for: ctx.caller) }
        })
    }

    func register(_ capability: Capability) {
        if capabilities[capability.name] == nil { order.append(capability.name) }
        capabilities[capability.name] = capability
    }

    func call(_ name: String, params: [String: Any], caller: Caller) async throws -> Any? {
        guard let capability = capabilities[name] else { throw CapabilityError("没有这个方法：\(name)") }
        guard caller.allows(capability.permission) else {
            throw CapabilityError("没有权限：\(name) 需要 \(capability.permission.rawValue)，请在 manifest.json 的 permissions 里声明")
        }
        guard !capability.agentOnly || caller.isAgent else { throw CapabilityError("\(name) 只开放给 Agent") }
        guard let host else { throw CapabilityError("浏览器还没准备好") }
        return try await capability.run(CallContext(caller: caller, args: Args(raw: params), host: host))
    }
}
