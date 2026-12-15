import AVFoundation
import AppKit
import Carbon.HIToolbox
import Foundation

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    enum Phase: Equatable { case idle, recording, finishing }

    // MARK: Einstellungen
    @Published var saveFolder: String { didSet { defaults.set(saveFolder, forKey: "saveFolder") } }
    @Published var modelPath: String { didSet { defaults.set(modelPath, forKey: "modelPath") } }
    @Published var language: String { didSet { defaults.set(language, forKey: "language") } }
    @Published var audioSource: AudioSource { didSet { defaults.set(audioSource.rawValue, forKey: "audioSource") } }
    /// nil = Ton aller Apps, sonst nur der Ton dieser App (z. B. Teams)
    @Published var systemAudioApp: AudioApp? {
        didSet {
            defaults.set(systemAudioApp?.bundleID, forKey: "systemAudioAppID")
            defaults.set(systemAudioApp?.name, forKey: "systemAudioAppName")
        }
    }
    @Published var openTranscriptWindow: Bool { didSet { defaults.set(openTranscriptWindow, forKey: "openTranscriptWindow") } }

    // MARK: Laufzeit
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var segments: [TranscriptSegment] = []
    @Published private(set) var level: Float = 0
    @Published private(set) var backlog: TimeInterval = 0
    @Published var message: String?
    /// Wird erhöht, wenn Apps starten/beenden, damit die App-Auswahl neu aufgebaut wird.
    @Published var appListRevision = 0
    @Published private(set) var lastSessionFolder: URL?

    let downloader = ModelDownloader()
    let updater = Updater()

    private let defaults = UserDefaults.standard
    private var recorder: Recorder?
    private var transcriber: Transcriber?
    private var transcriptHandle: FileHandle?
    private var transcriptURL: URL?
    private var startDate = Date()
    private var timer: Timer?
    private var hotKey: HotKey?

    static let languages: [(code: String, name: String)] = [
        ("auto", "Automatisch erkennen"), ("de", "Deutsch"), ("en", "Englisch"),
        ("fr", "Französisch"), ("es", "Spanisch"), ("it", "Italienisch"), ("nl", "Niederländisch"),
    ]

    private init() {
        saveFolder = defaults.string(forKey: "saveFolder") ?? ""
        modelPath = defaults.string(forKey: "modelPath") ?? ""
        language = defaults.string(forKey: "language") ?? "de"
        if let id = defaults.string(forKey: "systemAudioAppID") {
            systemAudioApp = AudioApp(bundleID: id, name: defaults.string(forKey: "systemAudioAppName") ?? id)
        }
        if let raw = defaults.string(forKey: "audioSource"), let saved = AudioSource(rawValue: raw) {
            audioSource = saved
        } else {
            // Übernahme der alten Einstellung „Systemaudio mitschneiden“ (Version 1.0)
            audioSource = defaults.object(forKey: "captureSystemAudio") as? Bool == false ? .microphone : .both
        }
        openTranscriptWindow = defaults.object(forKey: "openTranscriptWindow") as? Bool ?? false

        if modelPath.isEmpty, let installed = WhisperModel.catalog.first(where: \.isInstalled) {
            modelPath = installed.localURL.path
        }
        downloader.onFinished = { [weak self] url in
            guard let self else { return }
            if self.modelPath.isEmpty || !FileManager.default.fileExists(atPath: self.modelPath) {
                self.modelPath = url.path
            }
        }
        // ⌃⌥⌘R startet/stoppt die Aufnahme von überall.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.appListRevision += 1 }
            }
        }
        updater.startAutomaticChecks()
        hotKey = HotKey(keyCode: kVK_ANSI_R, modifiers: controlKey | optionKey | cmdKey) { [weak self] in
            self?.toggle()
        }
    }

    var isRecording: Bool { phase == .recording }
    var hasModel: Bool { !modelPath.isEmpty && FileManager.default.fileExists(atPath: modelPath) }
    var hasFolder: Bool { !saveFolder.isEmpty }
    var modelName: String { hasModel ? URL(fileURLWithPath: modelPath).lastPathComponent : "Kein Modell" }
    var elapsedText: String { TranscriptSegment.format(elapsed) }

    /// z. B. „Nur Systemaudio (Microsoft Teams)“
    var sourceDescription: String {
        guard audioSource.usesSystemAudio, let app = systemAudioApp else { return audioSource.title }
        switch audioSource {
        case .system: return "Nur \(app.name)"
        default: return "Mikrofon + \(app.name)"
        }
    }

    /// Auswahlliste für „Ton von“: laufende Apps plus die gespeicherte Auswahl.
    func audioAppChoices() -> [AudioApp] {
        var apps = AudioProcesses.runningApps()
        if let selected = systemAudioApp, !apps.contains(where: { $0.bundleID == selected.bundleID }) {
            apps.insert(selected, at: 0)
        }
        return apps
    }

    // MARK: Aktionen

    func toggle() {
        switch phase {
        case .idle: start()
        case .recording: stop()
        case .finishing: break
        }
    }

    func start() {
        guard phase == .idle else { return }
        message = nil
        if !hasFolder && !chooseFolder() { return }
        guard hasModel else {
            message = "Bitte zuerst in den Einstellungen ein Whisper-Modell laden."
            return
        }
        guard audioSource.usesMicrophone else {
            beginRecording()
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            beginRecording()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted { self.beginRecording() } else { self.microphoneDenied() }
                }
            }
        default:
            microphoneDenied()
        }
    }

    func stop() {
        guard phase == .recording else { return }
        timer?.invalidate()
        recorder?.stop()
        recorder = nil
        level = 0
        phase = .finishing
        transcriber?.finish { [weak self] in
            self?.finishSession()
        }
    }

    @discardableResult
    func chooseFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Speicherort für Meetings wählen"
        panel.prompt = "Auswählen"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if hasFolder { panel.directoryURL = URL(fileURLWithPath: saveFolder) }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        saveFolder = url.path
        return true
    }

    func chooseModelFile() {
        let panel = NSOpenPanel()
        panel.title = "Whisper-Modell (ggml-*.bin) wählen"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.data]
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { modelPath = url.path }
    }

    func openFolder() {
        let url = lastSessionFolder ?? URL(fileURLWithPath: saveFolder)
        NSWorkspace.shared.open(url)
    }

    func openLastTranscript() {
        guard let folder = lastSessionFolder else { return }
        NSWorkspace.shared.open(folder.appendingPathComponent("Transkript.md"))
    }

    func copyTranscript() {
        let text = segments.map { "[\($0.timestamp)] \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Ablauf

    private func microphoneDenied() {
        message = "Kein Zugriff aufs Mikrofon. Bitte in Systemeinstellungen › Datenschutz › Mikrofon erlauben."
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    private func beginRecording() {
        guard phase == .idle else { return }
        startDate = Date()
        let folderName = Self.folderFormatter.string(from: startDate) + " Meeting"
        let folder = URL(fileURLWithPath: saveFolder).appendingPathComponent(folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let transcriptURL = folder.appendingPathComponent("Transkript.md")
            let header = "# Meeting \(Self.titleFormatter.string(from: startDate))\n\n*Aufgenommen: \(sourceDescription)*\n\n"
            try header.write(to: transcriptURL, atomically: true, encoding: .utf8)
            transcriptHandle = try FileHandle(forWritingTo: transcriptURL)
            transcriptHandle?.seekToEndOfFile()
            self.transcriptURL = transcriptURL
        } catch {
            message = "Ordner konnte nicht angelegt werden: \(error.localizedDescription)"
            return
        }

        let transcriber = Transcriber(modelPath: modelPath, language: language)
        transcriber.onSegments = { [weak self] in self?.add($0) }
        transcriber.onError = { [weak self] in self?.message = $0 }
        transcriber.onBacklog = { [weak self] in self?.backlog = $0 }

        let recorder = Recorder()
        recorder.onWhisperSamples = { [weak transcriber] in transcriber?.append($0) }
        recorder.onLevel = { [weak self] peak in
            Task { @MainActor in self?.updateLevel(peak) }
        }
        do {
            try recorder.start(fileURL: folder.appendingPathComponent("Aufnahme.m4a"),
                               source: audioSource,
                               app: audioSource.usesSystemAudio ? systemAudioApp : nil)
        } catch {
            recorder.stop()
            transcriber.finish {}
            transcriptHandle?.closeFile()
            transcriptHandle = nil
            message = "Aufnahme konnte nicht gestartet werden: \(error.localizedDescription)"
            if audioSource == .system { openSystemAudioSettings() }
            return
        }
        lastSignal = Date()
        if let err = recorder.systemAudioError {
            message = "Nur Mikrofon wird aufgenommen – Systemaudio nicht verfügbar (\(err))"
        }

        self.recorder = recorder
        self.transcriber = transcriber
        lastSessionFolder = folder
        segments = []
        elapsed = 0
        backlog = 0
        phase = .recording
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.elapsed = Date().timeIntervalSince(self.startDate)
            }
        }
    }

    /// Hinweis, wenn bei „Nur Systemaudio“ längere Zeit kein Ton ankommt
    /// (Meeting noch nicht gestartet oder Systemaudio-Berechtigung fehlt).
    private var lastSignal = Date()
    private var noSignalHint: String {
        let from = systemAudioApp.map { "von „\($0.name)“" } ?? "vom Mac"
        return "Noch kein Ton \(from) empfangen. Läuft das Meeting? Sonst in Systemeinstellungen › Datenschutz die Systemaudio-Aufnahme für Whiscribe erlauben."
    }

    private func updateLevel(_ peak: Float) {
        level = peak
        guard phase == .recording, audioSource == .system else { return }
        if peak > 0.0005 {
            lastSignal = Date()
            if message == noSignalHint { message = nil }
        } else if Date().timeIntervalSince(lastSignal) > 20, message == nil {
            message = noSignalHint
        }
    }

    private func openSystemAudioSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func add(_ new: [TranscriptSegment]) {
        segments.append(contentsOf: new)
        let lines = new.map { "**[\($0.timestamp)]** \($0.text)\n\n" }.joined()
        transcriptHandle?.write(Data(lines.utf8))
    }

    private func finishSession() {
        let footer = "---\n\n*Dauer: \(TranscriptSegment.format(elapsed)) · aufgenommen mit Whiscribe*\n"
        transcriptHandle?.write(Data(footer.utf8))
        transcriptHandle?.closeFile()
        transcriptHandle = nil
        transcriber = nil
        backlog = 0
        phase = .idle
    }

    private static let folderFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm"
        return f
    }()

    private static let titleFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "d. MMMM yyyy, HH:mm 'Uhr'"
        return f
    }()
}
