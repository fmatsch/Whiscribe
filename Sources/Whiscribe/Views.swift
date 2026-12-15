import SwiftUI

@main
struct WhiscribeApp: App {
    @StateObject private var state = AppState.shared

    init() {
        SelfTest.runIfRequested()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(state).environmentObject(state.updater)
        } label: {
            MenuBarLabel().environmentObject(state)
        }
        .menuBarExtraStyle(.window)

        Window("Live-Transkript", id: "transcript") {
            TranscriptView().environmentObject(state)
        }
        .defaultSize(width: 560, height: 640)
        .defaultLaunchBehavior(.suppressed)

        Window("Whiscribe – Einstellungen", id: "settings") {
            SettingsView().environmentObject(state).environmentObject(state.downloader)
                .environmentObject(state.updater)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

struct MenuBarLabel: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        switch state.phase {
        case .recording:
            Image(systemName: "record.circle.fill")
            Text(state.elapsedText)
        case .finishing:
            Image(systemName: "ellipsis.circle")
        case .idle:
            Image(systemName: "waveform.circle")
        }
    }
}

// MARK: - Menü

struct MenuView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Whiscribe").font(.headline)
                Spacer()
                Text(state.modelName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }

            recordButton

            Picker(selection: $state.audioSource) {
                ForEach(AudioSource.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
            } label: {
                Label("Aufnehmen", systemImage: "waveform")
            }
            .pickerStyle(.menu)
            .disabled(state.phase != .idle)
            .help(state.phase == .idle ? state.audioSource.detail : "Quelle kann während der Aufnahme nicht geändert werden")

            if state.audioSource.usesSystemAudio {
                AudioAppPicker(title: "Ton von")
            }

            Picker(selection: $state.language) {
                ForEach(AppState.languages, id: \.code) { Text($0.name).tag($0.code) }
            } label: {
                Label("Gesprochene Sprache", systemImage: "globe")
            }
            .pickerStyle(.menu)
            .disabled(state.phase != .idle)
            .help(state.phase == .idle ? "Sprache des Meetings" : "Sprache kann während der Aufnahme nicht geändert werden")

            if let message = state.message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !state.hasModel {
                Button("Whisper-Modell einrichten …") { show("settings") }
            }

            UpdateBanner()

            if state.phase != .idle || !state.segments.isEmpty {
                livePreview
            }

            Divider()

            HStack(spacing: 14) {
                iconButton("text.bubble", "Live-Transkript") { show("transcript") }
                iconButton("folder", "Ordner öffnen") { state.openFolder() }
                    .disabled(!state.hasFolder)
                if state.phase == .idle, state.lastSessionFolder != nil {
                    iconButton("doc.text", "Letztes Transkript öffnen") { state.openLastTranscript() }
                }
                Spacer()
                iconButton("gearshape", "Einstellungen") { show("settings") }
                iconButton("power", "Beenden") {
                    if state.isRecording { state.stop() }
                    NSApp.terminate(nil)
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 15))
        }
        .padding(14)
        .frame(width: 340)
        .onAppear { state.appListRevision += 1 }
    }

    private var recordButton: some View {
        Button {
            let wasIdle = state.phase == .idle
            state.toggle()
            if wasIdle, state.openTranscriptWindow { show("transcript") }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: state.isRecording ? "stop.fill" : "record.circle")
                    .font(.system(size: 20, weight: .semibold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(buttonTitle).font(.system(size: 15, weight: .semibold))
                    Text(buttonSubtitle).font(.caption).opacity(0.85)
                }
                Spacer()
                if state.isRecording {
                    LevelMeter(level: state.level).frame(width: 46, height: 14)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .foregroundStyle(.white)
            .background(RoundedRectangle(cornerRadius: 10).fill(buttonColor))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state.phase == .finishing)
        .keyboardShortcut(.defaultAction)
    }

    private var buttonTitle: String {
        switch state.phase {
        case .idle: return "Aufnahme starten"
        case .recording: return "Aufnahme beenden"
        case .finishing: return "Transkript wird fertiggestellt …"
        }
    }

    private var buttonSubtitle: String {
        switch state.phase {
        case .idle: return "\(state.sourceDescription) · ⌃⌥⌘R"
        case .recording: return "Läuft seit \(state.elapsedText)"
        case .finishing: return state.backlog > 1 ? "noch ca. \(Int(state.backlog)) s Audio" : "gleich fertig"
        }
    }

    private var buttonColor: Color {
        switch state.phase {
        case .idle: return .accentColor
        case .recording: return .red
        case .finishing: return .gray
        }
    }

    private var livePreview: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if state.segments.isEmpty {
                        Text(state.isRecording ? "Warte auf Sprache …" : "")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(state.segments.suffix(30)) { seg in
                        Text(seg.text).font(.callout).id(seg.id)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .textSelection(.enabled)
                .padding(8)
            }
            .frame(height: 150)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
            .onChange(of: state.segments.count) {
                if let last = state.segments.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }.help(help)
    }

    private func show(_ id: String) {
        openWindow(id: id)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct LevelMeter: View {
    let level: Float
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white)
                    .frame(width: geo.size.width * CGFloat(min(1, sqrt(level) * 1.2)))
            }
        }
        .animation(.linear(duration: 0.1), value: level)
    }
}

