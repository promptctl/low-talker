#if os(macOS)
import Foundation
@testable import SpeechProvider
import Synchronization
import Testing

@Test func textLoggingRequiresAFreshOptInAndExpiresWithoutTheHost() throws {
    let domain = UUID().uuidString
    let app = SpeechTextLog(domain: domain), provider = SpeechTextLog(domain: domain)
    let records = Mutex<[String]>([])
    let write: SpeechTextLog.Write = { stage, text in records.withLock { $0.append(stage + " " + text) } }
    #expect(provider.capture(input: "private", write: write) == nil)
    let start = Date.now
    let end = try app.setEnabled(true, at: start)
    #expect(end == start.addingTimeInterval(600))
    #expect(provider.deadline(at: start.addingTimeInterval(600)) == nil)
    let capture = try #require(provider.capture(input: "1. Title", write: write))
    capture("Section 1, Title.")
    try app.setEnabled(false)
    capture("stopped")
    try app.setEnabled(true, at: start.addingTimeInterval(1))
    capture("earlier request")
    try app.setEnabled(true, at: start.addingTimeInterval(-601))
    #expect(provider.capture(input: "expired", write: write) == nil)
    try app.setEnabled(false)
    #expect(records.withLock { $0 } == ["input 1. Title", "model Section 1, Title."])
}
#endif
