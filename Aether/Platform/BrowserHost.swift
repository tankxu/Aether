import UIKit
import WebKit

/// 平台层看到的浏览器：标签页、界面反馈。由 BrowserViewController 实现，平台层不直接碰界面代码
protocol BrowserHost: AnyObject {
    var allTabs: [Tab] { get }
    var selectedTab: Tab? { get }
    /// 用户最近看的一个网页标签页（不是小应用、不是主页）：小应用说“当前网页”指的是它
    var lastWebTab: Tab? { get }
    func hostTab(for webView: WKWebView) -> Tab?
    @discardableResult
    func openTab(url: URL, incognito: Bool, select: Bool) -> Tab
    func selectTab(_ tab: Tab)
    func closeTab(_ tab: Tab)
    func toast(_ text: String)
    /// 弹确认框用
    var presenter: UIViewController { get }
    /// 顶层的自动化提示和点击动画
    var automation: AutomationOverlay { get }
}

extension Tab {
    /// 小应用所在的标签页
    var isMiniApp: Bool { url?.scheme == MiniAppStore.scheme }
}
