#if os(macOS)
import Foundation
@testable import SpeechProvider
import Synchronization
import Testing

@Test func textLoggingRequiresAFreshOptInAndExpiresWithoutTheHost() throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let app = SpeechTextLog(domain: domain), provider = SpeechTextLog(domain: domain)
    let records = Mutex<[String]>([])
    let write: SpeechTextLog.Write = { entry in records.withLock { $0.append("\(entry.stage) \(entry.chunk) \(entry.text)") } }
    let start = Date.now.addingTimeInterval(-10)
    #expect(provider.capture(input: "private", receivedAt: start, write: write) == nil)
    let end = try app.setEnabled(true, at: start)
    #expect(end == start.addingTimeInterval(600))
    #expect(try provider.deadline(at: start.addingTimeInterval(600)) == nil)
    #expect(provider.capture(input: "queued", receivedAt: start.addingTimeInterval(-1), write: write) == nil)
    let capture = try #require(provider.capture(input: "1. Title", receivedAt: .now, write: write))
    capture("Section 1, Title.")
    capture("Continue.")
    try app.setEnabled(false)
    capture("stopped")
    try app.setEnabled(true, at: start.addingTimeInterval(1))
    capture("earlier request")
    try app.setEnabled(true, at: start.addingTimeInterval(-601))
    #expect(provider.capture(input: "expired", receivedAt: .now, write: write) == nil)
    try app.setEnabled(false)
    #expect(records.withLock { $0 } == ["input 0 1. Title", "model 0 Section 1, Title.", "model 1 Continue."])
}

@Test func malformedLoggingConsentIsReportedAndNeverEnablesCapture() throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let preferences = VoicePreferences(domain: domain)
    let log = SpeechTextLog(domain: domain)
    preferences.set("speechTextLoggingUntil", "invalid" as CFString)
    try preferences.synchronize()
    #expect(throws: CocoaError.self) { try log.deadline() }
    #expect(log.capture(input: "private", receivedAt: .now) { _ in Issue.record("Unexpected capture") } == nil)
    try log.setEnabled(false)
}

@Test func storedSpeechTextFitsTheLogAndStopsBetweenPieces() throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let log = SpeechTextLog(domain: domain)
    try log.setEnabled(true)
    let input = String(repeating: "Écho 你好 🐣\n", count: 90)
    let pieces = Mutex<[SpeechTextLog.Entry]>([])
    let capture = try #require(log.capture(input: input, receivedAt: .now) { entry in
        pieces.withLock { $0.append(entry) }
        if entry.stage == "model" {
            do { try log.setEnabled(false) } catch { Issue.record(error) }
        }
    })
    let received = pieces.withLock { $0 }
    #expect(received.allSatisfy { $0.text.utf8.count <= 180 })
    #expect(received.map(\.piece) == Array(received.indices))
    #expect(received.filter(\.last).map(\.piece) == [received.count - 1])
    #expect(received.map(\.text).joined() == input.replacingOccurrences(of: "\n", with: "\\n"))
    capture(input)
    #expect(pieces.withLock { $0.count } == received.count + 1)
    #expect(pieces.withLock { $0.last?.last } == false)
}
#endif
