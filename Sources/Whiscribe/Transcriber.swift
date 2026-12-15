import AVFoundation
import CWhisper
import Foundation

struct TranscriptSegment: Identifiable, Equatable {
    let id = UUID()
    let start: TimeInterval
    let text: String

    var timestamp: String { Self.format(start) }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}

enum TranscriberError: LocalizedError {
    case modelLoad(String)
    var errorDescription: String? {
        switch self {
        case .modelLoad(let path): return "Whisper-Modell konnte nicht geladen werden: \(path)"
        }
    }
}

/// Live-Transkription: sammelt 16-kHz-Audio, schneidet es an Sprechpausen in Abschnitte
/// und transkribiert jeden Abschnitt mit whisper.cpp (Metal/GPU).
final class Transcriber {
    static let rate = 16_000

    /// Werden auf dem Main-Thread aufgerufen.
    var onSegments: (([TranscriptSegment]) -> Void)?
    var onError: ((String) -> Void)?
    var onBacklog: ((TimeInterval) -> Void)?

    private let queue = DispatchQueue(label: "whiscribe.whisper", qos: .userInitiated)
    private let modelPath: String
    private let language: String
    private var ctx: OpaquePointer?
    private var failed = false

    private var pending: [Float] = []
    private var pendingStart = 0 // absolute Sample-Position von pending[0]
    private var previousText = ""

    // Segmentierung
    private let minChunk = 4 * rate
    private let maxChunk = 25 * rate
    private let pauseLength = rate * 6 / 10
    private let silenceRMS: Float = 0.008
    private let speechRMS: Float = 0.006

    init(modelPath: String, language: String) {
        self.modelPath = modelPath
        self.language = language
        queue.async { self.loadModel() }
    }

    func append(_ samples: [Float]) {
        queue.async {
            guard !self.failed else { return }
            self.pending.append(contentsOf: samples)
            self.process(final: false)
        }
    }

    /// Transkribiert den Rest und gibt das Modell frei.
    func finish(_ completion: @escaping () -> Void) {
        queue.async {
            if !self.failed { self.process(final: true) }
            if let ctx = self.ctx { whisper_free(ctx) }
            self.ctx = nil
            DispatchQueue.main.async(execute: completion)
        }
    }

    // MARK: - Intern (alles auf `queue`)

    /// ggml-Backends (Metal/CPU) einmalig aus dem App-Bundle laden.
    private static let backendsLoaded: Void = {
        let dir = Bundle.main.executableURL!.deletingLastPathComponent().path
        ggml_backend_load_all_from_path(dir)
        if ggml_backend_reg_count() == 0 { ggml_backend_load_all() } // Fallback: Homebrew-Pfad
    }()

    private func loadModel() {
        _ = Self.backendsLoaded
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true
        ctx = whisper_init_from_file_with_params(modelPath, params)
        if ctx == nil {
            failed = true
            let message = TranscriberError.modelLoad(modelPath).localizedDescription
            DispatchQueue.main.async { self.onError?(message) }
        }
    }

    private func process(final: Bool) {
        while true {
            let n = pending.count
            if final {
                if n > Self.rate / 2 { emit(count: n) }
                pending.removeAll()
                return
            }
            if n < minChunk { return }
            if rms(pending, n - pauseLength, n) < silenceRMS {
                emit(count: n)
                continue
            }
            if n >= maxChunk {
                emit(count: quietestCut(in: pending, searchFrom: n - 5 * Self.rate, to: n))
                continue
            }
            return
        }
    }

    private func emit(count: Int) {
        let chunk = Array(pending[0..<count])
        let start = pendingStart
        pending.removeFirst(count)
        pendingStart += count

        let backlog = Double(pending.count) / Double(Self.rate)
        DispatchQueue.main.async { self.onBacklog?(backlog) }

        guard containsSpeech(chunk) else { return }
        let segments = transcribe(chunk, startSample: start)
        if !segments.isEmpty {
            DispatchQueue.main.async { self.onSegments?(segments) }
        }
    }

    private func transcribe(_ samples: [Float], startSample: Int) -> [TranscriptSegment] {
        guard let ctx else { return [] }
        var audio = samples
        let minimum = Self.rate + Self.rate / 10
        if audio.count < minimum { audio += [Float](repeating: 0, count: minimum - audio.count) }

        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        params.no_context = true
        params.suppress_blank = true
        params.suppress_nst = true
        params.no_speech_thold = 0.6

        let lang = strdup(language)
        let prompt = strdup(String(previousText.suffix(200)))
        defer { free(lang); free(prompt) }
        params.language = UnsafePointer(lang)
        params.detect_language = false
        if !previousText.isEmpty { params.initial_prompt = UnsafePointer(prompt) }

        let result = audio.withUnsafeBufferPointer { buf in
            whisper_full(ctx, params, buf.baseAddress, Int32(buf.count))
        }
        guard result == 0 else { return [] }

        var segments: [TranscriptSegment] = []
        let offset = Double(startSample) / Double(Self.rate)
        for i in 0..<whisper_full_n_segments(ctx) {
            guard let cText = whisper_full_get_segment_text(ctx, i) else { continue }
            let text = String(cString: cText).trimmingCharacters(in: .whitespacesAndNewlines)
            let noSpeech = whisper_full_get_segment_no_speech_prob(ctx, i)
            guard !text.isEmpty, noSpeech < 0.8, !Self.isHallucination(text) else { continue }
            let t0 = Double(whisper_full_get_segment_t0(ctx, i)) / 100.0
            segments.append(TranscriptSegment(start: offset + t0, text: text))
        }
        if !segments.isEmpty { previousText = segments.map(\.text).joined(separator: " ") }
        return segments
    }

