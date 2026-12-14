import CExpat
import Foundation

struct Utterance {
    struct Prosody: Equatable {
        var rate = 1.0
    }
    struct Part {
        var text: String
        let prosody: Prosody
        var sentence: NSRange?
        var section = false
        var endsSentence = false

        var modelText: String {
            var words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .replacing(#/ (?=[.,!?;:])/#, with: "")
            if sentence != nil, let first = words.first {
                words.replaceSubrange(words.startIndex...words.startIndex, with: first.uppercased())
            }
            if endsSentence, let last = words.last, last.isLetter || last.isNumber { words.append(".") }
            return words
        }
    }
    let parts: [Part]
    let input: String

    /// Expat reports lexical UTF-8 spans even for an entity or a normalized
    /// newline. Apple highlights UTF-16 offsets into the original SSML.
    init(ssml: String) throws {
        let bytes = Array(ssml.utf8)
        guard bytes.count < Int(Int32.max), let parser = XML_ParserCreateNS("UTF-8", 31) else {
            throw ProviderError.invalidSSML
        }
        defer { XML_ParserFree(parser) }
        let reader = Reader(ssml, parser: parser)
        XML_SetUserData(parser, Unmanaged.passUnretained(reader).toOpaque())
        XML_SetStartDoctypeDeclHandler(parser) { context, _, _, _, _ in
            let reader = Unmanaged<Reader>.fromOpaque(context!).takeUnretainedValue()
            XML_StopParser(reader.parser, 0)
        }
        XML_SetElementHandler(parser, { context, name, attributes in
            let reader = Unmanaged<Reader>.fromOpaque(context!).takeUnretainedValue()
            var values: [String: String] = [:], index = 0
            while let key = attributes?[index], let value = attributes?[index + 1] {
                values[String(cString: key)] = String(cString: value)
                index += 2
            }
            reader.start(Reader.localName(name!), attributes: values)
        }, { context, name in
            let reader = Unmanaged<Reader>.fromOpaque(context!).takeUnretainedValue()
            reader.end(Reader.localName(name!))
        })
        XML_SetCharacterDataHandler(parser) { context, text, length in
            guard let text, length > 0 else { return }
            let reader = Unmanaged<Reader>.fromOpaque(context!).takeUnretainedValue()
            let buffer = UnsafeRawBufferPointer(start: text, count: Int(length))
            reader.characters(String(decoding: buffer, as: UTF8.self))
        }
        let status = bytes.withUnsafeBytes { XML_Parse(parser, $0.bindMemory(to: CChar.self).baseAddress, Int32($0.count), 1) }
        guard status == XML_STATUS_OK, reader.speak else { throw ProviderError.invalidSSML }
        input = reader.runs.map(\.text).joined()
        parts = Self.sentences(reader.runs, layout: SpeechLayout(input, headingStarts: reader.headingStarts))
    }

    private struct Run {
        let text: String, prosody: Prosody, source: NSRange
        func original(_ local: NSRange) -> NSRange {
            guard text.utf16.count == source.length else { return source }
            return NSRange(location: source.location + local.location, length: local.length)
        }
    }

