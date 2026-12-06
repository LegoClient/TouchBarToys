import AppKit

/// Brightness and volume, drawn by hand like everything else on the bar.
///
/// Each control is a pill that fills from the left as the level rises, with
/// its icon in the cap at the left end and the level at the right. Touch
/// anywhere along a pill to set it, or drag. Tapping the speaker mutes.
///
/// Double-tapping the scene opens the panel. A double tap on empty space or
/// in place over a control closes it again, so does the X, and so does
/// leaving it alone for a few seconds.
final class ControlPanel {

    /// What a touch landed on.
    enum Hit: Equatable { case none, close, brightnessIcon, brightness, volumeIcon, volume }

    private enum Drag { case none, brightness, volume }

    // the live values
    private var brightness = 0.0
    private var volume = 0.0
    private var muted = false
    private var brightnessOK = true
    private var volumeOK = true
    private var volumeFixed = false

    // what's drawn, easing toward the live values so a tap glides there
    private var shownBrightness = 0.0
    private var shownVolume = 0.0

    private var drag: Drag = .none
    /// A touch that started on an icon. It's a tap (mute, for the speaker)
    /// unless it slides far enough to become a drag along the pill.
    private var iconTouch: (hit: Hit, x: CGFloat)?
    private var pressBrightness = 0.0
    private var pressVolume = 0.0
    private var bump = 0.0
    private var sinceRefresh = 9.0
    private var undo: (brightness: Double, volume: Double, muted: Bool)?

    private(set) var isOpen = false
    /// 0 when hidden, 1 when fully in, animated between.
    private var appear = 0.0
    var isVisible: Bool { isOpen || appear > 0 }
    /// Off for `--present`, which holds the panel up to be photographed.
    var autoHide = true
    private var untouched = 0.0
    static let autoHideAfter = 8.0

    func open() {
        // also when reopened mid fade-out, which skips the snap below
        refresh()
        if !isVisible {
            shownBrightness = brightness
            shownVolume = muted ? 0 : volume
        }
        isOpen = true
        untouched = 0
    }

    func close() {
        isOpen = false
        drag = .none
        iconTouch = nil
    }

    /// Remember the values before a tap is applied. If that tap turns out to
    /// be the first half of the double tap that closes the panel, it shouldn't
    /// have moved a slider, so `revertLastTap` puts things back.
    func checkpoint() {
        undo = (brightness, volume, muted)
    }

    func revertLastTap() {
        defer { undo = nil }
        guard let undo else { return }
        if undo.brightness != brightness {
            brightness = undo.brightness
            SystemControls.brightness = brightness
        }
        if undo.volume != volume {
            volume = undo.volume
            SystemControls.volume = volume
        }
        if undo.muted != muted {
            muted = undo.muted
            SystemControls.muted = muted
        }
        drag = .none
        iconTouch = nil
    }

    /// Pull the live values in. Skipped mid-drag so the slider doesn't fight
    /// the finger while the system catches up.
    func refresh() {
        guard drag == .none else { return }
        brightnessOK = SystemControls.brightnessAvailable
        brightness = brightnessOK ? SystemControls.brightness : 0
        volumeOK = SystemControls.volumeAvailable
        volumeFixed = volumeOK && !SystemControls.volumeSettable
        volume = volumeOK ? SystemControls.volume : 0
        muted = volumeOK && SystemControls.muted
    }

    /// Returns true when the panel has been left alone long enough to go.
    func update(dt: Double) -> Bool {
        appear = isOpen ? min(1, appear + dt / 0.22) : max(0, appear - dt / 0.16)
        guard isVisible else { return false }
        sinceRefresh += dt
        if isOpen, sinceRefresh >= 0.4 {
            sinceRefresh = 0
            refresh()
        }
        // follow the finger closely, glide after a tap or a key press
        let rate = drag == .none ? 16.0 : 45.0
        let k = min(1, rate * dt)
        shownBrightness += (brightness - shownBrightness) * k
        shownVolume += ((muted ? 0 : volume) - shownVolume) * k
        let p = min(1, dt * 14)
        pressBrightness += ((drag == .brightness ? 1 : 0) - pressBrightness) * p
        pressVolume += ((drag == .volume ? 1 : 0) - pressVolume) * p
        bump = max(0, bump - dt * 4)
        if drag == .none, iconTouch == nil { untouched += dt } else { untouched = 0 }
        return autoHide && isOpen && untouched > Self.autoHideAfter
    }

    // MARK: - Layout

    private struct Layout {
        var brightness: CGRect, volume: CGRect, close: CGRect
    }

