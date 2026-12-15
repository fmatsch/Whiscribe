import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

enum CaptureError: LocalizedError {
    case coreAudio(String, OSStatus)
    case noMicrophone
    case converter
    case appNotPlaying(String)

    var errorDescription: String? {
        switch self {
        case .coreAudio(let what, let status): return "\(what) fehlgeschlagen (Code \(status))."
        case .noMicrophone: return "Kein Mikrofon gefunden."
        case .converter: return "Audio-Konvertierung konnte nicht eingerichtet werden."
        case .appNotPlaying(let name): return "Der Ton von „\(name)“ ist gerade nicht abgreifbar. Läuft die App und ist das Meeting gestartet?"
        }
    }
}

/// Wandelt Audio-Puffer beliebigen Formats in Mono-Float mit Zielrate um (streamingfähig).
final class StreamConverter {
    let outFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init?(from inFormat: AVAudioFormat, sampleRate: Double) {
        guard let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                      channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFormat, to: out) else { return nil }
        conv.downmix = true
        outFormat = out
        converter = conv
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 256)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return [] }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let data = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }
}

/// Schneidet Systemaudio über einen Core-Audio-Process-Tap mit: entweder alles,
/// was der Mac abspielt, oder nur den Ton einer bestimmten App (z. B. Teams).
final class SystemAudioTap {
    private let app: AudioApp?
    private var description: CATapDescription?
    private var tappedProcesses: [AudioObjectID] = []
    private var processListener: AudioObjectPropertyListenerBlock?

    init(app: AudioApp? = nil) {
        self.app = app
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "whiscribe.systemtap", qos: .userInitiated)
    private var format: AVAudioFormat?

    /// Wird auf einem Audio-Thread aufgerufen. Der Puffer ist nur während des Aufrufs gültig.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    func start() throws {
        let description: CATapDescription
        if let app {
            let processes = AudioProcesses.matching(app)
            tappedProcesses = processes.map(\.objectID)
            description = CATapDescription(stereoMixdownOfProcesses: tappedProcesses)
            // macOS 26: Prozesse der App auch dann erfassen, wenn sie erst später starten.
            // Gemeinsam genutzte Systemprozesse (WebKit) nicht per Bundle-ID, sonst käme z. B. Safari mit.
            let ownIDs = processes.map(\.bundleID).filter { !$0.isEmpty && !$0.hasPrefix("com.apple.WebKit") }
            description.bundleIDs = Array(Set([app.bundleID] + ownIDs))
            description.isProcessRestoreEnabled = true
        } else {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        self.description = description
        description.uuid = UUID()
        description.name = "Whiscribe System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            if let app { throw CaptureError.appNotPlaying(app.name) }
            throw CaptureError.coreAudio("Systemaudio-Tap", status)
        }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let tapFormat = AVAudioFormat(streamDescription: &asbd) else {
            stop()
            throw CaptureError.coreAudio("Systemaudio-Format lesen", status)
        }
        format = tapFormat

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whiscribe Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else {
            stop()
            throw CaptureError.coreAudio("Aggregat-Gerät erstellen", status)
        }

        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            guard let self, let format = self.format,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil)
            else { return }
            self.onBuffer?(buffer)
        }
        guard status == noErr else {
            stop()
            throw CaptureError.coreAudio("Systemaudio-Callback", status)
        }

        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else {
            stop()
            throw CaptureError.coreAudio("Systemaudio starten", status)
        }
        if app != nil { watchProcesses() }
    }

    /// Startet die App neue Audio-Prozesse (z. B. Teams beim Beitreten zu einem Call),
    /// werden sie dem Tap nachträglich hinzugefügt.
    private func watchProcesses() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.updateProcesses() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            processListener = listener
        }
    }

    private func updateProcesses() {
        guard let app, let description, tapID != kAudioObjectUnknown else { return }
        let ids = AudioProcesses.matching(app).map(\.objectID)
        guard Set(ids) != Set(tappedProcesses) else { return }
        description.processes = ids
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var reference = Unmanaged.passUnretained(description)
        let status = AudioObjectSetPropertyData(tapID, &address, 0, nil,
                                                UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), &reference)
        if status == noErr { tappedProcesses = ids }
    }

    func stop() {
        if let processListener {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, processListener)
            self.processListener = nil
        }
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr else { throw CaptureError.coreAudio("Ausgabegerät finden", status) }

        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw CaptureError.coreAudio("Ausgabegerät-UID lesen", status) }
        return uid.takeRetainedValue() as String
    }
}

/// Welche Tonquellen aufgenommen werden.
enum AudioSource: String, CaseIterable, Identifiable {
    case both, microphone, system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .both: return "Mikrofon + Systemaudio"
        case .microphone: return "Nur Mikrofon"
        case .system: return "Nur Systemaudio"
        }
    }

    var detail: String {
        switch self {
        case .both: return "Du und die anderen Teilnehmer"
        case .microphone: return "Nur was ins Mikrofon gesprochen wird"
        case .system: return "Nur der Ton vom Mac, z. B. aus Teams oder Zoom"
        }
    }

    var symbol: String {
        switch self {
        case .both: return "person.2.wave.2"
        case .microphone: return "mic"
        case .system: return "speaker.wave.2"
        }
    }

    var usesMicrophone: Bool { self != .system }
    var usesSystemAudio: Bool { self != .microphone }
}

