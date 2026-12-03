// Renders the Testarossa demo film as PNG frames: testarossa-film <folder> [scale]
// What it shows is what the tool does: the strakes are the app's own indicator code, the clean
// sentence is the output of the app's own Cleaner on the raw one, and the wait between
// releasing the key and the paste is 0.45 s: the four real dictations on Parakeet on an
// M1 Pro, 3 Dec 2026, took 0.36, 0.42, 0.45 and 0.57 s.

import AppKit

let side: CGFloat = 1080
let fps = 30.0
let cream: UInt32 = 0xFFF3D6, ringRed: UInt32 = 0xFF2A1F

func colour(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: a)
}

func clamp(_ x: Double, _ a: Double = 0, _ b: Double = 1) -> Double { max(a, min(b, x)) }
func ramp(_ t: Double, _ from: Double, _ to: Double) -> Double { clamp((t - from) / (to - from)) }

// MARK: - One dictation

struct Round {
    let words: [String]
    let removed: [Bool]
    let clean: String
    let start: Double        // key down
    let perWord: Double
    var keyUp: Double { start + 0.15 + Double(words.count) * perWord + 0.2 }
    var paste: Double { keyUp + 0.45 }
    var end: Double { paste + 2.0 }

    init(raw: String, start: Double, perWord: Double) {
        self.start = start
        self.perWord = perWord
        words = raw.split(separator: " ").map(String.init)
        clean = Cleaner().clean(raw)
        // Which spoken words the cleaner dropped: longest common subsequence, later copies kept.
        func norm(_ s: String) -> String { s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?…")) }
        let a = words.map(norm), b = clean.split(separator: " ").map { norm(String($0)) }
        var dp = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0..<a.count { for j in 0..<b.count {
            dp[i + 1][j + 1] = a[i] == b[j] ? dp[i][j] + 1 : max(dp[i][j + 1], dp[i + 1][j])
        } }
        var gone = [Bool](repeating: true, count: a.count)
        var i = a.count, j = b.count
        while i > 0 && j > 0 {
            if a[i - 1] == b[j - 1] { gone[i - 1] = false; i -= 1; j -= 1 }
            else if dp[i - 1][j] > dp[i][j - 1] { i -= 1 } else { j -= 1 }
        }
        removed = gone
    }

    func wordTime(_ i: Int) -> Double { start + 0.15 + Double(i) * perWord }

    /// The microphone level a voice saying these words would give.
    func level(_ t: Double) -> Double {
        guard t >= start, t <= keyUp else { return 0 }
        var v = 0.04
        for i in words.indices {
            let x = t - wordTime(i)
            guard x >= 0 else { continue }
            let env = x < 0.05 ? x / 0.05 : exp(-(x - 0.05) / 0.17)
            v = max(v, env * (0.72 + 0.28 * abs(sin(Double(i) * 12.9898))))
        }
        return v
    }
}

let rounds = [
    Round(raw: "So, um, I think we should, we should ship the the new version on uh Friday.", start: -0.2, perWord: 0.27),
    Round(raw: "Euh, on se retrouve, on se retrouve demain à euh dix heures.", start: 7.0, perWord: 0.27),
]
let total = rounds.last!.paste + 2.6      // ends on the second pasted sentence; no end card
/// --tech: live timings beside the key, and a closing card of measured figures.
let tech = CommandLine.arguments.contains("--tech")
let cardAt = total
let filmTotal = tech ? total + 3.6 : total

// MARK: - Type

let rawFont = NSFont.monospacedSystemFont(ofSize: 35, weight: .regular)
let cleanFont = NSFont(name: "Futura-Bold", size: 46) ?? NSFont.boldSystemFont(ofSize: 46)
let titleFont = NSFont(name: "Futura-Bold", size: 72) ?? NSFont.boldSystemFont(ofSize: 72)
let keyFont = NSFont(name: "Futura-Medium", size: 31) ?? NSFont.systemFont(ofSize: 31)

func width(_ s: String, _ font: NSFont) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }

