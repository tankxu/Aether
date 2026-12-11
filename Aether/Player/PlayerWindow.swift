import UIKit

/// 全屏播放时控制层所在的独立窗口，盖在浏览器和 WebKit 元素全屏窗口之上。
/// 由它决定状态栏、Home 条和屏幕方向——WebKit 全屏窗口自带的那一套不受我们控制。
final class PlayerWindow: UIWindow {
    let host = PlayerHostController()
    private var keyObserver: NSObjectProtocol?

    init(scene: UIWindowScene, overlay: PlayerOverlayView) {
        super.init(windowScene: scene)
        windowLevel = .normal + 10
        backgroundColor = .clear
        rootViewController = host
        overlay.frame = host.view.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(overlay)
        isHidden = false
        // 界面方向由 key window 的根控制器决定。WebKit 元素全屏会把它自己的窗口设成 key，
        // 那个窗口横竖都允许：真机竖着拿、强制横屏后，界面会跟着设备转回竖屏，
        // 而本窗口只支持横屏、不跟着转，控制层就和画面错开了。所以播放期间 key 一直留在这里
        makeKey()
        keyObserver = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reclaimKey() }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isHidden: Bool {
        didSet {
            guard isHidden, let keyObserver else { return }
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
    }

    /// 下面的窗口（WebKit 全屏窗口、浏览器窗口）抢走 key 后拿回来；更高层的系统窗口不管。
    /// 等这次切换走完再拿，免得和 UIKit 来回抢
    private func reclaimKey() {
        guard !isHidden, let other = windowScene?.keyWindow, other !== self, other.windowLevel < windowLevel else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isHidden, !self.isKeyWindow else { return }
            self.makeKey()
            self.host.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }
}

final class PlayerHostController: UIViewController {
    var orientations: () -> UIInterfaceOrientationMask = { .allButUpsideDown }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { orientations() }
}
