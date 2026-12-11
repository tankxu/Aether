import CoreBluetooth
import CryptoKit
import SwiftUI
import WebKit

/// 网页蓝牙的原生一侧，配合 aether-bluetooth.js 提供标准的 Web Bluetooth（navigator.bluetooth）。
/// 规则和 Chrome 一样：
///   · requestDevice 弹出原生的设备列表，用户选中的设备才对这个网站开放（记住，getDevices 能拿回来，forget 撤销）
///   · 只能访问请求时 filters.services / optionalServices 里列过的服务
///   · 只在主框架、安全上下文（https、localhost）和小应用（aether-app://）里可用
/// 一个设备可以被几个页面同时用：按页面计数，最后一个页面断开或离开时才真正断开。
final class WebBluetooth: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = WebBluetooth()
    static let messageName = "aetherBluetooth"

    private static let script: WKUserScript? = {
        guard let url = Bundle.main.url(forResource: "aether-bluetooth", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }()

    var scripts: [WKUserScript] { Self.script.map { [$0] } ?? [] }

    func register(_ controller: WKUserContentController) {
        controller.addScriptMessageHandler(WeakReplyHandler(self), contentWorld: .page, name: Self.messageName)
    }

    /// 抛给网页的错误：name 是 DOMException 的名字（NotFoundError、SecurityError…）
    struct Failure: Error {
        let name: String
        let message: String
        init(_ name: String, _ message: String) { self.name = name; self.message = message }
    }

    // MARK: - 状态

    /// 创建时 iOS 才会弹蓝牙权限，所以等网页真的要用时再建
    private var central: CBCentralManager?
    private var stateWaiters: [CheckedContinuation<Void, Never>] = []

    /// 一台连着（或正在连）的外设
    private final class Link {
        let peripheral: CBPeripheral
        /// 用着它的页面
        var pages: Set<ObjectIdentifier> = []
        var connecting: [CheckedContinuation<Void, Error>] = []
        var servicesFound = false
        var serviceWaiters: [CheckedContinuation<Void, Error>] = []
        var characteristicWaiters: [ObjectIdentifier: [CheckedContinuation<Void, Error>]] = [:]
        var reads: [ObjectIdentifier: [CheckedContinuation<Data, Error>]] = [:]
        var writes: [ObjectIdentifier: [CheckedContinuation<Void, Error>]] = [:]
        var notifyWaiters: [ObjectIdentifier: [CheckedContinuation<Void, Error>]] = [:]
        var readyToSend: [CheckedContinuation<Void, Never>] = []
        init(_ peripheral: CBPeripheral) { self.peripheral = peripheral }
    }
    private var links: [UUID: Link] = [:]

    /// 一个页面（一次文档加载）的状态
    private final class Page {
        weak var webView: WKWebView?
        let origin: String
        /// 句柄 → 服务 / 特征（网页只拿句柄，不直接接触 CoreBluetooth 对象）
        var services: [Int: CBService] = [:]
        var characteristics: [Int: CBCharacteristic] = [:]
        var handles: [ObjectIdentifier: Int] = [:]
        var notifying: Set<Int> = []
        var devices: Set<UUID> = []
        var pending: [[String: Any]] = []
        var flushScheduled = false
        init(webView: WKWebView, origin: String) { self.webView = webView; self.origin = origin }
    }
    private var pages: [ObjectIdentifier: Page] = [:]
    private var nextHandle = 1

    private var chooser: BluetoothChooser?

    // MARK: - 网站记住的设备

    /// 授权给某个网站的设备。id 是按网站算出来的，不同网站看到的 id 不同，也不暴露系统的设备标识
    private struct Grant: Codable {
        var id: String
        var peripheral: UUID
        var name: String?
        var services: Set<String>
    }
    private static let grantsKey = "webBluetooth.grants"
    private lazy var grants: [String: [Grant]] = {
        guard let data = UserDefaults.standard.data(forKey: Self.grantsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: [Grant]].self, from: data)) ?? [:]
    }()

    private func saveGrants() {
        if let data = try? JSONEncoder().encode(grants) { UserDefaults.standard.set(data, forKey: Self.grantsKey) }
    }

    private func grant(_ origin: String, _ id: String) throws -> Grant {
        guard let g = grants[origin]?.first(where: { $0.id == id }) else {
            throw Failure("NotFoundError", "这个网站没有被允许使用这个设备，重新用 requestDevice() 选择")
        }
        return g
    }

    private static func deviceID(origin: String, peripheral: UUID) -> String {
        let digest = SHA256.hash(data: Data((origin + "|" + peripheral.uuidString).utf8))
        return Data(digest.prefix(16)).base64EncodedString()
    }

    // MARK: - 消息

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        let o = message.frameInfo.securityOrigin
        let local = o.protocol == "http" && ["localhost", "127.0.0.1", "::1"].contains(o.host)
        guard message.frameInfo.isMainFrame, o.protocol == "https" || o.protocol == MiniAppStore.scheme || local,
              let webView = message.webView, let body = message.body as? [String: Any], let type = body["type"] as? String
        else { return (nil, "SecurityError: 这个页面不能使用蓝牙") }
        let origin = o.port == 0 ? "\(o.protocol)://\(o.host)" : "\(o.protocol)://\(o.host):\(o.port)"
        prune()
        let page = page(for: webView, origin: origin)
        do {
            return (try await handle(type, body, page: page, webView: webView) ?? NSNull(), nil)
        } catch let f as Failure {
            return (nil, "\(f.name): \(f.message)")
        } catch {
            return (nil, "NetworkError: \(error.localizedDescription)")
        }
    }

    private func handle(_ type: String, _ body: [String: Any], page: Page, webView: WKWebView) async throws -> Any? {
        func str(_ k: String) throws -> String {
            guard let s = body[k] as? String else { throw Failure("TypeError", "缺少 \(k)") }
            return s
        }
        func handle(_ k: String) throws -> Int {
            guard let n = body[k] as? NSNumber else { throw Failure("TypeError", "缺少 \(k)") }
            return n.intValue
        }
        switch type {
        case "reset":
            release(page)
            pages[ObjectIdentifier(webView)] = Page(webView: webView, origin: page.origin)
            return nil
        case "availability":
            return central?.state != .unsupported
        case "devices":
            return (grants[page.origin] ?? []).map { ["id": $0.id, "name": $0.name as Any] }
        case "forget":
            let g = try grant(page.origin, try str("device"))
            disconnect(page, g.peripheral)
            grants[page.origin]?.removeAll { $0.id == g.id }
            saveGrants()
            return nil
        case "request":
            return try await request(body, page: page, webView: webView)
        case "connect":
            let g = try grant(page.origin, try str("device"))
            try await connect(page, g)
            return nil
        case "disconnect":
            let g = try grant(page.origin, try str("device"))
            disconnect(page, g.peripheral)
            return nil
        case "services":
            let g = try grant(page.origin, try str("device"))
            return try await services(page, g, uuid: body["uuid"] as? String, single: body["single"] as? Bool ?? false)
        case "characteristics":
            let g = try grant(page.origin, try str("device"))
            return try await characteristics(page, g, service: try handle("service"), uuid: body["uuid"] as? String,
                                             single: body["single"] as? Bool ?? false)
        case "read":
            let (link, c) = try characteristic(page, try str("device"), try handle("characteristic"))
            guard c.properties.contains(.read) else { throw Failure("NotSupportedError", "这个特征不支持读") }
            let data: Data = try await withCheckedThrowingContinuation { k in
                link.reads[ObjectIdentifier(c), default: []].append(k)
                link.peripheral.readValue(for: c)
            }
            return data.base64EncodedString()
        case "write":
            let (link, c) = try characteristic(page, try str("device"), try handle("characteristic"))
            guard let data = Data(base64Encoded: try str("value")) else { throw Failure("TypeError", "value 不是有效的数据") }
            try await write(link, c, data, withResponse: (body["mode"] as? String) == "response")
            return nil
        case "notify":
            let h = try handle("characteristic")
            let (link, c) = try characteristic(page, try str("device"), h)
            let on = body["on"] as? Bool ?? true
            if on {
                guard c.properties.contains(.notify) || c.properties.contains(.indicate) else {
                    throw Failure("NotSupportedError", "这个特征不支持通知（notify / indicate）")
                }
                page.notifying.insert(h)
            } else {
                page.notifying.remove(h)
                // 还有别的页面在听就不关
                if pages.values.contains(where: { p in p.notifying.contains { p.characteristics[$0] === c } }) { return nil }
            }
            if c.isNotifying == on { return nil }
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                link.notifyWaiters[ObjectIdentifier(c), default: []].append(k)
                link.peripheral.setNotifyValue(on, for: c)
            }
            return nil
        default:
            throw Failure("NotSupportedError", "不支持 \(type)")
        }
    }

    // MARK: - 页面

    private func page(for webView: WKWebView, origin: String) -> Page {
        let key = ObjectIdentifier(webView)
        if let p = pages[key], p.origin == origin { return p }
        // 同一个标签页换了网站：旧网站的连接全部放掉
        if let old = pages[key] { release(old) }
        let p = Page(webView: webView, origin: origin)
        pages[key] = p
        return p
    }

    /// 标签页关掉了：放掉它的连接
    private func prune() {
        for (key, page) in pages where page.webView == nil {
            release(page)
            pages[key] = nil
        }
    }

    private func release(_ page: Page) {
        for id in page.devices { disconnect(page, id) }
    }

    private func disconnect(_ page: Page, _ id: UUID) {
        page.devices.remove(id)
        for (h, c) in page.characteristics where c.service?.peripheral?.identifier == id {
            page.characteristics[h] = nil
            page.notifying.remove(h)
        }
        for (h, s) in page.services where s.peripheral?.identifier == id { page.services[h] = nil }
        guard let link = links[id] else { return }
        link.pages.remove(ObjectIdentifier(page))
        if link.pages.isEmpty, let central {
            central.cancelPeripheralConnection(link.peripheral)
        }
    }

    private func handle(for object: AnyObject, in page: Page) -> Int {
        if let h = page.handles[ObjectIdentifier(object)] { return h }
        let h = nextHandle
        nextHandle += 1
        page.handles[ObjectIdentifier(object)] = h
        return h
    }

    private func emit(_ page: Page, _ event: [String: Any]) {
        page.pending.append(event)
        guard !page.flushScheduled else { return }
        page.flushScheduled = true
        // 通知可能一秒几百条：攒到这一轮主线程结束再一次交给网页
        DispatchQueue.main.async { [weak page] in
            guard let page else { return }
            page.flushScheduled = false
            let events = page.pending
            page.pending = []
            page.webView?.callAsyncJavaScript("window.__aetherBluetoothEvent?.(e)", arguments: ["e": events], in: nil, in: .page)
        }
    }

    // MARK: - 蓝牙开关

    private func ready() async throws -> CBCentralManager {
        let central = self.central ?? {
            let c = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            self.central = c
            return c
        }()
        if central.state == .unknown || central.state == .resetting {
            await withCheckedContinuation { stateWaiters.append($0) }
        }
        switch central.state {
        case .poweredOn: return central
        case .unauthorized:
            throw Failure("NotAllowedError", "Aether 没有蓝牙权限：到系统设置 → Aether 里打开蓝牙")
        case .poweredOff:
            throw Failure("NotFoundError", "蓝牙已关闭：在控制中心打开蓝牙")
        default:
            throw Failure("NotFoundError", "这台设备不支持蓝牙")
        }
    }

    // MARK: - 选择设备

    private func request(_ body: [String: Any], page: Page, webView: WKWebView) async throws -> Any? {
        let central = try await ready()
        let filters = (body["filters"] as? [[String: Any]])?.map(Filter.init) ?? []
        let exclusions = (body["exclusionFilters"] as? [[String: Any]])?.map(Filter.init) ?? []
        let optional = Set((body["optionalServices"] as? [String] ?? []).map { $0.lowercased() })
        let all = body["acceptAllDevices"] as? Bool ?? false
        guard all || !filters.isEmpty else { throw Failure("TypeError", "需要 filters 或 acceptAllDevices") }
        guard chooser == nil else { throw Failure("InvalidStateError", "已经有一个设备选择框开着") }
        guard let presenter = Self.presenter(for: webView) else { throw Failure("InvalidStateError", "页面不在前台") }

        let site = siteName(page.origin)
        let model = BluetoothChooser(central: central, site: site, filters: all ? [] : filters, exclusions: exclusions)
        chooser = model
        defer { chooser = nil }
        guard let picked = await model.present(from: presenter) else {
            throw Failure("NotFoundError", "User cancelled the requestDevice() chooser.")
        }

        let services = Set(filters.flatMap(\.services)).union(optional)
        let (peripheral, name) = picked
        let id = Self.deviceID(origin: page.origin, peripheral: peripheral)
        var list = grants[page.origin] ?? []
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].services.formUnion(services)
            list[i].name = name ?? list[i].name
        } else {
            list.append(Grant(id: id, peripheral: peripheral, name: name, services: services))
        }
        grants[page.origin] = list
        saveGrants()
        return ["id": id, "name": name as Any]
    }

    private func siteName(_ origin: String) -> String {
        guard let url = URL(string: origin), let host = url.host() else { return origin }
        if url.scheme == MiniAppStore.scheme { return MiniAppStore.shared.apps[host]?.name ?? host }
        return host
    }

    static func presenter(for view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let r = responder, !(r is UIViewController) { responder = r.next }
        var top = responder as? UIViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    // MARK: - 连接

    private func connect(_ page: Page, _ grant: Grant) async throws {
        let central = try await ready()
        let link: Link
        if let existing = links[grant.peripheral] {
            link = existing
        } else {
            guard let p = central.retrievePeripherals(withIdentifiers: [grant.peripheral]).first else {
                throw Failure("NetworkError", "找不到这个设备：可能已经从系统里移除，重新用 requestDevice() 选择")
            }
            p.delegate = self
            link = Link(p)
            links[grant.peripheral] = link
        }
        link.pages.insert(ObjectIdentifier(page))
        page.devices.insert(grant.peripheral)
        if link.peripheral.state == .connected { return }
        if link.peripheral.state != .connecting { central.connect(link.peripheral) }
        do {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                link.connecting.append(k)
                // CoreBluetooth 的 connect 不会超时，设备不在附近会一直等
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak link] in
                    guard let self, let link, link.peripheral.state != .connected, !link.connecting.isEmpty else { return }
                    self.fail(link, Failure("NetworkError", "连接超时：设备不在附近、没开机，或者正被别的 App 连着"))
                    self.central?.cancelPeripheralConnection(link.peripheral)
                }
            }
        } catch {
            page.devices.remove(grant.peripheral)
            link.pages.remove(ObjectIdentifier(page))
            throw error
        }
    }

    private func connectedLink(_ page: Page, _ id: UUID) throws -> Link {
        guard page.devices.contains(id), let link = links[id], link.peripheral.state == .connected else {
            throw Failure("NetworkError", "GATT 服务器没有连接，先调用 device.gatt.connect()")
        }
        return link
    }

    private func services(_ page: Page, _ grant: Grant, uuid: String?, single: Bool) async throws -> [[String: Any]] {
        let link = try connectedLink(page, grant.peripheral)
        if let uuid, !grant.services.contains(uuid) {
            throw Failure("SecurityError", "没有权限访问服务 \(uuid)：请求设备时把它加进 filters 的 services 或 optionalServices")
        }
        guard !grant.services.isEmpty else {
            throw Failure("SecurityError", "这个网站没有被允许访问任何服务：请求设备时在 optionalServices 里列出要用的服务")
        }
        if !link.servicesFound {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                let first = link.serviceWaiters.isEmpty
                link.serviceWaiters.append(k)
                if first { link.peripheral.discoverServices(grant.services.map(Self.cbuuid)) }
            }
        }
        let found = (link.peripheral.services ?? []).filter { s in
            let u = Self.canonical(s.uuid)
            return grant.services.contains(u) && (uuid == nil || u == uuid)
        }
        if found.isEmpty {
            throw Failure("NotFoundError", uuid.map { "设备上没有服务 \($0)" } ?? "设备上没有允许访问的服务")
        }
        return (single ? [found[0]] : found).map { s in
            let h = handle(for: s, in: page)
            page.services[h] = s
            return ["uuid": Self.canonical(s.uuid), "handle": h]
        }
    }

    private func characteristics(_ page: Page, _ grant: Grant, service h: Int, uuid: String?, single: Bool) async throws -> [[String: Any]] {
        let link = try connectedLink(page, grant.peripheral)
        guard let service = page.services[h], service.peripheral === link.peripheral else {
            throw Failure("InvalidStateError", "服务已失效，重新获取")
        }
        if service.characteristics == nil {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                let key = ObjectIdentifier(service)
                let first = link.characteristicWaiters[key, default: []].isEmpty
                link.characteristicWaiters[key, default: []].append(k)
                if first { link.peripheral.discoverCharacteristics(nil, for: service) }
            }
        }
        let found = (service.characteristics ?? []).filter { uuid == nil || Self.canonical($0.uuid) == uuid }
        if found.isEmpty {
            throw Failure("NotFoundError", uuid.map { "服务里没有特征 \($0)" } ?? "服务里没有特征")
        }
        return (single ? [found[0]] : found).map { c in
            let h = handle(for: c, in: page)
            page.characteristics[h] = c
            let p = c.properties
            return ["uuid": Self.canonical(c.uuid), "handle": h, "properties": [
                "broadcast": p.contains(.broadcast), "read": p.contains(.read),
                "writeWithoutResponse": p.contains(.writeWithoutResponse), "write": p.contains(.write),
                "notify": p.contains(.notify), "indicate": p.contains(.indicate),
                "authenticatedSignedWrites": p.contains(.authenticatedSignedWrites),
                "reliableWrite": p.contains(.extendedProperties), "writableAuxiliaries": false,
            ]]
        }
    }

    private func characteristic(_ page: Page, _ device: String, _ h: Int) throws -> (Link, CBCharacteristic) {
        let g = try grant(page.origin, device)
        let link = try connectedLink(page, g.peripheral)
        guard let c = page.characteristics[h], c.service?.peripheral === link.peripheral else {
            throw Failure("InvalidStateError", "特征已失效，重新获取")
        }
        return (link, c)
    }

    private func write(_ link: Link, _ c: CBCharacteristic, _ data: Data, withResponse: Bool) async throws {
        let p = link.peripheral
        if withResponse {
            guard c.properties.contains(.write) else { throw Failure("NotSupportedError", "这个特征不支持带回复的写入") }
            guard data.count <= 512 else { throw Failure("InvalidModificationError", "一次最多写 512 字节") }
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                link.writes[ObjectIdentifier(c), default: []].append(k)
                p.writeValue(data, for: c, type: .withResponse)
            }
        } else {
            guard c.properties.contains(.writeWithoutResponse) else {
                throw Failure("NotSupportedError", "这个特征不支持不带回复的写入")
            }
            let max = p.maximumWriteValueLength(for: .withoutResponse)
            guard data.count <= max else {
                // CoreBluetooth 超长会悄悄截断，直接报错，调试硬件时好查
                throw Failure("InvalidModificationError", "不带回复的写入一次最多 \(max) 字节（当前 MTU），这次是 \(data.count) 字节，请分包")
            }
            // 发送队列满了先等一等，否则 CoreBluetooth 会直接丢包
            while !p.canSendWriteWithoutResponse && p.state == .connected {
                await withCheckedContinuation { link.readyToSend.append($0) }
            }
            guard p.state == .connected else { throw Failure("NetworkError", "设备已断开") }
            p.writeValue(data, for: c, type: .withoutResponse)
        }
    }

    /// 断开、连接失败：所有在等的操作一起失败
    private func fail(_ link: Link, _ error: Error) {
        link.connecting.forEach { $0.resume(throwing: error) }
        link.connecting = []
        link.serviceWaiters.forEach { $0.resume(throwing: error) }
        link.serviceWaiters = []
        for list in link.characteristicWaiters.values { list.forEach { $0.resume(throwing: error) } }
        link.characteristicWaiters = [:]
        for list in link.reads.values { list.forEach { $0.resume(throwing: error) } }
        link.reads = [:]
        for list in link.writes.values { list.forEach { $0.resume(throwing: error) } }
        link.writes = [:]
        for list in link.notifyWaiters.values { list.forEach { $0.resume(throwing: error) } }
        link.notifyWaiters = [:]
        link.readyToSend.forEach { $0.resume() }
        link.readyToSend = []
    }

    // MARK: - UUID

    /// 网页统一用小写的 128 位 UUID
    static func canonical(_ uuid: CBUUID) -> String {
        let hex = uuid.data.map { String(format: "%02x", $0) }.joined()
        switch uuid.data.count {
        case 2: return "0000\(hex)-0000-1000-8000-00805f9b34fb"
        case 4: return "\(hex)-0000-1000-8000-00805f9b34fb"
        default: return uuid.uuidString.lowercased()
        }
    }

    /// 标准基址的 UUID 转回 16 / 32 位短号，CoreBluetooth 才认得是同一个
    static func cbuuid(_ s: String) -> CBUUID {
        let base = "-0000-1000-8000-00805f9b34fb"
        if s.hasSuffix(base) {
            let head = String(s.prefix(8))
            return CBUUID(string: head.hasPrefix("0000") ? String(head.dropFirst(4)) : head)
        }
        return CBUUID(string: s)
    }

    /// requestDevice 的一条过滤条件
    struct Filter {
        var services: [String] = []
        var name: String?
        var namePrefix: String?
        var companies: [Int] = []

        init(_ raw: [String: Any]) {
            services = (raw["services"] as? [String] ?? []).map { $0.lowercased() }
            name = raw["name"] as? String
            namePrefix = raw["namePrefix"] as? String
            companies = (raw["manufacturerData"] as? [[String: Any]] ?? []).compactMap { ($0["companyIdentifier"] as? NSNumber)?.intValue }
        }

        func matches(name deviceName: String?, services advertised: Set<String>, companies advertisedCompanies: Set<Int>) -> Bool {
            if !services.allSatisfy(advertised.contains) { return false }
            if let name, deviceName != name { return false }
            if let namePrefix, !(deviceName ?? "").hasPrefix(namePrefix) { return false }
            if !companies.allSatisfy(advertisedCompanies.contains) { return false }
            return true
        }
    }
}

