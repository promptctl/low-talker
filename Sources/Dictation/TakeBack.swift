import LowTalkerCore

/// What a cancelled press's inserts put before the caret, and what taking its own words back
/// leaves there, fed each insert that landed in the order the field holds them: the text as it
/// landed and what it took the place of, then the held runs it carried and the press's new words.
///
/// [LAW:one-source-of-truth] `replacing` is the field's own text, as the input method answered it
/// landed, from the first insert holding the press's own words to the caret. An insert is taken
/// back whole: the input method fitted it to the field, so where one run ends inside it is not
/// known here. The earlier dictation those inserts carried is `leaving`, as it was sent, and the
/// input method fits it again to the text around the words it replaces. What those inserts took
/// the place of is `restoring`, as the input method answered it (`InsertRequest.TakeBack`). An
/// insert ahead of the press's first word holds nothing to take back, so it stays where it was
/// delivered, over whatever it replaced.
struct TakeBack: Sendable, Equatable {
    /// The take-back the press's inserts call for: none until one holding its own words lands,
    /// since replacing nothing is not a request.
    private(set) var request: Request?
    /// Earlier dictation its inserts carried into the field: delivered, not the press's, so it stays.
    private(set) var earlierWords = 0

    struct Request: Sendable, Equatable {
        /// The app the latest of the inserts went to, which the take-back is asked of.
        fileprivate(set) var into: BundleID
        /// The text immediately before the caret that the take-back replaces.
        fileprivate(set) var replacing = ""
        /// The earlier dictation inside `replacing`, which the take-back puts back in its place.
        fileprivate(set) var leaving = ""
        /// The field's own text the inserts inside `replacing` took the place of, in the order the
        /// field held it.
        fileprivate(set) var restoring = ""
        /// The press's own words that landed.
        fileprivate(set) var words = 0
    }

    /// An insert of `press`'s that landed as `performed` says: `carried`, the hold's runs and who
    /// said each, then `words`, the press's new ones.
    mutating func landed(_ performed: Executor.Performed, carrying carried: Held.Part?, then words: Transcript, of press: any Held.Owner) {
        let runs = carried?.runs ?? []
        let own = runs.filter { $0.said(by: press) }.map { Transcript(words: $0.words) } + [words]
        let earlier = runs.filter { !$0.said(by: press) }.map { Transcript(words: $0.words) }
        earlierWords += earlier.map(\.words.count).reduce(0, +)
        // Until the press's own text is in the field, nothing it carried sits between its words.
        guard request != nil || own.contains(where: { !$0.text.isEmpty }) else { return }
        var request = self.request ?? Request(into: performed.into)
        request.into = performed.into
        request.replacing += performed.landed
        request.leaving += earlier.map(\.text).joined()
        // Nil only where the field could not be read, which refuses a take-back, or from an input
        // method of a build before it said, whose insert's line says so: nothing known to put back.
        request.restoring += performed.replaced ?? ""
        request.words += own.map(\.words.count).reduce(0, +)
        self.request = request
    }
}
