import PhotosUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 局域网服务、剪贴板

extension Capabilities {
    static let lan: [Capability] = [
        Capability(name: "lan.start", permission: .lan,
                   summary: "在局域网开放这个小应用（端口 18766）：电脑浏览器打开返回的网址、输入配对码后就能用它的页面、后端和 /__aether/files/。"
                       + "第一次会弹窗确认；开它的页面关掉就停止，只在 Aether 开在前台时可用",
                   params: [Param("app", "string", "Agent 用：要开放的小应用 id"), Param("qr", "bool", "返回每个网址的二维码（data:image/png，扫码自带配对码）")]) { ctx in
            try await startLAN(ctx)
        },
        Capability(name: "lan.stop", permission: .lan, summary: "停止局域网开放") { ctx in
            if case .app(let app, _) = ctx.caller, LANServer.shared.app?.id != app.id { return false }
            LANServer.shared.stop()
            return true
        },
        Capability(name: "lan.status", permission: .lan,
                   summary: "局域网开放的状态：是否在运行、配对码、网址、最近连过来的设备",
                   params: [Param("qr", "bool", "返回每个网址的二维码")]) { ctx in
            if case .app(let app, _) = ctx.caller, let current = LANServer.shared.app, current.id != app.id {
                return ["running": false, "other": true]
            }
            return LANServer.shared.status(qr: ctx.args.bool("qr", default: false))
        },
        Capability(name: "lan.send", permission: .lan,
                   summary: "通过 WebSocket 发消息给连到 /__aether/ws 的设备（to 不给就广播）。连接、消息、断开会以 window 的 aetherlan 事件"
                       + "（type: ws.open / ws.message / ws.close，带 id）交给开服务的页面。返回发出的连接数",
                   params: [Param("data", "string", required: true, "消息（不是字符串时转成 JSON）"),
                            Param("to", "array", "连接 id（一个字符串或数组），不给就发给全部")]) { ctx in
            try requireOwn(ctx)
            let raw = ctx.args.raw["data"]
            let text: String
            if let s = raw as? String { text = s } else if let raw, JSONSerialization.isValidJSONObject([raw]),
                let data = try? JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed) {
                text = String(decoding: data, as: UTF8.self)
            } else { throw CapabilityError("data 要是字符串或 JSON") }
            let to = ctx.args.optString("to").map { [$0] } ?? (ctx.args.array("to") as? [String])
            return LANServer.shared.send(text, to: to)
        },
        Capability(name: "lan.close", permission: .lan, summary: "断开 WebSocket 连接（id 不给就断开全部）",
                   params: [Param("id", "string", "连接 id")]) { ctx in
            try requireOwn(ctx)
            LANServer.shared.closeSockets(ctx.args.optString("id").map { [$0] })
            return true
        },
        Capability(name: "lan.files", permission: .lan, summary: "/__aether/files/ 里的文件（名字、大小、修改时间、类型）",
                   params: [Param("app", "string", "Agent 用：小应用 id")]) { ctx in
            LANServer.listFiles(try lanApp(ctx).id)
        },
        Capability(name: "lan.pick", permission: .lan,
                   summary: "用系统的照片 / 文件选择器选文件，直接存进 /__aether/files/（不经过网页内存，大视频也行）。返回 [{name, original, size, type}]",
                   params: [Param("source", "string", "photos（默认）/ files"), Param("app", "string", "Agent 用：小应用 id")]) { ctx in
            let dir = LANServer.filesDirectory(try lanApp(ctx).id)
            let picked = await FilePicker.pick(ctx.args.optString("source") == "files" ? .files : .photos, host: ctx.host)
            return picked.compactMap { source -> [String: Any]? in
                let original = source.lastPathComponent
                let stored = String(UUID().uuidString.prefix(8)).lowercased() + "-" + original
                let target = dir.appendingPathComponent(stored)
                do { try FileManager.default.moveItem(at: source, to: target) } catch { return nil }
                let size = (try? target.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                let type = UTType(filenameExtension: target.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                return ["name": stored, "original": original, "size": size, "type": type]
            }
        },
        Capability(name: "lan.save", permission: .lan, summary: "弹出系统分享面板，把 /__aether/files/ 里的文件存到相册、文件 App 或发给别的 App",
                   params: [Param("name", "string", required: true, "文件名"), Param("app", "string", "Agent 用：小应用 id")]) { ctx in
            let name = try ctx.args.string("name")
            guard LANServer.fileName(LANServer.filesPath + name) != nil else { throw CapabilityError("文件名不合法：\(name)") }
            let file = LANServer.filesDirectory(try lanApp(ctx).id).appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { throw CapabilityError("没有这个文件：\(name)") }
            return await share(file, host: ctx.host)
        },
    ]

    private static func startLAN(_ ctx: CallContext) async throws -> Any? {
        switch ctx.caller {
        case .app(let app, let webView):
            try await LANServer.shared.start(app, owner: webView, host: ctx.host)
        case .agent:
            guard let app = MiniAppStore.shared.apps[try ctx.args.string("app")] else { throw CapabilityError("没有这个小应用") }
            try await LANServer.shared.start(app, owner: nil, host: ctx.host)
        }
        // 等监听就绪（最多 2 秒），返回的网址才连得上
        for _ in 0..<20 where !LANServer.shared.isRunning && LANServer.shared.error == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return LANServer.shared.status(qr: ctx.args.bool("qr", default: false))
    }

    /// 系统分享面板，返回用户是否完成了操作
    static func share(_ file: URL, host: BrowserHost) async -> Bool {
        var top = host.presenter
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let presenter = top
        return await withCheckedContinuation { continuation in
            let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            sheet.completionWithItemsHandler = { _, completed, _, _ in continuation.resume(returning: completed) }
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            presenter.present(sheet, animated: true)
        }
    }

    /// 小应用只能操作自己开的局域网服务
    private static func requireOwn(_ ctx: CallContext) throws {
        guard case .app(let app, _) = ctx.caller else { return }
        guard LANServer.shared.app?.id == app.id else { throw CapabilityError("先调用 lan.start") }
    }

    /// 小应用操作自己的文件；Agent 用参数 app 指定
    private static func lanApp(_ ctx: CallContext) throws -> MiniApp {
        switch ctx.caller {
        case .app(let app, _): return app
        case .agent:
            guard let app = MiniAppStore.shared.apps[try ctx.args.string("app")] else { throw CapabilityError("没有这个小应用") }
            return app
        }
    }

    static let clipboard: [Capability] = [
        Capability(name: "clipboard.read", permission: .storage, summary: "读剪贴板里的文字（系统会询问用户是否允许粘贴）") { _ in
            UIPasteboard.general.hasStrings ? UIPasteboard.general.string ?? NSNull() : NSNull()
        },
        Capability(name: "clipboard.write", permission: .storage, summary: "把文字写进剪贴板",
                   params: [Param("text", "string", required: true, "文字")]) { ctx in
            UIPasteboard.general.string = try ctx.args.string("text")
            return true
        },
    ]
}

/// 系统的照片 / 文件选择器：选中的文件先拷到临时目录，由调用方挪走
final class FilePicker: NSObject, PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
    enum Source { case photos, files }

