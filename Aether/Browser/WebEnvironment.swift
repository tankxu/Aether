import UIKit
import WebKit

/// 标签页的 WebKit 配置工厂。
/// 普通标签页用当前个人资料的数据存储；无痕标签页共用一个内存存储，全部关闭后丢弃。
/// 每个标签页有自己的 WKUserContentController，这样广告过滤可以按网站单独开关（白名单）。
/// target=_blank 打开的新标签页沿用打开者的配置，也就共用它的 controller。
final class WebEnvironment {
    static let messageName = "aether"
    static let chromeMessageName = "aetherChrome"
    /// 状态栏取色脚本跑在独立的 world 里，网页脚本碰不到
    static let chromeWorld = WKContentWorld.world(name: "aether-chrome")

    private let playerScript: WKUserScript?
    private let chromeScript: WKUserScript?
    private let translateScript: WKUserScript?
    private weak var scriptHandler: WKScriptMessageHandler?
    private weak var translator: PageTranslator?
    private var incognitoStore: WKWebsiteDataStore?

    init(scriptHandler: WKScriptMessageHandler, translator: PageTranslator) {
        self.scriptHandler = scriptHandler
        self.translator = translator
        if let url = Bundle.main.url(forResource: "aether-player", withExtension: "js"),
           var source = try? String(contentsOf: url, encoding: .utf8) {
            #if DEBUG
            // 调试截图用：允许不经用户手势直接进入播放器（Release 版没有这个入口）
            source = source.replacingOccurrences(of: "const DEBUG_ENTRY = false;", with: "const DEBUG_ENTRY = true;")
            #endif
            playerScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        } else {
            playerScript = nil
        }
        if let url = Bundle.main.url(forResource: "aether-chrome", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            chromeScript = WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Self.chromeWorld)
        } else {
            chromeScript = nil
        }
        // 翻译脚本注入每个框架，平时不做事，等原生打开翻译
        if let url = Bundle.main.url(forResource: "aether-translate", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            translateScript = WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: PageTranslator.world)
        } else {
            translateScript = nil
        }
    }

    func makeConfiguration(incognito: Bool) -> WKWebViewConfiguration {
        let controller = WKUserContentController()
        if let scriptHandler {
            controller.add(WeakScriptHandler(scriptHandler), contentWorld: .page, name: Self.messageName)
            controller.add(WeakScriptHandler(scriptHandler), contentWorld: ElementPicker.world, name: ElementPicker.messageName)
            controller.add(WeakScriptHandler(scriptHandler), contentWorld: Self.chromeWorld, name: Self.chromeMessageName)
        }
        if let translator {
            controller.addScriptMessageHandler(WeakReplyHandler(translator), contentWorld: PageTranslator.world, name: PageTranslator.messageName)
        }
        WebSpeech.shared.register(controller)
        WebBluetooth.shared.register(controller)
        // 小应用的 window.aether（只在 aether-app:// 页面生效，原生一侧再校验来源）
        MiniAppBridge.shared.register(controller)
        ContentBlocker.shared.register(controller, baseScripts: [playerScript, chromeScript, translateScript, MiniAppBridge.shared.script].compactMap { $0 }
                                       + WebSpeech.shared.scripts + WebBluetooth.shared.scripts)

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.websiteDataStore = incognito ? currentIncognitoStore() : ProfileStore.shared.dataStore
        // 有改写插件时每个数据存储（个人资料、无痕）都要接上代理
        Self.stores.add(config.websiteDataStore)
        config.websiteDataStore.proxyConfigurations = PluginStore.shared.proxyConfigurations
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        // 元素全屏只由 aether-player.js 在接管后调用，为了让系统能在离开 App 时自动画中画
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = .audio
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.applicationNameForUserAgent = Self.safariUserAgentSuffix
        config.setURLSchemeHandler(MiniAppSchemeHandler.shared, forURLScheme: MiniAppStore.scheme)
        return config
    }

    func makeWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        webView.isFindInteractionEnabled = true
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        #if DEBUG
        webView.isInspectable = true
        #endif
        return webView
    }

    /// 用过的数据存储（弱引用）：插件开关时一起改代理
    private static let stores = NSHashTable<WKWebsiteDataStore>.weakObjects()

    static func applyProxy() {
        let proxies = PluginStore.shared.proxyConfigurations
        for store in stores.allObjects { store.proxyConfigurations = proxies }
    }

    func dropIncognitoStore() {
        incognitoStore = nil
    }

    private func currentIncognitoStore() -> WKWebsiteDataStore {
        if let incognitoStore { return incognitoStore }
        let store = WKWebsiteDataStore.nonPersistent()
        incognitoStore = store
        return store
    }

    /// 让网站把我们当作 Safari（否则部分站点会降级或提示“请用 Safari 打开”）
    private static var safariUserAgentSuffix: String {
        let major = UIDevice.current.systemVersion.split(separator: ".").first ?? "18"
        return "Version/\(major).0 Mobile/15E148 Safari/604.1"
    }
}

/// WKUserContentController 强引用 handler，用弱代理打破循环
final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// 带回复的消息处理同样用弱代理
final class WeakReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    private weak var target: WKScriptMessageHandlerWithReply?

    init(_ target: WKScriptMessageHandlerWithReply) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let target else { return (nil, "gone") }
        return await target.userContentController(controller, didReceive: message)
    }
}
