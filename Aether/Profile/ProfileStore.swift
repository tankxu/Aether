import UIKit
import WebKit

/// 个人资料（像 Chrome 的多用户）：各自独立的网站数据（登录状态、Cookie）、标签页、历史记录和收藏。
/// 广告过滤、翻译、下载等设置所有个人资料共用。
struct Profile: Codable, Identifiable, Hashable {
    static let defaultID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    var id: UUID
    var name: String
    /// 预设头像的名字（ProfileAvatar.presets），或 photo：用户上传的照片
    var avatar: String

    var isDefault: Bool { id == Self.defaultID }
    /// 本地文件和设置项的后缀：默认个人资料沿用原来的名字，升级前的数据就是它的
    var suffix: String { isDefault ? "" : "-" + id.uuidString }
}

final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()
    static let photoAvatar = "photo"

    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var currentID = Profile.defaultID
    /// 换了上传的照片：头像缓存要重画
    @Published private(set) var photoRevision = 0

    private static let listKey = "profiles.list"
    private static let currentKey = "profiles.current"
    private var stores: [UUID: WKWebsiteDataStore] = [:]

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.listKey), let saved = try? JSONDecoder().decode([Profile].self, from: data), !saved.isEmpty {
            profiles = saved
        } else {
            profiles = [Profile(id: Profile.defaultID, name: L("个人"), avatar: "saturn")]
        }
        if let s = defaults.string(forKey: Self.currentKey), let id = UUID(uuidString: s), profiles.contains(where: { $0.id == id }) {
            currentID = id
        } else {
            currentID = profiles[0].id
        }
    }

    var current: Profile { profiles.first { $0.id == currentID } ?? profiles[0] }

    /// 当前个人资料的网站数据存储（无痕另有内存存储）
    var dataStore: WKWebsiteDataStore { dataStore(for: current) }

    private func dataStore(for profile: Profile) -> WKWebsiteDataStore {
        if profile.isDefault { return .default() }
        if let store = stores[profile.id] { return store }
        let store = WKWebsiteDataStore(forIdentifier: profile.id)
        stores[profile.id] = store
        return store
    }

    /// 只改记录；关标签页、换收藏和历史由 BrowserViewController 负责
    func setCurrent(_ id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        currentID = id
        UserDefaults.standard.set(id.uuidString, forKey: Self.currentKey)
    }

    func add(name: String, avatar: String) -> Profile {
        let profile = Profile(id: UUID(), name: name, avatar: avatar)
        profiles.append(profile)
        save()
        return profile
    }

    func update(_ profile: Profile) {
        guard let i = profiles.firstIndex(where: { $0.id == profile.id }), profiles[i] != profile else { return }
        profiles[i] = profile
        save()
    }

    /// 删掉个人资料和它的全部数据（不能删默认的和正在用的）
    func delete(_ id: UUID) async {
        guard let profile = profiles.first(where: { $0.id == id }), !profile.isDefault, id != currentID else { return }
        profiles.removeAll { $0.id == id }
        save()
        TabManager.deleteSession(suffix: profile.suffix)
        HistoryStore.deleteData(suffix: profile.suffix)
        AppLibrary.deleteData(suffix: profile.suffix)
        SnapshotStore.deleteData(suffix: profile.suffix)
        try? FileManager.default.removeItem(at: Self.photoURL(id))
        stores[id] = nil
        do {
            try await WKWebsiteDataStore.remove(forIdentifier: id)
        } catch {
            // 还有网页在用（比如刚关掉的标签页还没释放）：至少把数据清空
            DebugLog.log("remove data store failed: \(error.localizedDescription)")
            await WKWebsiteDataStore(forIdentifier: id).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
    }

    /// 新建个人资料时默认用一个还没人用的头像
    var unusedAvatar: String {
        let used = Set(profiles.map(\.avatar))
        return ProfileAvatar.presets.first { !used.contains($0) } ?? ProfileAvatar.presets.randomElement()!
    }

    // MARK: - 上传的照片

    private static var photoDirectory: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ProfileAvatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func photoURL(_ id: UUID) -> URL { photoDirectory.appendingPathComponent(id.uuidString + ".jpg") }

    func photo(for id: UUID) -> UIImage? {
        (try? Data(contentsOf: Self.photoURL(id))).flatMap(UIImage.init(data:))
    }

    /// 照片已经裁成正方形（ProfileAvatar.squareCrop）
    func setPhoto(_ image: UIImage, for id: UUID) {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return }
        try? data.write(to: Self.photoURL(id), options: .atomic)
        photoRevision += 1
        if var profile = profiles.first(where: { $0.id == id }) {
            profile.avatar = Self.photoAvatar
            update(profile)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: Self.listKey) }
    }
}