// MARK: - Live-Transkript-Fenster

struct TranscriptView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if state.segments.isEmpty {
                            Text(state.isRecording ? "Warte auf Sprache …" : "Noch kein Transkript. Starte eine Aufnahme über das Menüleisten-Symbol.")
                                .foregroundStyle(.secondary)
                                .padding(.top, 40)
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(state.segments) { seg in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(seg.timestamp)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(seg.text).font(.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .id(seg.id)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(16)
                }
                .onChange(of: state.segments.count) {
                    if let last = state.segments.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            Divider()
            HStack {
                if state.isRecording {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("Aufnahme läuft · \(state.elapsedText)").font(.callout)
                } else if state.phase == .finishing {
                    ProgressView().controlSize(.small)
                    Text("Wird fertiggestellt …").font(.callout)
                }
                Spacer()
                Button("Kopieren") { state.copyTranscript() }.disabled(state.segments.isEmpty)
                Button("Ordner öffnen") { state.openFolder() }.disabled(!state.hasFolder)
                Button(state.isRecording ? "Beenden" : "Aufnahme starten") { state.toggle() }
                    .buttonStyle(.borderedProminent)
                    .tint(state.isRecording ? .red : .accentColor)
                    .disabled(state.phase == .finishing)
            }
            .padding(12)
        }
        .frame(minWidth: 420, minHeight: 300)
    }
}

// MARK: - Einstellungen

