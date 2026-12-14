import Foundation

/// The sentence detector and the highlight mapper index the same UTF-16 units.
/// Keep substitutions width-preserving here. Add spoken words only after mapping
/// the source range. [LAW:one-source-of-truth]
struct SpeechLayout {
    let text: String
    enum Heading { case plain, numbered }
    private let headings: [Int: Heading]

    func heading(at sentence: NSRange) -> Heading? { headings[sentence.location] }

    init(_ input: String, headingStarts: IndexSet) throws {
        let source = try Self.joinNumberLines(Self.visibleText(input))
        var units = Array(source.utf16)
        headings = Self.markBoundaries(in: source, headingStarts: headingStarts, units: &units)
        Self.attachInlineNumbers(in: &units)
        text = String(decoding: units, as: UTF16.self)
    }

    private static func visibleText(_ input: String) throws -> String {
        // [LAW:single-enforcer] For literal Markdown use Foundation's source
        // spans. Mask syntax between visible runs without rewriting their words.
        // A URL beginning with a zero-width non-joiner shares a grapheme with "(".
        guard input.utf8.contains("](".utf8) || input.contains("**") || input.contains("__") else { return input }
        // An opening bracket attached to an identifier can be a subscript.
        // Hide it only from Markdown, keeping the original for speech.
        let markdown = input.replacing(#/(\w)\[/#) { String($0.1) + " " }
        let parsed = try AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, appliesSourcePositionAttributes: true))
        var units = Array(input.utf16)
        var previous = 0
        for run in parsed.runs {
            // If a run has no source span, the surrounding gap may include
            // words. Only suppress delimiters when both edges are known.
            guard let position = run.markdownSourcePosition,
                  let range = Range<String.Index>(position, in: markdown) else { return input }
            let visible = NSRange(range, in: markdown)
            for i in previous..<max(previous, visible.location) { units[i] = 32 }
            previous = max(previous, NSMaxRange(visible))
        }
        for i in previous..<units.count { units[i] = 32 }
        return String(decoding: units, as: UTF16.self)
    }

    private static func joinNumberLines(_ input: String) -> String {
        // A line containing just the number is a prefix of the following line.
        // Join before deciding whether the whole line is a title or a list item.
        let orphan = #/(?m)^\h*(?:#{1,6}\h+)?[0-9]{1,3}[.)]\h*\R\h*(?=\p{L})/#
        return input.replacing(orphan) { match in
            match.output.map { $0.isNewline ? String(repeating: " ", count: $0.utf16.count) : String($0) }.joined()
        }
    }

    private static func markBoundaries(in source: String, headingStarts: IndexSet,
                                       units: inout [UInt16]) -> [Int: Heading] {
        var headings: [Int: Heading] = [:]
        let lines = source.matches(of: #/\S.*/#).map { match in
            Line(match.output, in: source, headingStarts: headingStarts)
        }
        // [LAW:domain-language] Count markers across each paragraph, so
        // wrapping an item over several lines keeps the list intact.
        var listMarkers = IndexSet()
        var firstItem: Int?
        for (index, line) in lines.enumerated() {
            if index > 0 && paragraphBreak(source[lines[index - 1].content.endIndex..<line.content.startIndex]) {
                firstItem = nil
            }
            if line.item && !line.heading {
                if let firstItem {
                    listMarkers.insert(firstItem)
                    listMarkers.insert(index)
                } else { firstItem = index }
            }
        }
        var previousEnd = source.startIndex
        for (index, line) in lines.enumerated() {
            let gap = source[previousEnd..<line.content.startIndex]
            let previous = index > 0 ? lines[index - 1] : nil
            let next = index + 1 < lines.count ? lines[index + 1] : nil
            let offset = line.offset
            let start = previousEnd.utf16Offset(in: source)
            for i in start..<offset { units[i] = 32 }
            let hardBreak = paragraphBreak(gap)
            // [LAW:domain-language] A number after an unfinished line can
            // finish the sentence ("on page\n1. Next..."). A title, paragraph
            // break or neighbouring list item provides independent evidence.
            let wrappedNumber = line.number != nil && !line.heading && !hardBreak &&
                previous?.content.last?.isLetter == true && !listMarkers.contains(index)
            if let previous, headings[previous.offset] != nil || line.heading ||
                (line.item && !wrappedNumber) || (hardBreak && !line.continues(previous)) {
                units[offset - 1] = 10
            }
            if let number = line.number, !wrappedNumber {
                // "1." belongs to its title or list item, even when the next word
                // begins with a capital. The period otherwise ends a sentence.
                units[number.utf16Offset(in: source)] = 44
                if line.heading || (!listMarkers.contains(index) && line.isTitle(between: previous, and: next, in: source)) {
                    headings[offset] = .numbered
                }
            } else if line.heading {
                headings[offset] = .plain
            }
            previousEnd = line.content.endIndex
        }
        return headings
    }

    private static func attachInlineNumbers(in units: inout [UInt16]) {
        let source = String(decoding: units, as: UTF16.self)
        // Some clients flatten paragraphs into spaces. Keep the number with
        // its item, but keep dates and numbered references with their noun.
        for item in source.matches(of: #/\b(\p{L}+)([.!?:])\h+[0-9]{1,3}([.)])\h+(?=\p{Lu})/#) {
            if item.2 == ".", Self.abbreviations.contains(String(item.1)) {
                units[item.1.endIndex.utf16Offset(in: source)] = 32
            } else {
                units[item.2.endIndex.utf16Offset(in: source)] = 10
                units[item.3.startIndex.utf16Offset(in: source)] = 44
            }
        }
    }

    private static let abbreviations: Set<String> = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        return Set(calendar.shortMonthSymbols).union(["Sept", "Fig", "No", "Ch", "Vol", "p", "Sec"])
    }()

    private static func paragraphBreak(_ gap: Substring) -> Bool {
        gap.contains("\u{2029}") || gap.lazy.filter(\.isNewline).prefix(2).count == 2
    }

    private struct Line {
        let content: Substring
        var offset: Int { content.startIndex.utf16Offset(in: content.base) }
        let heading: Bool
        let item: Bool
        let number: String.Index?

        // Clients can put a style boundary anywhere in an unfinished phrase.
        // Keep a lowercase continuation with its text, including the first word.
        func continues(_ previous: Line) -> Bool {
            !previous.item && previous.content.last?.isLetter == true && content.first?.isLowercase == true
        }

        func isTitle(between previous: Line?, and next: Line?, in source: String) -> Bool {
            guard let number, source[number] == ".", previous?.item != true,
                  let next, !next.item, previous?.content.last != ":",
                  !content[number...].dropFirst().contains(where: { ".!?…".contains($0) }),
                  content[number...].dropFirst().first(where: { !$0.isWhitespace })?.isUppercase == true
            else { return false }
            if let previous, !SpeechLayout.paragraphBreak(source[previous.content.endIndex..<content.startIndex]),
               previous.content.last?.isPunctuation != true { return false }
            let gap = source[content.endIndex..<next.content.startIndex]
            return SpeechLayout.paragraphBreak(gap) ||
                (gap.last?.isNewline == true && next.content.first?.isUppercase == true)
        }

        init(_ line: Substring, in source: String, headingStarts: IndexSet) {
            let hashes = line.prefixMatch(of: #/#{1,6}\h+/#)
            heading = hashes != nil || headingStarts.contains(line.startIndex.utf16Offset(in: source))
            let bullet = line.prefixMatch(of: #/[-*+•◦▪]\h+(?=\S)/#)
            let start = hashes?.range.upperBound ?? bullet?.range.upperBound ?? line.startIndex
            var end = line.endIndex
            while end > start && source[source.index(before: end)].isWhitespace {
                end = source.index(before: end)
            }
            content = source[start..<end]
            number = content.prefixMatch(of: #/[0-9]{1,3}([.)])\h+\S/#)?.1.startIndex
            item = number != nil || bullet != nil
        }
    }
}
