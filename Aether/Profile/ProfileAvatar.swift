import UIKit

/// 个人资料头像：一套太空主题的圆形徽章，全部用代码画（任意尺寸都清晰，不占安装包）。
/// 统一的画法：深空渐变底 + 星点，中间一个天体；光从左上方来，行星有明暗交界和大气辉光。
enum ProfileAvatar {
    static let presets = [
        "saturn", "earth", "moon", "mars", "jupiter", "neptune", "lava", "ice",
        "sun", "blackhole", "nebula", "galaxy", "comet", "binary", "crescent", "ringworld",
    ]

    private static let cache = NSCache<NSString, UIImage>()

    static func image(for profile: Profile, size: CGFloat) -> UIImage {
        if profile.avatar == ProfileStore.photoAvatar {
            let key = "photo-\(profile.id)-\(ProfileStore.shared.photoRevision)@\(size)" as NSString
            if let image = cache.object(forKey: key) { return image }
            if let photo = ProfileStore.shared.photo(for: profile.id) {
                let image = circle(photo, size: size)
                cache.setObject(image, forKey: key)
                return image
            }
            return preset("saturn", size: size)
        }
        return preset(profile.avatar, size: size)
    }

    static func preset(_ name: String, size: CGFloat) -> UIImage {
        let key = "\(name)@\(size)" as NSString
        if let image = cache.object(forKey: key) { return image }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { ctx in
            let cg = ctx.cgContext
            cg.scaleBy(x: size, y: size)
            draw(name, Painter(ctx: cg, s: size))
        }
        cache.setObject(image, forKey: key)
        return image
    }

