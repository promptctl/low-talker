import Insertion
import LowTalkerCore

/// What a cancelled press's inserts put before the caret, and what taking its own words back
/// leaves there, fed each insert that landed in the order the field holds them: the text as it
/// landed and what it took the place of, then the held runs it carried and the press's new words.
///
/// [LAW:one-source-of-truth] What is taken back is the text the inserts landed as, as the input
/// method answered it, from the first insert holding the press's own words to the caret. An insert
/// is taken back whole: the input method fitted it to the field, so where one run ends inside it is
/// not known here. The earlier dictation those inserts carried is left, as it was sent, and the
/// input method fits it again to the text around the words it replaces. What those inserts took
/// the place of is restored, as the input method answered it (`InsertRequest.TakeBack`). An insert
/// ahead of the press's first word holds nothing to take back, so it stays where it was delivered,
/// over whatever it replaced.
struct TakeBack: Sendable, Equatable {
    /// What the inserts from the first holding the press's own words put before the caret: none
    /// until one lands.
    private var landed: Landed?
    /// Earlier dictation its inserts carried into the field: delivered, not the press's, so it stays.
    private(set) var earlierWords = 0

    private struct Landed: Sendable, Equatable {
        var into: BundleID
        var replacing = ""
        var leaving = ""
        var restoring = ""
        var words = 0
    }

    /// One take-back, proved by the words it names before the caret, or by the composition it ends.
    struct Request: Sendable, Equatable {
        /// The app the latest of the inserts went to, which the take-back is asked of.
        let into: BundleID
        let insert: InsertRequest
        /// The press's own words it takes back.
        let words: Int

        /// What it takes back: the text the inserts landed as.
        var replacing: String { insert.takeBack?.replacing ?? "" }
        /// The field's own text it puts back.
        var restoring: String { insert.takeBack?.restoring ?? "" }
    }

    /// The press's composition standing in the field, and the app whose client shows it.
    struct Standing: Sendable, Equatable {
        let composition: Composition
        let into: BundleID
    }

    /// The take-back the press's inserts call for, ending `standing`, the composition the press
    /// shows, with them: none until they landed words to find it by, since words that landed as
    /// nothing leave nothing before the caret to say where it is, unless a composition stands to.
    func request(ending standing: Standing?) -> Request? {
        guard let standing else {
            guard let landed, let takeBack = InsertRequest.TakeBack(replacing: landed.replacing, restoring: landed.restoring) else { return nil }
            return Request(into: landed.into, insert: InsertRequest(landed.leaving, into: .app(landed.into.rawValue), takeBack: takeBack), words: landed.words)
        }
        let into = landed?.into ?? standing.into
        return Request(into: into, insert: InsertRequest(landed?.leaving ?? "", into: .app(into.rawValue), replacing: landed?.replacing ?? "",
                                                         restoring: landed?.restoring ?? "", ending: standing.composition),
                       words: landed?.words ?? 0)
    }

    /// What ends `standing` when the press ends some way other than a cancel: its marked text taken
    /// away, the press's words staying where they landed; or, where none of the press's own landed,
    /// the field's own text the marking alone took the place of put back over it, as the press found
    /// the field.
    func ending(_ standing: Standing) -> InsertRequest {
        guard let landed, !landed.replacing.isEmpty else {
            return InsertRequest("", into: .app(standing.into.rawValue), replacing: "", restoring: landed?.restoring ?? "", ending: standing.composition)
        }
        return InsertRequest("", showing: "", into: .app(standing.into.rawValue), in: standing.composition)
    }

    /// An insert of `press`'s that landed as `performed` says: `carried`, the hold's runs and who
    /// said each, then `words`, the press's new ones.
    mutating func landed(_ performed: Executor.Performed, carrying carried: Held.Part?, then words: Transcript, of press: any Held.Owner) {
        let runs = carried?.runs ?? []
        let own = runs.filter { $0.said(by: press) }.map { Transcript(words: $0.words) } + [words]
        let earlier = runs.filter { !$0.said(by: press) }.map { Transcript(words: $0.words) }
        earlierWords += earlier.map(\.words.count).reduce(0, +)
        // Until the press's own text is in the field, nothing it carried sits between its words. A
        // request that landed nothing showed the press's marking alone, which took the place of
        // what it replaced: the press's to put back.
        guard self.landed != nil || own.contains(where: { !$0.text.isEmpty }) || performed.landed.isEmpty else { return }
        var landed = self.landed ?? Landed(into: performed.into)
        landed.into = performed.into
        landed.replacing += performed.landed
        landed.leaving += earlier.map(\.text).joined()
        // Nil where the field could not be read when this insert went in: nothing known to put back,
        // as the insert's own line says, and nothing the menu counts as gone.
        landed.restoring += performed.replaced ?? ""
        landed.words += own.map(\.words.count).reduce(0, +)
        self.landed = landed
    }
}