    /// Width of the cap at each pill's left end, where the icon sits.
    private static let cap: CGFloat = 26

    /// Two pills and the X, hard against the right end. The left of the bar
    /// stays clear so the scene behind is still visible.
    private func layout(_ size: CGSize) -> Layout {
        let h = size.height
        let d: CGFloat = 22
        let close = CGRect(x: size.width - 10 - d, y: (h - d) / 2, width: d, height: d)
        let pillH: CGFloat = 22, gap: CGFloat = 10
        let pillW = min(260, max(150, size.width * 0.24))
        let volume = CGRect(x: close.minX - gap - pillW, y: (h - pillH) / 2,
                            width: pillW, height: pillH)
        return Layout(brightness: volume.offsetBy(dx: -(pillW + gap), dy: 0),
                      volume: volume, close: close)
    }

    /// The stretch of a pill that maps to 0...1: from the end of the cap to
    /// the far end, so a level of zero still leaves the cap lit.
    private func fraction(_ x: CGFloat, _ pill: CGRect) -> Double {
        let lo = pill.minX + Self.cap
        return Double(min(1, max(0, (x - lo) / (pill.maxX - lo))))
    }

    private func fillEnd(_ v: Double, _ pill: CGRect) -> CGFloat {
        let lo = pill.minX + Self.cap
        return lo + (pill.maxX - lo) * CGFloat(min(1, max(0, v)))
    }

    /// Where on the brightness pill a given level sits. For `--testgesture`.
    func brightnessPoint(for value: Double, size: CGSize) -> CGPoint {
        let pill = layout(size).brightness
        return CGPoint(x: fillEnd(value, pill), y: pill.midY)
    }

    /// The middle of the speaker icon, across the bar. For `--testgesture`.
    func volumeIconX(size: CGSize) -> CGFloat {
        layout(size).volume.minX + Self.cap / 2
    }

    // MARK: - Input

    /// Hit-testing goes by x alone: the bar is only 30pt tall, so anywhere
    /// above or below a pill counts as on it. The left of the bar is empty,
    /// and a touch there must not grab the nearest slider.
    func hit(_ p: CGPoint, size: CGSize) -> Hit {
        let l = layout(size)
        if p.x >= l.close.minX - 7 { return .close }
        if p.x >= l.volume.minX - 4, p.x <= l.volume.maxX + 4 {
            return p.x < l.volume.minX + Self.cap ? .volumeIcon : .volume
        }
        if p.x >= l.brightness.minX - 4, p.x <= l.brightness.maxX + 4 {
            return p.x < l.brightness.minX + Self.cap ? .brightnessIcon : .brightness
        }
        return .none
    }

    /// Returns true when the panel wants to be dismissed.
    func began(at p: CGPoint, size: CGSize) -> Bool {
        untouched = 0
        let l = layout(size)
        let h = hit(p, size: size)
        switch h {
        case .close:
            return true
        case .brightnessIcon, .volumeIcon:
            iconTouch = (h, p.x)
        case .brightness:
            drag = .brightness
            setBrightness(p.x, l)
        case .volume:
            drag = .volume
            setVolume(p.x, l)
        case .none:
            break
        }
        return false
    }

    func moved(at p: CGPoint, size: CGSize) {
        untouched = 0
        let l = layout(size)
        if let touch = iconTouch, abs(p.x - touch.x) > 6 {
            // slid off the icon, so it's a drag along the pill after all
            drag = touch.hit == .volumeIcon ? .volume : .brightness
            iconTouch = nil
        }
        switch drag {
        case .brightness: setBrightness(p.x, l)
        case .volume: setVolume(p.x, l)
        case .none: break
        }
    }

    func ended() {
        if let touch = iconTouch, touch.hit == .volumeIcon, volumeOK {
            SystemControls.muted = !muted
            bump = 1
            // An output without a mute switch is muted by turning it down,
            // and unmuting puts the level back. Some can't be muted at all.
            // Read what actually happened rather than assume it worked.
            muted = SystemControls.muted
            volume = SystemControls.volume
            sinceRefresh = 0
        }
        iconTouch = nil
        drag = .none
    }

    private func setBrightness(_ x: CGFloat, _ l: Layout) {
        guard brightnessOK else { return }
        brightness = max(SystemControls.minimumBrightness, fraction(x, l.brightness))
        SystemControls.brightness = brightness
    }

    private func setVolume(_ x: CGFloat, _ l: Layout) {
        guard volumeOK, !volumeFixed else { return }
        volume = fraction(x, l.volume)
        SystemControls.volume = volume
        if volume > 0.001 { muted = false }
    }