/// Word positions for centred, wrapped lines; `top` is the baseline of the first line.
func layout(_ words: [String], font: NSFont, maxWidth: CGFloat, top: CGFloat, leading: CGFloat) -> [NSPoint] {
    let space = width(" ", font)
    func wrap(_ limit: CGFloat) -> (lines: [[Int]], widths: [CGFloat]) {
        var lines: [[Int]] = [[]], lineW: [CGFloat] = [0]
        for (i, w) in words.enumerated() {
            let ww = width(w, font), cur = lineW[lineW.count - 1]
            if !lines[lines.count - 1].isEmpty && cur + space + ww > limit { lines.append([]); lineW.append(0) }
            let n = lines.count - 1
            lineW[n] += (lines[n].isEmpty ? 0 : space) + ww
            lines[n].append(i)
        }
        return (lines, lineW)
    }
    // Balance the lines: the narrowest measure that keeps the same number of them.
    var best = wrap(maxWidth), limit = maxWidth - 20
    while limit > 200 {
        let w = wrap(limit)
        if w.lines.count != best.lines.count { break }
        best = w
        limit -= 20
    }
    var out = [NSPoint](repeating: .zero, count: words.count)
    for (n, line) in best.lines.enumerated() {
        var x = (side - best.widths[n]) / 2
        for i in line { out[i] = NSPoint(x: x, y: top - CGFloat(n) * leading); x += width(words[i], font) + space }
    }
    return out
}

func draw(_ s: String, at p: NSPoint, font: NSFont, _ c: NSColor, glow: CGFloat = 0, glowColour: NSColor? = nil) {
    var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: c]
    if glow > 0 {
        let sh = NSShadow()
        sh.shadowBlurRadius = glow
        sh.shadowOffset = .zero
        sh.shadowColor = glowColour ?? c
        attrs[.shadow] = sh
    }
    (s as NSString).draw(at: NSPoint(x: p.x, y: p.y + font.descender), withAttributes: attrs)
}

// MARK: - Frame

let rings = IndicatorState()
let cardRings = IndicatorState()
let mono27 = NSFont.monospacedSystemFont(ofSize: 27, weight: .regular)
var ringsOn = false

