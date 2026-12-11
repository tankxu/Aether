import Combine
import PhotosUI
import SwiftUI
import UIKit

struct AvatarImage: View {
    let profile: Profile
    var size: CGFloat
    @ObservedObject private var store = ProfileStore.shared

    var body: some View {
        let _ = store.photoRevision
        Image(uiImage: ProfileAvatar.image(for: profile, size: size))
            .resizable()
            .frame(width: size, height: size)
            .clipShape(Circle())
    }
}

/// 设置 → 个人资料：列表，点进去编辑
struct ProfilesView: View {
    var onSwitch: (UUID) -> Void
    /// 放在设置的导航栈里时不用自己的导航栈和“完成”
    var embedded = false

    @ObservedObject private var store = ProfileStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false

    var body: some View {
        if embedded {
            list
        } else {
            NavigationStack {
                list.toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button(L("完成")) { dismiss() } }
                }
            }
        }
    }

    private var list: some View {
        List {
            Section {
                ForEach(store.profiles) { profile in
                    NavigationLink {
                        ProfileEditView(original: profile, onSwitch: onSwitch)
                    } label: {
                        HStack(spacing: 12) {
                            AvatarImage(profile: profile, size: 40)
                            Text(profile.name)
                            Spacer()
                            if profile.id == store.currentID {
                                Text(L("正在使用")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } footer: {
                Text(L("每个个人资料有自己的登录状态、Cookie、标签页、历史记录和收藏，同一个网站可以在不同个人资料里登录不同的账号。广告过滤、翻译和下载所有个人资料共用。"))
            }
            Section {
                Button { creating = true } label: {
                    Label(L("新建个人资料"), systemImage: "person.crop.circle.badge.plus")
                }
            }
        }
        .navigationTitle(L("个人资料"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $creating) {
            NavigationStack { ProfileEditView(original: nil, onSwitch: onSwitch) }
        }
    }
}

/// 新建（original 为 nil）或编辑个人资料：名字、头像、切换、删除
struct ProfileEditView: View {
    let original: Profile?
    var onSwitch: (UUID) -> Void

    @ObservedObject private var store = ProfileStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var avatar: String
    /// 新建时先选好的照片，创建后再保存
    @State private var pendingPhoto: UIImage?
    @State private var pickerItem: PhotosPickerItem?
    @State private var confirmDelete = false

    init(original: Profile?, onSwitch: @escaping (UUID) -> Void) {
        self.original = original
        self.onSwitch = onSwitch
        _name = State(initialValue: original?.name ?? L("个人资料 %d", ProfileStore.shared.profiles.count + 1))
        _avatar = State(initialValue: original?.avatar ?? ProfileStore.shared.unusedAvatar)
    }

    /// 编辑时的实时数据（照片、名字改了会更新）
    private var profile: Profile? { original.flatMap { o in store.profiles.first { $0.id == o.id } } }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section {
                TextField(L("名字"), text: $name)
                    .onChange(of: name) {
                        guard var p = profile, !trimmedName.isEmpty else { return }
                        p.name = trimmedName
                        store.update(p)
                    }
            } header: {
                preview
                    .frame(width: 96, height: 96)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }

            Section(L("头像")) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: 12)], spacing: 12) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        photoCell
                    }
                    .buttonStyle(.plain)
                    ForEach(ProfileAvatar.presets, id: \.self) { preset in
                        Button { select(preset) } label: {
                            Image(uiImage: ProfileAvatar.preset(preset, size: 54))
                                .resizable()
                                .frame(width: 54, height: 54)
                                .overlay(selectionRing(avatar == preset))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
            }

            if let profile {
                if profile.id != store.currentID {
                    Section {
                        Button(L("切换到这个个人资料")) {
                            onSwitch(profile.id)
                            dismiss()
                        }
                    }
                }
                if !profile.isDefault {
                    Section {
                        Button(L("删除个人资料"), role: .destructive) { confirmDelete = true }
                            .disabled(profile.id == store.currentID)
                    } footer: {
                        if profile.id == store.currentID { Text(L("切换到其他个人资料后才能删除。")) }
                    }
                }
            }
        }
        .navigationTitle(original == nil ? L("新建个人资料") : L("编辑个人资料"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if original == nil {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("创建")) { create() }.disabled(trimmedName.isEmpty)
                }
            }
        }
        .onChange(of: pickerItem) {
            guard let item = pickerItem else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
                let square = ProfileAvatar.squareCrop(image)
                avatar = ProfileStore.photoAvatar
                if let profile { store.setPhoto(square, for: profile.id) } else { pendingPhoto = square }
                pickerItem = nil
            }
        }
        .confirmationDialog(L("删除“%@”？", profile?.name ?? ""), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(L("删除"), role: .destructive) {
                guard let id = profile?.id else { return }
                dismiss()
                Task { await store.delete(id) }
            }
        } message: {
            Text(L("这个个人资料的登录状态、网站数据、标签页、历史记录和收藏都会被删除，无法恢复。"))
        }
    }

    @ViewBuilder private var preview: some View {
        if avatar == ProfileStore.photoAvatar, let pendingPhoto {
            Image(uiImage: ProfileAvatar.circle(pendingPhoto, size: 96)).resizable()
        } else if avatar == ProfileStore.photoAvatar, let profile {
            AvatarImage(profile: profile, size: 96)
        } else {
            Image(uiImage: ProfileAvatar.preset(avatar, size: 96)).resizable()
        }
    }

    /// 第一格：上传照片（已经上传过就显示照片）
    @ViewBuilder private var photoCell: some View {
        let photo = pendingPhoto ?? original.flatMap { store.photo(for: $0.id) }
        ZStack {
            if let photo {
                Image(uiImage: ProfileAvatar.circle(photo, size: 54)).resizable()
                Image(systemName: "camera.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(.black.opacity(0.55), in: Circle())
                    .offset(x: 18, y: 18)
            } else {
                Circle().fill(Color(uiColor: .tertiarySystemFill))
                Image(systemName: "photo.badge.plus").font(.system(size: 20)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 54, height: 54)
        .overlay(selectionRing(avatar == ProfileStore.photoAvatar))
    }

    private func selectionRing(_ selected: Bool) -> some View {
        Circle()
            .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
            .padding(-5)
    }

    private func select(_ preset: String) {
        avatar = preset
        guard var p = profile else { return }
        p.avatar = preset
        store.update(p)
    }

    private func create() {
        let photo = avatar == ProfileStore.photoAvatar ? pendingPhoto : nil
        let profile = store.add(name: trimmedName, avatar: avatar == ProfileStore.photoAvatar && photo == nil ? store.unusedAvatar : avatar)
        if let photo { store.setPhoto(photo, for: profile.id) }
        onSwitch(profile.id)
        dismiss()
    }
}

/// 首页左上角的头像按钮：只有一个个人资料时只显示头像，多个时带上名字。点开是切换菜单
final class ProfileButton: UIButton {
    var onSwitch: ((UUID) -> Void)?
    /// true = 新建，false = 管理
    var onManage: ((Bool) -> Void)?

    private var subscription: AnyCancellable?

    init() {
        super.init(frame: .zero)
        showsMenuAsPrimaryAction = true
        accessibilityLabel = L("个人资料")
        subscription = ProfileStore.shared.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        let store = ProfileStore.shared
        let showName = store.profiles.count > 1
        var config: UIButton.Configuration
        if #available(iOS 26.0, *) {
            config = .glass()
        } else {
            config = .gray()
            config.background.visualEffect = UIBlurEffect(style: .systemChromeMaterial)
        }
        config.cornerStyle = .capsule
        config.image = ProfileAvatar.image(for: store.current, size: 34).withRenderingMode(.alwaysOriginal)
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 5, bottom: 5, trailing: showName ? 14 : 5)
        if showName {
            var title = AttributedString(store.current.name)
            title.font = .systemFont(ofSize: 15, weight: .semibold)
            config.attributedTitle = title
            config.imagePadding = 8
        }
        config.baseForegroundColor = .label
        configuration = config
        menu = Self.menu(onSwitch: { [weak self] in self?.onSwitch?($0) }, onManage: { [weak self] in self?.onManage?($0) })
    }

    static func menu(onSwitch: @escaping (UUID) -> Void, onManage: @escaping (Bool) -> Void) -> UIMenu {
        let store = ProfileStore.shared
        let profiles = store.profiles.map { profile in
            UIAction(title: profile.name, image: ProfileAvatar.image(for: profile, size: 28).withRenderingMode(.alwaysOriginal),
                     state: profile.id == store.currentID ? .on : .off) { _ in
                if profile.id != ProfileStore.shared.currentID { onSwitch(profile.id) }
            }
        }
        let manage = UIMenu(options: .displayInline, children: [
            UIAction(title: L("新建个人资料"), image: UIImage(systemName: "person.crop.circle.badge.plus")) { _ in onManage(true) },
            UIAction(title: L("管理个人资料"), image: UIImage(systemName: "person.2")) { _ in onManage(false) },
        ])
        return UIMenu(title: profiles.count > 1 ? L("切换个人资料") : "", children: profiles + [manage])
    }
}