    // MARK: - Drawing

    private static let rgb = CGColorSpaceCreateDeviceRGB()

    private static func gradient(_ colors: [(CGFloat, CGFloat, CGFloat, CGFloat)],
                                 _ stops: [CGFloat]) -> CGGradient {
        let cg = colors.map { CGColor(colorSpace: rgb, components: [$0.0, $0.1, $0.2, $0.3])! }
        return CGGradient(colorsSpace: rgb, colors: cg as CFArray, locations: stops)!
    }

    private static let warm = gradient([(1.00, 0.50, 0.12, 1), (1.00, 0.76, 0.26, 1),
                                        (1.00, 0.94, 0.66, 1)], [0, 0.55, 1])
    private static let cool = gradient([(0.42, 0.30, 1.00, 1), (0.20, 0.58, 1.00, 1),
                                        (0.42, 0.92, 1.00, 1)], [0, 0.55, 1])
    private static let grey = gradient([(0.34, 0.34, 0.37, 1), (0.48, 0.48, 0.52, 1)], [0, 1])
    private static let glass = gradient([(1, 1, 1, 0.17), (1, 1, 1, 0.07)], [0, 1])
    private static let gloss = gradient([(1, 1, 1, 0.30), (1, 1, 1, 0)], [0, 1])
    private static let warmGlow = CGColor(red: 1, green: 0.68, blue: 0.25, alpha: 1)
    private static let coolGlow = CGColor(red: 0.30, green: 0.62, blue: 1, alpha: 1)

