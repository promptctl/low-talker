import Dictation
import DictationFakes
import Foundation
import Insertion
import InsertionFakes
import LowTalkerCore
import LowTalkerCoreFakes
import Testing
import TestProbes

/// A press's words not yet committed, shown in the field as marked text while it is open: each
/// pass's replacing the last, the final transcript's going in over them, and every other ending
/// leaving none, read off the document the fake input method keeps and the press's report.
/// [LAW:behavior-not-structure]
///
/// The engine confirms `"hello"` then `"hello there"` as the samples grow, and reads past them
/// `" there"` then `" friend"`, which are the words the field shows marked.
@MainActor
@Suite struct PreviewTests {
    private static func engine(confirming: Bool = true) -> FakeTranscriber {
        FakeTranscriber(
            reading: { samples in Transcript(typed: samples.count >= 4 ? " friend" : samples.count >= 2 ? " there" : "") },
            confirming: { samples in Transcript(typed: !confirming ? "" : samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "") }
        ) { _ in Transcript(typed: confirming ? "hello there friend" : "") }
    }

    private static func begin(_ rig: Rig) {
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
    }

    /// Says `samples`, and waits until the field shows `marking` marked.
    private static func said(_ samples: [Float], in rig: Rig, showing marking: String) async {
        rig.speak(samples)
        await rig.until { rig.inputMethod.marking == marking }
    }

    /// What a person reads of a composition the app ended, beside the words it holds.
    private static let appEnded = "WARNING: com.apple.TextEdit ended your dictation's underlined words itself."

    /// The words committed during the press, then the rest shown marked after them, each pass's
    /// replacing the last, so the field never shows two passes' words and shows every word once;
    /// the final transcript's last words go in over the marking, which leaves nothing marked.
    @Test(arguments: [PressKind.hold, .tap])
    func aPressShowsItsWordsNotYetCommittedAfterItsCommits(_ kind: PressKind) async throws {
        let rig = try await Rig(hearing: Self.engine())
        Self.begin(rig)
        await Self.said([1, 2], in: rig, showing: " there")
        #expect(rig.inputMethod.shown == "hello there")
        await Self.said([3, 4], in: rig, showing: " friend")
        #expect(rig.inputMethod.shown == "hello there friend")

        rig.dictation.press(.ended(.released(kind, at: rig.now)))
        let report = await rig.pressReport()

        _ = try report.outcome.get()
        #expect(rig.inputMethod.field == "hello there friend")
        #expect(rig.inputMethod.marking == "")
        #expect(rig.inputMethod.inserted == ["hello", " there", " friend"])
        #expect(rig.inputMethod.markings == [" there", " friend", ""])
        #expect(report.opened?.preview == .shown(partials: 2, ended: .replaced))
        #expect(report.record.contains("a preview of 2 passes, replaced by its words"))
        #expect(!report.record.contains("friend"))
    }

    /// A field that shows no marking is asked for none again, and takes every word once, as it
    /// would with no preview at all.
    @Test func aFieldShowingNoPreviewTakesEveryWordOnce() async throws {
        let rig = try await Rig(hearing: Self.engine())
        rig.inputMethod.unshowing("it gives no document access")
        Self.begin(rig)
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.speak([3, 4])
        await rig.until { rig.inputMethod.inserted == ["hello", " there"] }
        rig.keyUp()
        let report = await rig.pressReport()

        _ = try report.outcome.get()
        #expect(rig.inputMethod.field == "hello there friend")
        #expect(rig.inputMethod.markings == [" there"])
        #expect(report.opened?.preview == .none(unshown: "it gives no document access"))
        #expect(report.record.contains("no preview, because it gives no document access"))
    }

    /// A press the hotkey stopped during takes its marking away, and puts back the selection the
    /// marking alone took the place of: no word of it landed, so the field is as it found it.
    @Test func aLapseLeavesNoMarkedTextAndPutsBackTheSelection() async throws {
        let rig = try await Rig(hearing: Self.engine(confirming: false))
        rig.inputMethod.typing("Good morning")
        rig.inputMethod.selecting(7)
        Self.begin(rig)
        await Self.said([1, 2], in: rig, showing: " there")
        #expect(rig.inputMethod.shown == "Good  there")

        rig.dictation.press(.ended(.lapsed))
        let report = await rig.pressReport()

        #expect(report.outcome.failure is PressStopped)
        #expect(rig.inputMethod.shown == "Good morning")
        #expect(report.opened?.preview == .shown(partials: 1, ended: .removed(restored: 7)))
        #expect(report.stillReplaced == 0)
    }

