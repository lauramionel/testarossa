// Testarossa — hold a key, speak, release: the cleaned text is pasted where the cursor is.
// Everything runs on this Mac (whisper.cpp for speech, rules for the clean-up).

import AppKit
import AVFoundation
import ApplicationServices
import CWhisper
import ServiceManagement

// MARK: - Config

struct Config: Codable {
    /// "fn", "rightOption", "rightCommand" or "rightControl"
    var key: String = "fn"
    /// "auto", "en", "fr"…
    var language: String = "auto"
    /// Path to a ggml model; empty = best one found in the models folder.
    var model: String = ""
    /// Words Whisper should know how to spell (names, jargon).
    var vocabulary: String = ""
    /// Extra filler words (regex allowed) on top of um/uh/euh…
    var extraFillers: [String] = []
    var trailingSpace: Bool = true
    var restoreClipboard: Bool = true
    var threads: Int = 4
    /// Free the model's memory after this many idle minutes (0 = keep it loaded).
    var unloadAfterMinutes: Double = 0
    /// Shorten Whisper's fixed 30 s window for short clips: about a third faster, less reliable.
    var fast: Bool = false
    /// Show the indicator at the bottom right while listening and working.
    var indicator: Bool = true
    /// The speech model: "whisper" (large-v3-turbo: slower, safest in French) or "parakeet" (much faster).
    var engine: String = "whisper"

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? key
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? language
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? model
        vocabulary = try c.decodeIfPresent(String.self, forKey: .vocabulary) ?? vocabulary
        extraFillers = try c.decodeIfPresent([String].self, forKey: .extraFillers) ?? extraFillers
        trailingSpace = try c.decodeIfPresent(Bool.self, forKey: .trailingSpace) ?? trailingSpace
        restoreClipboard = try c.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? restoreClipboard
        threads = try c.decodeIfPresent(Int.self, forKey: .threads) ?? threads
        unloadAfterMinutes = try c.decodeIfPresent(Double.self, forKey: .unloadAfterMinutes) ?? unloadAfterMinutes
        fast = try c.decodeIfPresent(Bool.self, forKey: .fast) ?? fast
        if let on = try? c.decodeIfPresent(Bool.self, forKey: .indicator) { indicator = on }
        else if let old = try? c.decodeIfPresent(String.self, forKey: .indicator) { indicator = old != "none" }
        engine = try c.decodeIfPresent(String.self, forKey: .engine) ?? engine
    }
}

let supportDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Testarossa")
let configURL = supportDir.appendingPathComponent("config.json")
let modelsDir = supportDir.appendingPathComponent("models")
let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Testarossa.log")

func loadConfig() -> Config {
    try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
    if let data = try? Data(contentsOf: configURL), let c = try? JSONDecoder().decode(Config.self, from: data) {
        return c
    }
    let c = Config()
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if !FileManager.default.fileExists(atPath: configURL.path), let data = try? enc.encode(c) {
        try? data.write(to: configURL)
    }
    return c
}

func saveConfig(_ c: Config) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(c) { try? data.write(to: configURL) }
}

func findModel(_ config: Config, engine: String = "whisper") -> String? {
    let fm = FileManager.default
    let files = ((try? fm.contentsOfDirectory(atPath: modelsDir.path)) ?? []).filter { $0.hasSuffix(".bin") }.sorted()
    if engine == "parakeet" {
        return files.first { $0.contains("parakeet") }.map { modelsDir.appendingPathComponent($0).path }
    }
    if !config.model.isEmpty {
        let p = (config.model as NSString).expandingTildeInPath
        return fm.fileExists(atPath: p) ? p : nil
    }
    let home = fm.homeDirectoryForCurrentUser.path
    let candidates = [
        modelsDir.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin").path,
        modelsDir.appendingPathComponent("ggml-large-v3-turbo.bin").path,
        modelsDir.appendingPathComponent("ggml-small.bin").path,
        home + "/.cache/whisper/ggml-small.bin",
    ]
    if let hit = candidates.first(where: { fm.fileExists(atPath: $0) }) { return hit }
    return files.first { !$0.contains("parakeet") }.map { modelsDir.appendingPathComponent($0).path }
}

// MARK: - Log (timings only, never what was said)

let logQueue = DispatchQueue(label: "testarossa.log")
func log(_ s: String) {
    let line = ISO8601DateFormatter().string(from: Date()) + "  " + s + "\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    logQueue.async {
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.data(using: .utf8)!.write(to: logURL)
        }
    }
}

// MARK: - Speech to text

/// A speech model: 16 kHz mono samples (one part, up to about 30 s) in, text out.
protocol Engine: AnyObject {
    var modelName: String { get }
    func transcribe(_ input: [Float]) -> String
}

private var backendsLoaded = false
/// Metal + CPU backends ship as plugins; load them once.
func loadBackends() {
    guard !backendsLoaded else { return }
    backendsLoaded = true
    // By default the GPU memory is given back after 180 idle seconds and the next run pays to
    // get it again (0.35 s instead of 0.16 s after four idle minutes, measured). Keep it.
    setenv("GGML_METAL_RESIDENCY_KEEP_ALIVE_S", "86400", 0)
    ggml_log_set({ _, _, _ in }, nil)
    ggml_backend_load_all()
}

