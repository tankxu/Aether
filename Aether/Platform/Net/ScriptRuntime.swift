import Foundation
import JavaScriptCore

/// 插件脚本的运行环境（JavaScriptCore）。提供 Surge 和 Quantumult X 两套常用接口，现成脚本大多不用改：
///   $request / $response / $done / $argument / $script
///   $persistentStore.read/write（Surge）、$prefs.valueForKey/setValueForKey（QX）
///   $httpClient.get/post/…（Surge 回调式）、$task.fetch（QX Promise）
///   $notification.post / $notify、console.log、setTimeout / setInterval
/// 每次执行一个新的 JSContext，全部在 queue 上跑。脚本到时没调 $done 视为不改
nonisolated final class ScriptRuntime: @unchecked Sendable {
    static let shared = ScriptRuntime()

    fileprivate let queue = DispatchQueue(label: "aether.scripts")
    private var vm: JSVirtualMachine?
    /// 正在跑的脚本（跑完才释放）
    fileprivate var active: [ObjectIdentifier: ScriptRun] = [:]
    fileprivate let store = UserDefaults(suiteName: "com.tankxu.aether.scripts") ?? .standard

    /// 脚本的输入（$request / $response）
    struct Input {
        var url: String
        var method: String
        var requestHeaders: [String: String]
        var requestBody: Data?
        var status: Int?
        var responseHeaders: [String: String]?
        var responseBody: Data?
    }

    /// $done 的参数；nil 表示不改
    struct Output {
        var url: String?
        var method: String?
        var status: Int?
        var headers: [String: String]?
        var body: Data?
        /// 请求阶段直接回应：$done({response: {...}})
        var response: Response?

        struct Response {
            var status: Int
            var headers: [String: String]
            var body: Data
        }
    }

    func run(_ spec: ScriptSpec, input: Input) async -> Output? {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.vm == nil { self.vm = JSVirtualMachine() }
                let run = ScriptRun(spec: spec, runtime: self, vm: self.vm!) { continuation.resume(returning: $0) }
                self.active[ObjectIdentifier(run)] = run
                run.start(input)
            }
        }
    }

    fileprivate func finished(_ run: ScriptRun) {
        active[ObjectIdentifier(run)] = nil
    }
}