    /// 上传的照片：裁成居中的正方形，缩到 512 像素保存
    static func squareCrop(_ image: UIImage) -> UIImage {
        let side = min(image.size.width, image.size.height)
        let target = min(side, 512)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: target, height: target), format: format).image { _ in
            let scale = target / side
            let w = image.size.width * scale, h = image.size.height * scale
            image.draw(in: CGRect(x: (target - w) / 2, y: (target - h) / 2, width: w, height: h))
        }
    }

    static func circle(_ image: UIImage, size: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { _ in
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            UIBezierPath(ovalIn: rect).addClip()
            let side = min(image.size.width, image.size.height)
            let scale = size / max(side, 1)
            let w = image.size.width * scale, h = image.size.height * scale
            image.draw(in: CGRect(x: (size - w) / 2, y: (size - h) / 2, width: w, height: h))
        }
    }

    // MARK: - 各个天体

    private static func draw(_ name: String, _ p: Painter) {
        let c = CGPoint(x: 0.5, y: 0.5)
        switch name {
        case "earth":
            p.background(0x0E2C50, 0x020812, stars: 22, seed: 2)
            p.sphere(c, 0.3, (0x8FD3FF, 0x2A7FD4, 0x0B2A5A), rim: 0x8FD0FF) { p in
                // 大陆：几块小椭圆叠成不规则的形状
                for (x, y, rx, ry, a) in [(0.36, 0.38, 0.07, 0.045, 0.5), (0.41, 0.44, 0.05, 0.06, -0.2), (0.45, 0.55, 0.035, 0.07, -0.35),
                                          (0.48, 0.64, 0.025, 0.04, 0.2), (0.62, 0.34, 0.06, 0.03, 0.2), (0.68, 0.39, 0.035, 0.035, 0),
                                          (0.65, 0.62, 0.05, 0.035, 0.6), (0.70, 0.66, 0.03, 0.025, 0)] {
                    p.ellipse(CGPoint(x: x, y: y), rx, ry, angle: a, p.color(0x4CAF6A, 0.92))
                }
                p.ellipse(CGPoint(x: 0.42, y: 0.43), 0.03, 0.025, angle: 0, p.color(0xC8B070, 0.6))
                for (x, y, rx, a) in [(0.42, 0.30, 0.12, -0.2), (0.58, 0.50, 0.14, -0.15), (0.40, 0.66, 0.10, 0.1), (0.70, 0.45, 0.07, 0.3)] {
                    p.ellipse(CGPoint(x: x, y: y), rx, 0.018, angle: a, p.color(0xFFFFFF, 0.55))
                }
            }
        case "moon":
            p.background(0x1B2036, 0x05060C, stars: 26, seed: 3)
            p.sphere(c, 0.3, (0xF4F4F0, 0xBDBDB8, 0x55555A), rim: 0xFFFFFF) { p in
                for (x, y, r) in [(0.40, 0.38, 0.06), (0.60, 0.45, 0.045), (0.47, 0.62, 0.075), (0.66, 0.66, 0.03), (0.34, 0.55, 0.03), (0.56, 0.30, 0.025)] {
                    p.fill(CGPoint(x: x + 0.006, y: y + 0.006), r, p.color(0xFFFFFF, 0.35))
                    p.fill(CGPoint(x: x, y: y), r, p.color(0x8A8A88, 0.55))
                }
            }
        case "mars":
            p.background(0x3A1410, 0x0C0403, stars: 20, seed: 4)
            p.sphere(c, 0.28, (0xFFB48C, 0xD2552E, 0x5A1A0C), rim: 0xFF9A70) { p in
                for (x, y, rx, ry, a) in [(0.42, 0.50, 0.12, 0.04, -0.2), (0.60, 0.58, 0.09, 0.035, 0.1), (0.52, 0.40, 0.06, 0.025, 0.3)] {
                    p.ellipse(CGPoint(x: x, y: y), rx, ry, angle: a, p.color(0x8A2A14, 0.5))
                }
                p.ellipse(CGPoint(x: 0.5, y: 0.235), 0.1, 0.035, angle: 0, p.color(0xFFFFFF, 0.85))
            }
            p.sphere(CGPoint(x: 0.82, y: 0.24), 0.045, (0xC8BBB0, 0x8A7A70, 0x3A302A))
        case "jupiter":
            p.background(0x2B2014, 0x080604, stars: 18, seed: 5)
            p.sphere(c, 0.32, (0xFBE7C8, 0xD9A777, 0x6B4424), rim: 0xFFE0B8) { p in
                for (i, y) in [0.30, 0.38, 0.45, 0.53, 0.61, 0.70].enumerated() {
                    p.ellipse(CGPoint(x: 0.5, y: y), 0.5, 0.022 + Double(i % 2) * 0.01, angle: -0.08,
                              i % 2 == 0 ? p.color(0xB86E42, 0.5) : p.color(0xFFF0D8, 0.4))
                }
                p.ellipse(CGPoint(x: 0.6, y: 0.6), 0.06, 0.034, angle: -0.08, p.color(0xC8502E, 0.9))
            }
        case "neptune":
            p.background(0x0A1A4A, 0x02040F, stars: 24, seed: 6)
            p.ring(c, rx: 0.42, ry: 0.07, angle: 0.25, bands: [(0xBFD8FF, 0.35, 0.008)], front: false)
            p.sphere(c, 0.28, (0xA8DCFF, 0x3A6FE0, 0x0E1F6A), rim: 0x6AA8FF) { p in
                for y in [0.40, 0.55, 0.64] {
                    p.ellipse(CGPoint(x: 0.5, y: y), 0.5, 0.015, angle: 0.05, p.color(0xD8F0FF, 0.25))
                }
                p.ellipse(CGPoint(x: 0.44, y: 0.47), 0.045, 0.025, angle: 0.05, p.color(0x0A1650, 0.5))
            }
            p.ring(c, rx: 0.42, ry: 0.07, angle: 0.25, bands: [(0xBFD8FF, 0.35, 0.008)], front: true)
        case "lava":
            p.background(0x2A0A06, 0x050101, stars: 16, seed: 7)
            p.glow(c, 0.42, p.color(0xFF5A1A, 0.45))
            p.sphere(c, 0.29, (0x5E2E22, 0x2A1210, 0x0A0404), rim: 0xFF6A2A) { p in
                p.cracks(c, 0.29, seed: 77, color: 0xFF7A1A)
            }
        case "ice":
            p.background(0x0F2A3A, 0x02080C, stars: 22, seed: 8)
            p.sphere(c, 0.29, (0xFFFFFF, 0xA8E4F0, 0x3A8AA8), rim: 0xC8F4FF) { p in
                for (y, a) in [(0.42, 0.12), (0.52, -0.1), (0.62, 0.08)] {
                    p.ellipse(CGPoint(x: 0.5, y: y), 0.3, 0.01, angle: a, p.color(0xFFFFFF, 0.45))
                }
                p.ellipse(CGPoint(x: 0.5, y: 0.23), 0.16, 0.06, angle: 0, p.color(0xFFFFFF, 0.9))
                p.ellipse(CGPoint(x: 0.5, y: 0.78), 0.14, 0.05, angle: 0, p.color(0xFFFFFF, 0.6))
            }
        case "sun":
            p.background(0x3A1A05, 0x0A0402, stars: 12, seed: 9)
            p.glow(c, 0.5, p.color(0xFFB040, 0.9))
            p.sphere(c, 0.22, (0xFFFBE0, 0xFFC03A, 0xF06A10), shade: false) { p in
                p.fill(CGPoint(x: 0.56, y: 0.55), 0.018, p.color(0xA03A08, 0.6))
                p.fill(CGPoint(x: 0.6, y: 0.5), 0.01, p.color(0xA03A08, 0.5))
            }
        case "blackhole":
            p.background(0x1C1040, 0x030108, stars: 26, seed: 10)
            let disk: [(UInt32, CGFloat, CGFloat)] = [(0xFF8A2A, 0.45, 0.07), (0xFFC060, 0.75, 0.035), (0xFFF4D0, 0.95, 0.014)]
            p.ring(c, rx: 0.4, ry: 0.11, angle: -0.18, bands: disk, front: false)
            p.strokeCircle(c, 0.19, width: 0.03, p.color(0xFFC880, 0.75), glow: 0.05)
            p.fill(c, 0.165, p.color(0x000000))
            p.ring(c, rx: 0.4, ry: 0.11, angle: -0.18, bands: disk, front: true)
        case "nebula":
            p.background(0x14082A, 0x020108, stars: 30, seed: 11)
            p.glow(CGPoint(x: 0.36, y: 0.40), 0.34, p.color(0xFF4FA8, 0.6))
            p.glow(CGPoint(x: 0.64, y: 0.56), 0.32, p.color(0x3AD0FF, 0.5))
            p.glow(CGPoint(x: 0.48, y: 0.70), 0.28, p.color(0x8A5AFF, 0.55))
            p.glow(CGPoint(x: 0.55, y: 0.45), 0.12, p.color(0xFFFFFF, 0.8))
            p.sparkle(CGPoint(x: 0.55, y: 0.45), 0.22, alpha: 0.95)
            p.sparkle(CGPoint(x: 0.3, y: 0.66), 0.08, alpha: 0.7)
        case "galaxy":
            p.background(0x0C0C2A, 0x010106, stars: 24, seed: 12)
            p.glow(c, 0.42, p.color(0x5A6AFF, 0.25))
            p.spiral(c, seed: 12)
            p.glow(c, 0.13, p.color(0xFFF2D0, 1))
        case "comet":
            p.background(0x0A1838, 0x01040C, stars: 26, seed: 13)
            let head = CGPoint(x: 0.66, y: 0.34)
            p.tail(from: head, angle: 2.25, length: 0.8, spread: 0.16, p.color(0xFFFFFF, 0.55))
            p.tail(from: head, angle: 2.4, length: 0.85, spread: 0.07, p.color(0x7FE0FF, 0.75))
            p.glow(head, 0.1, p.color(0xBFF2FF, 0.9))
            p.fill(head, 0.028, p.color(0xFFFFFF))
        case "binary":
            p.background(0x1A0A2A, 0x040108, stars: 24, seed: 14)
            p.orbit(c, rx: 0.3, ry: 0.13, angle: -0.5)
            p.glow(CGPoint(x: 0.38, y: 0.56), 0.26, p.color(0xFF9A3A, 0.6))
            p.glow(CGPoint(x: 0.68, y: 0.38), 0.18, p.color(0x6AA8FF, 0.6))
            p.sphere(CGPoint(x: 0.38, y: 0.56), 0.14, (0xFFF0C0, 0xFFA040, 0xD05010), shade: false)
            p.sphere(CGPoint(x: 0.68, y: 0.38), 0.085, (0xF0F8FF, 0x8AC4FF, 0x3A6AD8), shade: false)
        case "crescent":
            p.background(0x0D1640, 0x02040E, stars: 30, seed: 15)
            p.fill(c, 0.27, p.color(0xC0D0FF, 0.1))
            p.crescent(c, 0.27, cut: CGPoint(x: 0.62, y: 0.42), cutRadius: 0.24, (0xFFFAE8, 0xF3DCA0, 0xC9A860))
            p.sparkle(CGPoint(x: 0.74, y: 0.7), 0.1, alpha: 0.85)
        case "ringworld":
            p.background(0x1D0B33, 0x05020C, stars: 22, seed: 16)
            let bands: [(UInt32, CGFloat, CGFloat)] = [(0xFF9AD8, 0.65, 0.03), (0xFFD8F4, 0.5, 0.012)]
            p.ring(c, rx: 0.4, ry: 0.13, angle: 0.45, bands: bands, front: false)
            p.sphere(c, 0.2, (0xF4C0FF, 0xA050E0, 0x3A1470), rim: 0xE0A0FF) { p in
                p.ellipse(CGPoint(x: 0.5, y: 0.47), 0.3, 0.02, angle: 0.45, p.color(0xFFE0FF, 0.3))
                p.ellipse(CGPoint(x: 0.5, y: 0.56), 0.3, 0.015, angle: 0.45, p.color(0x5A1A90, 0.4))
            }
            p.ring(c, rx: 0.4, ry: 0.13, angle: 0.45, bands: bands, front: true)
            p.sphere(CGPoint(x: 0.22, y: 0.76), 0.045, (0xFFE0F0, 0xC890B0, 0x4A2A40))
        default: // saturn
            p.background(0x2A1F5C, 0x0B0820, stars: 22, seed: 1)
            let bands: [(UInt32, CGFloat, CGFloat)] = [(0xE8C99A, 0.8, 0.034), (0xB98D5A, 0.55, 0.016)]
            p.ring(c, rx: 0.43, ry: 0.11, angle: -0.35, bands: bands, front: false)
            p.sphere(c, 0.22, (0xFFE6B8, 0xE0A860, 0x7A4A20), rim: 0xFFD8A0) { p in
                for (i, y) in [0.38, 0.46, 0.54, 0.62].enumerated() {
                    p.ellipse(CGPoint(x: 0.5, y: y), 0.4, 0.018, angle: -0.35, p.color(i % 2 == 0 ? 0x9A6A3A : 0xFFF0D0, 0.35))
                }
            }
            p.ring(c, rx: 0.43, ry: 0.11, angle: -0.35, bands: bands, front: true)
        }
    }
}

