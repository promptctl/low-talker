import AVFAudio
import Foundation
import Identity

/// [LAW:one-source-of-truth] The host and extension share a user domain
/// across processes. Synchronize before reading and after a batch of writes.
struct VoicePreferences: Sendable {
    let domain: String

    func synchronize() throws {
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func value(_ key: String) -> CFPropertyList? {
        CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    func set(_ key: String, _ value: CFPropertyList?) {
        CFPreferencesSetValue(key as CFString, value, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}

/// The host is the only writer. The extension reads a fresh selection whenever the OS asks.
public struct SystemVoiceSelection: Sendable {
    private struct Settings: Codable, Equatable {
        var enabled: Bool
        var identifiers: Set<String>?

        func selected(default first: String?) -> Set<String> {
            identifiers ?? Set([first].compactMap { $0 })
        }
    }

    private let preferences: VoicePreferences
    #if os(macOS)
    // [LAW:composability] Auditions and tests can select a different domain.
    // Never consult the installed app's consent on their behalf.
    public var speechTextLog: SpeechTextLog { SpeechTextLog(domain: preferences.domain) }
    #endif
    private let sharedFile: @Sendable () throws -> URL?
    private let changed: @Sendable () -> Void
    private let key = "visibleSystemVoiceIdentifiers"
    private let enabledKey = "systemVoicesEnabled"
    private static let writer = NSLock()

    public init(domain: String = AppIdentity.voiceSelectionDomain,
                changed: @escaping @Sendable () -> Void = { AVSpeechSynthesisProviderVoice.updateSpeechVoices() }) {
        self.init(domain: domain, sharedFile: {
            #if os(iOS)
            guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: domain) else {
                throw CocoaError(.fileReadNoPermission)
            }
            return group.appending(path: "system-voice-selection.plist")
            #else
            return nil
            #endif
        }, changed: changed)
    }

    init(domain: String, sharedFile: @escaping @Sendable () throws -> URL?, changed: @escaping @Sendable () -> Void) {
        self.preferences = VoicePreferences(domain: domain)
        self.sharedFile = sharedFile
        self.changed = changed
    }

    private func read(_ file: URL?) throws -> Settings {
        if let file {
            do { return try PropertyListDecoder().decode(Settings.self, from: Data(contentsOf: file)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { }
        }
        // macOS shares this domain directly. On iOS the host carries earlier preferences
        // into the shared file on its first edit, including an explicitly empty list.
        try preferences.synchronize()
        var settings = Settings(enabled: true)
        if let stored = preferences.value(enabledKey) {
            guard CFGetTypeID(stored) == CFBooleanGetTypeID(), let enabled = stored as? Bool else { throw CocoaError(.propertyListReadCorrupt) }
            settings.enabled = enabled
        }
        if let stored = preferences.value(key) {
            guard let names = stored as? [String] else { throw CocoaError(.propertyListReadCorrupt) }
            settings.identifiers = Set(names)
        }
        return settings
    }

    private func update(_ edit: (inout Settings) -> Void) throws {
        let didChange = try Self.writer.withLock {
            let file = try sharedFile()
            let original = try read(file)
            var settings = original
            edit(&settings)
            guard settings != original else { return false }
            if let file {
                let data = try PropertyListEncoder().encode(settings)
                try data.write(to: file, options: .atomic)
            } else {
                if settings.enabled != original.enabled {
                    preferences.set(enabledKey, settings.enabled ? kCFBooleanTrue : kCFBooleanFalse)
                }
                if let ids = settings.identifiers, ids != original.identifiers {
                    preferences.set(key, ids.sorted() as CFArray)
                }
                try preferences.synchronize()
            }
            return true
        }
        if didChange { changed() }
    }

    public func isEnabled() throws -> Bool { try read(sharedFile()).enabled }

    public func setEnabled(_ enabled: Bool) throws {
        try update { $0.enabled = enabled }
    }

    public func selected(default first: String?) throws -> Set<String> {
        try read(sharedFile()).selected(default: first)
    }

    public func set(_ identifier: String, visible: Bool, default first: String?) throws {
        try update { settings in
            var ids = settings.selected(default: first)
            guard ids.contains(identifier) != visible else { return }
            if visible { ids.insert(identifier) } else { ids.remove(identifier) }
            settings.identifiers = ids
        }
    }

    public func advertised(_ installed: [ProviderVoice]) throws -> [ProviderVoice] {
        let settings = try read(sharedFile())
        guard settings.enabled else { return [] }
        let ids = settings.selected(default: ProviderVoice.defaultIdentifier(in: installed))
        return installed.filter { ids.contains($0.identifier) }
    }
}
