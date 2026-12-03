// The small indicator shown at the bottom right while Testarossa listens and works.
// A black disc with five strakes, after the fins of the car's side intakes: light runs in along
// them with the voice, the top one first. Phosphor glow and scanlines, and it switches off like
// a CRT: to a line, then to a point.

import AppKit
import QuartzCore

enum IndicatorMode { case listening, working, closing }

private func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: a)
}

private struct Spring {
    var x = 0.0, v = 0.0
    mutating func step(to target: Double, k: Double, c: Double, dt: Double) {
        v += (k * (target - x) - c * v) * dt
        x += v * dt
    }
}

/// Moves `x` towards `target` at `rate` per second, whatever the frame rate.
private func follow(_ x: Double, _ target: Double, _ rate: Double, _ dt: Double) -> Double {
    x + (target - x) * (1 - exp(-rate * dt))
}

private func smooth(_ x: Double) -> Double { let t = max(0, min(1, x)); return t * t * (3 - 2 * t) }

final class IndicatorState {
    static let diameter: CGFloat = 60      // points
    /// The light along each strake, from left to right: purple, red, orange.
    static let colours: [UInt32] = [0x8A3CFF, 0xFF2A1F, 0xFF8A1A]
    static let core: UInt32 = 0xFFF3D6
    static let strakes = 5
    /// How long the switch-off takes: the strakes draw back, then the disc folds to a line and a point.
    static let closingTime = 0.43

    var mode: IndicatorMode = .listening { didSet { if mode != oldValue { time = 0 } } }
    private(set) var frame = 0
    private(set) var level = 0.0                     // smoothed, 0…1
    private var time = 0.0                           // seconds in the current mode
    private var listen = 0.0, work = 0.0             // 0…1, eased
    private var fill = [Double](repeating: 0, count: IndicatorState.strakes)     // how far the light has run in
    private var slide = [Spring](repeating: Spring(), count: IndicatorState.strakes)   // how far each strake is out

    /// True once the switch-off has played to the end.
    var finished: Bool { mode == .closing && time >= Self.closingTime }

    func reset() {
        frame = 0; level = 0; time = 0; listen = 0; work = 0
        fill = fill.map { _ in 0 }
        slide = slide.map { _ in Spring() }
        mode = .listening
    }

    /// One animation step of `dt` seconds. `input` is the microphone level, 0…1.
    func step(input: Double, dt: Double = 0.04) {
        frame += 1
        let n = max(1, Int((dt / 0.012).rounded(.up)))      // small steps keep the springs the same at any frame rate
        for _ in 0..<n { advance(input: input, dt: dt / Double(n)) }
    }

    private func advance(input: Double, dt: Double) {
        time += dt
        let target = mode == .listening ? max(0, min(1, input)) : 0
        level = follow(level, target, target > level ? 42 : 11, dt)
        listen = follow(listen, mode == .listening ? 1 : 0, 18, dt)
        work = follow(work, mode == .working ? 1 : 0, 16, dt)
        for i in 0..<Self.strakes {
            // The strakes come out one after the other, and draw back when it is over.
            let out = mode == .working || (mode == .listening && time > Double(i) * 0.045)
            slide[i].step(to: out ? 1 : 0, k: 420, c: 30, dt: dt)
            // The voice runs in along the top strake; each one below follows the one above.
            let source = i == 0 ? pow(level, 0.75) * listen : fill[i - 1]
            fill[i] = follow(fill[i], source, source > fill[i] ? 34 : 9, dt)
        }
    }