/// Hinweis im Menü, wenn eine neue Version auf GitHub liegt.
struct UpdateBanner: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var updater: Updater

    var body: some View {
        if let release = updater.available {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Update auf \(release.version) verfügbar").font(.callout.weight(.semibold))
                    Group {
                        switch updater.status {
                        case .downloading: Text("Wird geladen …")
                        case .installing: Text("Wird installiert, Whiscribe startet neu …")
                        default:
                            if state.phase != .idle { Text("Nach der Aufnahme installieren") }
                            else { Link("Was ist neu?", destination: release.pageURL) }
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                switch updater.status {
                case .downloading(let progress):
                    ProgressView(value: progress).frame(width: 60)
                case .installing:
                    ProgressView().controlSize(.small)
                default:
                    Button("Installieren") { Task { await updater.install() } }
                        .disabled(state.phase != .idle)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
        }
        if case .failed(let message) = updater.status {
            Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Auswahl „Alle Apps“ oder eine bestimmte App, deren Ton aufgenommen wird.
struct AudioAppPicker: View {
    @EnvironmentObject var state: AppState
    let title: String

    var body: some View {
        let _ = state.appListRevision // neu aufbauen, wenn Apps starten/beenden
        let choices = state.phase == .idle ? state.audioAppChoices() : (state.systemAudioApp.map { [$0] } ?? [])
        Picker(selection: selection(choices)) {
            Label("Alle Apps", systemImage: "macwindow.on.rectangle").tag("")
            Divider()
            ForEach(choices) { app in
                Label {
                    Text(app.isPlaying ? "\(app.name)  🔊" : app.name)
                } icon: {
                    if let icon = app.icon { Image(nsImage: icon) } else { Image(systemName: "app") }
                }
                .tag(app.bundleID)
            }
        } label: {
            Label(title, systemImage: "app.badge")
        }
        .pickerStyle(.menu)
        .disabled(state.phase != .idle)
    }

    private func selection(_ choices: [AudioApp]) -> Binding<String> {
        Binding(
            get: { state.systemAudioApp?.bundleID ?? "" },
            set: { id in
                state.systemAudioApp = choices.first { $0.bundleID == id }
                    .map { AudioApp(bundleID: $0.bundleID, name: $0.name) }
            }
        )
    }
}

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var downloader: ModelDownloader
    @EnvironmentObject var updater: Updater

    var body: some View {
        Form {
            Section("Speicherort") {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(.secondary)
                    Text(state.hasFolder ? state.saveFolder : "Noch kein Ordner gewählt")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(state.hasFolder ? .primary : .secondary)
                    Spacer()
                    Button("Wählen …") { state.chooseFolder() }
                }
                Text("Jedes Meeting bekommt einen eigenen Unterordner mit Aufnahme.m4a und Transkript.md.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Aufnahme") {
                Picker("Tonquelle", selection: $state.audioSource) {
                    ForEach(AudioSource.allCases) { source in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(source.title)
                            Text(source.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(source)
                    }
                }
                .pickerStyle(.radioGroup)
                .disabled(state.phase != .idle)
                if state.audioSource.usesSystemAudio {
                    HStack {
                        AudioAppPicker(title: "Systemaudio von")
                        Button { state.appListRevision += 1 } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                            .help("App-Liste aktualisieren")
                    }
                    Text("Mit einer App gewählt, wird nur deren Ton aufgenommen – Benachrichtigungen, Musik usw. bleiben draußen. Hilfsprozesse (z. B. Teams WebView) werden automatisch erfasst. 🔊 = spielt gerade Ton ab.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Sprache", selection: $state.language) {
                    ForEach(AppState.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                Toggle("Live-Transkript-Fenster beim Start öffnen", isOn: $state.openTranscriptWindow)
                LabeledContent("Tastenkürzel", value: "⌃⌥⌘R  (Start / Stopp)")
            }

            Section("Updates") {
                LabeledContent("Installierte Version", value: updater.currentVersion)
                Toggle("Automatisch nach Updates suchen", isOn: $updater.automaticChecks)
                HStack {
                    Button("Jetzt prüfen") { Task { await updater.check() } }
                        .disabled(updater.isBusy)
                    switch updater.status {
                    case .checking: ProgressView().controlSize(.small)
                    case .upToDate: Label("Whiscribe ist aktuell", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    default: EmptyView()
                    }
                    Spacer()
                    if let release = updater.available {
                        Text("Version \(release.version) verfügbar").foregroundStyle(.secondary)
                        Button("Installieren") { Task { await updater.install() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(state.phase != .idle || updater.isBusy)
                    }
                }
                if case .failed(let message) = updater.status {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            }

            Section("Whisper-Modell") {
                ForEach(WhisperModel.catalog) { model in
                    modelRow(model)
                }
                HStack {
                    Text(state.hasModel ? "Aktiv: \(state.modelName)" : "Kein Modell aktiv")
                        .font(.caption).foregroundStyle(state.hasModel ? Color.secondary : Color.orange)
                    Spacer()
                    Button("Eigene Modelldatei …") { state.chooseModelFile() }
                }
                if let error = downloader.error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func modelRow(_ model: WhisperModel) -> some View {
        let active = state.modelPath == model.localURL.path
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                Text("\(model.detail) · \(model.sizeMB) MB").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let progress = downloader.progress[model.id] {
                ProgressView(value: progress).frame(width: 90)
                Button { downloader.cancel(model) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
            } else if model.isInstalled {
                if active {
                    Label("Aktiv", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Verwenden") { state.modelPath = model.localURL.path }
                }
            } else {
                Button("Laden") { downloader.download(model) }
            }
        }
    }
}
