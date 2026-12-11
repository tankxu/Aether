import Combine
import WebKit

protocol TabManagerDelegate: AnyObject {
    func tabManager(_ manager: TabManager, didCreate tab: Tab)
    func tabManager(_ manager: TabManager, didSelect tab: Tab?, previous: Tab?)
    func tabManager(_ manager: TabManager, didUpdate tab: Tab)
}

final class TabManager: ObservableObject {
    @Published private(set) var tabs: [Tab] = []
    @Published private(set) var selected: Tab?

    weak var delegate: TabManagerDelegate?
    private let environment: WebEnvironment

    /// 每个个人资料各存一份（默认个人资料没有后缀）
    private static var sessionKey: String { "session.tabs" + ProfileStore.shared.current.suffix }
    private static var selectedKey: String { "session.selected" + ProfileStore.shared.current.suffix }

    init(environment: WebEnvironment) {
        self.environment = environment
    }

    func tabs(incognito: Bool) -> [Tab] {
        tabs.filter { $0.isIncognito == incognito }
    }

    @discardableResult
    func open(
        url: URL?,
        incognito: Bool,
        configuration: WKWebViewConfiguration? = nil,
        after opener: Tab? = nil,
        select: Bool = true,
        lazyTitle: String? = nil,
        lazy: Bool = false
    ) -> Tab {
        let config = configuration ?? environment.makeConfiguration(incognito: incognito)
        let webView = environment.makeWebView(configuration: config)
        let tab = Tab(webView: webView, incognito: incognito, pendingURL: lazy ? url : nil, pendingTitle: lazyTitle)
        tab.onUpdate = { [weak self] tab in
            guard let self else { return }
            self.objectWillChange.send()
            self.delegate?.tabManager(self, didUpdate: tab)
        }

        if let opener, let index = tabs.firstIndex(of: opener) {
            // 从置顶标签页里打开的新页面不插进置顶区
            tabs.insert(tab, at: max(index + 1, pinnedEnd))
        } else {
            tabs.append(tab)
        }
        delegate?.tabManager(self, didCreate: tab)
        if let url, !lazy { tab.load(url) }
        if select { self.select(tab) }
        return tab
    }

    func select(_ tab: Tab) {
        guard tab !== selected else { return }
        let previous = selected
        selected = tab
        tab.activate()
        delegate?.tabManager(self, didSelect: tab, previous: previous)
    }

    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: index)

        if tab === selected {
            // 优先切到同模式的相邻标签页
            let sameMode = tabs.enumerated().filter { $0.element.isIncognito == tab.isIncognito }
            let next = sameMode.last(where: { $0.offset < index })?.element
                ?? sameMode.first?.element
                ?? tabs.last
            let previous = selected
            selected = nil
            if let next {
                select(next)
            } else {
                delegate?.tabManager(self, didSelect: nil, previous: previous)
            }
        }
        // 放在切换之后：正在全屏播放时，先让播放器正常退出
        tab.tearDown()

        if tab.isIncognito, tabs(incognito: true).isEmpty {
            environment.dropIncognitoStore()
        }
    }

    /// 关闭所有网页标签页（主页不算标签页，置顶的也保留）
    func closeAll(incognito: Bool) {
        tabs(incognito: incognito).filter { !$0.isBlank && !$0.isPinned }.forEach(close)
    }

    /// 置顶区的末尾（置顶标签页总在数组最前面）
    private var pinnedEnd: Int { tabs.firstIndex { !$0.isPinned } ?? tabs.count }

    /// 置顶放到置顶区末尾，取消置顶放回普通标签页的最前面
    func setPinned(_ tab: Tab, _ pinned: Bool) {
        guard tab.isPinned != pinned, let index = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: index)
        tab.isPinned = pinned
        tabs.insert(tab, at: pinnedEnd)
        if !tab.isIncognito { saveSession() }
    }

    // MARK: - 会话（只保存普通标签页）

    func saveSession() {
        let normal = tabs(incognito: false)
        let items: [[String: String]] = normal.compactMap { tab in
            guard let url = tab.url, !tab.isBlank else { return nil }
            var item = ["url": url.absoluteString, "title": tab.title]
            if tab.isPinned { item["pinned"] = "1" }
            return item
        }
        UserDefaults.standard.set(items, forKey: Self.sessionKey)
        SnapshotStore.prune(keeping: normal.compactMap { $0.isBlank ? nil : $0.url })
        let selectedIndex = selected.flatMap { s in normal.filter { !$0.isBlank }.firstIndex(of: s) } ?? -1
        UserDefaults.standard.set(selectedIndex, forKey: Self.selectedKey)
    }

    /// 切换个人资料：关掉当前个人资料的所有普通标签页（无痕的留着），调用前先 saveSession
    func unloadProfileTabs() {
        let closing = tabs(incognito: false)
        tabs.removeAll { !$0.isIncognito }
        if let previous = selected, !previous.isIncognito {
            selected = nil
            delegate?.tabManager(self, didSelect: nil, previous: previous)
        }
        closing.forEach { $0.tearDown() }
    }

    static func deleteSession(suffix: String) {
        UserDefaults.standard.removeObject(forKey: "session.tabs" + suffix)
        UserDefaults.standard.removeObject(forKey: "session.selected" + suffix)
    }

    /// select：选中上次的标签页（切换个人资料回到首页时不选，免得白白加载）
    func restoreSession(select: Bool = true) {
        let items = UserDefaults.standard.array(forKey: Self.sessionKey) as? [[String: String]] ?? []
        let selectedIndex = UserDefaults.standard.integer(forKey: Self.selectedKey)
        var restored: [Tab] = []
        for item in items {
            guard let s = item["url"], let url = URL(string: s) else { continue }
            let tab = open(url: url, incognito: false, select: false, lazyTitle: item["title"], lazy: true)
            tab.isPinned = item["pinned"] == "1"
            tab.snapshot = SnapshotStore.load(for: url)
            restored.append(tab)
        }
        guard select else { return }
        if restored.indices.contains(selectedIndex) {
            self.select(restored[selectedIndex])
        } else if let last = restored.last {
            self.select(last)
        }
    }
}