func makeEngine(_ name: String, config: Config) -> Engine? {
    guard let path = findModel(config, engine: name) else { return nil }
    return name == "parakeet" ? ParakeetEngine(modelPath: path, config: config) : Transcriber(modelPath: path, config: config)
}

/// NVIDIA Parakeet TDT v3 through whisper.cpp's libparakeet: works on the length actually
/// spoken, so a few tenths of a second per part. It is not told the language.
final class ParakeetEngine: Engine {
    private var ctx: OpaquePointer?
    private let threads: Int32
    let modelName: String

    init?(modelPath: String, config: Config) {
        parakeet_log_set({ _, _, _ in }, nil)
        loadBackends()
        var cp = parakeet_context_default_params()
        cp.use_gpu = true
        guard let c = parakeet_init_from_file_with_params(modelPath, cp) else { return nil }
        ctx = c
        threads = Int32(max(1, config.threads))
        modelName = (modelPath as NSString).lastPathComponent
    }

    deinit { if let ctx { parakeet_free(ctx) } }

    func transcribe(_ input: [Float]) -> String {
        guard let ctx else { return "" }
        var samples = input
        let minCount = 16000 * 12 / 10
        if samples.count < minCount { samples += [Float](repeating: 0, count: minCount - samples.count) }
        var p = parakeet_full_default_params(PARAKEET_SAMPLING_GREEDY)
        p.n_threads = threads
        let rc = samples.withUnsafeBufferPointer { parakeet_full(ctx, p, $0.baseAddress, Int32($0.count)) }
        guard rc == 0 else { return "" }
        var out = ""
        for i in 0..<parakeet_full_n_segments(ctx) {
            if let t = parakeet_full_get_segment_text(ctx, i) { out += String(cString: t) }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// OpenAI Whisper through whisper.cpp.
final class Transcriber: Engine {
    private var ctx: OpaquePointer?
    private let language: String
    private let vocabulary: String
    private let threads: Int32
    let modelName: String

    init?(modelPath: String, config: Config) {
        whisper_log_set({ _, _, _ in }, nil)
        loadBackends()
        var cp = whisper_context_default_params()
        cp.use_gpu = true
        cp.flash_attn = true
        guard let c = whisper_init_from_file_with_params(modelPath, cp) else { return nil }
        ctx = c
        language = config.language
        vocabulary = config.vocabulary
        threads = Int32(max(1, config.threads))
        modelName = (modelPath as NSString).lastPathComponent
    }

    deinit { if let ctx { whisper_free(ctx) } }

    /// 16 kHz mono samples (one part, up to about 30 s) in, text out.
    /// Each part stands alone: feeding the previous part's text in as context made the model
    /// translate when the speaker changed language mid-dictation (54 % of words right against
    /// 97 % without, on a French–English–French test, 3 Dec 2026).
    func transcribe(_ input: [Float]) -> String {
        guard let ctx else { return "" }
        var samples = input
        // Whisper refuses clips under a second: pad with silence.
        let minCount = 16000 * 12 / 10
        if samples.count < minCount { samples += [Float](repeating: 0, count: minCount - samples.count) }

        var p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        p.print_progress = false
        p.print_realtime = false
        p.print_timestamps = false
        p.print_special = false
        p.no_timestamps = true
        p.no_context = true
        p.suppress_nst = true
        p.n_threads = threads
        p.detect_language = false
        let lang = strdup(language)
        let prompt = vocabulary.isEmpty ? nil : strdup(vocabulary)
        defer { free(lang); if let prompt { free(prompt) } }
        p.language = UnsafePointer(lang)
        p.initial_prompt = prompt.map { UnsafePointer($0) }

        let rc = samples.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }
        guard rc == 0 else { return "" }
        var out = ""
        for i in 0..<whisper_full_n_segments(ctx) {
            if whisper_full_get_segment_no_speech_prob(ctx, i) > 0.9 { continue }   // the model itself says: no speech here
            if let t = whisper_full_get_segment_text(ctx, i) { out += String(cString: t) }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Audio: where to cut, what is silence

enum Audio {
    static let rate = 16000
    static let frame = 320            // 20 ms

    /// Loudness (RMS) of each 20 ms frame.
    static func frames(_ x: [Float]) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(x.count / frame)
        x.withUnsafeBufferPointer { b in
            var i = 0
            while i + frame <= b.count {
                var sum: Float = 0
                for k in i..<i + frame { sum += b[k] * b[k] }
                out.append((sum / Float(frame)).squareRoot())
                i += frame
            }
        }
        return out
    }

    static func percentile(_ sorted: [Float], _ q: Double) -> Float {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    /// The loud end of the take (90th percentile of frame loudness): 0.0005 is an idle
    /// microphone, 0.003 a quiet voice, 0.03 a normal one.
    static func loudness(_ x: [Float]) -> Float { percentile(frames(x).sorted(), 0.9) }

    /// Below this there is nothing but the room: no point asking the model, it would invent text.
    static func hasSpeech(_ x: [Float]) -> Bool { loudness(x) >= 0.0009 }

    /// A quiet take, brought up to a normal level.
    static func normalised(_ x: [Float]) -> [Float] {
        var peak: Float = 0
        for v in x { peak = max(peak, abs(v)) }
        guard peak > 0, peak < 0.25 else { return x }
        let gain = min(40, 0.7 / peak)
        return x.map { $0 * gain }
    }

    /// Given the audio captured since the last cut, where to cut next (a sample index), or nil
    /// to wait. Cuts fall in the middle of a pause, at least `minSeconds` in; with no pause for
    /// `maxSeconds`, at the quietest moment of the last ten seconds.
    static func cut(_ x: [Float], minSeconds: Double = 20, maxSeconds: Double = 28) -> Int? {
        let f = frames(x), n = f.count
        guard Double(n) / 50 >= minSeconds else { return nil }
        let sorted = f.sorted()
        let p10 = percentile(sorted, 0.1), p90 = percentile(sorted, 0.9)
        let quietBelow = p10 + 0.2 * (p90 - p10)
        let first = Int((minSeconds - 3) * 50), limit = Int(maxSeconds * 50)
        var best: Int?, runStart: Int?
        for i in 0...n {
            if i < n, f[i] < quietBelow {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                let mid = s + (i - s) / 2
                if i - s >= 22, mid >= first, mid <= limit { best = mid }    // a pause of 0.44 s or more
                runStart = nil
            }
        }
        if let best { return best * frame }
        guard n > limit else { return nil }
        var at = limit - 13, least = Float.greatestFiniteMagnitude
        for s in (limit - 500)..<(limit - 25) {
            var sum: Float = 0
            for k in s..<s + 25 { sum += f[k] }
            if sum < least { least = sum; at = s + 12 }
        }
        return at * frame
    }

    /// A whole recording, cut the same way (used for the tail, and by --file).
    static func split(_ x: [Float]) -> [[Float]] {
        var parts = [[Float]](), rest = x
        while Double(rest.count) / Double(rate) > 28, let c = cut(rest), c > 0, c < rest.count {
            parts.append(Array(rest[..<c]))
            rest = Array(rest[c...])
        }
        if !rest.isEmpty { parts.append(rest) }
        return parts
    }

    /// 16-bit mono WAV, for takes that produced nothing and may need a second look.
    static func writeWAV(_ x: [Float], to url: URL) {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(x.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        for v in x { u16(UInt16(bitPattern: Int16(max(-1, min(1, v)) * 32767))) }
        try? d.write(to: url)
    }
}

// MARK: - Microphone

let whisperFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

/// Every call that touches the audio engine runs on `queue`, one at a time.
final class Recorder {
    let queue = DispatchQueue(label: "testarossa.audio")
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var samples = [Float]()
    private var session = -1
    private let lock = NSLock()
    private var loudness: Float = 0
    /// Tests only (--simulate): a recording played into the app in place of the microphone.
    var simulated: (samples: [Float], speed: Double)?
    var onSimulationEnd: (() -> Void)?
    private var feeding = false

    /// How loud the last buffer was, 0…1 (quiet room to raised voice).
    var level: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(loudness)
    }

    /// The audio of take `id` from sample `from` on; nil if that take is not the one being recorded.
    func samples(from: Int, session id: Int) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        guard session == id, from <= samples.count else { return nil }
        return Array(samples[from...])
    }

    private func open() throws {
        let e = AVAudioEngine()
        let input = e.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
              let conv = AVAudioConverter(from: inFormat, to: whisperFormat) else {
            throw NSError(domain: "Testarossa", code: 1, userInfo: [NSLocalizedDescriptionKey: "no microphone"])
        }
        let ratio = whisperFormat.sampleRate / inFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buf, _ in
            guard let self else { return }
            let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: whisperFormat, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buf
            }
            guard err == nil, out.frameLength > 0, let ch = out.floatChannelData else { return }
            let chunk = UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength))
            var sum: Float = 0
            for v in chunk { sum += v * v }
            let db = 20 * log10(max((sum / Float(chunk.count)).squareRoot(), 1e-6))
            let loud = max(0, min(1, (db + 52) / 38))   // -52 dB → 0, -14 dB → 1
            self.lock.lock(); self.samples.append(contentsOf: chunk); self.loudness = loud; self.lock.unlock()
        }
        e.prepare()
        try e.start()
        engine = e
        // Headphones plugged in, AirPods connecting, another input chosen: the engine stops.
        // Open it again on the new device and keep what was already recorded.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, self.engine === e else { return }
                self.close()
                do { try self.open(); log("microphone changed during the take: reopened") }
                catch { log("microphone changed during the take and could not be reopened: \(error.localizedDescription)") }
            }
        }
    }

    private func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    /// On `queue`.
    func start(session id: Int) throws {
        close()
        lock.lock(); samples.removeAll(keepingCapacity: true); loudness = 0; session = id; lock.unlock()
        if let sim = simulated { feed(sim.samples, speed: sim.speed) } else { try open() }
    }

    private func feed(_ x: [Float], speed: Double) {
        feeding = true
        Thread.detachNewThread { [weak self] in
            var i = 0
            let n = 1024
            while let self, self.feeding, i < x.count {
                let chunk = x[i..<min(i + n, x.count)]
                var sum: Float = 0
                for v in chunk { sum += v * v }
                let db = 20 * log10(max((sum / Float(chunk.count)).squareRoot(), 1e-6))
                self.lock.lock(); self.samples.append(contentsOf: chunk); self.loudness = max(0, min(1, (db + 52) / 38)); self.lock.unlock()
                i += n
                Thread.sleep(forTimeInterval: Double(n) / 16000 / speed)
            }
            if let self, self.feeding { self.onSimulationEnd?() }
        }
    }

    /// On `queue`. Everything recorded for the take.
    func stop() -> [Float] {
        feeding = false
        close()
        lock.lock(); defer { lock.unlock() }
        session = -1
        loudness = 0
        return samples
    }
}

