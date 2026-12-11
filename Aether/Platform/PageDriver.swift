import UIKit
import WebKit

/// 操作网页：把 aether-driver.js 里的函数跑在指定标签页的独立 content world 里，并在界面上给出反馈
enum PageDriver {
    static let world = WKContentWorld.world(name: "aether-driver")

    private static let source: String = Bundle.main.url(forResource: "aether-driver", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    /// 调用驱动里的函数。驱动按需安装（网页刷新、跳转后会重新装）
    static func run(_ function: String, _ args: [Any], in webView: WKWebView) async throws -> Any? {
        let js = "\(source)\nreturn await window.__aetherDriver[fn](...args);"
        return try await evaluate(js, arguments: ["fn": function, "args": args], in: webView, world: world)
    }

    /// 在网页自己的 world 里执行脚本（page.eval）
    static func evaluate(_ js: String, arguments: [String: Any] = [:], in webView: WKWebView, world: WKContentWorld) async throws -> Any? {
        let box: Box = try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript(js, arguments: arguments, in: nil, in: world) { result in
                switch result {
                case .success(let value): continuation.resume(returning: Box(value: value))
                case .failure(let error): continuation.resume(throwing: CapabilityError(message(for: error)))
                }
            }
        }
        return box.value
    }

    private struct Box: @unchecked Sendable { let value: Any? }

    /// 网页脚本抛出的错误只留下错误文字
    private static func message(for error: Error) -> String {
        let info = (error as NSError).userInfo
        if var text = info["WKJavaScriptExceptionMessage"] as? String {
            for prefix in ["Error: ", "TypeError: "] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
            return text
        }
        return error.localizedDescription
    }

