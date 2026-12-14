#if os(macOS)
import Foundation
import Identity
import os

/// The extension already has read access to the host's voice preferences.
/// Only the deadline crosses that boundary. No text goes into preferences.
public struct SpeechTextLog: Sendable {
    private let preferences: VoicePreferences
    private let key = "speechTextLoggingUntil"
    public static let minutes = 10
    private static let duration = TimeInterval(minutes * 60)

    public init(domain: String = AppIdentity.voiceSelectionDomain) { preferences = VoicePreferences(domain: domain) }

    public func deadline(at now: Date = .now) throws -> Date? {
        try preferences.synchronize()
        guard let stored = preferences.value(key) else { return nil }
        guard let end = stored as? Date else { throw CocoaError(.propertyListReadCorrupt) }
        return now < end && now >= end.addingTimeInterval(-Self.duration) ? end : nil
    }

    // [LAW:no-silent-failure] Unreadable consent disables capture. A diagnostic
    // failure must leave the voice available to the person listening.
    private func authorizedUntil() -> Date? {
        do { return try deadline() }
        catch {
            let log = Logger(subsystem: "ai.promptctl.low-talker", category: "system-speech")
            log.error("speech_text_preferences_unavailable error=\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, at now: Date = .now) throws -> Date? {
        let end = enabled ? now.addingTimeInterval(Self.duration) : nil
        preferences.set(key, end as NSDate?)
        do { try preferences.synchronize() }
        catch {
            // A failed Start must not leave a pending opt-in which another
            // write to the shared domain could publish later.
            if enabled {
                preferences.set(key, nil)
                try preferences.synchronize()
            }
            throw error
        }
        return end
    }

    struct Entry: Sendable {
        let stage: String
        let chunk: Int
        let piece: Int
        let last: Bool
        let text: String
    }
    typealias Write = @Sendable (Entry) -> Void

    static func writer(request: UUID, logger: Logger) -> Write {
        { entry in
            // macOS trims whitespace at the end of an entry. Quote each
            // piece so a space at the split survives a log show round trip.
            logger.notice("speech_text request=\(request, privacy: .public) stage=\(entry.stage, privacy: .public) chunk=\(entry.chunk) piece=\(entry.piece) last=\(entry.last) text=\"\(entry.text, privacy: .public)\"")
        }
    }

    // [LAW:no-ambient-temporal-coupling] Eligibility starts at receipt. Parsing
    // and voice lookup can finish in a later logging session.
    func capture(input: String, receivedAt: Date, write: @escaping Write) -> (@Sendable (String) -> Void)? {
        guard let end = authorizedUntil(), receivedAt >= end.addingTimeInterval(-Self.duration), receivedAt < end else { return nil }

        @Sendable func record(_ stage: String, _ chunk: Int, _ text: String) {
            // [LAW:effects-at-boundaries] Saved log entries allow 256 dynamic
            // bytes. Leave room for the request ID, stage and index.
            var piece = "", index = 0
            for scalar in text.unicodeScalars {
                let escaped = scalar.escaped(asASCII: false)
                if piece.utf8.count + escaped.utf8.count > 180 {
                    guard authorizedUntil() == end else { return }
                    write(Entry(stage: stage, chunk: chunk, piece: index, last: false, text: piece))
                    index += 1
                    piece = ""
                }
                piece += escaped
            }
            if authorizedUntil() == end {
                write(Entry(stage: stage, chunk: chunk, piece: index, last: true, text: piece))
            }
        }
        record("input", 0, input)
        let next = OSAllocatedUnfairLock(initialState: 0)
        return { text in
            let chunk = next.withLock { index in defer { index += 1 }; return index }
            record("model", chunk, text)
        }
    }
}
#endif