    private var continuation: CheckedContinuation<[URL], Never>?
    private var retained: FilePicker?
    private let temp = FileManager.default.temporaryDirectory.appendingPathComponent("pick-\(UUID().uuidString)", isDirectory: true)

    static func pick(_ source: Source, host: BrowserHost) async -> [URL] {
        var top = host.presenter
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let presenter = top
        let picker = FilePicker()
        try? FileManager.default.createDirectory(at: picker.temp, withIntermediateDirectories: true)
        return await withCheckedContinuation { continuation in
            picker.continuation = continuation
            picker.retained = picker
            switch source {
            case .photos:
                var config = PHPickerConfiguration()
                config.selectionLimit = 0
                config.preferredAssetRepresentationMode = .current
                let controller = PHPickerViewController(configuration: config)
                controller.delegate = picker
                presenter.present(controller, animated: true)
            case .files:
                let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
                controller.allowsMultipleSelection = true
                controller.delegate = picker
                presenter.present(controller, animated: true)
            }
        }
    }

    private func finish(_ urls: [URL]) {
        continuation?.resume(returning: urls)
        continuation = nil
        retained = nil
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return finish([]) }
        let temp = temp
        Task {
            var urls: [URL] = []
            for result in results {
                if let url = await Self.copy(result.itemProvider, into: temp) { urls.append(url) }
            }
            finish(urls)
        }
    }

    /// 原图 / 原视频（HEIC、MOV 保持原样）
    private static func copy(_ provider: NSItemProvider, into dir: URL) async -> URL? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        guard let type = types.first(where: { $0.conforms(to: .movie) }) ?? types.first(where: { $0.conforms(to: .image) }) ?? types.first else { return nil }
        let base = provider.suggestedName ?? "file"
        let name = type.preferredFilenameExtension.map { base.hasSuffix("." + $0) ? base : base + "." + $0 } ?? base
        let target = dir.appendingPathComponent(name)
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url, (try? FileManager.default.copyItem(at: url, to: target)) != nil else { return continuation.resume(returning: nil) }
                continuation.resume(returning: target)
            }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish([])
    }
}