/// Reads any audio file as 16 kHz mono (used by --file).
func loadAudio(_ path: String) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let inFormat = file.processingFormat
    guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(file.length)),
          let conv = AVAudioConverter(from: inFormat, to: whisperFormat) else { return [] }
    try file.read(into: inBuf)
    let cap = AVAudioFrameCount(Double(inBuf.frameLength) * 16000 / inFormat.sampleRate) + 1024
    guard let out = AVAudioPCMBuffer(pcmFormat: whisperFormat, frameCapacity: cap) else { return [] }
    var fed = false
    var err: NSError?
    conv.convert(to: out, error: &err) { _, status in
        if fed { status.pointee = .endOfStream; return nil }
        fed = true
        status.pointee = .haveData
        return inBuf
    }
    if let err { throw err }
    return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
}

// MARK: - Paste

/// What was on the clipboard before Testarossa borrowed it, until it has been put back.
private var borrowedClipboard: (original: String?, stamp: Int)?

func paste(_ text: String, restore: Bool) {
    let pb = NSPasteboard.general
    // If an earlier dictation is still on the clipboard, the user's own content is the one saved then.
    let original: String?
    if let b = borrowedClipboard, pb.changeCount == b.stamp { original = b.original } else { original = pb.string(forType: .string) }
    pb.clearContents()
    pb.setString(text, forType: .string)
    // Tells clipboard managers not to keep this entry.
    pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    let stamp = pb.changeCount

    let src = CGEventSource(stateID: .combinedSessionState)
    let v: CGKeyCode = 9
    let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
    let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
    down?.flags = .maskCommand
    up?.flags = .maskCommand
    down?.post(tap: .cghidEventTap)
    up?.post(tap: .cghidEventTap)

    guard restore else { return }
    borrowedClipboard = (original, stamp)
    // Long enough for a slow app to have read the clipboard before it is put back.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        guard pb.changeCount == stamp else { return }   // something else was copied meanwhile
        pb.clearContents()
        if let original { pb.setString(original, forType: .string) }
        borrowedClipboard = nil
    }
}