    // MARK: - Hilfsfunktionen

    private func rms(_ s: [Float], _ from: Int, _ to: Int) -> Float {
        let a = max(0, from), b = min(s.count, to)
        guard b > a else { return 0 }
        var sum: Float = 0
        for i in a..<b { sum += s[i] * s[i] }
        return (sum / Float(b - a)).squareRoot()
    }

    /// Schnittpunkt mit der leisesten 100-ms-Stelle im Suchbereich.
    private func quietestCut(in s: [Float], searchFrom: Int, to: Int) -> Int {
        let frame = Self.rate / 10
        var best = to, bestRMS = Float.greatestFiniteMagnitude
        var i = max(minChunk, searchFrom)
        while i + frame <= to {
            let r = rms(s, i, i + frame)
            if r < bestRMS { bestRMS = r; best = i + frame / 2 }
            i += frame
        }
        return best
    }

    private func containsSpeech(_ s: [Float]) -> Bool {
        let frame = Self.rate / 10
        var loudFrames = 0
        var i = 0
        while i + frame <= s.count {
            if rms(s, i, i + frame) > speechRMS { loudFrames += 1 }
            if loudFrames >= 3 { return true }
            i += frame
        }
        return false
    }

    private static let hallucinations = [
        "untertitel", "amara.org", "vielen dank fürs zuschauen", "danke fürs zuschauen",
        "thanks for watching", "thank you for watching", "subtitles by", "copyright",
        "bis zum nächsten mal", "swr 20", "im auftrag des zdf",
    ]

    static func isHallucination(_ text: String) -> Bool {
        let lower = text.lowercased()
        if hallucinations.contains(where: { lower.contains($0) }) { return true }
        // Rein in Klammern stehende Geräuschbeschreibungen: [Musik], (Applaus), *Lachen*
        if let first = text.first, let last = text.last,
           (first == "[" && last == "]") || (first == "(" && last == ")") || (first == "*" && last == "*") {
            return true
        }
        return text.allSatisfy { !$0.isLetter && !$0.isNumber }
    }
}

// MARK: - Selbsttest: Whiscribe --selftest <modell.bin> <audio>
// Speist eine Audiodatei in Echtzeit-ähnlichen Häppchen durch die Live-Pipeline.
enum SelfTest {
    static func runIfRequested() {
        let args = CommandLine.arguments
        if args.contains("--check-update") || args.contains("--install-update") {
            // Update-Prüfung (und optional Installation) ohne Oberfläche testen.
            MainActor.assumeIsolated {
                let updater = Updater()
                Task {
                    await updater.check()
                    print("Installiert: \(updater.currentVersion) · Verfügbar: \(updater.available?.version ?? "–") · Status: \(updater.status)")
                    if args.contains("--install-update"), updater.available != nil {
                        await updater.install(relaunch: !args.contains("--no-relaunch"))
                        print("Status: \(updater.status)")
                    }
                    exit(0)
                }
            }
            RunLoop.main.run()
        }
        if args.contains("--list-audio-apps") {
            // Zeigt, welche Audio-Prozesse welcher App zugeordnet werden.
            let processes = AudioProcesses.all()
            for app in AudioProcesses.runningApps() {
                let matched = AudioProcesses.matching(app, in: processes)
                let detail = matched.map { "\($0.bundleID)\($0.isPlaying ? "🔊" : "")" }.joined(separator: ", ")
                print("\(app.isPlaying ? "🔊" : "  ") \(app.name) [\(app.bundleID)] → \(matched.count): \(detail)")
            }
            exit(0)
        }
        guard let i = args.firstIndex(of: "--selftest"), args.count > i + 2 else { return }
        let model = args[i + 1], audioURL = URL(fileURLWithPath: args[i + 2])
        let lang = args.count > i + 3 ? args[i + 3] : "auto"
        do {
            let file = try AVAudioFile(forReading: audioURL)
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                             frameCapacity: AVAudioFrameCount(file.length)) else { exit(2) }
            try file.read(into: buf)
            guard let conv = StreamConverter(from: file.processingFormat, sampleRate: 16_000) else { exit(3) }
            let samples = conv.convert(buf)
            print("Audio: \(Double(samples.count) / 16_000) s")
            let t = Transcriber(modelPath: model, language: lang)
            t.onSegments = { for s in $0 { print("[\(s.timestamp)] \(s.text)") } }
            t.onError = { print("FEHLER: \($0)"); exit(4) }
            let started = Date()
            for start in stride(from: 0, to: samples.count, by: 1600) {
                t.append(Array(samples[start..<min(samples.count, start + 1600)]))
            }
            t.finish {
                print(String(format: "Fertig in %.1f s", Date().timeIntervalSince(started)))
                exit(0)
            }
            RunLoop.main.run()
        } catch {
            print("FEHLER: \(error)")
            exit(1)
        }
    }
}
