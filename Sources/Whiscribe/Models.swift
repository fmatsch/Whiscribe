import Foundation

struct WhisperModel: Identifiable {
    let id: String // Dateiname
    let title: String
    let detail: String
    let sizeMB: Int

    var url: URL { URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(id)")! }
    var localURL: URL { ModelStore.directory.appendingPathComponent(id) }
    var isInstalled: Bool { FileManager.default.fileExists(atPath: localURL.path) }

    static let catalog: [WhisperModel] = [
        WhisperModel(id: "ggml-large-v3-turbo-q5_0.bin", title: "Beste Qualität (empfohlen)",
                     detail: "large-v3-turbo, komprimiert", sizeMB: 574),
        WhisperModel(id: "ggml-small.bin", title: "Ausgewogen",
                     detail: "small", sizeMB: 488),
        WhisperModel(id: "ggml-base.bin", title: "Schnell",
                     detail: "base, für ältere Macs", sizeMB: 148),
    ]
}

enum ModelStore {
    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whiscribe/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

@MainActor
final class ModelDownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var progress: [String: Double] = [:]
    @Published var error: String?
    var onFinished: ((URL) -> Void)?

    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private var tasks: [Int: WhisperModel] = [:]

    func download(_ model: WhisperModel) {
        guard progress[model.id] == nil else { return }
        error = nil
        progress[model.id] = 0
        let task = session.downloadTask(with: model.url)
        tasks[task.taskIdentifier] = model
        task.resume()
    }

    func cancel(_ model: WhisperModel) {
        session.getAllTasks { tasks in
            Task { @MainActor in
                for task in tasks where self.tasks[task.taskIdentifier]?.id == model.id { task.cancel() }
            }
        }
        progress[model.id] = nil
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData _: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let value = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let id = downloadTask.taskIdentifier
        Task { @MainActor in
            if let model = self.tasks[id] { self.progress[model.id] = value }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // Datei muss noch in diesem Aufruf verschoben werden.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let moved = (try? FileManager.default.moveItem(at: location, to: temp)) != nil
        let id = downloadTask.taskIdentifier
        Task { @MainActor in
            guard let model = self.tasks[id] else { return }
            self.progress[model.id] = nil
            guard moved, status == 200 else {
                self.error = "Download fehlgeschlagen (HTTP \(status))."
                try? FileManager.default.removeItem(at: temp)
                return
            }
            try? FileManager.default.removeItem(at: model.localURL)
            do {
                try FileManager.default.moveItem(at: temp, to: model.localURL)
                self.onFinished?(model.localURL)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled else { return }
        let id = task.taskIdentifier
        Task { @MainActor in
            if let model = self.tasks[id] { self.progress[model.id] = nil }
            self.error = error.localizedDescription
        }
    }
}