    /// 等网页加载完（主框架不再加载，或超时）
    static func waitForLoad(_ webView: WKWebView, timeout: TimeInterval = 15) async {
        let deadline = Date().addingTimeInterval(timeout)
        try? await Task.sleep(for: .milliseconds(80))
        while webView.isLoading, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// 动作做完后在点击处画涟漪，并稍停一下让人看得清（标签页不在前台时不画也不停）
    static func showAction(_ result: Any?, in webView: WKWebView, overlay: AutomationOverlay) async {
        guard webView.window != nil, let r = result as? [String: Any],
              let x = (r["x"] as? NSNumber)?.doubleValue, let y = (r["y"] as? NSNumber)?.doubleValue else { return }
        let viewport = r["viewport"] as? [String: Any] ?? [:]
        let left = (viewport["left"] as? NSNumber)?.doubleValue ?? 0
        let top = (viewport["top"] as? NSNumber)?.doubleValue ?? 0
        let width = (viewport["width"] as? NSNumber)?.doubleValue ?? Double(webView.bounds.width)
        let scale = Double(webView.bounds.width) / max(width, 1)
        let point = CGPoint(x: (x - left) * scale, y: (y - top) * scale + Double(webView.scrollView.adjustedContentInset.top))
        overlay.tap(at: point, in: webView)
        try? await Task.sleep(for: .milliseconds(380))
    }

    /// 截图（JPEG data URL）。标签页必须在前台
    static func screenshot(_ webView: WKWebView, width: CGFloat = 390) async throws -> String {
        guard webView.window != nil else { throw CapabilityError("标签页不在前台，无法截图（先用 tabs.select 切过去）") }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: Double(min(width, webView.bounds.width)))
        let image = try await webView.takeSnapshot(configuration: config)
        guard let data = image.jpegData(compressionQuality: 0.7) else { throw CapabilityError("截图失败") }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    /// 给状态胶囊用的一句话描述
    static func label(_ action: String, _ args: [String: Any]) -> String {
        let target = (args["text"] as? String) ?? (args["selector"] as? String) ?? (args["ref"].map { "#\($0)" }) ?? ""
        switch action {
        case "click": return L("点击“%@”", target)
        case "type": return L("输入“%@”", (args["value"] as? String) ?? "")
        case "press": return L("按下 %@", (args["key"] as? String) ?? "Enter")
        case "select": return L("选择“%@”", (args["value"] as? String) ?? "")
        case "scroll": return L("滚动页面")
        case "waitFor": return L("等待“%@”", target)
        case "check": return L("检查“%@”", (args["text"] as? String) ?? target)
        case "open": return L("打开 %@", (args["url"] as? String) ?? "")
        case "screenshot": return L("截图")
        case "back": return L("后退")
        default: return action
        }
    }
}

// MARK: - UI 测试

/// 把一组步骤（JSON）在一个标签页里按顺序跑完，返回报告。
/// 整个流程在原生一侧执行：发起测试的小应用切到后台也不影响，Agent 以后也直接产出这种步骤来测自己做的页面
enum TestRunner {
    static func run(_ ctx: CallContext) async throws -> [String: Any] {
        let args = ctx.args
        guard let steps = args.array("steps") as? [[String: Any]], !steps.isEmpty else { throw CapabilityError("steps 不能为空") }
        let host = ctx.host
        let overlay = host.automation
        let title = args.optString("title") ?? L("UI 测试")
        let callerTab: Tab? = { if case .app(_, let webView) = ctx.caller { return host.hostTab(for: webView) } else { return host.selectedTab } }()

        // 目标：给了 url 就新开一个标签页，否则用指定 / 默认的标签页
        let tab: Tab
        var openedHere = false
        if args.has("url") {
            tab = host.openTab(url: try args.url("url"), incognito: false, select: true)
            openedHere = true
        } else {
            tab = try Capabilities.targetTab(ctx)
            host.selectTab(tab)
        }
        let webView = tab.webView
        await PageDriver.waitForLoad(webView)

        let stopOnFailure = args.bool("stopOnFailure", default: true)
        var report: [[String: Any]] = []
        var passed = 0
        let started = Date()
        for (i, step) in steps.enumerated() {
            let action = step["do"] as? String ?? ""
            var target = step["target"] as? [String: Any] ?? [:]
            for key in ["ref", "selector", "text", "role"] where target[key] == nil && step[key] != nil && action != "check" && action != "waitFor" {
                target[key] = step[key]
            }
            let name = step["name"] as? String ?? PageDriver.label(action, action == "type" ? ["value": step["text"] ?? ""] : step)
            overlay.status("\(title) \(i + 1)/\(steps.count) · \(name)", hold: true)
            let t0 = Date()
            var entry: [String: Any] = ["index": i + 1, "do": action, "name": name]
            do {
                switch action {
                case "open":
                    guard let url = (step["url"] as? String).flatMap(URL.init(string:)) else { throw CapabilityError("open 需要 url") }
                    tab.load(url)
                    await PageDriver.waitForLoad(webView)
                case "click":
                    let r = try await PageDriver.run("click", [target], in: webView)
                    await PageDriver.showAction(r, in: webView, overlay: overlay)
                    await PageDriver.waitForLoad(webView, timeout: 10)
                case "type":
                    let options: [String: Any] = ["text": step["text"] ?? "", "clear": step["clear"] ?? true, "submit": step["submit"] ?? false]
                    let r = try await PageDriver.run("type", [target, options], in: webView)
                    await PageDriver.showAction(r, in: webView, overlay: overlay)
                    if step["submit"] as? Bool == true { await PageDriver.waitForLoad(webView, timeout: 10) }
                case "press":
                    _ = try await PageDriver.run("press", [["key": step["key"] ?? "Enter"]], in: webView)
                    await PageDriver.waitForLoad(webView, timeout: 10)
                case "select":
                    let r = try await PageDriver.run("select", [target, ["value": step["value"] ?? ""]], in: webView)
                    await PageDriver.showAction(r, in: webView, overlay: overlay)
                case "scroll":
                    _ = try await PageDriver.run("scroll", [step], in: webView)
                    try? await Task.sleep(for: .milliseconds(400))
                case "waitFor":
                    _ = try await PageDriver.run("waitFor", [step], in: webView)
                case "check", "assert":
                    _ = try await PageDriver.run("check", [step], in: webView)
                case "screenshot":
                    entry["screenshot"] = try await PageDriver.screenshot(webView)
                case "wait":
                    try? await Task.sleep(for: .milliseconds((step["ms"] as? NSNumber)?.intValue ?? 500))
                case "back":
                    webView.goBack()
                    await PageDriver.waitForLoad(webView)
                default:
                    throw CapabilityError("不认识的步骤：\(action)")
                }
                entry["ok"] = true
                passed += 1
            } catch {
                entry["ok"] = false
                entry["error"] = error.localizedDescription
                // 失败时留一张现场截图
                entry["screenshot"] = try? await PageDriver.screenshot(webView)
            }
            entry["ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            report.append(entry)
            if entry["ok"] as? Bool != true, stopOnFailure { break }
        }

        let ok = passed == steps.count
        overlay.status(ok ? L("%@ 全部通过（%d/%d）", title, passed, steps.count) : L("%@ 未通过（%d/%d）", title, passed, steps.count))
        UINotificationFeedbackGenerator().notificationOccurred(ok ? .success : .error)
        let finalURL = webView.url?.absoluteString ?? ""
        if args.bool("returnToCaller", default: true), let callerTab, callerTab !== tab, host.allTabs.contains(callerTab) {
            try? await Task.sleep(for: .milliseconds(600))
            host.selectTab(callerTab)
            if openedHere, args.bool("closeTab", default: true) { host.closeTab(tab) }
        }
        return [
            "ok": ok, "passed": passed, "total": steps.count, "title": title,
            "ms": Int(Date().timeIntervalSince(started) * 1000), "url": finalURL, "steps": report,
        ]
    }
}