/// 在 0…1 的单位坐标里画；s 是实际边长（点），阴影模糊不受坐标变换影响，要乘回去
private struct Painter {
    let ctx: CGContext
    let s: CGFloat

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: Self.space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, alpha])!
    }

    private func clear(_ c: CGColor) -> CGColor { c.copy(alpha: 0)! }

    private func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient {
        CGGradient(colorsSpace: Self.space, colors: colors as CFArray, locations: locations)!
    }

    private func rect(_ c: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }

    func fill(_ c: CGPoint, _ r: CGFloat, _ color: CGColor) {
        ctx.setFillColor(color)
        ctx.fillEllipse(in: rect(c, r))
    }

    func ellipse(_ c: CGPoint, _ rx: CGFloat, _ ry: CGFloat, angle: CGFloat, _ color: CGColor) {
        ctx.saveGState()
        ctx.translateBy(x: c.x, y: c.y)
        ctx.rotate(by: angle)
        ctx.setFillColor(color)
        ctx.fillEllipse(in: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2))
        ctx.restoreGState()
    }

    /// 从中心向外淡出的光晕
    func glow(_ c: CGPoint, _ r: CGFloat, _ color: CGColor) {
        ctx.drawRadialGradient(gradient([color, color.copy(alpha: color.alpha * 0.35)!, clear(color)], [0, 0.4, 1]),
                               startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [])
    }

    /// 深空底色 + 星点；之后所有内容都裁在圆里
    func background(_ top: UInt32, _ bottom: UInt32, stars: Int, seed: UInt64) {
        ctx.addEllipse(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.clip()
        ctx.drawRadialGradient(gradient([color(top), color(bottom)]), startCenter: CGPoint(x: 0.3, y: 0.2), startRadius: 0,
                               endCenter: CGPoint(x: 0.5, y: 0.55), endRadius: 0.8, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        var rng = SeededRandom(seed)
        for i in 0..<stars {
            let p = CGPoint(x: rng.next(), y: rng.next())
            let r = 0.004 + rng.next() * 0.008
            fill(p, r, color(0xFFFFFF, 0.25 + rng.next() * 0.6))
            if i % 9 == 0 { sparkle(p, 0.035 + rng.next() * 0.03, alpha: 0.6) }
        }
    }

    /// 四角星芒
    func sparkle(_ c: CGPoint, _ size: CGFloat, alpha: CGFloat) {
        let white = color(0xFFFFFF, alpha)
        ellipse(c, size / 2, size * 0.05, angle: 0, white)
        ellipse(c, size / 2, size * 0.05, angle: .pi / 2, white)
        glow(c, size * 0.3, color(0xFFFFFF, alpha * 0.8))
    }

    /// 球体：左上受光的渐变，features 画在球面上（已裁剪），shade 时加明暗交界和高光，rim 是大气辉光
    func sphere(_ c: CGPoint, _ r: CGFloat, _ colors: (UInt32, UInt32, UInt32), shade: Bool = true, rim: UInt32? = nil,
                corona: Bool = true, features: ((Painter) -> Void)? = nil) {
        let light = CGPoint(x: c.x - r * 0.4, y: c.y - r * 0.45)
        if !shade, corona {
            // 恒星自己发光：外面一圈柔光
            glow(c, r * 1.5, color(colors.1, 0.5))
        }
        ctx.saveGState()
        ctx.addEllipse(in: rect(c, r))
        ctx.clip()
        ctx.drawRadialGradient(gradient([color(colors.0), color(colors.1), color(colors.2)], [0, 0.55, 1]),
                               startCenter: light, startRadius: 0, endCenter: c, endRadius: r * 1.05,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        features?(self)
        if shade {
            let black = color(0x000000, 1)
            ctx.drawRadialGradient(gradient([clear(black), black.copy(alpha: 0.2)!, black.copy(alpha: 0.8)!], [0, 0.5, 1]),
                                   startCenter: light, startRadius: r * 0.2, endCenter: light, endRadius: r * 1.75,
                                   options: [.drawsAfterEndLocation])
            glow(light, r * 0.4, color(0xFFFFFF, 0.3))
        }
        ctx.restoreGState()
        if let rim {
            ctx.saveGState()
            // 只要一圈柔和的辉光，不要像描边
            ctx.setShadow(offset: .zero, blur: 0.06 * s, color: color(rim, 0.8))
            ctx.setStrokeColor(color(rim, 0.22))
            ctx.setLineWidth(0.006)
            ctx.strokeEllipse(in: rect(c, r))
            ctx.restoreGState()
        }
    }

    func strokeCircle(_ c: CGPoint, _ r: CGFloat, width: CGFloat, _ color: CGColor, glow blur: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: blur * s, color: color)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.strokeEllipse(in: rect(c, r))
        ctx.restoreGState()
    }

    /// 行星环 / 吸积盘：先画后半圈（被球挡住的那侧），球画完再画前半圈
    func ring(_ c: CGPoint, rx: CGFloat, ry: CGFloat, angle: CGFloat, bands: [(UInt32, CGFloat, CGFloat)], front: Bool) {
        ctx.saveGState()
        ctx.translateBy(x: c.x, y: c.y)
        ctx.rotate(by: angle)
        ctx.clip(to: CGRect(x: -1, y: front ? 0 : -1, width: 2, height: 1))
        for (i, band) in bands.enumerated() {
            // 外圈到内圈依次缩小
            let k = 1 - CGFloat(i) * 0.1
            ctx.setStrokeColor(color(band.0, band.1))
            ctx.setLineWidth(band.2)
            if i == bands.count - 1 { ctx.setShadow(offset: .zero, blur: 0.02 * s, color: color(band.0, 0.8)) }
            ctx.strokeEllipse(in: CGRect(x: -rx * k, y: -ry * k, width: rx * k * 2, height: ry * k * 2))
        }
        ctx.restoreGState()
    }

    /// 虚线轨道
    func orbit(_ c: CGPoint, rx: CGFloat, ry: CGFloat, angle: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: c.x, y: c.y)
        ctx.rotate(by: angle)
        ctx.setLineDash(phase: 0, lengths: [0.018, 0.018])
        ctx.setStrokeColor(color(0xFFFFFF, 0.3))
        ctx.setLineWidth(0.006)
        ctx.strokeEllipse(in: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2))
        ctx.restoreGState()
    }

    /// 熔岩星球表面发光的裂缝
    func cracks(_ c: CGPoint, _ r: CGFloat, seed: UInt64, color hex: UInt32) {
        var rng = SeededRandom(seed)
        let path = CGMutablePath()
        for _ in 0..<7 {
            var p = CGPoint(x: c.x + (rng.next() - 0.5) * r * 1.6, y: c.y + (rng.next() - 0.5) * r * 1.6)
            var heading = rng.next() * .pi * 2
            path.move(to: p)
            for _ in 0..<5 {
                heading += (rng.next() - 0.5) * 1.4
                p = CGPoint(x: p.x + cos(heading) * 0.05, y: p.y + sin(heading) * 0.05)
                path.addLine(to: p)
            }
        }
        ctx.saveGState()
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.addPath(path)
        ctx.setShadow(offset: .zero, blur: 0.03 * s, color: color(hex, 1))
        ctx.setStrokeColor(color(hex, 0.95))
        ctx.setLineWidth(0.014)
        ctx.strokePath()
        ctx.addPath(path)
        ctx.setStrokeColor(color(0xFFE08A, 0.9))
        ctx.setLineWidth(0.005)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 斜着的螺旋星系：两条旋臂上的星点
    func spiral(_ c: CGPoint, seed: UInt64) {
        var rng = SeededRandom(seed)
        ctx.saveGState()
        ctx.translateBy(x: c.x, y: c.y)
        ctx.rotate(by: -0.45)
        ctx.scaleBy(x: 1, y: 0.58)
        for arm in 0..<2 {
            for i in 0..<170 {
                let t = CGFloat(i) / 170
                let angle = t * .pi * 3.1 + CGFloat(arm) * .pi
                let radius = 0.04 + t * 0.38
                let p = CGPoint(x: cos(angle) * radius + (rng.next() - 0.5) * 0.04, y: sin(angle) * radius + (rng.next() - 0.5) * 0.04)
                let hex: UInt32 = rng.next() > 0.6 ? 0xBFD0FF : (rng.next() > 0.8 ? 0xFFB0E0 : 0xFFFFFF)
                fill(p, 0.004 + (1 - t) * 0.006, color(hex, (1 - t * 0.8) * (0.5 + rng.next() * 0.5)))
            }
        }
        ctx.restoreGState()
    }

    /// 彗尾：从彗头往 angle 方向展开、渐隐的扇形
    func tail(from head: CGPoint, angle: CGFloat, length: CGFloat, spread: CGFloat, _ color: CGColor) {
        ctx.saveGState()
        ctx.translateBy(x: head.x, y: head.y)
        ctx.rotate(by: angle)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: -0.03))
        path.addQuadCurve(to: CGPoint(x: length, y: -spread), control: CGPoint(x: length * 0.4, y: -spread * 0.5))
        path.addLine(to: CGPoint(x: length, y: spread))
        path.addQuadCurve(to: CGPoint(x: 0, y: 0.03), control: CGPoint(x: length * 0.4, y: spread * 0.5))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.clip()
        ctx.drawLinearGradient(gradient([color, clear(color)]), start: .zero, end: CGPoint(x: length, y: 0), options: [])
        ctx.restoreGState()
    }

    /// 月牙：整个圆减去偏移的圆
    func crescent(_ c: CGPoint, _ r: CGFloat, cut: CGPoint, cutRadius: CGFloat, _ colors: (UInt32, UInt32, UInt32)) {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 0.06 * s, color: color(colors.1, 0.8))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.addRect(CGRect(x: -1, y: -1, width: 3, height: 3))
        ctx.addEllipse(in: rect(cut, cutRadius))
        ctx.clip(using: .evenOdd)
        sphere(c, r, colors, shade: false, corona: false)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

/// 固定种子的伪随机数：同一个头像每次画出来都一样
private struct SeededRandom {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat(state >> 33) / CGFloat(1 << 31)
    }
}