    /// A chord that was a typed key's modifier takes its marking away too, and drops what it heard.
    @Test func aModifierChordLeavesNoMarkedText() async throws {
        let rig = try await Rig(hearing: Self.engine())
        Self.begin(rig)
        await Self.said([1, 2], in: rig, showing: " there")

        rig.dictation.press(.ended(.usedAsModifier))
        let report = await rig.pressReport()

        guard case .usedAsModifier(landed: 1, standing: 0, _) = report.outcome else { Issue.record("\(report.outcome)"); return }
        #expect(rig.inputMethod.shown == "hello")
        #expect(report.opened?.preview == .shown(partials: 1, ended: .removed(restored: 0)))
    }

    /// The app ends the composition itself: what it showed stays as typed text and counts as
    /// landed, the press commits nothing more, and the words it heard past its own commits stand
    /// for the person to insert or dismiss, since the app may already have kept some of them.
    @Test func whenTheAppEndsTheCompositionThePressStopsNamingIt() async throws {
        let rig = try await Rig(hearing: Self.engine())
        Self.begin(rig)
        await Self.said([1, 2], in: rig, showing: " there")
        rig.inputMethod.appEndingComposition()
        rig.speak([3, 4])
        await rig.until { rig.hold.held != nil }

        rig.keyUp()
        let report = await rig.pressReport()

        let stopped = try #require(report.outcome.failure as? PressStopped)
        #expect(failureLine(stopped) == Self.appEnded + " "
            + "2 words of your dictation were inserted before it. 2 words may have been inserted; do not dictate them again. No others were inserted or held.")
        #expect(rig.inputMethod.field == "hello there")
        #expect(rig.inputMethod.marking == "")
        #expect(rig.inputMethod.inserted == ["hello"])
        #expect(rig.hold.held == .unaccounted(part(" there friend", Self.appEnded)))
        #expect(report.opened?.preview == .shown(partials: 1, ended: .endedByApp(keptAsTyped: true)))
    }

    /// Marked text the field still shows once the press took it away is the press's failure, by
    /// name, ahead of what else the press came to.
    @Test func aPreviewLeftMarkedFailsThePressByName() async throws {
        let rig = try await Rig(hearing: Self.engine(confirming: false))
        rig.inputMethod.strandingRemovals()
        Self.begin(rig)
        await Self.said([1, 2], in: rig, showing: " there")

        rig.dictation.press(.ended(.lapsed))
        let report = await rig.pressReport()

        let left = try #require(report.outcome.failure as? PreviewLeftMarked)
        #expect(left.app.rawValue == "com.apple.TextEdit")
        #expect(left.then is PressStopped)
        #expect("\(left)".hasPrefix("WARNING: Your last dictation left underlined text in com.apple.TextEdit (6 UTF-16 units still marked)"))
    }

    /// A cancel takes back the words committed and the marking after them, and puts back the
    /// selection the press replaced, character for character.
    @Test func aCancelWithAPreviewLeavesTheFieldAsItWas() async throws {
        let rig = try await Rig(hearing: Self.engine())
        rig.inputMethod.typing("Good morning")
        rig.inputMethod.selecting(7)
        Self.begin(rig)
        await Self.said([1, 2], in: rig, showing: " there")
        #expect(rig.inputMethod.shown == "Good hello there")

        rig.dictation.press(.ended(.cancelled))
        let report = await rig.pressReport()

        #expect(rig.inputMethod.shown == "Good morning")
        #expect(report.outcome.cancelled?.restored == 7)
        #expect(report.opened?.preview == .shown(partials: 1, ended: .takenBack))
    }

    /// Cancelled before any of its words was committed, the press's marking alone stood over the
    /// selection, which goes back in its place.
    @Test func aCancelBeforeAnyCommitPutsBackTheSelection() async throws {
        let rig = try await Rig(hearing: Self.engine(confirming: false))
        rig.inputMethod.typing("Good morning")
        rig.inputMethod.selecting(7)
        Self.begin(rig)
        await Self.said([1, 2], in: rig, showing: " there")

        rig.dictation.press(.ended(.cancelled))
        let report = await rig.pressReport()

        #expect(rig.inputMethod.shown == "Good morning")
        #expect(report.outcome.cancelled?.restored == 7)
        #expect(report.stillReplaced == 0)
    }
}
