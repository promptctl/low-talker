import Foundation

/// The sentence detector and the highlight mapper index the same UTF-16 units.
/// Keep substitutions width-preserving here. Add spoken words only after mapping
/// the source range. [LAW:one-source-of-truth]
struct SpeechLayout {
    let text: String
    let sections: Set<Int>

    init(_ input: String, headingStarts: IndexSet = []) {
        // A selection may arrive as rendered link text or as literal Markdown.
        // Mask the destination without moving the label or its punctuation.
        var units = Array(input.utf16)
        let markdownLink = #/\[([^\[\]\v]+)\]\([^()\v]+\)/#.matchingSemantics(.unicodeScalar)
        for link in input.matches(of: markdownLink) {
            let label = NSRange(link.1.startIndex..<link.1.endIndex, in: input)
            units[label.location - 1] = 32
            for i in NSMaxRange(label)..<link.range.upperBound.utf16Offset(in: input) { units[i] = 32 }
        }
        // A line containing just the number is a prefix of the following line.
        // Join before deciding whether the whole line is a title or a list item.
        let orphan = #/(?m)^\h*(?:#{1,6}\h+)?[0-9]{1,3}[.)](\h*\R\h*)(?=\p{L})/#
        for match in input.matches(of: orphan) {
            let gap = NSRange(match.1.startIndex..<match.1.endIndex, in: input)
            for i in gap.location..<NSMaxRange(gap) { units[i] = 32 }
        }
        let source = String(decoding: units, as: UTF16.self)
        var sections = Set<Int>()
        let lines = source.matches(of: #/\S.*/#).map { match in
            Line(match.output, in: source, headingStarts: headingStarts)
        }
        var previousEnd = source.startIndex
        var afterHeading = false
        for (index, line) in lines.enumerated() {
            let gap = source[previousEnd..<line.content.startIndex]
            let previous = index > 0 ? lines[index - 1] : nil
            let next = index + 1 < lines.count ? lines[index + 1] : nil
            let offset = line.content.startIndex.utf16Offset(in: source)
            let hardBreak = Self.paragraphBreak(gap)
            let start = previousEnd.utf16Offset(in: source)
            for i in start..<offset { units[i] = 32 }
            let continuesWord = previous?.content.contains(where: \.isWhitespace) == false &&
                previous?.content.last?.isLetter == true && line.content.first?.isLowercase == true
            if index > 0 && ((hardBreak && !continuesWord) || line.heading || line.number != nil || afterHeading) {
                units[offset - 1] = 10
            }
            afterHeading = line.heading
            if let number = line.number {
                // "1." belongs to its title or list item, even when the next word
                // begins with a capital. The period otherwise ends a sentence.
                units[number.utf16Offset(in: source)] = 44
                if line.heading || line.isTitle(between: previous, and: next, in: source) {
                    sections.insert(offset)
                    afterHeading = true
                }
            }
            previousEnd = line.content.endIndex
        }
        // Some clients flatten paragraphs into spaces. Keep the number with
        // its item, but leave dates after abbreviated month names alone.
        for item in source.matches(of: #/\b(\p{L}+)[.!?]\h+[0-9]{1,3}([.)])\h+(?=\p{Lu})/#) {
            if Self.months.contains(item.1.lowercased()) {
                units[item.1.endIndex.utf16Offset(in: source)] = 32
            } else {
                units[item.2.startIndex.utf16Offset(in: source)] = 44
            }
        }
        self.text = String(decoding: units, as: UTF16.self)
        self.sections = sections
    }

    private static let months: Set<String> = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        return Set(calendar.shortMonthSymbols.map { $0.lowercased() })
    }()

    private static func paragraphBreak(_ gap: Substring) -> Bool {
        gap.contains("\u{2029}") || gap.lazy.filter(\.isNewline).prefix(2).count == 2
    }

    private struct Line {
        let content: Substring
        let heading: Bool
        let number: String.Index?

        func isTitle(between previous: Line?, and next: Line?, in source: String) -> Bool {
            guard let number, source[number] == ".", previous?.number == nil,
                  let next, next.number == nil, previous?.content.last != ":",
                  !content[number...].dropFirst().contains(where: { ".!?…".contains($0) }),
                  content[number...].dropFirst().first(where: { !$0.isWhitespace })?.isUppercase == true
            else { return false }
            if let previous, !SpeechLayout.paragraphBreak(source[previous.content.endIndex..<content.startIndex]),
               previous.content.last?.isPunctuation != true { return false }
            return SpeechLayout.paragraphBreak(source[content.endIndex..<next.content.startIndex]) ||
                next.content.first?.isUppercase == true
        }

        init(_ line: Substring, in source: String, headingStarts: IndexSet) {
            let hashes = line.prefixMatch(of: #/#{1,6}\h+/#)
            heading = hashes != nil || headingStarts.contains(line.startIndex.utf16Offset(in: source))
            let start = hashes?.range.upperBound ?? line.startIndex
            var end = line.endIndex
            while end > start && source[source.index(before: end)].isWhitespace {
                end = source.index(before: end)
            }
            content = source[start..<end]
            number = content.prefixMatch(of: #/[0-9]{1,3}([.)])\h+\S/#)?.1.startIndex
        }
    }
}
