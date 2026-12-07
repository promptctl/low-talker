import Foundation
@testable import Insertion
import TestProbes
import Testing

/// The text before the cursor as it crosses: the answer's bytes, and the app asking a real port in
/// the suite for it.
@Suite struct TextBeforeTests {
    @Test(arguments: [TextBefore.read("Thanks for the notes, and "), .read(""), .read("🫠 cafe\u{301}\n"), .unreadable("it gives no document access"),
                      .refused(.noTextFieldHasFocus), .refused(.inputMethodIsBusy)])
    func everyAnswerCrosses(_ answer: TextBefore) {
        #expect(Wire.textBefore(of: Wire.textBefore(answer)) == answer)
    }

    /// An input method from before it was asked reads the asking as an insert it cannot read, and
    /// its refusal reads as the refusal it is.
    @Test func anEarlierInputMethodsRefusalIsARefusal() {
        #expect(Wire.textBefore(of: Wire.answer(.refused(.requestWasNotReadable))) == .refused(.requestWasNotReadable))
    }

    /// The text is the person's words: an answer is said by its count, in the UTF-16 units the
    /// input method counts every reading of a field in.
    @Test func anAnswerIsSaidWithoutItsText() {
        #expect("\(TextBefore.read("Thanks for the notes 🫠"))" == "read 23 units")
    }

    /// A message not in the channel's shape is no asking, so no field is read for it.
    @Test func anAskingNotInTheChannelsShapeIsRefusedUnread() {
        let said = InsertionPort.respond(to: Wire.textBefore, carrying: nil, build: aBuild, textBefore: unasked) { _ in .refused(.noTextFieldHasFocus) }
        #expect(Wire.textBefore(of: said) == .refused(.requestWasNotReadable))
    }

    @Test func theAppReadsWhatThePortAnswers() async throws {
        for answer in [TextBefore.read("Thanks for the notes, and "), .unreadable("it gives no document access"), .refused(.noTextFieldHasFocus)] {
            let name = aPortNobodyElseUses()
            let port = try hostInsertion(name: name, textBefore: { answer }) { _ in
                Issue.record("a read was answered as an insert")
                return .refused(.noTextFieldHasFocus)
            }
            #expect(await (try inserter(name)).textBefore() == answer.outcome)
            withExtendedLifetime(port) {}
        }
    }

    /// The text goes to this installation's app alone: a reader the port does not admit is refused
    /// before anything is read.
    @Test func aReaderThatIsNotTheOneNamedIsRefused() async throws {
        let name = aPortNobodyElseUses()
        let told = Told()
        let required = PeerIdentity.signed(identifier: "ai.promptctl.low-talker.test.app", certificate: "00")
        let port = try hostInsertion(name: name, senders: required, queue: DispatchQueue(label: name), told: told.record) { _ in
            .refused(.noTextFieldHasFocus)
        }
        #expect(await (try inserter(name)).textBefore() == .failure(.refused(.senderIsNotThisInstallationsApp)))
        #expect(told.events.count == 1)
        withExtendedLifetime(port) {}
    }

    /// An input method from before the asking reads it as an insert it cannot read.
    @Test func anEarlierInputMethodRefusesTheAskingByName() async throws {
        let name = aPortNobodyElseUses()
        let port = try InsertionPort(portName: name, queue: DispatchQueue(label: name), told: { _ in }) { request in
            request.id == Wire.greeting ? Wire.said(aBuild) : Wire.answer(request.payload.flatMap(Wire.request(of:)).map { _ in .refused(.noTextFieldHasFocus) } ?? .refused(.requestWasNotReadable))
        }
        #expect(await (try inserter(name)).textBefore() == .failure(.refused(.requestWasNotReadable)))
        withExtendedLifetime(port) {}
    }

    /// The asking carries nothing, so an asking with bytes beside it is none this build reads.
    @Test func anAskingWithBytesBesideItIsRefused() async throws {
        let name = aPortNobodyElseUses()
        let port = try hostInsertion(name: name, textBefore: unasked) { _ in .refused(.noTextFieldHasFocus) }
        let said = try await onAThreadOfItsOwn {
            try Exchange(portName: name, answerer: try OwnProcess.identity()).roundTrip(Data("words".utf8), id: Wire.textBefore, within: aBudgetTheRunnerCannotSpend)
        }
        #expect(Wire.textBefore(of: said) == .refused(.requestWasNotReadable))
        withExtendedLifetime(port) {}
    }

    @Test func noInputMethodListeningIsUnreachable() async throws {
        let name = aPortNobodyElseUses()
        #expect(await (try inserter(name)).textBefore() == .failure(.unreachable(.nobodyIsListening(port: name))))
    }

    @Test func aReaderThatCannotNameItsInputMethodSaysSo() async {
        let reading = InputMethodInserter(portName: aPortNobodyElseUses(), timeout: .seconds(1), answerer: .failure(.noCertificate))
        #expect(await reading.textBefore() == .failure(.answererUnreadable(.noCertificate)))
    }
}
