import AppKit
import CoreAudio

/// Eine App, deren Ton gezielt aufgenommen werden kann.
struct AudioApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    var isPlaying = false

    var id: String { bundleID }
    var icon: NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}

/// Zugriff auf die Prozesse, die Core Audio kennt.
enum AudioProcesses {
    struct Process {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String
        let isPlaying: Bool
        let name: String?
    }

    static func all() -> [Process] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.map { id in
            var pid: pid_t = -1
            read(id, kAudioProcessPropertyPID, &pid)
            var bundle: Unmanaged<CFString>?
            read(id, kAudioProcessPropertyBundleID, &bundle)
            var running: UInt32 = 0
            read(id, kAudioProcessPropertyIsRunningOutput, &running)
            return Process(objectID: id, pid: pid,
                           bundleID: bundle?.takeRetainedValue() as String? ?? "",
                           isPlaying: running != 0,
                           name: NSRunningApplication(processIdentifier: pid)?.localizedName)
        }
    }

    /// Alle Audio-Prozesse, die zu einer App gehören – inklusive Hilfsprozessen wie
    /// „com.microsoft.teams2.helper“ oder WebKit-Prozessen („Safari Graphics and Media“).
    static func matching(_ app: AudioApp, in processes: [Process] = all()) -> [Process] {
        processes.filter { belongs($0, to: app) }
    }

    static func belongs(_ process: Process, to app: AudioApp) -> Bool {
        if process.bundleID == app.bundleID || process.bundleID.hasPrefix(app.bundleID + ".") { return true }
        if let name = process.name, name.hasPrefix(app.name + " ") { return true }
        return false
    }

    /// Laufende Programme mit Fenster, zuerst die, die gerade Ton abspielen.
    static func runningApps() -> [AudioApp] {
        let processes = all()
        let own = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        let apps: [AudioApp] = NSWorkspace.shared.runningApplications.compactMap { running in
            guard running.activationPolicy == .regular,
                  let id = running.bundleIdentifier, id != own, seen.insert(id).inserted
            else { return nil }
            var app = AudioApp(bundleID: id, name: running.localizedName ?? id)
            app.isPlaying = processes.contains { $0.isPlaying && belongs($0, to: app) }
            return app
        }
        return apps.sorted {
            $0.isPlaying != $1.isPlaying ? $0.isPlaying : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    @discardableResult
    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
    }
}
