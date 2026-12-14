#if os(macOS)
import Foundation
import Identity
import os

/// The extension already has read access to the host's voice preferences.
/// Only the deadline crosses that boundary. No text goes into preferences.
public struct SpeechTextLog: Sendable {
    private let domain: String
    private let key = "speechTextLoggingUntil"

    public init(domain: String = AppIdentity.voiceSelectionDomain) { self.domain = domain }

    public func deadline(at now: Date = .now) -> Date? {
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
              let end = CFPreferencesCopyValue(key as CFString, domain as CFString,
                                               kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Date,
              now < end else { return nil }
        return end
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, at now: Date = .now) throws -> Date? {
        let end = enabled ? now.addingTimeInterval(600) : nil
        CFPreferencesSetValue(key as CFString, end as NSDate?, domain as CFString,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return end
    }

    // [LAW:effects-at-boundaries] Explicit capture covers only requests begun
    // during this session. Check again between chunks so Stop also covers long reads.
    typealias Write = @Sendable (_ stage: String, _ text: String) -> Void

    static func writer(request: UUID, logger: Logger) -> Write {
        { stage, text in
            // Long selections exceed the unified log's single-entry limit.
            // Split at scalar boundaries and escape embedded line breaks.
            let scalars = String(reflecting: text).unicodeScalars
            var cursor = scalars.startIndex, index = 0
            while cursor < scalars.endIndex {
                let next = scalars.index(cursor, offsetBy: 180, limitedBy: scalars.endIndex) ?? scalars.endIndex
                let piece = String(scalars[cursor..<next])
                logger.info("speech_text request=\(request, privacy: .public) stage=\(stage, privacy: .public) piece=\(index) text=\(piece, privacy: .public)")
                cursor = next
                index += 1
            }
        }
    }

    func capture(input: String, write: @escaping Write) -> (@Sendable (String) -> Void)? {
        guard let end = deadline() else { return nil }
        write("input", input)
        return { text in
            guard deadline() == end else { return }
            write("model", text)
        }
    }
}
#endif
