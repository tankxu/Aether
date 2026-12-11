import AVFoundation
import WebKit

/// 网页朗读的原生一侧，配合 aether-speech.js 接管 speechSynthesis。
/// WKWebView（和 Safari 一样）只给网页最基础的语音；这里改用本机装好的最好语音
///（Premium > Enhanced > 默认），比如中文的 Lilian (Premium)、英文的 Ava (Premium)。
final class WebTTS: NSObject, WKScriptMessageHandler, AVSpeechSynthesizerDelegate {
    static let shared = WebTTS()
    static let messageName = "aetherTTS"

    private let synth = AVSpeechSynthesizer()
    /// 正在读的那一句属于哪个网页的哪个请求
    private var current: (id: Int, utterance: ObjectIdentifier, webView: WKWebView?)?

    override private init() {
        super.init()
        synth.delegate = self
    }

    func register(_ controller: WKUserContentController) {
        controller.add(WeakScriptHandler(self), contentWorld: .page, name: Self.messageName)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "speak":
            guard let id = body["id"] as? Int, let text = body["text"] as? String else { return }
            speak(id: id, text: text, lang: body["lang"] as? String ?? "", rate: body["rate"] as? Double ?? 1,
                  pitch: body["pitch"] as? Double ?? 1, webView: message.webView)
        case "cancel":
            cancel()
        default:
            break
        }
    }

    private func speak(id: Int, text: String, lang: String, rate: Double, pitch: Double, webView: WKWebView?) {
        cancel()
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.bestVoice(for: lang)
        // 网页的 rate 以 1 为正常速度；原生以 AVSpeechUtteranceDefaultSpeechRate 为正常
        u.rate = Float(min(max(Double(AVSpeechUtteranceDefaultSpeechRate) * rate, Double(AVSpeechUtteranceMinimumSpeechRate)),
                           Double(AVSpeechUtteranceMaximumSpeechRate)))
        u.pitchMultiplier = Float(min(max(pitch, 0.5), 2))
        current = (id, ObjectIdentifier(u), webView)
        synth.speak(u)
    }

    private func cancel() {
        guard let current else { return }
        self.current = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        send(current.webView, id: current.id, type: "end")
    }

    /// 这个语言里质量最高的语音；"zh" 这样只给语言不给地区的，优先大陆普通话 / 美式英语
    private static func bestVoice(for lang: String) -> AVSpeechSynthesisVoice? {
        let want = lang.replacingOccurrences(of: "_", with: "-").lowercased()
        let all = AVSpeechSynthesisVoice.speechVoices().filter { $0.voiceTraits.isDisjoint(with: .isNoveltyVoice) }
        let exact = all.filter { $0.language.lowercased() == want }
        let base = String(want.prefix(while: { $0 != "-" }))
        let preferred = ["zh": "zh-cn", "en": "en-us"][base]
        let family = all.filter { $0.language.lowercased().hasPrefix(base) }
        let pool = !exact.isEmpty ? exact : family.filter { $0.language.lowercased() == preferred }.isEmpty ? family
            : family.filter { $0.language.lowercased() == preferred }
        return pool.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: lang)
    }

    private func finished(_ utterance: ObjectIdentifier, type: String) {
        // 已经被新的一句替换掉的旧回调不算数
        guard let current, current.utterance == utterance else { return }
        if type != "start" { self.current = nil }
        send(current.webView, id: current.id, type: type)
    }

    private func send(_ webView: WKWebView?, id: Int, type: String) {
        webView?.callAsyncJavaScript("window.__aetherTTSEvent?.(e)", arguments: ["e": ["id": id, "type": type]], in: nil, in: .page)
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in self.finished(id, type: "start") }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in self.finished(id, type: "end") }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in self.finished(id, type: "end") }
    }
}
