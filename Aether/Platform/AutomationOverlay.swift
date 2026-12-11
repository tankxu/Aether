import UIKit

/// 自动化的可见反馈，盖在整个浏览器最上层、不拦截触摸：
/// 顶部一条状态胶囊（正在做什么），以及模拟点击处的涟漪。用户随时知道是 Agent / 测试在操作
final class AutomationOverlay: UIView {
    private let capsule = GlassCapsuleView(interactive: false)
    private let icon = UIImageView(image: UIImage(systemName: "sparkles"))
    private let label = UILabel()
    private var hideWork: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        icon.tintColor = .systemPurple
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .label
        label.lineBreakMode = .byTruncatingTail
        capsule.contentView.addSubview(icon)
        capsule.contentView.addSubview(label)
        capsule.alpha = 0
        addSubview(capsule)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutCapsule()
    }

    private func layoutCapsule() {
        label.sizeToFit()
        let width = min(bounds.width - 48, label.bounds.width + 54)
        capsule.bounds = CGRect(x: 0, y: 0, width: width, height: 34)
        capsule.center = CGPoint(x: bounds.midX, y: safeAreaInsets.top + 24)
        icon.frame = CGRect(x: 14, y: 9, width: 16, height: 16)
        label.frame = CGRect(x: 36, y: 0, width: width - 50, height: 34)
    }

    /// 显示一条状态；hold 为 false 时 2.5 秒后自动隐藏，nil 立即隐藏
    func status(_ text: String?, hold: Bool = false) {
        hideWork?.cancel()
        guard let text else { return hide() }
        superview?.bringSubviewToFront(self)
        label.text = text
        layoutCapsule()
        if capsule.alpha < 1 {
            capsule.transform = CGAffineTransform(translationX: 0, y: -8)
            UIView.animate(withDuration: 0.25) {
                self.capsule.alpha = 1
                self.capsule.transform = .identity
            }
        }
        guard !hold else { return }
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func hide() {
        UIView.animate(withDuration: 0.3) { self.capsule.alpha = 0 }
    }

    /// 在 view 坐标系里的 point 处画一个点击涟漪（view 不在界面上时不画）
    func tap(at point: CGPoint, in view: UIView) {
        guard view.window != nil, view.window === window else { return }
        let center = convert(point, from: view)
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        dot.center = center
        dot.layer.cornerRadius = 22
        dot.backgroundColor = UIColor.systemPurple.withAlphaComponent(0.35)
        dot.layer.borderColor = UIColor.systemPurple.cgColor
        dot.layer.borderWidth = 2
        dot.transform = CGAffineTransform(scaleX: 0.4, y: 0.4)
        addSubview(dot)
        UIView.animate(withDuration: 0.18, animations: {
            dot.transform = .identity
        }, completion: { _ in
            UIView.animate(withDuration: 0.45, delay: 0.15, options: [.curveEaseOut], animations: {
                dot.transform = CGAffineTransform(scaleX: 1.8, y: 1.8)
                dot.alpha = 0
            }, completion: { _ in dot.removeFromSuperview() })
        })
    }
}
