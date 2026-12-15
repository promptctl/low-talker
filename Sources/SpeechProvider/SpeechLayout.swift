import Foundation
import NaturalLanguage

/// [LAW:types-are-the-program] A number belongs to a block. Only the
/// body goes to the sentence detector. Its first sentence owns the number,
/// the spoken introduction and the highlight over the original marker.
struct SpeechLayout {
    enum Kind {
        case prose
        case item(String)
        case heading(String?)

        var introduction: String {
            switch self {
            case .item(let number): "\(Self.spokenNumber(number)), "
            case .heading(let number?): "Section \(number), "
            case .prose, .heading(nil): ""
            }
        }

        // A leading digit and comma can disappear in
        // synthesis ("1, Buy milk"). Spell the label only in the spoken text.
        private static func spokenNumber(_ digits: String) -> String {
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "en_US")
            formatter.numberStyle = .spellOut
            guard let value = Int(digits), let words = formatter.string(from: NSNumber(value: value))
            else { return digits }
            return words.prefix(1).uppercased() + words.dropFirst()
        }

        var isHeading: Bool {
            if case .heading = self { return true }
            return false
        }
    }

    struct Sentence {
        let kind: Kind
        let highlight: NSRange
        let body: NSRange
    }

    private struct Block {
        let kind: Kind
        let start: Int
        let bodyStart: Int
        var end: Int
    }

    let sentences: [Sentence]
    private let units: [UInt16]
    private var hidden = IndexSet()

    init(_ input: String, headingStarts: IndexSet) throws {
        let visible = try Self.visibleText(input, hidden: &hidden)
        var source = Self.joinNumberLines(visible)
        source = Self.inlineNumbers(source)
        let blocks = Self.blocks(in: source, headingStarts: headingStarts)
        // Line wraps carry no punctuation. Paragraphs and headings have
        // already been separated, so the segmenter sees each block on its own.
        units = source.utf16.map { $0 == 10 || $0 == 13 || $0 == 0x2028 || $0 == 0x2029 ? 32 : $0 }
        let text = String(decoding: units, as: UTF16.self)
        let content = text as NSString
        let nonSpace = CharacterSet.whitespacesAndNewlines.inverted
        var sentences: [Sentence] = []
        for block in blocks {
            let body = NSRange(location: block.bodyStart, length: block.end - block.bodyStart)
            var first = true
            func add(_ span: NSRange) {
                let start = content.rangeOfCharacter(from: nonSpace, options: [], range: span)
                guard start.location != NSNotFound else { return }
                let last = content.rangeOfCharacter(from: nonSpace, options: .backwards, range: span)
                let highlight = NSUnionRange(first ? NSRange(location: block.start, length: 1) : start, last)
                sentences.append(Sentence(kind: first ? block.kind : .prose, highlight: highlight,
                                          body: NSUnionRange(start, last)))
                first = false
            }
            if block.kind.isHeading {
                add(body)
            } else {
                content.enumerateSubstrings(in: body, options: [.bySentences, .substringNotRequired]) { _, span, _, _ in
                    add(span)
                }
            }
        }
        self.sentences = sentences
    }

    func spoken(in span: NSRange) -> String {
        let range = span.location..<NSMaxRange(span)
        if hidden.intersects(integersIn: range) {
            return String(decoding: range.compactMap { hidden.contains($0) ? nil : units[$0] }, as: UTF16.self)
        }
        return String(decoding: units[range], as: UTF16.self)
    }

    private static func visibleText(_ input: String, hidden: inout IndexSet) throws -> String {
        // [LAW:single-enforcer] For literal Markdown use Foundation's source
        // spans. Mask syntax between visible runs without rewriting their words.
        // A URL beginning with a zero-width non-joiner shares a grapheme with "(".
        guard input.utf8.contains("](".utf8) || input.contains("**") || input.contains("__") else { return input }
        // An opening bracket attached to an identifier can be a subscript.
        // Hide it only from Markdown, keeping the original for speech.
        let markdown = input.replacing(#/(\w)\[/#) { String($0.1) + " " }
        let parsed = try AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, appliesSourcePositionAttributes: true))
        var previous = 0
        for run in parsed.runs {
            // If a run has no source span, the surrounding gap may include
            // words. Only suppress delimiters when both edges are known.
            guard let position = run.markdownSourcePosition,
                  let range = Range<String.Index>(position, in: markdown) else { hidden.removeAll(); return input }
            let visible = NSRange(range, in: markdown)
            if previous < visible.location { hidden.insert(integersIn: previous..<visible.location) }
            previous = max(previous, NSMaxRange(visible))
        }
        var units = Array(input.utf16)
        hidden.insert(integersIn: previous..<units.count)
        for i in hidden { units[i] = 32 }
        return String(decoding: units, as: UTF16.self)
    }

    private static func joinNumberLines(_ input: String) -> String {
        // A line containing just the number is a prefix of the following line.
        // Join before deciding whether the whole line is a title or a list item.
        let orphan = #/(?m)^\h*(?:#{1,6}\h+)?[0-9]+[.)]\h*\R\h*(?=\p{L})/#
        return input.replacing(orphan) { match in
            match.output.map { $0.isNewline ? String(repeating: " ", count: $0.utf16.count) : String($0) }.joined()
        }
    }

    private static func blocks(in source: String, headingStarts: IndexSet) -> [Block] {
        var blocks = [Block]()
        let lines = lines(in: source, headingStarts: headingStarts)
        // Count markers across each paragraph, so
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
            let hardBreak = paragraphBreak(gap)
            let afterHeading = blocks.last?.kind.isHeading == true
            let wrappedNumber = line.number != nil && !line.heading && !hardBreak && !afterHeading &&
                previous?.content.last?.isLetter == true && !listMarkers.contains(index)
            let number = wrappedNumber ? nil : line.number
            let freshLine = previous == nil || hardBreak || previous?.endsSentence == true ||
                (afterHeading && line.number == nil)
            let title = line.heading || (freshLine && !listMarkers.contains(index) &&
                line.isTitle(between: previous, and: next, in: source, followedByList: listMarkers.contains(index + 1)))
            let end = line.content.endIndex.utf16Offset(in: source)
            if let previous, !title, (!line.item || wrappedNumber), !afterHeading,
               !hardBreak || line.continues(previous) {
                blocks[blocks.count - 1].end = end
            } else {
                let digits = number.map { String(line.content[..<$0]) }
                let kind: Kind = title ? .heading(digits) : digits.map(Kind.item) ?? .prose
                let start = number.map { source.index(after: $0).utf16Offset(in: source) } ?? offset
                blocks.append(Block(kind: kind, start: offset, bodyStart: start, end: end))
            }
            previousEnd = line.content.endIndex
        }
        return blocks
    }

    // [LAW:parse-dont-validate] A Markdown underline closes the whole
    // wrapped title. Its own characters are outside the highlight.
    private static func lines(in source: String, headingStarts: IndexSet) -> [Line] {
        var lines = [Line]()
        for match in source.matches(of: #/(?m)(\S.*)(\R\h*(?:-+|=+)\h*$)?/#) {
            let line = Line(match.1, in: source, headingStarts: headingStarts, underlined: match.2 != nil)
            guard match.2 != nil, line.heading, !line.item else {
                lines.append(line)
                continue
            }
            var start = match.1.startIndex
            while let previous = lines.last, !previous.item, !previous.heading, !previous.endsSentence,
                  !paragraphBreak(source[previous.content.endIndex..<start]) {
                start = lines.removeLast().content.startIndex
            }
            lines.append(Line(source[start..<match.1.endIndex], in: source, headingStarts: headingStarts, underlined: true))
        }
        return lines
    }

    private static func inlineNumbers(_ source: String) -> String {
        var units = Array(source.utf16)
        // Some clients flatten paragraphs into spaces. Keep the number with
        // its item, but keep dates and numbered references with their noun.
        for item in source.matches(of: #/\b(\p{L}+)([.!?:])\h+[0-9]+[.)]\h+(?=\p{Lu})/#) {
            if item.2 == ".", Self.abbreviations.contains(String(item.1)) {
                units[item.1.endIndex.utf16Offset(in: source)] = 32
            } else {
                units[item.2.endIndex.utf16Offset(in: source)] = 10
            }
        }
        return String(decoding: units, as: UTF16.self)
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
        let endsSentence: Bool

        // Clients can put a style boundary anywhere in an unfinished phrase.
        // Keep a lowercase continuation with its text, including the first word.
        func continues(_ previous: Line) -> Bool {
            !previous.item && previous.content.last?.isLetter == true && content.first?.isLowercase == true
        }

        // [LAW:single-enforcer] Explicit headings need no guess. For a soft
        // wrap, look for a complete short label followed by a fresh thought.
        func isTitle(between previous: Line?, and next: Line?, in source: String, followedByList: Bool) -> Bool {
            guard let next, !endsSentence, !item || number != nil else { return false }
            let words = number.map { content[$0...].dropFirst().drop(while: \.isWhitespace) } ?? content
            let labelWordLimit = 10
            guard let last = words.last,
                  last.isLetter || last.isNumber || last == ")" || last == ":",
                  !words.contains(#/[.!?…]["'”’)\]]*\s/#),
                  words.split(maxSplits: labelWordLimit, whereSeparator: \.isWhitespace).count <= labelWordLimit
            else { return false }
            if let number {
                let gap = source[content.endIndex..<next.content.startIndex]
                guard source[number] == ".", previous?.item != true, !next.item, previous?.content.last != ":",
                      words.first?.isUppercase == true, SpeechLayout.paragraphBreak(gap) ||
                        (gap.last?.isNewline == true && next.content.first?.isUppercase == true) else { return false }
            } else if !next.item && next.content.first?.isUppercase != true {
                return false
            }
            if next.number != nil && !followedByList &&
                words.contains(#/(?i)\b(?:page|chapter|section|figure|table|volume|number|version|step|item)$/#) {
                return false
            }
            return !Self.isUnfinished(words)
        }

        // A name or number can start a continuation. Ask about the grammar
        // of the short English label before treating a capital as a full stop.
        private static func isUnfinished(_ words: Substring) -> Bool {
            if words.contains(#/(?i)['‘’]s$/#) { return true }
            let text = String(words)
            let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
            tagger.string = text
            tagger.setLanguage(.english, range: text.startIndex..<text.endIndex)
            let end = text.index(before: text.endIndex)
            let (part, range) = tagger.tag(at: end, unit: .word, scheme: .lexicalClass)
            switch part {
            case .preposition, .conjunction, .determiner, .pronoun, .particle:
                return true
            case .adjective:
                // “your usual” still needs a noun, even before “Speak Selection”.
                guard let prior = text[..<range.lowerBound].lastIndex(where: { !$0.isWhitespace }) else { return false }
                return tagger.tag(at: prior, unit: .word, scheme: .lexicalClass).0 == .determiner
            case .verb:
                return text.lowercased().hasSuffix("ing") ||
                    tagger.tag(at: end, unit: .word, scheme: .lemma).0?.rawValue == "be" ||
                    tagger.tag(at: text.startIndex, unit: .word, scheme: .lexicalClass).0 == .pronoun
            default:
                return false
            }
        }

        init(_ line: Substring, in source: String, headingStarts: IndexSet, underlined: Bool) {
            let hashes = line.prefixMatch(of: #/#{1,6}\h+/#)
            let bullet = line.prefixMatch(of: #/[-*+•◦▪]\h+(?=\S)/#)
            let start = hashes?.range.upperBound ?? bullet?.range.upperBound ?? line.startIndex
            var end = line.endIndex
            while end > start && source[source.index(before: end)].isWhitespace {
                end = source.index(before: end)
            }
            content = source[start..<end]
            number = content.prefixMatch(of: #/[0-9]+([.)])\h+\S/#)?.1.startIndex
            item = number != nil || bullet != nil
            endsSentence = content.contains(#/[.!?…]["'”’)\]]*$/#)
            heading = hashes != nil || headingStarts.contains(line.startIndex.utf16Offset(in: source)) ||
                (underlined && !item && !endsSentence)
        }
    }
}