    private static let font: CTFont = {
        let base = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded),
              let f = NSFont(descriptor: rounded, size: 10.5) else { return base }
        return f
    }()

    /// The scene dimmed behind the controls, then the controls sliding in.
    func drawOver(in ctx: CGContext, size: CGSize) {
        guard appear > 0 else { return }
        let e = CGFloat(1 - pow(1 - appear, 3))
        let l = layout(size)

        // Light over the scene, dark behind the controls, blended between.
        let fade0 = l.brightness.minX - 90, fade1 = l.brightness.minX - 8
        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.4 * e))
        ctx.fill(CGRect(x: 0, y: 0, width: max(0, fade0), height: size.height))
        ctx.clip(to: CGRect(x: fade0, y: 0, width: size.width - fade0, height: size.height))
        let dim = CGGradient(colorsSpace: Self.rgb,
                             colors: [CGColor(gray: 0, alpha: 0.4 * e),
                                      CGColor(gray: 0, alpha: 0.86 * e)] as CFArray,
                             locations: [0, 1])!
        ctx.drawLinearGradient(dim, start: CGPoint(x: fade0, y: 0), end: CGPoint(x: fade1, y: 0),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()

        ctx.saveGState()
        if e < 1 {
            // in as a group, so the layers of each pill don't show through
            // one another while it's half transparent
            ctx.setAlpha(e)
            ctx.translateBy(x: (1 - e) * 26, y: 0)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        draw(in: ctx, size: size)
        if e < 1 { ctx.endTransparencyLayer() }
        ctx.restoreGState()
    }

    /// The controls alone, fully in.
    func draw(in ctx: CGContext, size: CGSize) {
        let l = layout(size)
        let bLabel = brightnessOK ? "\(Int((brightness * 100).rounded()))%" : "N/A"
        pill(ctx, l.brightness, level: shownBrightness, fill: brightnessOK ? Self.warm : nil,
             glow: Self.warmGlow, press: pressBrightness, label: bLabel) { ctx, c, ink in
            Self.sun(ctx, c, level: self.shownBrightness, ink: ink)
        }

        let vLabel = !volumeOK ? "N/A" : muted ? "Muted" : volumeFixed ? "Fixed"
            : "\(Int((volume * 100).rounded()))%"
        let live = volumeOK && !volumeFixed && !muted
        // muted, the old level stays as a ghost so you can see what comes back
        let ghost = muted ? volume : nil
        pill(ctx, l.volume, level: volumeFixed ? volume : shownVolume,
             fill: live ? Self.cool : (volumeOK ? Self.grey : nil),
             glow: Self.coolGlow, press: pressVolume, label: vLabel, ghost: ghost,
             pop: bump, marker: live) { ctx, c, ink in
            Self.speaker(ctx, c, level: self.muted ? 0 : self.volume, muted: self.muted, ink: ink)
        }

        closeButton(ctx, l.close)
    }

    private func pill(_ ctx: CGContext, _ rect: CGRect, level: Double, fill: CGGradient?,
                      glow: CGColor, press: Double, label: String, ghost: Double? = nil,
                      pop: Double = 0, marker: Bool = true,
                      icon: (CGContext, CGPoint, CGColor) -> Void) {
        let grow = CGFloat(1.5 * press)
        let r = rect.insetBy(dx: -grow, dy: -grow)
        let radius = r.height / 2
        let shape = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius,
                           transform: nil)

        // lifts and glows while a finger is on it
        if press > 0.01 {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 8,
                          color: glow.copy(alpha: CGFloat(0.65 * press)))
            ctx.addPath(shape)
            ctx.setFillColor(CGColor(gray: 0.05, alpha: 1))
            ctx.fillPath()
            ctx.restoreGState()
        }

        // the empty track: dark glass, lighter at the top
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.setFillColor(CGColor(gray: 0.04, alpha: 0.9))
        ctx.fill(r)
        ctx.drawLinearGradient(Self.glass, start: CGPoint(x: 0, y: r.maxY),
                               end: CGPoint(x: 0, y: r.minY), options: [])
        ctx.restoreGState()

        // the filled part, a capsule of its own inside the pill
        let end = max(r.minX + Self.cap, fillEnd(level, rect) + grow)
        let filled = CGRect(x: r.minX, y: r.minY, width: end - r.minX, height: r.height)
        let capsule = CGPath(roundedRect: filled, cornerWidth: radius, cornerHeight: radius,
                             transform: nil)
        if let ghost {
            let g = CGRect(x: r.minX, y: r.minY,
                           width: max(Self.cap, fillEnd(ghost, rect) + grow - r.minX),
                           height: r.height)
            ctx.addPath(CGPath(roundedRect: g, cornerWidth: radius, cornerHeight: radius,
                               transform: nil))
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.10))
            ctx.fillPath()
        }
        if let fill {
            ctx.saveGState()
            ctx.addPath(capsule)
            ctx.clip()
            // anchored to the whole pill, so filling up reveals more of it
            ctx.drawLinearGradient(fill, start: CGPoint(x: r.minX, y: 0),
                                   end: CGPoint(x: r.maxX, y: 0), options: [])
            ctx.drawLinearGradient(Self.gloss, start: CGPoint(x: 0, y: r.maxY),
                                   end: CGPoint(x: 0, y: r.midY), options: [])
            // A bright edge where the level is. It fades as the fill shrinks
            // back into the cap, where it would sit on the icon.
            let clear = min(1, max(0, (end - r.minX - Self.cap - grow) / 10))
            if marker, clear > 0 {
                let bar = CGRect(x: end - 6.5 - grow * 0.5, y: r.midY - 7 - grow,
                                 width: 2.5 + grow * 0.6, height: 14 + 2 * grow)
                ctx.addPath(CGPath(roundedRect: bar, cornerWidth: bar.width / 2,
                                   cornerHeight: bar.width / 2, transform: nil))
                ctx.setFillColor(CGColor(gray: 1, alpha: 0.92 * clear))
                ctx.fillPath()
            }
            ctx.restoreGState()
        }

        // a hairline rim, brighter along the top edge
        ctx.addPath(CGPath(roundedRect: r.insetBy(dx: 0.25, dy: 0.25),
                           cornerWidth: radius - 0.25, cornerHeight: radius - 0.25,
                           transform: nil))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.13))
        ctx.setLineWidth(0.5)
        ctx.strokePath()

        // the icon, dark on the lit cap; it jumps a little when tapped
        let iconCenter = CGPoint(x: r.minX + Self.cap / 2 + 1, y: r.midY)
        ctx.saveGState()
        if pop > 0 {
            let s = 1 + 0.25 * CGFloat(sin(pop * .pi))
            ctx.translateBy(x: iconCenter.x, y: iconCenter.y)
            ctx.scaleBy(x: s, y: s)
            ctx.translateBy(x: -iconCenter.x, y: -iconCenter.y)
        }
        icon(ctx, iconCenter, fill == nil ? CGColor(gray: 0.6, alpha: 1)
             : CGColor(gray: 0.06, alpha: 0.88))
        ctx.restoreGState()

        // the level: dark where it sits on the fill, light where it doesn't
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: label, attributes: [kCTFontAttributeName as NSAttributedString.Key: Self.font,
                                        kCTForegroundColorFromContextAttributeName
                                            as NSAttributedString.Key: true]))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let origin = CGPoint(x: r.maxX - 9 - width, y: r.midY - CTFontGetCapHeight(Self.font) / 2)
        func text(_ color: CGColor) {
            ctx.setFillColor(color)
            ctx.textMatrix = .identity
            ctx.textPosition = origin
            CTLineDraw(line, ctx)
        }
        ctx.saveGState()
        ctx.addPath(capsule)
        ctx.clip()
        text(fill == nil ? CGColor(gray: 0.95, alpha: 0.9) : CGColor(gray: 0.05, alpha: 0.85))
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addRect(r.insetBy(dx: -2, dy: -2))
        ctx.addPath(capsule)
        ctx.clip(using: .evenOdd)
        text(CGColor(gray: 1, alpha: fill == nil ? 0.5 : 0.88))
        ctx.restoreGState()
    }

    private func closeButton(_ ctx: CGContext, _ r: CGRect) {
        ctx.saveGState()
        ctx.addEllipse(in: r)
        ctx.clip()
        ctx.setFillColor(CGColor(gray: 0.04, alpha: 0.9))
        ctx.fill(r)
        ctx.drawLinearGradient(Self.glass, start: CGPoint(x: 0, y: r.maxY),
                               end: CGPoint(x: 0, y: r.minY), options: [])
        ctx.restoreGState()
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.13))
        ctx.setLineWidth(0.5)
        ctx.strokeEllipse(in: r.insetBy(dx: 0.25, dy: 0.25))

        ctx.setStrokeColor(CGColor(gray: 0.9, alpha: 1))
        ctx.setLineWidth(1.6)
        ctx.setLineCap(.round)
        let i: CGFloat = 7.5
        ctx.move(to: CGPoint(x: r.minX + i, y: r.minY + i))
        ctx.addLine(to: CGPoint(x: r.maxX - i, y: r.maxY - i))
        ctx.move(to: CGPoint(x: r.minX + i, y: r.maxY - i))
        ctx.addLine(to: CGPoint(x: r.maxX - i, y: r.minY + i))
        ctx.strokePath()
    }

    /// A sun whose rays grow with the brightness.
    private static func sun(_ ctx: CGContext, _ c: CGPoint, level: Double, ink: CGColor) {
        ctx.setFillColor(ink)
        ctx.fillEllipse(in: CGRect(x: c.x - 3.3, y: c.y - 3.3, width: 6.6, height: 6.6))
        ctx.setStrokeColor(ink)
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        let inner: CGFloat = 5.4
        let outer = inner + 0.9 + 2.6 * CGFloat(min(1, max(0, level)))
        for i in 0..<8 {
            let a = CGFloat(i) / 8 * 2 * .pi
            ctx.move(to: CGPoint(x: c.x + cos(a) * inner, y: c.y + sin(a) * inner))
            ctx.addLine(to: CGPoint(x: c.x + cos(a) * outer, y: c.y + sin(a) * outer))
        }
        ctx.strokePath()
    }

    /// A speaker with a wave for each third of the volume, or a cross when
    /// muted.
    private static func speaker(_ ctx: CGContext, _ center: CGPoint, level: Double,
                                muted: Bool, ink: CGColor) {
        let c = CGPoint(x: center.x - 3.5, y: center.y)
        ctx.setFillColor(ink)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: c.x - 4.2, y: c.y - 2.4))
        ctx.addLine(to: CGPoint(x: c.x - 1.6, y: c.y - 2.4))
        ctx.addLine(to: CGPoint(x: c.x + 2.4, y: c.y - 5.8))
        ctx.addLine(to: CGPoint(x: c.x + 2.4, y: c.y + 5.8))
        ctx.addLine(to: CGPoint(x: c.x - 1.6, y: c.y + 2.4))
        ctx.addLine(to: CGPoint(x: c.x - 4.2, y: c.y + 2.4))
        ctx.closePath()
        ctx.fillPath()

        ctx.setStrokeColor(ink)
        ctx.setLineWidth(1.4)
        ctx.setLineCap(.round)
        if muted {
            let x = c.x + 6
            ctx.move(to: CGPoint(x: x, y: c.y - 2.8))
            ctx.addLine(to: CGPoint(x: x + 5.2, y: c.y + 2.8))
            ctx.move(to: CGPoint(x: x + 5.2, y: c.y - 2.8))
            ctx.addLine(to: CGPoint(x: x, y: c.y + 2.8))
            ctx.strokePath()
            return
        }
        let waves = level <= 0.001 ? 0 : level < 0.34 ? 1 : level < 0.67 ? 2 : 3
        for i in 0..<waves {
            ctx.addArc(center: CGPoint(x: c.x + 2.4, y: c.y), radius: 3.4 + CGFloat(i) * 2.8,
                       startAngle: -0.78, endAngle: 0.78, clockwise: false)
            ctx.strokePath()
        }
    }
}
