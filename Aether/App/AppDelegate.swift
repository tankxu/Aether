import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // 地区与语言要在创建任何 WKWebView 之前设好
        RegionSettings.applyAtLaunch()
        Settings.registerDefaults()
        DebugLog.trim()
        // 网页视频不受静音键影响，和 Safari 一致
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        ContentBlocker.shared.prepare()
        // 图标规则更新后给已有收藏重新抓一次图标
        AppIconStore.shared.refreshAllIfNeeded()
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var browser: BrowserViewController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        #if DEBUG
        // -AetherMITMProto：装上代理自检插件（解密 example.com / httpbin.org，往网页里注入自检）
        if ProcessInfo.processInfo.arguments.contains("-AetherMITMProto") { PluginSelfTest.install() }
        #endif
        // 有开着的改写插件时启动代理：要在创建任何网页之前
        PluginStore.shared.activate()
        #if DEBUG
        // -AetherDevServer <令牌>：打开局域网开发并用指定令牌（真机测试用），地址写进调试日志
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-AetherDevServer") {
            let args = ProcessInfo.processInfo.arguments
            if i + 1 < args.count { DevGrants.shared.debugEnsure(token: args[i + 1]) }
            UserDefaults.standard.set(true, forKey: DevServer.enabledKey)
            DebugLog.log("devserver \(DevServer.shared.addresses.map(\.url))")
        }
        #endif
        if DevServer.shared.isEnabled { DevServer.shared.start() }
        let browser = BrowserViewController()
        window.rootViewController = browser
        window.makeKeyAndVisible()
        self.window = window
        self.browser = browser

        #if DEBUG
        // 调试入口：-AetherOpenURL <url> 启动即打开指定页面
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-AetherOpenURL"), i + 1 < args.count, let url = URL(string: args[i + 1]) {
            browser.load(url)
        }
        // -AetherGeminiKey / -AetherOpenAIKey <key>：把 Key 写进钥匙串，测试时免得在设备上手输
        for (flag, account) in [("-AetherGeminiKey", TranslationSettings.geminiKeyAccount), ("-AetherOpenAIKey", TranslationSettings.openAIKeyAccount)] {
            if let i = args.firstIndex(of: flag), i + 1 < args.count { Keychain.set(account, args[i + 1]) }
        }
        if args.contains("-AetherLandscape") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { browser.debugShow("landscape") }
        }
        // -AetherAgent '[{"method":"page.click","params":{...},"wait":1}]'：以 Agent 身份依次调用能力，结果写进调试日志
        if let i = args.firstIndex(of: "-AetherAgent"), i + 1 < args.count,
           let calls = (try? JSONSerialization.jsonObject(with: Data(args[i + 1].utf8))) as? [[String: Any]] {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                for call in calls {
                    try? await Task.sleep(for: .seconds((call["wait"] as? NSNumber)?.doubleValue ?? 0))
                    let method = call["method"] as? String ?? ""
                    do {
                        let result = try await CapabilityRegistry.shared.call(method, params: call["params"] as? [String: Any] ?? [:], caller: .agent)
                        var text = result.flatMap { JSONSerialization.isValidJSONObject($0) ? (try? JSONSerialization.data(withJSONObject: $0)).map { String(decoding: $0, as: UTF8.self) } : "\($0)" } ?? "null"
                        text = text.replacingOccurrences(of: #""data:image[^"]+""#, with: "\"<image>\"", options: .regularExpression)
                        DebugLog.log("agent \(method) ok: \(text.prefix(1500))")
                    } catch {
                        DebugLog.log("agent \(method) error: \(error.localizedDescription)")
                    }
                }
                DebugLog.log("agent done")
            }
        }
        if let i = args.firstIndex(of: "-AetherDebugUI"), i + 1 < args.count {
            let what = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { browser.debugShow(what) }
        }
        #endif
    }

    func sceneWillResignActive(_ scene: UIScene) {
        browser?.sceneWillResignActive()
        browser?.setPrivacyCover(true)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        DevServer.shared.resume()
        DeviceLink.shared.refresh()
        HTTPProxy.shared.resume()
        LANServer.shared.resume()
        browser?.setPrivacyCover(false)
        browser?.sceneDidBecomeActive()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        DeviceLink.shared.stop()
        browser?.sceneDidEnterBackground()
        browser?.saveSession()
    }
}