    /// Draws into a square of `size` units. `blurScale` converts points to the context's base
    /// units for the glow (shadows ignore the current transform).
    func draw(in ctx: CGContext, size: CGFloat, blurScale: CGFloat = 1, scanlines: Bool = true) {
        let u = size / Self.diameter, c = CGPoint(x: size / 2, y: size / 2)
        let disc = CGRect(x: 0, y: 0, width: size, height: size)
        var sx: CGFloat = 1, sy: CGFloat = 1, flash: CGFloat = 0
        if mode == .closing {
            let t = max(0, min(1, (time - 0.22) / 0.2))
            sy = CGFloat(1 - 0.965 * smooth(t * 2))
            sx = CGFloat(1 - smooth(t * 2 - 1))
            flash = CGFloat(0.5 * t)
            if sx < 0.002 { return }
        }
        ctx.saveGState()
        ctx.setShouldAntialias(true)
        ctx.translateBy(x: c.x, y: c.y); ctx.scaleBy(x: sx, y: sy); ctx.translateBy(x: -c.x, y: -c.y)
        ctx.addEllipse(in: disc)
        ctx.clip()
        ctx.setFillColor(rgb(0x060606))
        ctx.fill(disc)

        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let light = CGGradient(colorsSpace: space, colors: Self.colours.map { rgb($0) } as CFArray, locations: [0, 0.5, 1])!
        func bar(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGPath {
            let r = min(w, h) / 2 * u * 0.999
            return CGPath(roundedRect: CGRect(x: x * u, y: (y - h / 2) * u, width: w * u, height: h * u),
                          cornerWidth: r, cornerHeight: r, transform: nil)
        }
        func fillLight(_ path: CGPath, alpha: CGFloat) {
            ctx.saveGState()
            ctx.addPath(path); ctx.clip()
            ctx.setAlpha(alpha)
            ctx.drawLinearGradient(light, start: CGPoint(x: 5 * u, y: 0), end: CGPoint(x: 55 * u, y: 0),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.restoreGState()
        }

        let h: CGFloat = 3.3
        for i in 0..<Self.strakes {
            // The top strake is the first; each one starts a little further in, like the rake of the fins.
            let y = 30 + CGFloat(2 - i) * 7.6, half = (26 * 26 - (y - 30) * (y - 30)).squareRoot() - 1.2
            let lean = CGFloat(i) * 1.1, x0 = 30 - half + lean
            let len = (2 * half - lean) * CGFloat(max(0, min(1.05, slide[i].x)))
            guard len > 0.5 else { continue }
            let whole = bar(x0, y, len, h)
            // Unlit: a faint trace, so the instrument is there before the voice.
            fillLight(whole, alpha: 0.17)

            // Working: a hot point runs down the rake, again and again.
            if work > 0.02 {
                var p = (time * 1.5 - Double(i) * 0.07).truncatingRemainder(dividingBy: 1.25)
                if p < 0 { p += 1.25 }
                let x = x0 + len * CGFloat(p - 0.12), w = CGFloat(work)
                let pulse = CGGradient(colorsSpace: space, colors: [rgb(0xFF2A1F, 0), rgb(0xFF8A1A, 0.95 * w), rgb(Self.core, w)] as CFArray,
                                       locations: [0, 0.75, 1])!
                ctx.saveGState()
                ctx.addPath(whole); ctx.clip()
                ctx.drawLinearGradient(pulse, start: CGPoint(x: (x - 9) * u, y: 0), end: CGPoint(x: (x + 3) * u, y: 0), options: [])
                ctx.restoreGState()
            }

            // Lit: the light with its halo, and a cream tip at the leading edge.
            // Between words it shrinks to a pilot light at the root of the strake, then fades.
            let f = CGFloat(fill[i]), a = max(0, min(1, (f - 0.008) / 0.04))
            guard a > 0.01 else { continue }
            let l = max(h, len * f), lit = bar(x0, y, l, h)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 4.5 * blurScale, color: rgb(0xFF2A1F, 0.9 * a))
            ctx.setFillColor(rgb(0xFF2A1F, a))
            ctx.addPath(lit); ctx.fillPath()
            ctx.restoreGState()
            fillLight(lit, alpha: a)
            ctx.setFillColor(rgb(Self.core, 0.9 * a * min(1, f * 3)))
            ctx.addPath(bar(x0 + l - 3.2, y, 3.2, h - 1.4)); ctx.fillPath()
        }

        // Scanlines.
        if scanlines {
            ctx.setFillColor(rgb(0x000000, 0.34))
            var y: CGFloat = 0
            while y < size { ctx.fill(CGRect(x: 0, y: y, width: size, height: 0.5 * u)); y += u }
        }
        // Switching off: the picture whitens as it folds.
        if flash > 0 { ctx.setFillColor(rgb(Self.core, flash)); ctx.fill(disc) }
        ctx.restoreGState()
    }
}

// MARK: - On screen

final class GlowView: NSView {
    let state = IndicatorState()
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: IndicatorState.diameter, height: IndicatorState.diameter))
    }
    required init?(coder: NSCoder) { fatalError() }
    private(set) var draws = 0
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        draws += 1
        state.draw(in: ctx, size: bounds.width)
    }
}

/// A click-through floating panel at the bottom right of the screen.
/// A new window is made for every showing and checked against the window server: a window kept
/// from hours earlier can be "visible" as far as the app knows and still never reach the screen.
final class Indicator {
    let view = GlowView()
    private var panel: NSPanel?
    private var timer: Timer?
    private var lastTick = CACurrentMediaTime()
    private var closeToken = 0
    var levelSource: () -> Double = { 0 }
    /// Called when the indicator could not be put on screen even with new windows.
    var onFailure: (() -> Void)?
    /// How the last showing went, for the log: "ok", "ok on retry 1", "FAILED"…
    private(set) var lastOutcome = "not shown"
    static let margin: CGFloat = 24

    private func makePanel(attempt: Int) -> NSPanel {
        let p = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        switch attempt {
        case 0: p.level = .statusBar; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        case 1: p.level = .statusBar; p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        default: p.level = .screenSaver; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
        return p
    }

    /// The window server's own answer to "is this window on the screen?".
    static func onScreen(_ w: NSWindow) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { ($0[kCGWindowNumber as String] as? Int) == w.windowNumber }
    }