/// Nimmt Mikrofon und/oder Systemaudio auf, mischt beides, speichert es als M4A
/// und liefert 16-kHz-Samples für Whisper.
final class Recorder {
    static let mixRate: Double = 48_000
    static let whisperRate: Double = 16_000

    var onWhisperSamples: (([Float]) -> Void)?
    var onLevel: ((Float) -> Void)?
    private(set) var systemAudioError: String?

    private let engine = AVAudioEngine()
    private var systemTap: SystemAudioTap?
    private var micConverter: StreamConverter?
    private var systemConverter: StreamConverter?
    private var systemInFormat: AVAudioFormat?
    private var whisperConverter: StreamConverter?
    private var mixFormat: AVAudioFormat!

    private let lock = NSLock()
    private var systemBuffer: [Float] = []

    private let writeQueue = DispatchQueue(label: "whiscribe.writer", qos: .userInitiated)
    private var file: AVAudioFile?
    private var configObserver: NSObjectProtocol?

    private var source: AudioSource = .both

    func start(fileURL: URL, source: AudioSource, app: AudioApp? = nil) throws {
        self.source = source
        mixFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.mixRate,
                                  channels: 1, interleaved: false)
        guard let whisperConv = StreamConverter(from: mixFormat, sampleRate: Self.whisperRate) else {
            throw CaptureError.converter
        }
        whisperConverter = whisperConv

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.mixRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96_000,
        ]
        file = try AVAudioFile(forWriting: fileURL, settings: settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)

        if source.usesSystemAudio {
            let tap = SystemAudioTap(app: app)
            tap.onBuffer = { [weak self] buffer in self?.handleSystem(buffer) }
            do {
                try tap.start()
                systemTap = tap
            } catch {
                // Ohne Mikrofon gibt es nichts aufzunehmen: Fehler weitergeben.
                if source == .system { throw error }
                systemAudioError = error.localizedDescription
            }
        }

        guard source.usesMicrophone else { return }
        try startMicrophone()

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            // z. B. Headset an-/abgesteckt: Mikrofon mit neuem Format neu starten.
            guard let self else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            try? self.startMicrophone()
        }
    }

    private func startMicrophone() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.noMicrophone }
        guard let conv = StreamConverter(from: format, sampleRate: Self.mixRate) else { throw CaptureError.converter }
        micConverter = conv
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.handleMic(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        systemTap?.stop()
        systemTap = nil
        writeQueue.sync {
            file?.close()
            file = nil
        }
    }

    private func handleSystem(_ buffer: AVAudioPCMBuffer) {
        if systemConverter == nil || systemInFormat != buffer.format {
            systemConverter = StreamConverter(from: buffer.format, sampleRate: Self.mixRate)
            systemInFormat = buffer.format
        }
        guard let samples = systemConverter?.convert(buffer), !samples.isEmpty else { return }
        if source == .system {
            // Kein Mikrofon: das Systemaudio bestimmt den Takt und geht direkt in Datei und Whisper.
            output(samples)
            return
        }
        lock.lock()
        systemBuffer.append(contentsOf: samples)
        // Nicht mehr als 1 s Rückstand halten (Uhren von Mikrofon und Ausgabe laufen leicht auseinander).
        let maxBacklog = Int(Self.mixRate)
        if systemBuffer.count > maxBacklog {
            systemBuffer.removeFirst(systemBuffer.count - maxBacklog / 2)
        }
        lock.unlock()
    }

    private func handleMic(_ buffer: AVAudioPCMBuffer) {
        guard let mic = micConverter?.convert(buffer), !mic.isEmpty else { return }
        var mixed = mic
        lock.lock()
        let n = min(mixed.count, systemBuffer.count)
        for i in 0..<n { mixed[i] += systemBuffer[i] }
        if n > 0 { systemBuffer.removeFirst(n) }
        lock.unlock()
        output(mixed)
    }

    /// Begrenzt, misst den Pegel, schreibt in die Datei und reicht an Whisper weiter.
    private func output(_ samples: [Float]) {
        var mixed = samples
        var peak: Float = 0
        for i in 0..<mixed.count {
            let v = max(-1, min(1, mixed[i]))
            mixed[i] = v
            peak = max(peak, abs(v))
        }
        onLevel?(peak)

        writeQueue.async { [weak self] in
            guard let self, let format = self.mixFormat,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(mixed.count))
            else { return }
            pcm.frameLength = AVAudioFrameCount(mixed.count)
            mixed.withUnsafeBufferPointer { src in
                pcm.floatChannelData![0].update(from: src.baseAddress!, count: mixed.count)
            }
            try? self.file?.write(from: pcm)
            if let samples = self.whisperConverter?.convert(pcm), !samples.isEmpty {
                self.onWhisperSamples?(samples)
            }
        }
    }
}