func frame(_ t: Double, _ ctx: CGContext) {
    ctx.setFillColor(colour(0x050505).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
    let ringSize: CGFloat = 440, ringOrigin = CGPoint(x: (side - ringSize) / 2, y: 548)

    if !(tech && t >= cardAt), let r = rounds.last(where: { t >= $0.start - 0.8 }) ?? rounds.first {
        // Everything leaves before the next round; the last round stays to the end.
        let isLast = r.start == rounds.last!.start
        let out = isLast ? (tech ? 1 - ramp(t, cardAt - 0.3, cardAt) : 1) : 1 - ramp(t, r.end - 0.3, r.end)
        let held = t >= r.start && t < r.keyUp

        // The indicator, exactly as in the app: there while the key is held and while it works.
        if t >= r.start && t < r.paste + IndicatorState.closingTime {
            if !ringsOn { rings.reset(); ringsOn = true }
            rings.mode = t < r.keyUp ? .listening : t < r.paste ? .working : .closing
            rings.step(input: r.level(t), dt: 1 / fps)
            ctx.saveGState()
            ctx.translateBy(x: ringOrigin.x, y: ringOrigin.y)
            rings.draw(in: ctx, size: ringSize, blurScale: ringSize / IndicatorState.diameter, scanlines: false)
            ctx.restoreGState()
        } else {
            ringsOn = false
        }

        // What was said, word by word; what the cleaner drops is struck in red, then goes.
        let pos = layout(r.words, font: rawFont, maxWidth: 940, top: 470, leading: 54)
        for (i, w) in r.words.enumerated() where t >= r.wordTime(i) {
            let born = ramp(t, r.wordTime(i), r.wordTime(i) + 0.08)
            var alpha = 0.62 * born
            var c = colour(cream)
            if r.removed[i] {
                let strike = ramp(t, r.keyUp + 0.02 + Double(i) * 0.012, r.keyUp + 0.24 + Double(i) * 0.012)
                if strike > 0 { c = colour(ringRed); alpha = 0.95 }
                alpha *= 1 - ramp(t, r.paste + 0.55, r.paste + 1.05)
                draw(w, at: pos[i], font: rawFont, c.withAlphaComponent(alpha * out), glow: strike > 0 ? 10 : 0)
                if strike > 0 {
                    colour(ringRed, alpha * out).setFill()
                    NSRect(x: pos[i].x - 3, y: pos[i].y + 10, width: (width(w, rawFont) + 6) * CGFloat(strike), height: 3.5).fill()
                }
            } else {
                alpha *= 1 - 0.5 * ramp(t, r.paste, r.paste + 0.4)
                draw(w, at: pos[i], font: rawFont, c.withAlphaComponent(alpha * out))
            }
        }

        // A text field, as in any app: the cursor waits in it, and the clean text is pasted there in one go.
        let box = NSRect(x: 84, y: 186, width: side - 168, height: 184)
        let lit = t >= r.paste ? 1 - ramp(t, r.paste, r.paste + 0.5) : 0          // the field lights up as the text lands
        let field = NSBezierPath(roundedRect: box, xRadius: 26, yRadius: 26)
        ctx.saveGState()
        if lit > 0 { ctx.setShadow(offset: .zero, blur: 26 * lit, color: colour(cream, 0.8 * lit * out).cgColor) }
        colour(cream, (0.42 + 0.5 * lit) * out).setStroke()
        field.lineWidth = 3
        field.stroke()
        ctx.restoreGState()
        // A send button, so that it reads as a message box.
        let send = NSRect(x: box.maxX - 82, y: box.minY + 22, width: 60, height: 60)
        colour(cream, 0.3 * out).setFill()
        NSBezierPath(ovalIn: send).fill()
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: send.midX, y: send.minY + 17)); arrow.line(to: NSPoint(x: send.midX, y: send.maxY - 17))
        arrow.move(to: NSPoint(x: send.midX - 11, y: send.maxY - 28)); arrow.line(to: NSPoint(x: send.midX, y: send.maxY - 17))
        arrow.line(to: NSPoint(x: send.midX + 11, y: send.maxY - 28))
        arrow.lineWidth = 4; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
        colour(0x050505, out).setStroke()
        arrow.stroke()

        let cleanWords = r.clean.split(separator: " ").map(String.init)
        let inset: CGFloat = 36, firstLine = box.maxY - 68, leading: CGFloat = 62
        // Left-aligned, as typed text is.
        let space = width(" ", cleanFont)
        func wrap(_ limit: CGFloat) -> (pos: [NSPoint], lines: Int) {
            var pos = [NSPoint](), x = box.minX + inset, line: CGFloat = 0
            for w in cleanWords {
                let ww = width(w, cleanFont)
                if x + ww > limit, x > box.minX + inset { x = box.minX + inset; line += 1 }
                pos.append(NSPoint(x: x, y: firstLine - line * leading))
                x += ww + space
            }
            return (pos, Int(line) + 1)
        }
        // Balanced lines: the narrowest measure that keeps the same number of them (no orphan word).
        var best = wrap(box.maxX - 100), limit = box.maxX - 120
        while limit > box.minX + 300 {
            let w = wrap(limit)
            if w.lines != best.lines { break }
            best = w
            limit -= 20
        }
        let cpos = best.pos
        var caret = NSPoint(x: box.minX + inset, y: firstLine)
        if t >= r.paste {
            let flash = 1 - ramp(t, r.paste, r.paste + 0.35)
            for (i, w) in cleanWords.enumerated() {
                draw(w, at: cpos[i], font: cleanFont, colour(cream, out), glow: 12 + 26 * flash, glowColour: colour(cream, 0.7 * out))
            }
            let last = cleanWords.count - 1
            caret = NSPoint(x: cpos[last].x + width(cleanWords[last], cleanFont) + 7, y: cpos[last].y)
        }
        if Int(t * 2) % 2 == 0 || (t >= r.paste && t < r.paste + 0.5) {
            colour(cream, 0.9 * out).setFill()
            NSRect(x: caret.x, y: caret.y - 9, width: 4, height: 50).fill()
        }

        // The fn key.
        let key = NSRect(x: side / 2 - 50, y: 52 - (held ? 3 : 0), width: 100, height: 76)
        let cap = NSBezierPath(roundedRect: key, xRadius: 16, yRadius: 16)
        if held {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 22, color: colour(cream, 0.8).cgColor)
            colour(cream).setFill(); cap.fill()
            ctx.restoreGState()
        } else {
            colour(cream, 0.55).setStroke(); cap.lineWidth = 2.5; cap.stroke()
        }
        let label = "fn", lw = width(label, keyFont)
        draw(label, at: NSPoint(x: key.midX - lw / 2, y: key.minY + 27), font: keyFont, held ? colour(0x050505) : colour(cream, 0.7))

        if tech {
            // Two readings beside the key: how long was said, and how long the paste took.
            let base: CGFloat = 80
            if t >= r.start {
                let said = String(format: "%.1f s", max(0, min(t, r.keyUp) - r.start)), name = "speech  "
                let x = side / 2 - 96 - width(name + said, mono27)
                draw(name, at: NSPoint(x: x, y: base), font: mono27, colour(cream, 0.5 * out))
                draw(said, at: NSPoint(x: x + width(name, mono27), y: base), font: mono27, colour(cream, 0.95 * out))
            }
            if t >= r.keyUp {
                let done = t >= r.paste
                let took = String(format: "%.2f s", min(t, r.paste) - r.keyUp), name = "paste  "
                let x = side / 2 + 96
                draw(name, at: NSPoint(x: x, y: base), font: mono27, colour(cream, 0.5 * out))
                draw(took, at: NSPoint(x: x + width(name, mono27), y: base), font: mono27,
                     colour(done ? 0xFF8A1A : cream, 0.95 * out), glow: done ? 10 : 0)
            }
        }
    }

    if tech && t >= cardAt {
        // The figures, as measured on 3 Dec 2026 (see x-post.md for where each comes from).
        let a = CGFloat(ramp(t, cardAt, cardAt + 0.35))
        cardRings.mode = .listening
        cardRings.step(input: 0.82 + 0.18 * sin(t * 5), dt: 1 / fps)
        let size: CGFloat = 290
        ctx.saveGState()
        ctx.translateBy(x: (side - size) / 2, y: 730)
        cardRings.draw(in: ctx, size: size, blurScale: size / IndicatorState.diameter, scanlines: false)
        ctx.restoreGState()
        let big = NSFont(name: "Futura-Bold", size: 62) ?? NSFont.boldSystemFont(ofSize: 62)
        let rows = [("0.45 s", "from key release to pasted text"), ("0.28 s", "to transcribe 9 s of speech"),
                    ("416 MB", "speech model, on this Mac"), ("1,631", "lines of Swift")]
        for (i, row) in rows.enumerated() {
            let y = 600 - CGFloat(i) * 114
            draw(row.0, at: NSPoint(x: 130, y: y), font: big, colour(cream, a), glow: 14, glowColour: colour(cream, 0.6 * a))
            draw(row.1, at: NSPoint(x: 430, y: y + 6), font: mono27, colour(cream, 0.6 * a))
        }
        let foot = "M1 Pro · median of 7 real dictations"
        let small = NSFont.monospacedSystemFont(ofSize: 23, weight: .regular)
        draw(foot, at: NSPoint(x: (side - width(foot, small)) / 2, y: 110), font: small, colour(cream, 0.38 * a))
    }

    // The tube: scanlines over everything.
    ctx.setFillColor(colour(0x000000, 0.24).cgColor)
    var y: CGFloat = 0
    while y < side { ctx.fill(CGRect(x: 0, y: y, width: side, height: 3)); y += 6 }
}

// MARK: - Render

let args = CommandLine.arguments
guard args.count > 1 else { print("usage: testarossa-film <folder> [scale]"); exit(1) }
let dir = args[1], scale = args.count > 2 ? CGFloat(Double(args[2]) ?? 1) : 1
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for r in rounds { print("raw:   \(r.words.joined(separator: " "))\nclean: \(r.clean)") }

let frames = Int((filmTotal * fps).rounded())
// A few frames run before the first one kept, so the film opens with the indicator already lit.
for f in -6..<frames {
    let px = Int(side * scale)
    guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
    ctx.scaleBy(x: scale, y: scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    frame(Double(f) / fps, ctx)
    NSGraphicsContext.restoreGraphicsState()
    guard f >= 0, let img = ctx.makeImage() else { continue }
    try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
        .write(to: URL(fileURLWithPath: String(format: "%@/f%04d.png", dir, f)))
}
print(String(format: "%d frames, %.1f s", frames, filmTotal))
