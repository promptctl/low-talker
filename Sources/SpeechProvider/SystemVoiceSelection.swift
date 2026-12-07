import AVFAudio
import Foundation
import Identity

/// The app writes one explicit list and the OS provider reads it anew. macOS
/// uses a narrowly shared preferences domain, accessible to self-signed builds;
/// iOS grants both processes access to an app-group suite.
public struct SystemVoiceSelection: Sendable {
    private let domain: String
    private let changed: @Sendable () -> Void
    private let key = "visibleSystemVoiceIdentifiers"
    private let enabledKey = "systemVoicesEnabled"

    public init(domain: String = AppIdentity.voiceSelectionDomain,
                changed: @escaping @Sendable () -> Void = { AVSpeechSynthesisProviderVoice.updateSpeechVoices() }) {
        self.domain = domain
        self.changed = changed
    }

    private func synchronise() throws {
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    public func isEnabled() throws -> Bool {
        try synchronise()
        guard let stored = CFPreferencesCopyValue(enabledKey as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        else { return true }
        guard CFGetTypeID(stored) == CFBooleanGetTypeID(), let enabled = stored as? Bool else { throw CocoaError(.propertyListReadCorrupt) }
        return enabled
    }

    public func setEnabled(_ enabled: Bool) throws {
        guard try isEnabled() != enabled else { return }
        CFPreferencesSetValue(enabledKey as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse,
                              domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        try synchronise()
        changed()
    }

    /// Only a missing setting receives the default; an empty list is a choice.
    public func selected(default first: String?) throws -> Set<String> {
        try synchronise()
        guard let value = CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        else { return Set([first].compactMap { $0 }) }
        guard let names = value as? [String] else { throw CocoaError(.propertyListReadCorrupt) }
        return Set(names)
    }

    public func set(_ identifier: String, visible: Bool, default first: String?) throws {
        var ids = try selected(default: first)
        guard ids.contains(identifier) != visible else { return }
        if visible { ids.insert(identifier) } else { ids.remove(identifier) }
        CFPreferencesSetValue(key as CFString, ids.sorted() as CFArray, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        try synchronise()
        changed()
    }

    public func advertised(_ installed: [ProviderVoice]) throws -> [ProviderVoice] {
        guard try isEnabled() else { return [] }
        let ids = try selected(default: ProviderVoice.defaultIdentifier(in: installed))
        return installed.filter { ids.contains($0.identifier) }
    }
}