/// 一次脚本执行
nonisolated private final class ScriptRun {
    let spec: ScriptSpec
    unowned let runtime: ScriptRuntime
    var context: JSContext?
    var completion: ((ScriptRuntime.Output?) -> Void)?
    var timers: [Int: DispatchWorkItem] = [:]
    var nextTimer = 1
    let started = Date()

    init(spec: ScriptSpec, runtime: ScriptRuntime, vm: JSVirtualMachine, completion: @escaping (ScriptRuntime.Output?) -> Void) {
        self.spec = spec
        self.runtime = runtime
        self.completion = completion
        context = JSContext(virtualMachine: vm)
    }

    var queue: DispatchQueue { runtime.queue }

    func start(_ input: ScriptRuntime.Input) {
        guard let ctx = context else { return finish(nil) }
        ctx.name = spec.name
        ctx.exceptionHandler = { [weak self] _, exception in
            guard let self else { return }
            let line = exception?.objectForKeyedSubscript("line")?.toString() ?? "?"
            netLog("script \(self.spec.name) error: \(exception?.toString() ?? "") (line \(line))")
            self.finish(nil)
        }
        install(ctx)
        ctx.setObject(spec.argument, forKeyedSubscript: "$argument" as NSString)
        ctx.setObject(["name": spec.name, "type": spec.phase == .request ? "http-request" : "http-response",
                       "startTime": started.timeIntervalSince1970] as NSDictionary, forKeyedSubscript: "$script" as NSString)
        ctx.setObject(["system": "iOS", "language": Locale.preferredLanguages.first ?? "zh-Hans", "aether-version": 1] as NSDictionary,
                      forKeyedSubscript: "$environment" as NSString)

        let request = JSValue(newObjectIn: ctx)!
        request.setValue(input.url, forProperty: "url")
        request.setValue(input.method, forProperty: "method")
        request.setValue(input.requestHeaders, forProperty: "headers")
        if let body = input.requestBody, spec.phase == .request || spec.echo { request.setValue(bodyValue(body, ctx), forProperty: "body") }
        ctx.setObject(request, forKeyedSubscript: "$request" as NSString)
        if let status = input.status {
            let response = JSValue(newObjectIn: ctx)!
            response.setValue(status, forProperty: "status")
            response.setValue(status, forProperty: "statusCode")
            response.setValue(input.responseHeaders ?? [:], forProperty: "headers")
            if let body = input.responseBody { response.setValue(bodyValue(body, ctx), forProperty: "body") }
            ctx.setObject(response, forKeyedSubscript: "$response" as NSString)
        }

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.completion != nil else { return }
            netLog("script \(self.spec.name) timed out")
            self.finish(nil)
        }
        timers[0] = timeout
        queue.asyncAfter(deadline: .now() + max(1, spec.timeout), execute: timeout)
        ctx.evaluateScript(spec.code, withSourceURL: URL(string: "aether-script://\(spec.name).js"))
    }

    /// 文本内容给字符串；binary-body-mode 或不是 UTF-8 时给 Uint8Array
    private func bodyValue(_ data: Data, _ ctx: JSContext) -> JSValue {
        if !spec.binaryBody, let text = String(data: data, encoding: .utf8) { return JSValue(object: text, in: ctx) }
        return bodyValueBinary(data, ctx)
    }

    fileprivate static func bodyData(_ value: JSValue?) -> Data? {
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        if value.isString { return Data((value.toString() ?? "").utf8) }
        let ctx = value.context!.jsGlobalContextRef
        let ref = value.jsValueRef
        if JSValueGetTypedArrayType(ctx, ref, nil) != kJSTypedArrayTypeNone, let object = JSValueToObject(ctx, ref, nil),
           let ptr = JSObjectGetTypedArrayBytesPtr(ctx, object, nil) {
            let offset = JSObjectGetTypedArrayByteOffset(ctx, object, nil)
            let length = JSObjectGetTypedArrayByteLength(ctx, object, nil)
            return Data(bytes: ptr.advanced(by: offset), count: length)
        }
        // 有的脚本直接给对象：按 JSON 发出去
        if value.isObject, let json = value.context.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [value]),
           json.isString {
            return Data((json.toString() ?? "").utf8)
        }
        return Data((value.toString() ?? "").utf8)
    }

    fileprivate static func headers(_ value: JSValue?) -> [String: String]? {
        guard let value, value.isObject, let dict = value.toDictionary() else { return nil }
        var result: [String: String] = [:]
        for (k, v) in dict {
            guard let key = k as? String else { continue }
            switch v {
            case let s as String: result[key] = s
            case let n as NSNumber: result[key] = n.stringValue
            case let a as [Any]: result[key] = a.map { "\($0)" }.joined(separator: ", ")
            default: continue
            }
        }
        return result
    }

    /// 200 或 "HTTP/1.1 200 OK"
    fileprivate static func status(_ value: JSValue?) -> Int? {
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        if value.isNumber { return Int(value.toInt32()) }
        let parts = (value.toString() ?? "").split(separator: " ")
        return parts.lazy.compactMap { Int($0) }.first
    }

    // MARK: - $done

    func done(_ value: JSValue?) {
        guard completion != nil else { return }
        guard let value, value.isObject else { return finish(nil) }
        var out = ScriptRuntime.Output()
        let response = value.forProperty("response")
        if let response, response.isObject {
            out.response = .init(status: Self.status(response.forProperty("status")) ?? Self.status(response.forProperty("statusCode")) ?? 200,
                                 headers: Self.headers(response.forProperty("headers")) ?? [:],
                                 body: Self.bodyData(response.forProperty("body")) ?? Data())
        } else if spec.echo {
            out.response = .init(status: Self.status(value.forProperty("status")) ?? 200, headers: Self.headers(value.forProperty("headers")) ?? [:],
                                 body: Self.bodyData(value.forProperty("body")) ?? Data())
        }
        if let url = value.forProperty("url"), url.isString { out.url = url.toString() }
        if let method = value.forProperty("method"), method.isString { out.method = method.toString()?.uppercased() }
        out.status = Self.status(value.forProperty("status")) ?? Self.status(value.forProperty("statusCode"))
        out.headers = Self.headers(value.forProperty("headers"))
        out.body = Self.bodyData(value.forProperty("body"))
        finish(out)
    }

    func finish(_ output: ScriptRuntime.Output?) {
        guard let completion else { return }
        self.completion = nil
        timers.values.forEach { $0.cancel() }
        timers.removeAll()
        // 断开 JS 里对原生对象的引用，让 context 能释放
        // 可能正在 JS 调用栈里（脚本同步调用了 $done）：等这一轮跑完再放掉
        let ctx = context
        ctx?.exceptionHandler = nil
        context = nil
        queue.async { _ = ctx }
        runtime.finished(self)
        netLog("script \(spec.name) done in \(Int(Date().timeIntervalSince(started) * 1000))ms\(output == nil ? " (unchanged)" : "")")
        completion(output)
    }

    // MARK: - 原生接口

    private func install(_ ctx: JSContext) {
        let native = JSValue(newObjectIn: ctx)!
        let done: @convention(block) (JSValue?) -> Void = { [weak self] v in self?.done(v) }
        let log: @convention(block) (String) -> Void = { [weak self] s in netLog("script \(self?.spec.name ?? "") log: \(s.prefix(500))") }
        let read: @convention(block) (String) -> Any = { [weak self] key in self?.runtime.store.string(forKey: key) ?? NSNull() }
        let write: @convention(block) (JSValue, String) -> Bool = { [weak self] value, key in
            guard let store = self?.runtime.store else { return false }
            if value.isNull || value.isUndefined { store.removeObject(forKey: key) } else { store.set(value.toString(), forKey: key) }
            return true
        }
        let notify: @convention(block) (String, String, String) -> Void = { title, subtitle, body in
            let text = [title, subtitle, body].filter { !$0.isEmpty }.joined(separator: " · ")
            Task { @MainActor in CapabilityRegistry.shared.host?.toast(text) }
        }
        let timer: @convention(block) (Double, JSValue, Bool) -> Int = { [weak self] ms, fn, repeats in
            self?.schedule(ms, fn, repeats) ?? 0
        }
        let clearTimer: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers.removeValue(forKey: id)?.cancel()
        }
        let fetch: @convention(block) (JSValue, JSValue) -> Void = { [weak self] options, callback in
            self?.fetch(options, callback)
        }
        native.setObject(done, forKeyedSubscript: "done" as NSString)
        native.setObject(log, forKeyedSubscript: "log" as NSString)
        native.setObject(read, forKeyedSubscript: "read" as NSString)
        native.setObject(write, forKeyedSubscript: "write" as NSString)
        native.setObject(notify, forKeyedSubscript: "notify" as NSString)
        native.setObject(timer, forKeyedSubscript: "timer" as NSString)
        native.setObject(clearTimer, forKeyedSubscript: "clearTimer" as NSString)
        native.setObject(fetch, forKeyedSubscript: "fetch" as NSString)
        ctx.setObject(native, forKeyedSubscript: "__aether" as NSString)
        ctx.evaluateScript(Self.prelude)
    }

    private func schedule(_ ms: Double, _ fn: JSValue, _ repeats: Bool) -> Int {
        let id = nextTimer
        nextTimer += 1
        func arm() {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.timers[id] != nil, self.completion != nil else { return }
                if repeats { arm() } else { self.timers[id] = nil }
                fn.call(withArguments: [])
            }
            timers[id] = item
            queue.asyncAfter(deadline: .now() + max(0, ms) / 1000, execute: item)
        }
        arm()
        return id
    }

    /// $httpClient / $task.fetch 的底层：脚本自己的请求直接发，不经过代理
    private func fetch(_ options: JSValue, _ callback: JSValue) {
        let dict = options.toDictionary() ?? [:]
        guard let urlString = dict["url"] as? String, let url = URL(string: urlString) else {
            callback.call(withArguments: ["invalid url", NSNull(), NSNull()])
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = (dict["method"] as? String)?.uppercased() ?? "GET"
        for (k, v) in dict["headers"] as? [String: Any] ?? [:] { request.setValue("\(v)", forHTTPHeaderField: k) }
        if let body = Self.bodyData(options.forProperty("body")), request.httpMethod != "GET" { request.httpBody = body }
        if let t = (dict["timeout"] as? NSNumber)?.doubleValue { request.timeoutInterval = t > 1000 ? t / 1000 : t }
        let binary = (dict["binary-mode"] as? Bool) == true || (dict["resultType"] as? String) == "buffer"
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                guard self.completion != nil, let ctx = self.context else { return }
                if let error {
                    callback.call(withArguments: [error.localizedDescription, NSNull(), NSNull()])
                    return
                }
                let http = response as? HTTPURLResponse
                var headers: [String: String] = [:]
                for (k, v) in http?.allHeaderFields ?? [:] { headers["\(k)"] = "\(v)" }
                let status = http?.statusCode ?? 0
                let info: [String: Any] = ["status": status, "statusCode": status, "headers": headers]
                let body: JSValue = binary ? self.bodyValueBinary(data ?? Data(), ctx)
                    : JSValue(object: String(data: data ?? Data(), encoding: .utf8) ?? "", in: ctx)
                callback.call(withArguments: [NSNull(), info, body])
            }
        }.resume()
    }

    private func bodyValueBinary(_ data: Data, _ ctx: JSContext) -> JSValue {
        let count = data.count
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: max(count, 1), alignment: 1)
        data.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self), count: count)
        let array = JSObjectMakeTypedArrayWithBytesNoCopy(ctx.jsGlobalContextRef, kJSTypedArrayTypeUint8Array, bytes, count,
                                                          { ptr, _ in ptr?.deallocate() }, nil, nil)
        return JSValue(jsValueRef: array, in: ctx)
    }

    /// 用原生接口拼出 Surge / QX 的全局对象
    private static let prelude = #"""
    (() => {
      const A = __aether;
      const text = (x) => typeof x === 'string' ? x : (() => { try { return JSON.stringify(x); } catch (e) { return String(x); } })();
      const log = (...a) => A.log(a.map(text).join(' '));
      globalThis.console = { log, info: log, warn: log, error: log, debug: log };
      globalThis.setTimeout = (fn, ms, ...args) => A.timer(ms || 0, () => fn(...args), false);
      globalThis.setInterval = (fn, ms, ...args) => A.timer(ms || 0, () => fn(...args), true);
      globalThis.clearTimeout = globalThis.clearInterval = (id) => { if (id) A.clearTimer(id); };
      globalThis.$done = (v) => A.done(v === undefined ? null : v);
      const read = (k) => A.read(String(k ?? ''));
      const write = (v, k) => A.write(v === undefined ? null : v, String(k ?? ''));
      globalThis.$persistentStore = { read, write };
      globalThis.$prefs = {
        valueForKey: read,
        setValueForKey: write,
        removeValueForKey: (k) => write(null, k),
        removeAllValues: () => false,
      };
      const notify = (t, s, b) => A.notify(String(t ?? ''), String(s ?? ''), String(b ?? ''));
      globalThis.$notification = { post: notify };
      globalThis.$notify = notify;
      const client = (method) => (opts, cb) => {
        if (typeof opts === 'string') opts = { url: opts };
        A.fetch(Object.assign({}, opts, { method: opts.method || method }), (err, resp, body) => {
          if (cb) cb(err, resp === null ? undefined : resp, body === null ? undefined : body);
        });
      };
      globalThis.$httpClient = {
        get: client('GET'), post: client('POST'), put: client('PUT'), delete: client('DELETE'),
        head: client('HEAD'), patch: client('PATCH'), options: client('OPTIONS'),
      };
      globalThis.$task = {
        fetch: (opts) => new Promise((resolve, reject) => {
          if (typeof opts === 'string') opts = { url: opts };
          A.fetch(opts, (err, resp, body) => err ? reject({ error: err }) : resolve(Object.assign({}, resp, { body })));
        }),
      };
    })();
    """#
}
