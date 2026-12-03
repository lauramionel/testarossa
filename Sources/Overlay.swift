// The small indicator shown at the bottom right while Testarossa listens and works.
// A black disc, a cream core and four rings of light that open with the voice:
// phosphor glow, afterglow and scanlines, in the manner of late-70s broadcast idents.

import AppKit

enum IndicatorMode { case listening, working }

private func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: a)
}

private func lighten(_ hex: UInt32, _ t: Double) -> UInt32 {
    func ch(_ s: UInt32) -> UInt32 {
        let x = Double((hex >> s) & 255)
        return UInt32((x + (255 - x) * t).rounded()) << s
    }
    return ch(16) | ch(8) | ch(0)
}

final class IndicatorState {
    static let diameter: CGFloat = 60      // points
    /// Ring colours from the centre outwards: purple, red, red, orange.
    static let rings: [UInt32] = [0x8A3CFF, 0xFF2A1F, 0xFF2A1F, 0xFF8A1A]
    static let core: UInt32 = 0xFFF3D6

    var mode: IndicatorMode = .listening
    private(set) var frame = 0
    private(set) var level = 0.0                                          // smoothed, 0…1
    private var glow = [Double](repeating: 0, count: IndicatorState.rings.count)   // per ring, 0…1
    private var presence = 1.0     // opaque from the first frame: never wait on a timer to be seen

    func reset() { frame = 0; level = 0; presence = 1; glow = glow.map { _ in 0 }; mode = .listening }

    /// One animation step. `input` is the microphone level, 0…1.
    func step(input: Double) {
        frame += 1
        let target = mode == .listening ? max(0, min(1, input)) : 0
        level += (target - level) * (target > level ? 0.65 : 0.25)
        let n = Double(glow.count)
        for i in glow.indices {
            let want: Double
            if mode == .listening {
                // The voice opens the rings from the centre outwards.
                want = max(0, min(1, pow(level, 0.7) * (n + 0.4) - Double(i)))
            } else {
                // A pulse travelling outwards, again and again.
                let p = (Double(frame) * 0.2).truncatingRemainder(dividingBy: n + 1.6) - 0.6
                want = max(0, 1 - abs(Double(i) - p) * 1.25)
            }
            // Phosphor: lights at once, fades slowly.
            glow[i] += (want - glow[i]) * (want > glow[i] ? 0.75 : 0.2)
        }
    }

    /// Draws into a square of `size` units. `blurScale` converts points to the context's base
    /// units for the glow (shadows ignore the current transform).
    func draw(in ctx: CGContext, size: CGFloat, blurScale: CGFloat = 1, scanlines: Bool = true) {
        let u = size / Self.diameter, c = CGPoint(x: size / 2, y: size / 2)
        let disc = CGRect(x: 0, y: 0, width: size, height: size)
        ctx.setShouldAntialias(true)
        ctx.setAlpha(CGFloat(presence))
        ctx.setFillColor(rgb(0x060606))
        ctx.fillEllipse(in: disc)
        ctx.saveGState()
        ctx.addEllipse(in: disc)
        ctx.clip()

        for (i, colour) in Self.rings.enumerated() {
            let g = CGFloat(glow[i]), r = (9.5 + 5.4 * CGFloat(i)) * u
            let ring = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            // Unlit: a faint trace, so the instrument is there before the voice.
            ctx.setStrokeColor(rgb(colour, 0.13)); ctx.setLineWidth(2.3 * u); ctx.strokeEllipse(in: ring)
            guard g > 0.02 else { continue }
            // Lit: a coloured stroke with its halo, then a hotter, thinner line down the middle.
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 5 * blurScale * g, color: rgb(colour, 0.95 * g))
            ctx.setStrokeColor(rgb(colour, g)); ctx.setLineWidth(2.3 * u); ctx.strokeEllipse(in: ring)
            ctx.restoreGState()
            ctx.setStrokeColor(rgb(lighten(colour, 0.5), 0.85 * g)); ctx.setLineWidth(0.9 * u); ctx.strokeEllipse(in: ring)
        }

        // The core.
        let k = 3.7 * u
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 5 * blurScale, color: rgb(Self.core, 0.9))
        ctx.setFillColor(rgb(Self.core))
        ctx.fillEllipse(in: CGRect(x: c.x - k, y: c.y - k, width: k * 2, height: k * 2))
        ctx.restoreGState()

        // Scanlines.
        if scanlines {
            ctx.setFillColor(rgb(0x000000, 0.34))
            var y: CGFloat = 0
            while y < size { ctx.fill(CGRect(x: 0, y: y, width: size, height: 0.5 * u)); y += u }
        }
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
    var levelSource: () -> Double = { 0 }
    /// Called when the rings could not be put on screen even with new windows.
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
        view.state.mode = mode
        guard timer == nil else { return }
        view.state.reset()
        view.state.mode = mode
        lastOutcome = "unchecked"
        open(attempt: 0)
        let t = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.view.state.step(input: self.levelSource())
            self.view.needsDisplay = true
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var diagnosis: String {
        guard let p = panel else { return "no window, last showing: \(lastOutcome)" }
        return "last showing \(lastOutcome), on screen now \(Self.onScreen(p)), \(view.state.frame) steps, \(view.draws) draws, frame \(p.frame)"
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        if let p = panel { p.contentView = NSView(); p.orderOut(nil); p.close() }
        panel = nil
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

/// Writes frames of the indicator on a light and a dark ground.
func renderPreview(to dir: String, frames: Int = 160, listenFrames: Int = 115) {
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
            s.mode = f < listenFrames ? .listening : .working
            s.step(input: fakeLevel(f))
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

/// Shows the indicator at the bottom right for a while, with a made-up voice.
func runDemo(seconds: Double) {
    let nsapp = NSApplication.shared
    nsapp.setActivationPolicy(.accessory)
    let indicator = Indicator()
    var frame = 0
    indicator.levelSource = { fakeLevel(frame) }
    indicator.show(.listening)
    let cycle = 190     // 5 s listening, 2.6 s working
    let t = Timer(timeInterval: 0.04, repeats: true) { _ in
        frame += 1
        indicator.view.state.mode = frame % cycle < 125 ? .listening : .working
        if Double(frame) * 0.04 >= seconds { exit(0) }
    }
    RunLoop.main.add(t, forMode: .common)
    nsapp.run()
}
