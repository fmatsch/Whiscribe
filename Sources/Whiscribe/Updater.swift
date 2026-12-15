import AppKit
import Foundation

/// Prüft GitHub-Releases auf neue Versionen und installiert sie auf Wunsch:
/// ZIP laden, entpacken, prüfen, App-Bundle austauschen, neu starten.
@MainActor
final class Updater: ObservableObject {
    struct Release: Equatable {
        let version: String
        let notes: String
        let pageURL: URL
        let downloadURL: URL
    }

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case downloading(Double)
        case installing
        case failed(String)
    }

    static let repo = "fmatsch/Whiscribe"
    static let assetName = "Whiscribe.zip"

    @Published private(set) var available: Release?
    @Published private(set) var status: Status = .idle
    @Published var automaticChecks: Bool {
        didSet { UserDefaults.standard.set(automaticChecks, forKey: "automaticUpdateChecks") }
    }

    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    private var timer: Timer?

    init() {
        automaticChecks = UserDefaults.standard.object(forKey: "automaticUpdateChecks") as? Bool ?? true
    }

    /// Beim Start nach kurzer Pause und danach täglich prüfen.
    func startAutomaticChecks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.automaticChecks else { return }
            Task { await self.check(manual: false) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.automaticChecks else { return }
                await self.check(manual: false)
            }
        }
    }

    func check(manual: Bool = true) async {
        guard !isBusy else { return }
        status = .checking
        do {
            let release = try await Self.fetchLatest()
            if Self.isNewer(release.version, than: currentVersion) {
                available = release
                status = .idle
            } else {
                available = nil
                status = manual ? .upToDate : .idle
            }
        } catch {
            // Automatische Prüfungen scheitern still (z. B. offline).
            status = manual ? .failed("Update-Prüfung fehlgeschlagen: \(error.localizedDescription)") : .idle
        }
    }

    var isBusy: Bool {
        switch status {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    // MARK: Installation

    func install(relaunch: Bool = true) async {
        guard let release = available, !isBusy else { return }
        status = .downloading(0)
        do {
            let work = FileManager.default.temporaryDirectory
                .appendingPathComponent("Whiscribe-Update-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

            let zip = work.appendingPathComponent(Self.assetName)
            try await download(release.downloadURL, to: zip)

            status = .installing
            try await Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])
            let newApp = work.appendingPathComponent("Whiscribe.app")
            try await verify(newApp, expectedVersion: release.version)
            try replaceAndRelaunch(with: newApp, relaunch: relaunch)
        } catch {
            status = .failed("Update fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func download(_ url: URL, to destination: URL) async throws {
        let delegate = DownloadProgress { [weak self] value in
            Task { @MainActor in self?.status = .downloading(value) }
        }
        let (temp, response) = try await URLSession.shared.download(from: url, delegate: delegate)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.download }
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    /// Bundle-ID, Version und Signatur der neuen App prüfen, bevor die alte ersetzt wird.
    private func verify(_ app: URL, expectedVersion: String) async throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              let version = info["CFBundleShortVersionString"] as? String,
              !Self.isNewer(version, than: expectedVersion), !Self.isNewer(expectedVersion, than: version)
        else { throw UpdateError.invalidBundle }
        try await Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    /// Ein kleines Skript tauscht das Bundle aus, sobald Whiscribe beendet ist, und startet es neu.
    private func replaceAndRelaunch(with newApp: URL, relaunch: Bool) throws {
        let current = Bundle.main.bundleURL
        let parent = current.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else { throw UpdateError.notWritable(parent.path) }

        let backup = parent.appendingPathComponent(".Whiscribe-alt-\(UUID().uuidString).app")
        let script = """
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
        if mv "$1" "$3" && mv "$2" "$1"; then
          rm -rf "$3"
          xattr -dr com.apple.quarantine "$1" 2>/dev/null
        else
          [ -d "$3" ] && [ ! -d "$1" ] && mv "$3" "$1"
        fi
        [ "$4" = "1" ] && open "$1"
        rm -rf "$(dirname "$2")"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "whiscribe-update", current.path, newApp.path, backup.path, relaunch ? "1" : "0"]
        try process.run()
        // Im Selbsttest läuft keine NSApplication – dann direkt beenden.
        if NSApplication.shared.isRunning { NSApp.terminate(nil) } else { exit(0) }
    }

    // MARK: GitHub

    private static func fetchLatest() async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Whiscribe-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData // GitHub erlaubt 60 s Cache – wir wollen den echten Stand
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.noRelease }

        struct Payload: Decodable {
            struct Asset: Decodable { let name: String; let browser_download_url: URL }
            let tag_name: String
            let body: String?
            let html_url: URL
            let assets: [Asset]
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard let asset = payload.assets.first(where: { $0.name == assetName }),
              asset.browser_download_url.host?.hasSuffix("github.com") == true
        else { throw UpdateError.noRelease }
        return Release(version: normalized(payload.tag_name), notes: payload.body ?? "",
                       pageURL: payload.html_url, downloadURL: asset.browser_download_url)
    }

    static func normalized(_ version: String) -> String {
        version.hasPrefix("v") ? String(version.dropFirst()) : version
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = normalized(candidate).split(separator: ".").map { Int($0) ?? 0 }
        let b = normalized(current).split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func run(_ tool: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { p in
                if p.terminationStatus == 0 { continuation.resume() }
                else { continuation.resume(throwing: UpdateError.tool(URL(fileURLWithPath: tool).lastPathComponent)) }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}

enum UpdateError: LocalizedError {
    case noRelease, download, invalidBundle, tool(String), notWritable(String)

    var errorDescription: String? {
        switch self {
        case .noRelease: return "Keine passende Version auf GitHub gefunden."
        case .download: return "Download fehlgeschlagen."
        case .invalidBundle: return "Die geladene App ist ungültig."
        case .tool(let name): return "\(name) ist fehlgeschlagen."
        case .notWritable(let path): return "Keine Schreibrechte für \(path)."
        }
    }
}

private final class DownloadProgress: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate {
    let onProgress: (Double) -> Void
    init(_ onProgress: @escaping (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