// MARK: - Menu bar icon

/// The strakes, small: grey when idle (follows the menu bar's colour), lit while listening or working.
func statusIcon(_ phase: Phase) -> NSImage {
    let side: CGFloat = 18
    let lit = phase == .recording || phase == .working
    let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        func colour(_ hex: UInt32) -> CGColor {
            CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        // Five strakes, as in the indicator: full while listening, drawn half-way while working.
        let light = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                               colors: [colour(0x8A3CFF), colour(0xFF2A1F), colour(0xFF8A1A)] as CFArray, locations: [0, 0.5, 1])!
        let h: CGFloat = 1.8
        for i in 0..<5 {
            let y = side / 2 + CGFloat(2 - i) * 3.2, half = (8.4 * 8.4 - (y - side / 2) * (y - side / 2)).squareRoot()
            let lean = CGFloat(i) * 0.5, x0 = side / 2 - half + lean
            let len = (2 * half - lean) * (phase == .working ? 0.55 : 1)
            let path = CGPath(roundedRect: CGRect(x: x0, y: y - h / 2, width: len, height: h), cornerWidth: h / 2 * 0.999, cornerHeight: h / 2 * 0.999, transform: nil)
            ctx.saveGState()
            ctx.addPath(path)
            if lit {
                ctx.clip()
                ctx.drawLinearGradient(light, start: CGPoint(x: 1, y: 0), end: CGPoint(x: side - 1, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            } else {
                ctx.setFillColor(CGColor(gray: 0, alpha: phase == .loading ? 0.35 : 1))
                ctx.fillPath()
            }
            ctx.restoreGState()
        }
        return true
    }
    image.isTemplate = !lit
    return image
}

// MARK: - App

enum Phase { case loading, idle, recording, working }

/// One dictation, from key down to paste.
final class Take {
    let id: Int
    let pressedAt = Date()
    var releasedAt = Date()
    // Main thread:
    var cursor = 0                  // samples already handed to the transcriber
    var keySeenDown = false
    var keyUpTicks = 0
    var warnedNoAudio = false
    var closed = false
    // Work queue:
    var parts = [String]()
    var partCount = 0
    var speechSeconds = 0.0
    var engine = ""

    init(id: Int) { self.id = id }
}

final class App: NSObject, NSApplicationDelegate {
    var config = loadConfig()
    var cleaner = Cleaner()
    var transcriber: Engine?             // touched on the work queue only
    var engineName = "whisper"          // work queue: which engine `transcriber` should be
    var modelReady = false
    var lastUse = Date()
    let recorder = Recorder()
    let work = DispatchQueue(label: "testarossa.work")
    var status: NSStatusItem!
    var tap: CFMachPort?
    var indicator: Indicator?
    var testSignal: DispatchSourceSignal?
    /// Held for the app's whole life: macOS otherwise naps a background app that has been idle
    /// for hours, which stalls its timers and slows the transcription.
    let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                      reason: "Dictation has to answer the key at once")

    // Takes: one may be recording while earlier ones are still being transcribed.
    var recording: Take?
    var openTakes = 0
    var nextID = 1
    var ticker: Timer?
    var lastText = ""
    var wantsRelaunch = false
    /// Tests only (--simulate): no key listener, no paste; the result is printed and the app exits.
    var simulation = false

    var phase: Phase = .loading {
        didSet {
            guard phase != oldValue else { return }
            render()
            switch phase {
            case .recording: indicator?.show(.listening)
            case .working: indicator?.show(.working)
            default: indicator?.hide()
            }
        }
    }
    var note = "Loading model…"

    func refreshPhase() {
        if recording != nil { phase = .recording }
        else if openTakes > 0 { phase = .working }
        else { phase = modelReady ? .idle : .loading }
    }

    // Hot key
    var keyCode: Int64 = 63
    var keyFlag: CGEventFlags = .maskSecondaryFn

    /// ggml aborts if the process exits while a model still holds GPU memory, which macOS
    /// records as a crash: let the model go before any exit. Waits for a part being transcribed.
    func releaseModel() { work.sync { transcriber = nil } }

    func applicationWillTerminate(_ n: Notification) { releaseModel() }

    func applicationDidFinishLaunching(_ n: Notification) {
        cleaner.fillers += config.extraFillers
        switch config.key {
        case "rightOption": keyCode = 61; keyFlag = .maskAlternate
        case "rightCommand": keyCode = 54; keyFlag = .maskCommand
        case "rightControl": keyCode = 62; keyFlag = .maskControl
        default: keyCode = 63; keyFlag = .maskSecondaryFn
        }

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        render()
        setIndicator(config.indicator)

        // `kill -USR1 <pid>` shows the indicator for four seconds: a check that needs no microphone.
        signal(SIGUSR1, SIG_IGN)
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1.setEventHandler { [weak self] in
            guard let self, self.recording == nil, self.openTakes == 0 else { return }
            self.indicator?.show(.working)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                log("indicator test after 1 s: \(self.indicator?.diagnosis ?? "none")")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                if self.recording == nil && self.openTakes == 0 { self.indicator?.hide() }
            }
        }
        usr1.resume()
        testSignal = usr1

        if simulation {
            recorder.onSimulationEnd = { DispatchQueue.main.async { self.end() } }
        } else {
            AVCaptureDevice.requestAccess(for: .audio) { ok in log("microphone access: \(ok ? "granted" : "DENIED")") }
            let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            log("accessibility: \(trusted ? "granted" : "not yet")")
            installTap()
        }

        if findModel(config, engine: config.engine) == nil { config.engine = "whisper" }
        guard findModel(config, engine: config.engine) != nil else {
            log("no model found in \(modelsDir.path)")
            note = "No model — see README"
            render()
            return
        }
        let wanted = config.engine
        work.async {
            self.engineName = wanted
            let ok = self.ensureModel()
            DispatchQueue.main.async {
                self.note = ok ? "Hold \(self.config.key) to dictate" : "Model failed to load"
                self.modelReady = ok
                self.refreshPhase()
                self.render()
                if self.simulation { self.begin() }
            }
        }
    }

    // MARK: model (kept loaded; freed when idle only if the settings ask for it)

    /// Work queue only.
    @discardableResult
    func ensureModel() -> Bool {
        lastUse = Date()
        if transcriber != nil { return true }
        let t0 = Date()
        transcriber = makeEngine(engineName, config: config)
        _ = transcriber?.transcribe([Float](repeating: 0, count: 16000))   // warm up the GPU
        log(String(format: "model %@ %@ in %.1fs", transcriber?.modelName ?? engineName,
                   transcriber == nil ? "FAILED" : "ready", Date().timeIntervalSince(t0)))
        scheduleUnload()
        return transcriber != nil
    }

    func scheduleUnload() {
        let limit = config.unloadAfterMinutes * 60
        guard limit > 0 else { return }
        work.asyncAfter(deadline: .now() + limit + 1) {
            guard self.transcriber != nil else { return }
            if Date().timeIntervalSince(self.lastUse) >= limit {
                self.transcriber = nil
                log("model unloaded after \(Int(self.config.unloadAfterMinutes)) idle minutes")
            } else {
                self.scheduleUnload()
            }
        }
    }

    // MARK: menu bar

    func render() {
        guard let button = status?.button else { return }
        button.title = ""
        button.image = statusIcon(phase)
        button.toolTip = "Testarossa"
        let menu = NSMenu()
        menu.addItem(withTitle: tap == nil ? "Waiting for Accessibility permission…" : note, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        let again = NSMenuItem(title: "Copy last dictation", action: lastText.isEmpty ? nil : #selector(copyLast), keyEquivalent: "")
        again.target = self
        menu.addItem(again)
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Start at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        if findModel(config, engine: "parakeet") != nil {
            for (name, title) in [("whisper", "Whisper · slower, safest in French"), ("parakeet", "Parakeet · much faster")] {
                let item = NSMenuItem(title: title, action: #selector(pickEngine(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = name
                item.state = config.engine == name ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        let rings = NSMenuItem(title: "Show indicator", action: #selector(toggleIndicator), keyEquivalent: "")
        rings.target = self
        rings.state = config.indicator ? .on : .off
        menu.addItem(rings)
        let cfg = NSMenuItem(title: "Open settings file", action: #selector(openConfig), keyEquivalent: "")
        cfg.target = self
        menu.addItem(cfg)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu
    }

    /// Swap the speech model. Takes already queued finish on the old one first.
    @objc func pickEngine(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, name != config.engine else { return }
        config.engine = name
        saveConfig(config)
        render()
        work.async {
            self.transcriber = nil
            self.engineName = name
            self.ensureModel()
        }
    }

    @objc func copyLast() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastText, forType: .string)
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { log("login item: \(error.localizedDescription)") }
        render()
    }

    @objc func openConfig() { NSWorkspace.shared.open(configURL) }

    func setIndicator(_ on: Bool) {
        indicator?.hide(now: true)
        indicator = nil
        guard on else { return }
        let i = Indicator()
        i.levelSource = { [recorder] in recorder.level }
        i.onFailure = { [weak self] in self?.indicatorFailed() }
        indicator = i
    }

    @objc func toggleIndicator() {
        config.indicator.toggle()
        saveConfig(config)
        setIndicator(config.indicator)
        render()
    }

    // MARK: last resort: start afresh

    var screenLocked: Bool {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// The indicator could not be put on screen, even with new windows. A newly started app can
    /// always show them, so restart once the current work is pasted.
    func indicatorFailed() {
        guard !screenLocked else { return }
        log("indicator could not be put on screen (\(indicator?.diagnosis ?? "")): will restart when idle")
        wantsRelaunch = true
        relaunchIfIdle()
    }

    func relaunchIfIdle() {
        guard wantsRelaunch, recording == nil, openTakes == 0 else { return }
        wantsRelaunch = false
        let path = Bundle.main.bundlePath
        let now = Date().timeIntervalSince1970
        guard path.hasSuffix(".app"), now - UserDefaults.standard.double(forKey: "lastSelfRestart") > 600 else {
            log("not restarting (already did in the last ten minutes)")
            return
        }
        UserDefaults.standard.set(now, forKey: "lastSelfRestart")
        log("restarting to get the indicator back")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 0.8; /usr/bin/open -g \"$0\"", path]
        try? p.run()
        logQueue.sync {}
        releaseModel()
        exit(0)
    }

    // MARK: key listening

    func installTap() {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, _ in
            // Never hold up the keyboard: note what happened and deal with it right after.
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            DispatchQueue.main.async { app.handle(type: type, keyCode: code, flags: flags) }
            return Unmanaged.passUnretained(event)
        }
        if let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: CGEventMask(mask), callback: callback, userInfo: nil) {
            tap = t
            let src = CFMachPortCreateRunLoopSource(nil, t, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: t, enable: true)
            log("listening for \(config.key)")
            render()
        } else {
            // Not trusted yet: try again until the permission is granted.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.installTap() }
        }
    }

    func handle(type: CGEventType, keyCode code: Int64, flags: CGEventFlags) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            log("key listener was switched off by the system and is back on")
            return
        }
        if type == .keyDown {
            // Another key right after the dictation key: it is being used as a modifier
            // (fn+arrow, ⌥+letter…). Later than that, a stray key must not throw a take away.
            if let t = recording, Date().timeIntervalSince(t.pressedAt) < 0.8 { cancel() }
            return
        }
        guard type == .flagsChanged, code == keyCode else { return }
        let down = flags.contains(keyFlag)
        if down, recording == nil { begin() }
        else if !down, recording != nil { end() }
    }

    // MARK: record → transcribe → clean → paste

    func begin() {
        let take = Take(id: nextID)
        nextID += 1
        recording = take
        openTakes += 1
        refreshPhase()                          // the indicator first: opening the mic takes 0.1–0.4 s
        recorder.queue.async {
            let t0 = Date()
            do {
                try self.recorder.start(session: take.id)
                log(String(format: "mic on in %.0f ms", Date().timeIntervalSince(t0) * 1000))
            } catch {
                log("mic failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    NSSound.beep()
                    if self.recording === take { self.stopTicker(); self.recording = nil }
                    self.close(take)
                }
            }
        }
        work.async {
            // After a pause the first run is slow (1.7 s instead of 0.3 s after 16 idle minutes,
            // seen on 3 Dec 2026). Wake the model with a second of silence while the user is
            // still speaking. Parakeet only: for Whisper that would cost its fixed 1.8 s.
            let idle = Date().timeIntervalSince(self.lastUse)
            guard self.ensureModel(), self.engineName == "parakeet", idle > 45 else { return }
            let t0 = Date()
            _ = self.transcriber?.transcribe([Float](repeating: 0, count: 16000))
            self.lastUse = Date()
            log(String(format: "woke the model after %.0f idle seconds (took %.2fs)", idle, Date().timeIntervalSince(t0)))
        }
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    func stopTicker() { ticker?.invalidate(); ticker = nil }

    /// Five times a second while the key is held.
    func tick() {
        guard let take = recording else { return }
        let held = Date().timeIntervalSince(take.pressedAt)

        // A missed key-up (screen lock, a password field, the system switching the listener off)
        // must not leave the microphone open for ever: check the key itself.
        if simulation {
            // no key in a simulated take
        } else if CGEventSource.flagsState(.combinedSessionState).contains(keyFlag) {
            take.keySeenDown = true
            take.keyUpTicks = 0
        } else if take.keySeenDown {
            take.keyUpTicks += 1
            if take.keyUpTicks >= 3 { log("the key was released without the app being told: ending the take"); end(); return }
        }
        if held > 900 { log("take stopped at 15 minutes"); end(); return }

        guard let fresh = recorder.samples(from: take.cursor, session: take.id) else { return }
        if fresh.isEmpty, take.cursor == 0, held > 2, !take.warnedNoAudio {
            take.warnedNoAudio = true
            log("no audio from the microphone 2 s into the take")
        }
        // Transcribe as we go: at each pause, hand the part before it to the model.
        if let cut = Audio.cut(fresh) {
            take.cursor += cut
            let part = Array(fresh[..<cut])
            work.async { self.transcribe(part, of: take) }
        }
    }

    /// Work queue.
    func transcribe(_ part: [Float], of take: Take) {
        guard Audio.hasSpeech(part), ensureModel(), let transcriber else { return }
        let t0 = Date()
        let text = transcriber.transcribe(Audio.normalised(part))
        take.speechSeconds += Date().timeIntervalSince(t0)
        take.partCount += 1
        take.engine = engineName
        if !text.isEmpty { take.parts.append(text) }
        lastUse = Date()
    }

    func cancel() {
        guard let take = recording else { return }
        stopTicker()
        recording = nil
        recorder.queue.async { _ = self.recorder.stop() }
        close(take)
    }

    func end() {
        guard let take = recording else { return }
        stopTicker()
        recording = nil
        take.releasedAt = Date()
        refreshPhase()
        let held = take.releasedAt.timeIntervalSince(take.pressedAt), cursor = take.cursor
        recorder.queue.async {
            Thread.sleep(forTimeInterval: 0.12)       // let the last syllable reach the buffer
            let all = self.recorder.stop()
            guard held >= 0.3 else { DispatchQueue.main.async { self.close(take) }; return }
            let tail = cursor < all.count ? Array(all[cursor...]) : []
            self.work.async {
                for part in Audio.split(tail) { self.transcribe(part, of: take) }
                self.finish(take, audio: all)
            }
        }
    }

    /// Work queue: every part is in. Clean, paste, account for it.
    func finish(_ take: Take, audio: [Float]) {
        let raw = take.parts.joined(separator: " ")
        var text = cleaner.clean(raw)
        let seconds = Double(audio.count) / Double(Audio.rate)
        if knownHallucinations.contains(text.lowercased()) && seconds < 3 { text = "" }
        let heard = Audio.hasSpeech(audio)
        if text.isEmpty && heard && seconds >= 2 {
            // Something was said and nothing came out: keep the audio so it is not lost.
            let url = supportDir.appendingPathComponent("last-empty-take.wav")
            Audio.writeWAV(audio, to: url)
        }
        DispatchQueue.main.async {
            let wait = Date().timeIntervalSince(take.releasedAt)
            if self.simulation {
                print(String(format: "SIMULATED TAKE (%@): %.1fs audio, %d parts, %.2fs of model time, text ready %.2fs after release, indicator %@\n%@",
                             take.engine, seconds, take.partCount, take.speechSeconds, wait, self.indicator?.lastOutcome ?? "off", text))
                logQueue.sync {}
                self.releaseModel()
                exit(0)
            }
            if !text.isEmpty {
                self.lastText = text
                paste(text + (self.config.trailingSpace ? " " : ""), restore: self.config.restoreClipboard)
            } else if heard && seconds >= 2 {
                NSSound.beep()
            }
            log(String(format: "%.1fs audio, %d part%@ (%.2fs of %@) → %@ %.2fs after release, %d → %d chars, loudness %.4f, indicator %@",
                       seconds, take.partCount, take.partCount == 1 ? "" : "s", take.speechSeconds, take.engine.isEmpty ? "model time" : take.engine,
                       text.isEmpty ? (heard ? "NOTHING (audio kept)" : "nothing (silence)") : "pasted", wait,
                       raw.count, text.count, Audio.loudness(audio), self.indicator?.lastOutcome ?? "off"))
            self.close(take)
        }
    }

    /// Main thread: the take is over, one way or another.
    func close(_ take: Take) {
        guard !take.closed else { return }
        take.closed = true
        openTakes = max(0, openTakes - 1)
        refreshPhase()
        render()
        relaunchIfIdle()
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
let app = App()

if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
    // Testarossa --render <folder> : frames of the indicator on a light and a dark ground
    renderPreview(to: args[i + 1])
    // …and the menu-bar icon in its four states, enlarged, on a light and a dark bar.
    let phases: [Phase] = [.loading, .idle, .recording, .working], k: CGFloat = 8, cell: CGFloat = 18 * k + 40
    if let ctx = CGContext(data: nil, width: Int(cell) * 4, height: Int(cell) * 2, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
        for row in 0..<2 {
            ctx.setFillColor(row == 0 ? CGColor(gray: 0.16, alpha: 1) : CGColor(gray: 0.93, alpha: 1))
            ctx.fill(CGRect(x: 0, y: CGFloat(row) * cell, width: cell * 4, height: cell))
            for (n, phase) in phases.enumerated() {
                let icon = statusIcon(phase)
                var rect = CGRect(x: CGFloat(n) * cell + 20, y: CGFloat(row) * cell + 20, width: 18 * k, height: 18 * k)
                guard let cg = icon.cgImage(forProposedRect: &rect, context: NSGraphicsContext(cgContext: ctx, flipped: false), hints: nil) else { continue }
                if icon.isTemplate && row == 0 {            // a template icon is drawn white on a dark bar
                    ctx.saveGState(); ctx.clip(to: rect, mask: cg); ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(rect); ctx.restoreGState()
                } else { ctx.draw(cg, in: rect) }
            }
        }
        if let img = ctx.makeImage() {
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: args[i + 1] + "/icons.png"))
        }
    }
} else if args.contains("--demo") {
    // Testarossa --demo : the indicator on screen with a made-up voice, 30 s
    runDemo(seconds: 30)
} else if let i = args.firstIndex(of: "--simulate"), i + 1 < args.count {
    // Testarossa --simulate clip.wav [speed] : the live path end to end (cutting while "speaking",
    // the queue, the rings) with a recording in place of the microphone; prints, never pastes.
    let speed = i + 2 < args.count ? Double(args[i + 2]) ?? 1 : 1
    guard let x = try? loadAudio(args[i + 1]), !x.isEmpty else { print("cannot read \(args[i + 1])"); exit(1) }
    app.simulation = true
    if let e = args.firstIndex(of: "--engine"), e + 1 < args.count { app.config.engine = args[e + 1] }
    app.recorder.simulated = (x, speed)
    let nsapp = NSApplication.shared
    nsapp.setActivationPolicy(.accessory)
    nsapp.delegate = app
    nsapp.run()
} else if let i = args.firstIndex(of: "--clean"), i + 1 < args.count {
    // Testarossa --clean "um so the the thing"
    var c = Cleaner()
    c.fillers += loadConfig().extraFillers
    print(c.clean(args[i + 1]))
} else if let i = args.firstIndex(of: "--file"), i + 1 < args.count {
    // Testarossa --file clip.wav [--gain 0.05] : the same cutting, model and clean-up as a real
    // dictation, printed instead of pasted. --gain scales the audio, to try a quiet voice.
    var config = loadConfig()
    var skip = Set<String>()
    func value(_ flag: String) -> String? {
        guard let k = args.firstIndex(of: flag), k + 1 < args.count else { return nil }
        skip.insert(args[k + 1])
        return args[k + 1]
    }
    if let m = value("--model") { config.model = m }
    if let l = value("--language") { config.language = l }
    let gain = Float(value("--gain") ?? "1") ?? 1
    let engine = value("--engine") ?? config.engine
    let t0 = Date()
    guard let t = makeEngine(engine, config: config) else { print("no model for \(engine), or it failed to load"); exit(1) }
    _ = t.transcribe([Float](repeating: 0, count: 16000))
    print(String(format: "model %@ loaded in %.1fs", t.modelName, Date().timeIntervalSince(t0)))
    // --idle N: run the files, wait N seconds doing nothing, run them again (does the model go cold?).
    let idle = Double(value("--idle") ?? "0") ?? 0
    for pass in 0..<(idle > 0 ? 2 : 1) {
    if pass == 1 { print(String(format: "\n… idle for %.0f s …", idle)); Thread.sleep(forTimeInterval: idle) }
    for f in args[(i + 1)...] where !f.hasPrefix("--") && !skip.contains(f) {
        do {
            let samples = try loadAudio(f).map { $0 * gain }
            let t1 = Date()
            var parts = [String](), cuts = [String]()
            for part in Audio.split(samples) {
                cuts.append(String(format: "%.1f", Double(part.count) / 16000))
                guard Audio.hasSpeech(part) else { continue }
                let text = t.transcribe(Audio.normalised(part))
                if !text.isEmpty { parts.append(text) }
            }
            let raw = parts.joined(separator: " ")
            print(String(format: "\n%@ — %.1fs audio, loudness %.4f, parts of %@ s, %.0f ms in all",
                         (f as NSString).lastPathComponent, Double(samples.count) / 16000, Audio.loudness(samples),
                         cuts.joined(separator: " + "), Date().timeIntervalSince(t1) * 1000))
            print("raw:   \(raw)")
            print("clean: \(Cleaner().clean(raw))")
        } catch { print("\(f): \(error.localizedDescription)") }
    }
    }
} else {
    let nsapp = NSApplication.shared
    nsapp.setActivationPolicy(.accessory)
    nsapp.delegate = app
    nsapp.run()
}