    private func open(attempt: Int) {
        if let old = panel { old.contentView = NSView(); old.orderOut(nil); old.close() }
        let p = makePanel(attempt: attempt)
        p.contentView = view
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: (f.maxX - view.frame.width - Self.margin).rounded(),
                                     y: (f.minY + Self.margin).rounded()))
        }
        p.orderFrontRegardless()
        p.displayIfNeeded()         // painted now, not when the run loop next gets a turn
        panel = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.timer != nil, self.panel === p else { return }
            if Self.onScreen(p) {
                self.lastOutcome = attempt == 0 ? "ok" : "ok on retry \(attempt)"
            } else if attempt < 2 {
                self.open(attempt: attempt + 1)
            } else {
                self.lastOutcome = "FAILED"
                self.onFailure?()
            }
        }
    }

    func show(_ mode: IndicatorMode) {
        if timer != nil {
            // Asked for again before it had switched off: same window, from the top.
            if view.state.mode == .closing { view.state.reset(); closeToken += 1 }
            view.state.mode = mode
            return
        }
        view.state.reset()
        view.state.mode = mode
        lastOutcome = "unchecked"
        open(attempt: 0)
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CACurrentMediaTime(), dt = min(0.05, max(0.001, now - self.lastTick))
            self.lastTick = now
            self.view.state.step(input: self.levelSource(), dt: dt)
            self.view.needsDisplay = true
            if self.view.state.finished { self.close() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var diagnosis: String {
        guard let p = panel else { return "no window, last showing: \(lastOutcome)" }
        return "last showing \(lastOutcome), on screen now \(Self.onScreen(p)), \(view.state.frame) steps, \(view.draws) draws, frame \(p.frame)"
    }

    /// Plays the switch-off, then takes the window away. `now` skips the switch-off.
    func hide(now: Bool = false) {
        guard timer != nil else { return }
        if now { close(); return }
        guard view.state.mode != .closing else { return }
        view.state.mode = .closing
        closeToken += 1
        let token = closeToken
        // Should the animation never get to its end, the window still goes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.closeToken == token, self.view.state.mode == .closing else { return }
            self.close()
        }
    }

    private func close() {
        timer?.invalidate()
        timer = nil
        if let p = panel { p.contentView = NSView(); p.orderOut(nil); p.close() }
        panel = nil
    }

    deinit {
        timer?.invalidate()
        panel?.orderOut(nil)
    }
}

// MARK: - Previews (no microphone, no permissions)

/// A made-up voice: syllables in phrases with pauses. 25 steps a second.
func fakeLevel(_ frame: Int) -> Double {
    let t = Double(frame) / 25
    let phrase = max(0, sin(t * 1.9 + 0.4))
    let syllable = abs(sin(t * 8.5)) * (0.75 + 0.25 * sin(t * 23))
    return min(1, 0.04 + 0.96 * phrase.squareRoot() * syllable)
}

/// Writes frames of the indicator on a light and a dark ground: speaking, working, switching off.
func renderPreview(to dir: String, frames: Int = 170, listenFrames: Int = 115, workFrames: Int = 40) {
    let scale: CGFloat = 4, box = IndicatorState.diameter * scale, pad: CGFloat = 80
    let W = Int(pad * 4 + box * 2), H = Int(pad * 2 + box)
    let states = [IndicatorState(), IndicatorState()]
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for f in 0..<frames {
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(rgb(0xECE8E0)); ctx.fill(CGRect(x: 0, y: 0, width: W / 2, height: H))
        ctx.setFillColor(rgb(0x1D1D22)); ctx.fill(CGRect(x: W / 2, y: 0, width: W / 2, height: H))
        for (i, s) in states.enumerated() {
            s.mode = f < listenFrames ? .listening : f < listenFrames + workFrames ? .working : .closing
            s.step(input: fakeLevel(f), dt: 0.04)
            ctx.saveGState()
            ctx.translateBy(x: pad + CGFloat(i) * CGFloat(W / 2), y: pad)
            s.draw(in: ctx, size: box, blurScale: scale)
            ctx.restoreGState()
        }
        guard let img = ctx.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: img)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(format: "%@/f%04d.png", dir, f)))
    }
    print("wrote \(frames) frames to \(dir)")
}

/// Shows the indicator at the bottom right for a while, with a made-up voice:
/// 5.6 s of speech, 1.6 s of work, the switch-off, a rest, and again.
func runDemo(seconds: Double) {
    let nsapp = NSApplication.shared
    nsapp.setActivationPolicy(.accessory)
    let indicator = Indicator()
    let start = CACurrentMediaTime()
    var spoken = 0.0, phase = -1
    indicator.levelSource = { fakeLevel(Int(spoken * 25)) }
    let t = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
        let now = CACurrentMediaTime() - start
        if now >= seconds { exit(0) }
        let c = now.truncatingRemainder(dividingBy: 8.5)
        let p = c < 5.6 ? 0 : c < 7.2 ? 1 : 2
        if p == 0 { spoken = c }
        guard p != phase else { return }
        phase = p
        switch p {
        case 0: indicator.show(.listening)
        case 1: indicator.show(.working)
        default: indicator.hide()
        }
    }
    RunLoop.main.add(t, forMode: .common)
    nsapp.run()
}
