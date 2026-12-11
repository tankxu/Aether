import AVFoundation
import Speech
import UIKit
import WebKit

/// 网页语音识别的原生一侧，配合 aether-speech.js 提供标准的 SpeechRecognition。
/// 同一时间只有一个网页在听；每个网站第一次使用时询问（本次运行内记住），和 Safari 用麦克风一样。
final class WebSpeech: NSObject, WKScriptMessageHandler {
    static let shared = WebSpeech()
    static let messageName = "aetherSpeech"

    private static let script: WKUserScript? = {
        guard let url = Bundle.main.url(forResource: "aether-speech", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }()

    private struct Session {
        let id: Int
        weak var webView: WKWebView?
        let continuous: Bool
    }

    private var session: Session?
    private var allowedHosts: Set<String> = []
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var transcript = ""
    private var silenceTimer: Timer?
    private var limitTimer: Timer?

    var scripts: [WKUserScript] { Self.script.map { [$0] } ?? [] }

    func register(_ controller: WKUserContentController) {
        controller.add(WeakScriptHandler(self), contentWorld: .page, name: Self.messageName)
        WebTTS.shared.register(controller)   // 朗读也在 aether-speech.js 里
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String,
              let id = body["id"] as? Int, let webView = message.webView else { return }
        switch type {
        case "start":
            let host = message.frameInfo.securityOrigin.host
            let lang = body["lang"] as? String ?? "zh-CN"
            let continuous = body["continuous"] as? Bool ?? false
            Task { await start(id: id, webView: webView, host: host, lang: lang, continuous: continuous) }
        case "stop":
            if session?.id == id { finish() }
        case "abort":
            if session?.id == id { end(error: "aborted") }
        default:
            break
        }
    }

    // MARK: 开始

    private func start(id: Int, webView: WKWebView, host: String, lang: String, continuous: Bool) async {
        if session != nil { end(error: "aborted") }
        session = Session(id: id, webView: webView, continuous: continuous)

        guard await allow(host: host, in: webView) else { return end(error: "not-allowed") }
        let speechOK = await Self.requestSpeechAuthorization()
        let micOK = await AVAudioApplication.requestRecordPermission()
        // 等权限的时候网页可能已经取消或重新开始了
        guard session?.id == id else { return }
        guard speechOK, micOK else { return end(error: "not-allowed") }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: lang)) else {
            return end(error: "language-not-supported")
        }
        guard recognizer.isAvailable else { return end(error: "network") }

        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try audio.setActive(true)
        } catch {
            return end(error: "audio-capture")
        }

        transcript = ""
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        task = Self.recognize(recognizer, req) { [weak self] text, isFinal, failed in
            self?.update(id: id, text: text, isFinal: isFinal, failed: failed)
        }
        Self.tap(engine.inputNode, into: req)
        engine.prepare()
        do { try engine.start() } catch { return end(error: "audio-capture") }

        send(["type": "start"])
        // 不说话也不会一直开着麦克风
        limitTimer = Timer.scheduledTimer(withTimeInterval: continuous ? 120 : 30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        if !continuous { armSilenceTimer(seconds: 8) }
    }

    /// 每个网站第一次用语音输入时问一下
    private func allow(host: String, in webView: WKWebView) async -> Bool {
        if allowedHosts.contains(host) { return true }
        guard let presenter = Self.presenter(for: webView) else { return false }
        let ok = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let alert = UIAlertController(title: L("“%@”想使用语音输入", host),
                                          message: L("你说的话会在本机转成文字，交给这个网页。"), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L("不允许"), style: .cancel) { _ in done.resume(returning: false) })
            alert.addAction(UIAlertAction(title: L("允许"), style: .default) { _ in done.resume(returning: true) })
            presenter.present(alert, animated: true)
        }
        if ok { allowedHosts.insert(host) }
        return ok
    }

    private static func presenter(for view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let r = responder, !(r is UIViewController) { responder = r.next }
        var top = responder as? UIViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    // MARK: 识别过程

    private func update(id: Int, text: String?, isFinal: Bool, failed: Bool) {
        guard session?.id == id else { return }
        if let text, !text.isEmpty { transcript = text }
        if isFinal || failed {
            if !transcript.isEmpty { send(["type": "result", "transcript": transcript, "isFinal": true]) }
            return end(error: transcript.isEmpty ? "no-speech" : nil)
        }
        guard let text, !text.isEmpty else { return }
        send(["type": "result", "transcript": text, "isFinal": false])
        // 单句模式停顿一下就算说完；连续模式一直听到网页叫停（或到时间上限）。
        // 连续模式下整段话是一条不断变长的结果，停下时才定稿。
        if session?.continuous == false { armSilenceTimer(seconds: 1.2) }
    }

    private func armSilenceTimer(seconds: TimeInterval) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
    }

    /// 停止收音，等系统给出最后的结果
    private func finish() {
        guard let session else { return }
        silenceTimer?.invalidate()
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        guard let request else { return end(error: transcript.isEmpty ? "no-speech" : nil) }
        request.endAudio()
        self.request = nil
        // 最后的结果一般很快就到；到不了也要收尾
        let id = session.id
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session?.id == id else { return }
                if !self.transcript.isEmpty { self.send(["type": "result", "transcript": self.transcript, "isFinal": true]) }
                self.end(error: self.transcript.isEmpty ? "no-speech" : nil)
            }
        }
    }

    private func end(error: String?) {
        silenceTimer?.invalidate()
        limitTimer?.invalidate()
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        // 还给视频播放用的设置（见 AppDelegate）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        if let error { send(["type": "error", "error": error]) }
        send(["type": "end"])
        session = nil
    }

    private func send(_ event: [String: Any]) {
        guard let session, let webView = session.webView else { return }
        var event = event
        event["id"] = session.id
        webView.callAsyncJavaScript("window.__aetherSpeechEvent?.(e)", arguments: ["e": event], in: nil, in: .page)
    }

    // 以下回调跑在系统权限、音频和识别的线程上，闭包不能带着 MainActor 隔离（Swift 6 运行时会检查）
    nonisolated private static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
    }

    nonisolated private static func tap(_ input: AVAudioInputNode, into req: SFSpeechAudioBufferRecognitionRequest) {
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buf, _ in req.append(buf) }
    }

    nonisolated private static func recognize(
        _ recognizer: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
        update: @escaping @MainActor @Sendable (String?, Bool, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: req) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil && result == nil
            Task { @MainActor in update(text, isFinal, failed) }
        }
    }
}
