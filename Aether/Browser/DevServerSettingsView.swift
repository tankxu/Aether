import SwiftUI

/// 设置 → 开发者连接：Aether Studio 开关、局域网 MCP 服务、每个 Agent 的授权（令牌 + 能做什么）
struct DevServerSettingsView: View {
    @ObservedObject private var server = DevServer.shared
    @ObservedObject private var grants = DevGrants.shared
    @ObservedObject private var link = DeviceLink.shared
    @State private var lanEnabled = DevServer.shared.isEnabled
    @State private var editing: DevGrant?

    var body: some View {
        Form {
            Section {
                Toggle(L("允许 Aether Studio 在这台手机上开发"), isOn: Binding(
                    get: { grants.studio != nil },
                    set: { grants.setStudio($0) }))
                if let studio = grants.studio {
                    LabeledContent(L("连接"), value: linkStatus)
                    if !studio.apps.isEmpty {
                        LabeledContent(L("它做的小应用"), value: "\(studio.apps.count)")
                    }
                }
            } header: {
                Text("Aether Studio")
            } footer: {
                Text(L("打开后，在 Studio 里说想要的工具，需要手机能力（局域网互传、遥控器、剪贴板、相册）时它会直接在这台手机上做本地小应用并调试。它只能改自己新建的小应用，碰不到浏览记录和其他网页；小应用要用的权限仍然会弹窗问你。Aether 在前台时才能连接。"))
            }

            Section {
                ForEach(grants.grants.filter { !$0.isStudio }) { grant in
                    Button { editing = grant } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(grant.name).foregroundStyle(.primary)
                            Text(summary(grant)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Button(L("新建连接")) {
                    editing = grants.add(name: L("我的 Agent"), level: .apps, ownAppsOnly: false, remote: false)
                }
            } header: {
                Text(L("其他 Agent"))
            } footer: {
                Text(L("给电脑上的 Claude Code 等 Agent 用，每个连接一个令牌，可以随时删掉。"))
            }

            Section {
                Toggle(L("局域网直连"), isOn: $lanEnabled)
                    .onChange(of: lanEnabled) { _, on in server.isEnabled = on }
                if lanEnabled {
                    LabeledContent(L("状态"), value: server.isRunning ? L("运行中") : (server.error ?? L("启动中…")))
                    ForEach(server.addresses, id: \.self) { address in
                        LabeledContent(address.label) { Text(address.url).font(.footnote.monospaced()) }
                    }
                }
                if let call = server.lastCall {
                    LabeledContent(L("最近调用"), value: call)
                }
            } footer: {
                Text(L("同一个 Wi-Fi 或 Tailscale 里的电脑直接连手机，不经过服务器。打开期间屏幕不会自动锁定。"))
            }
        }
        .navigationTitle(L("开发者连接"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { grant in
            NavigationStack { GrantEditor(grant: grant, lanEnabled: lanEnabled) }
        }
    }

    private var linkStatus: String {
        switch link.state {
        case .off: L("未连接")
        case .connecting: L("连接中…")
        case .online: L("已连接")
        case .signedOut: L("先在 Aether 里打开 Studio 登录")
        case .failed(let e): e
        }
    }

    private func summary(_ g: DevGrant) -> String {
        var parts = [g.level.title]
        if g.remote { parts.append(L("可经服务器连接")) }
        if let used = g.lastUsed { parts.append(L("上次使用 %@", used.formatted(.relative(presentation: .named)))) }
        return parts.joined(separator: " · ")
    }
}

/// 一个连接的详情：名字、权限、令牌和连接命令
private struct GrantEditor: View {
    @State var grant: DevGrant
    let lanEnabled: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var showToken = false
    @State private var copied: String?
    @State private var confirmDelete = false

    var body: some View {
        Form {
            Section {
                TextField(L("名字"), text: $grant.name)
                Picker(L("权限"), selection: $grant.level) {
                    ForEach(DevGrant.Level.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if grant.level == .apps {
                    Toggle(L("只能改它自己新建的小应用"), isOn: $grant.ownAppsOnly)
                }
                Toggle(L("允许经 Aether 服务器连接"), isOn: $grant.remote)
            } footer: {
                Text(grant.level == .full
                     ? L("完全控制能读浏览记录、操作任何网页（包括已登录的网站）、改设置。只给你自己信任的 Agent。")
                     : L("能新建和调试小应用，网页操作只限这些小应用的标签页；小应用申请的权限仍然会弹窗问你。"))
            }

            Section {
                HStack {
                    Text(showToken ? grant.token : String(repeating: "•", count: 16))
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    Button(showToken ? L("隐藏") : L("显示")) { showToken.toggle() }
                        .buttonStyle(.borderless)
                }
                Button(copied == "token" ? L("已复制") : L("复制令牌")) { copy(grant.token, as: "token") }
                Button(L("重新生成令牌")) {
                    DevGrants.shared.regenerateToken(grant.id)
                    if let g = DevGrants.shared.grants.first(where: { $0.id == grant.id }) { grant.token = g.token }
                    copied = nil
                }
            } header: {
                Text(L("令牌"))
            } footer: {
                Text(L("请求头带上 Authorization: Bearer <令牌>。重新生成后旧令牌立即失效。"))
            }

            Section(L("Claude Code 命令")) {
                if grant.remote {
                    commandRow(L("经服务器（在哪都能连）"), url: DeviceLink.shared.remoteURL, key: "remote")
                }
                if lanEnabled {
                    ForEach(DevServer.shared.addresses, id: \.self) { address in
                        commandRow(address.label, url: address.url, key: address.ip)
                    }
                }
                if !grant.remote && !lanEnabled {
                    Text(L("打开“局域网直连”或“允许经 Aether 服务器连接”后显示")).foregroundStyle(.secondary)
                }
            }

            Section {
                Button(L("删除这个连接"), role: .destructive) { confirmDelete = true }
            }
        }
        .navigationTitle(grant.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(L("完成")) {
                    DevGrants.shared.update(grant)
                    dismiss()
                }
            }
        }
        .confirmationDialog(L("删除后用这个令牌的 Agent 就连不上了"), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(L("删除"), role: .destructive) {
                DevGrants.shared.remove(grant.id)
                dismiss()
            }
        }
    }

    private func commandRow(_ label: String, url: String, key: String) -> some View {
        Button { copy(DevServer.shared.claudeCommand(url, grant), as: key) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label).foregroundStyle(.primary)
                    Spacer()
                    Text(copied == key ? L("已复制命令") : L("复制")).font(.footnote).foregroundStyle(.tint)
                }
                Text(url).font(.footnote.monospaced()).foregroundStyle(.secondary)
            }
        }
    }

    private func copy(_ text: String, as key: String) {
        UIPasteboard.general.string = text
        copied = key
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
