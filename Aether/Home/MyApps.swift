import UIKit
import WebKit

/// 收藏里的 My Apps 文件夹：第一个是“创建应用”（打开 Aether Studio），后面是在 Studio 里做的应用。
/// 用网页里登录 Studio 留下的 Cookie 拉应用列表；没登录时只有“创建应用”。
/// 认文件夹靠里面的“创建应用”，用户改了文件夹名字也找得到；用户删掉文件夹后不再加回来
enum MyApps {
    static let studio = URL(string: "https://aether.poplab.ai/")!
    /// Studio 做的应用都在 <id>-app.poplab.ai
    private static let appHostSuffix = "-app.poplab.ai"
    private static var seededKey: String { "myApps.seeded" + ProfileStore.shared.current.suffix }
    /// 应用图标（网址 → SF Symbol 和颜色）：服务器上的应用不在本机的小应用目录里，图标规格记在这里
    private static let iconsKey = "myApps.icons"
    private static var lastSync = Date.distantPast
    private static var syncing = false

    private struct Session: Decodable {
        struct Icon: Codable { var symbol: String; var colors: [String]? }
        var id: String
        var name: String?
        var title: String?
        var url: String
        var icon: Icon?
    }

    static func isStudio(_ url: String) -> Bool {
        URL(string: url)?.host()?.lowercased() == studio.host()
    }

    /// Studio 和它做的应用：自己的页面，按 safe-area 留边，可以铺到状态栏下面
    static func isOwnPage(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return host == studio.host() || host.hasSuffix(appHostSuffix)
    }

    private static func isMine(_ url: String) -> Bool {
        URL(string: url)?.host()?.lowercased().hasSuffix(appHostSuffix) == true
    }

    /// 每个个人资料放一次文件夹（AppLibrary 读完收藏后调用）
    static func seedIfNeeded(_ library: AppLibrary) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: seededKey) else { return }
        defaults.set(true, forKey: seededKey)
        guard folderLocation(in: library.pages) == nil else { return }
        let folder = HomeItem.folder(AppFolder(name: L("我的应用"), apps: [WebApp(title: L("创建应用"), url: studio.absoluteString)]))
        var p = library.pages
        if p.isEmpty { p = [[]] }
        if let i = p.firstIndex(where: { $0.count < AppLibrary.capacity }) { p[i].append(folder) } else { p.append([folder]) }
        library.setPages(p)
    }

    private static func folderLocation(in pages: [[HomeItem]]) -> (page: Int, index: Int)? {
        for (i, page) in pages.enumerated() {
            for (j, item) in page.enumerated() {
                if case .folder(let f) = item, f.apps.contains(where: { isStudio($0.url) }) { return (i, j) }
            }
        }
        return nil
    }

    /// 拉 Studio 里的应用填进文件夹：回到首页时调用，30 秒内不重复
    @MainActor
    static func sync() {
        guard !syncing, Date().timeIntervalSince(lastSync) > 30, folderLocation(in: AppLibrary.shared.pages) != nil else { return }
        syncing = true
        lastSync = Date()
        let store = ProfileStore.shared.dataStore
        Task {
            defer { syncing = false }
            guard let sessions = await fetch(store: store), store === ProfileStore.shared.dataStore else { return }
            apply(sessions)
        }
    }

    @MainActor
    private static func fetch(store: WKWebsiteDataStore) async -> [Session]? {
        let host = studio.host() ?? ""
        let cookies = await store.httpCookieStore.allCookies().filter { c in
            let domain = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        guard !cookies.isEmpty else { return nil }
        var request = URLRequest(url: studio.appending(path: "api/sessions"), timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies)
        // 没登录 / 登录过期（401）时不动文件夹
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([String: [Session]].self, from: data)["sessions"] else { return nil }
        // 还没说过话的空会话不算应用
        return list.filter { $0.title?.isEmpty == false }
    }

    @MainActor
    private static func apply(_ sessions: [Session]) {
        let library = AppLibrary.shared
        var pages = library.pages
        guard let at = folderLocation(in: pages), case .folder(var folder) = pages[at.page][at.index] else { return }

        var icons = UserDefaults.standard.dictionary(forKey: iconsKey) as? [String: [String: Any]] ?? [:]
        let oldIcons = NSDictionary(dictionary: icons)
        let existing = Dictionary(folder.apps.filter { isMine($0.url) }.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        let mine = sessions.map { s -> WebApp in
            let url = URL(string: s.url).map { $0.absoluteString.hasSuffix("/") ? $0.absoluteString : $0.absoluteString + "/" } ?? s.url
            if let icon = s.icon { icons[url] = ["symbol": icon.symbol, "colors": icon.colors ?? []] }
            var app = existing[url] ?? WebApp(title: "", url: url)
            app.title = s.name.flatMap { $0.isEmpty || $0 == s.id ? nil : $0 } ?? s.title ?? s.id
            return app
        }
        // “创建应用”和用户自己拖进来的放在原处，Studio 的应用按服务器的顺序排在后面
        let others = folder.apps.filter { !isMine($0.url) }
        let apps = others + mine
        guard apps != folder.apps || !oldIcons.isEqual(to: icons) else { return }
        let removed = folder.apps.filter { app in isMine(app.url) && !mine.contains { $0.id == app.id } }
        folder.apps = apps
        pages[at.page][at.index] = .folder(folder)
        UserDefaults.standard.set(icons, forKey: iconsKey)
        library.setPages(pages)
        removed.forEach { AppIconStore.shared.remove($0.id) }
        AppIconStore.shared.invalidate()
    }

    /// 文件夹里的图标：“创建应用”是 Studio 的星球，Studio 的应用用它自己设的符号和颜色
    static func icon(for app: WebApp) -> UIImage? {
        if isStudio(app.url) { return studioIcon }
        guard isMine(app.url), let spec = (UserDefaults.standard.dictionary(forKey: iconsKey) as? [String: [String: Any]])?[app.url],
              let symbol = spec["symbol"] as? String else { return nil }
        let colors = (spec["colors"] as? [String] ?? []).compactMap(UIColor.init(hex:))
        return AppIconStore.symbolIcon(symbol, colors: colors.isEmpty ? [.systemIndigo, .systemPurple] : colors)
    }

    private static let studioIcon: UIImage = {
        let side = AppIconStore.side
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            let colors = [UIColor(red: 0.16, green: 0.12, blue: 0.32, alpha: 1), UIColor(red: 0.03, green: 0.03, blue: 0.08, alpha: 1)]
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors.map(\.cgColor) as CFArray, locations: nil)!
            let center = CGPoint(x: side / 2, y: side / 2)
            ctx.cgContext.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: side * 0.75,
                                             options: .drawsAfterEndLocation)
            guard let mark = UIImage(named: "AgentIcon") else { return }
            let w = side * 0.86, h = w * mark.size.height / mark.size.width
            mark.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
    }()
}