// MARK: - CoreBluetooth 回调（主队列）

extension WebBluetooth: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let waiters = stateWaiters
        stateWaiters = []
        waiters.forEach { $0.resume() }
        chooser?.stateChanged()
        let available = central.state != .unsupported
        for page in pages.values { emit(page, ["type": "availability", "value": available]) }
        if central.state != .poweredOn {
            for link in links.values { fail(link, Failure("NetworkError", "蓝牙已关闭")) }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        chooser?.discovered(peripheral, advertisement: advertisementData, rssi: rssi.intValue)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let link = links[peripheral.identifier] else { return }
        link.servicesFound = false
        let waiters = link.connecting
        link.connecting = []
        waiters.forEach { $0.resume() }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard let link = links[peripheral.identifier] else { return }
        fail(link, Failure("NetworkError", "连接失败：\(error?.localizedDescription ?? "未知原因")"))
        links[peripheral.identifier] = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        guard let link = links.removeValue(forKey: id) else { return }
        fail(link, Failure("NetworkError", "设备已断开"))
        for page in pages.values where page.devices.contains(id) {
            disconnect(page, id)
            if let g = grants[page.origin]?.first(where: { $0.peripheral == id }) {
                emit(page, ["type": "disconnected", "device": g.id])
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let link = links[peripheral.identifier] else { return }
        let waiters = link.serviceWaiters
        link.serviceWaiters = []
        if let error {
            waiters.forEach { $0.resume(throwing: Failure("NetworkError", "获取服务失败：\(error.localizedDescription)")) }
        } else {
            link.servicesFound = true
            waiters.forEach { $0.resume() }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let link = links[peripheral.identifier] else { return }
        let waiters = link.characteristicWaiters.removeValue(forKey: ObjectIdentifier(service)) ?? []
        if let error {
            waiters.forEach { $0.resume(throwing: Failure("NetworkError", "获取特征失败：\(error.localizedDescription)")) }
        } else {
            waiters.forEach { $0.resume() }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = links[peripheral.identifier] else { return }
        let key = ObjectIdentifier(characteristic)
        let value = characteristic.value ?? Data()
        // 正在 readValue 的先拿到结果（读的回复和通知走同一个回调）
        if var list = link.reads[key], !list.isEmpty {
            let k = list.removeFirst()
            link.reads[key] = list
            if let error {
                k.resume(throwing: Failure("NetworkError", "读取失败：\(error.localizedDescription)"))
            } else {
                k.resume(returning: value)
            }
            if !characteristic.isNotifying { return }
        }
        guard error == nil else { return }
        let encoded = value.base64EncodedString()
        for page in pages.values {
            guard let h = page.handles[key], page.notifying.contains(h) else { continue }
            emit(page, ["type": "value", "characteristic": h, "value": encoded])
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = links[peripheral.identifier], var list = link.writes[ObjectIdentifier(characteristic)], !list.isEmpty else { return }
        let k = list.removeFirst()
        link.writes[ObjectIdentifier(characteristic)] = list
        if let error {
            k.resume(throwing: Failure("NetworkError", "写入失败：\(error.localizedDescription)"))
        } else {
            k.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = links[peripheral.identifier] else { return }
        let waiters = link.notifyWaiters.removeValue(forKey: ObjectIdentifier(characteristic)) ?? []
        if let error {
            waiters.forEach { $0.resume(throwing: Failure("NetworkError", "开关通知失败：\(error.localizedDescription)")) }
        } else {
            waiters.forEach { $0.resume() }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let link = links[peripheral.identifier] else { return }
        let waiters = link.readyToSend
        link.readyToSend = []
        waiters.forEach { $0.resume() }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        links[peripheral.identifier]?.servicesFound = false
    }
}

// MARK: - 设备选择框

/// requestDevice 弹出的设备列表：边扫描边刷新，选中一个就返回
final class BluetoothChooser: ObservableObject {
    struct Found: Identifiable {
        let peripheral: CBPeripheral
        var name: String?
        var rssi: Int
        /// 已经连在这台手机上（不再广播，扫描扫不到，从系统里取回来的）
        var connected: Bool
        var id: UUID { peripheral.identifier }
    }

    @Published private(set) var found: [Found] = []
    @Published private(set) var state: CBManagerState
    let site: String
    let acceptsAll: Bool

    private let central: CBCentralManager
    private let filters: [WebBluetooth.Filter]
    private let exclusions: [WebBluetooth.Filter]
    /// 选中的设备（系统标识和名字）
    private var done: CheckedContinuation<(UUID, String?)?, Never>?
    private weak var sheet: UIViewController?

    init(central: CBCentralManager, site: String, filters: [WebBluetooth.Filter], exclusions: [WebBluetooth.Filter]) {
        self.central = central
        self.site = site
        self.filters = filters
        self.exclusions = exclusions
        self.acceptsAll = filters.isEmpty
        self.state = central.state
    }

    func present(from presenter: UIViewController) async -> (UUID, String?)? {
        await withCheckedContinuation { k in
            done = k
            let host = UIHostingController(rootView: BluetoothChooserView(model: self))
            host.presentationController?.delegate = dismissWatcher
            if let sheet = host.sheetPresentationController {
                sheet.detents = [.medium(), .large()]
                sheet.prefersGrabberVisible = true
            }
            self.sheet = host
            presenter.present(host, animated: true)
            startScan()
        }
    }

    private lazy var dismissWatcher = DismissWatcher { [weak self] in self?.finish(nil) }

    func pick(_ f: Found) {
        finish((f.id, f.name))
    }

    func cancel() {
        finish(nil)
    }

    private func finish(_ p: (UUID, String?)?) {
        guard let k = done else { return }
        done = nil
        if central.isScanning { central.stopScan() }
        if let sheet, sheet.presentingViewController != nil, !sheet.isBeingDismissed { sheet.dismiss(animated: true) }
        k.resume(returning: p)
    }

    func stateChanged() {
        state = central.state
        if state == .poweredOn, done != nil { startScan() }
    }

    private func startScan() {
        guard central.state == .poweredOn else { return }
        // 每条过滤都限定了服务时，按服务扫描（iOS 推荐这么做）；否则全扫
        let byService = !filters.isEmpty && filters.allSatisfy { !$0.services.isEmpty }
        let services = byService ? Array(Set(filters.flatMap(\.services))).map(WebBluetooth.cbuuid) : nil
        central.scanForPeripherals(withServices: services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        // 已经连在手机上的设备不再广播：按服务从系统里取回来（比如手环正被官方 App 连着）
        if let services {
            for p in central.retrieveConnectedPeripherals(withServices: services) {
                let advertised = Set(services.map(WebBluetooth.canonical))
                guard filters.contains(where: { $0.companies.isEmpty && $0.matches(name: p.name, services: advertised, companies: []) }) else { continue }
                upsert(p, name: p.name, rssi: 0, connected: true)
            }
        }
    }

    func discovered(_ p: CBPeripheral, advertisement: [String: Any], rssi: Int) {
        guard done != nil, rssi < 0 else { return }
        let name = advertisement[CBAdvertisementDataLocalNameKey] as? String ?? p.name
        let uuids = (advertisement[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (advertisement[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let services = Set(uuids.map(WebBluetooth.canonical))
        var companies: Set<Int> = []
        if let m = advertisement[CBAdvertisementDataManufacturerDataKey] as? Data, m.count >= 2 {
            companies.insert(Int(m[m.startIndex]) | Int(m[m.startIndex + 1]) << 8)
        }
        if !acceptsAll, !filters.contains(where: { $0.matches(name: name, services: services, companies: companies) }) { return }
        if exclusions.contains(where: { $0.matches(name: name, services: services, companies: companies) }) { return }
        upsert(p, name: name, rssi: rssi, connected: false)
    }

    private func upsert(_ p: CBPeripheral, name: String?, rssi: Int, connected: Bool) {
        if let i = found.firstIndex(where: { $0.id == p.identifier }) {
            // 信号强度变化很频繁，差得不多就不刷新界面
            if abs(found[i].rssi - rssi) >= 4 || (found[i].name == nil && name != nil) {
                found[i].rssi = rssi
                found[i].name = found[i].name ?? name
            }
        } else {
            found.append(Found(peripheral: p, name: name, rssi: rssi, connected: connected))
        }
    }
}

/// 下拉关掉选择框也算取消
private final class DismissWatcher: NSObject, UIAdaptivePresentationControllerDelegate {
    let onDismiss: () -> Void
    init(_ onDismiss: @escaping () -> Void) { self.onDismiss = onDismiss }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { onDismiss() }
}

private struct BluetoothChooserView: View {
    @ObservedObject var model: BluetoothChooser

    var body: some View {
        NavigationStack {
            List {
                Section {
                    switch model.state {
                    case .poweredOn, .unknown, .resetting:
                        if model.found.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(L("正在查找附近的设备…")).foregroundStyle(.secondary)
                            }
                        }
                        // 信号强的排前面；已经连在手机上的放最前
                        ForEach(model.found.sorted { ($0.connected ? 1 : 0, $0.rssi) > ($1.connected ? 1 : 0, $1.rssi) }) { f in
                            Button { model.pick(f) } label: { row(f) }
                        }
                    case .poweredOff:
                        Text(L("蓝牙已关闭：在控制中心打开蓝牙")).foregroundStyle(.secondary)
                    case .unauthorized:
                        Text(L("Aether 没有蓝牙权限：到系统设置 → Aether 里打开蓝牙")).foregroundStyle(.secondary)
                    default:
                        Text(L("这台设备不支持蓝牙")).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(model.acceptsAll
                         ? L("这个网页要求显示附近所有蓝牙设备。选中的设备会对它开放，以后可以再次连接。")
                         : L("选中的设备会对这个网页开放，以后可以再次连接。"))
                }
            }
            .navigationTitle(L("“%@”想连接蓝牙设备", model.site))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("取消")) { model.cancel() }
                }
            }
        }
    }

    private func row(_ f: BluetoothChooser.Found) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(f.name ?? L("未命名设备")).foregroundStyle(.primary)
                Text(f.connected ? L("已连接到这台手机") : String(f.id.uuidString.suffix(12)))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            if !f.connected { SignalBars(rssi: f.rssi) }
        }
    }
}

/// 信号强度：四格
private struct SignalBars: View {
    let rssi: Int

    var body: some View {
        let level = rssi >= -60 ? 4 : rssi >= -70 ? 3 : rssi >= -80 ? 2 : 1
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i <= level ? Color.primary : Color.secondary.opacity(0.3))
                    .frame(width: 3, height: CGFloat(4 + i * 3))
            }
        }
        .accessibilityLabel(Text(verbatim: "\(rssi) dBm"))
    }
}