    private static func sentences(_ runs: [Run], layout: SpeechLayout) -> [Part] {
        let text = layout.text
        let content = text as NSString
        var parts: [Part] = [], runIndex = 0, runStart = 0
        let nonSpace = CharacterSet.whitespacesAndNewlines.inverted
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .substringNotRequired]) { _, range, _, _ in
            let span = NSRange(range, in: text)
            let first = content.rangeOfCharacter(from: nonSpace, options: [], range: span)
            guard first.location != NSNotFound else { return }
            let last = content.rangeOfCharacter(from: nonSpace, options: .backwards, range: span)
            let sentence = NSUnionRange(first, last), index = parts.count
            var original: NSRange?
            while runIndex < runs.count && runStart < NSMaxRange(sentence) {
                let run = runs[runIndex], extent = NSRange(location: runStart, length: run.text.utf16.count)
                let segment = NSIntersectionRange(sentence, extent)
                if segment.length > 0 {
                    let local = NSRange(location: segment.location - runStart, length: segment.length)
                    let source = run.original(local)
                    original = original.map { NSUnionRange($0, source) } ?? source
                    let spoken = content.substring(with: segment)
                    if parts.count > index && parts.last?.prosody == run.prosody { parts[parts.count - 1].text += spoken }
                    else { parts.append(Part(text: spoken, prosody: run.prosody)) }
                }
                if NSMaxRange(extent) > NSMaxRange(sentence) { break }
                runStart = NSMaxRange(extent)
                runIndex += 1
            }
            if let original {
                parts[index].sentence = original
                parts[parts.count - 1].endsSentence = true
                if layout.sections.contains(sentence.location) {
                    parts[index].section = true
                    parts[index].text = "Section " + parts[index].text
                }
            }
        }
        return parts
    }

    private final class Reader {
        let parser: XML_Parser
        let offsets: [Int]
        var runs: [Run] = [], stack: [Prosody] = []
        var speak = false, boundary = true
        var headingStarts = IndexSet()
        private var heading = false, position = 0
        private var metadataDepth = 0

        init(_ source: String, parser: XML_Parser) {
            self.parser = parser
            var map: [Int] = [], position = 0
            map.reserveCapacity(source.utf8.count + 1)
            for scalar in source.unicodeScalars {
                map.append(contentsOf: repeatElement(position, count: scalar.utf8.count))
                position += scalar.utf16.count
            }
            offsets = map + [position]
        }

        static func localName(_ pointer: UnsafePointer<CChar>) -> String {
            String(String(cString: pointer).split(separator: "\u{1f}").last ?? "")
        }
        func start(_ name: String, attributes: [String: String]) {
            if metadataDepth > 0 || name == "metadata" { metadataDepth += 1; return }
            if stack.isEmpty { speak = name == "speak" }
            var prosody = stack.last ?? Prosody()
            if name == "prosody" {
                if let value = attributes["rate"] { prosody.rate = min(4, max(0.25, prosody.rate * Self.factor(value))) }
            }
            if Self.isHeading(name) { heading = true; boundary = true }
            if name == "s" || name == "p" { boundary = true }
            stack.append(prosody)
        }
        private static func isHeading(_ name: String) -> Bool {
            name.wholeMatch(of: #/h[1-6]/#) != nil
        }
        func end(_ name: String) {
            if metadataDepth > 0 { metadataDepth -= 1; return }
            _ = stack.popLast()
            if Self.isHeading(name) { heading = false; boundary = true }
            if name == "s" || name == "p" { boundary = true }
        }
        func characters(_ text: String) {
            guard metadataDepth == 0, let prosody = stack.last else { return }
            let start = Int(XML_GetCurrentByteIndex(parser)), end = start + Int(XML_GetCurrentByteCount(parser))
            let source = NSRange(location: offsets[start], length: offsets[end] - offsets[start])
            if boundary && !runs.isEmpty {
                runs.append(Run(text: "\u{2029}", prosody: prosody, source: NSRange(location: start, length: 0)))
                position += 1
            }
            boundary = false
            if heading, let first = text.firstIndex(where: { !$0.isWhitespace }) {
                headingStarts.insert(position + first.utf16Offset(in: text))
                heading = false
            }
            position += text.utf16.count
            runs.append(Run(text: text, prosody: prosody, source: source))
        }
        private static func factor(_ value: String) -> Double {
            if value.hasSuffix("%"), let percentage = Double(value.dropLast()), percentage.isFinite, percentage > 0 {
                return min(4, max(0.25, percentage / 100))
            }
            return ["x-slow": 0.5, "slow": 0.75, "medium": 1, "default": 1, "fast": 1.5, "x-fast": 2][value] ?? 1
        }
    }
}

enum ProviderError: LocalizedError {
    case invalidSSML, unknownVoice, unavailable, invalidFormat
    var errorDescription: String? {
        switch self {
        case .invalidSSML: "The speech request contains invalid SSML."
        case .unknownVoice: "The requested voice is unavailable."
        case .unavailable: "The speech model is unavailable."
        case .invalidFormat: "The speech provider requires 24 kHz mono Float32 audio."
        }
    }
}
