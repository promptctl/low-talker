import CExpat
import Foundation

struct Utterance {
    struct Prosody: Equatable {
        var rate = 1.0
    }
    struct Part {
        var text: String
        let prosody: Prosody
    }

    // [LAW:one-source-of-truth] One highlight and one heading decision for
    // the whole sentence, even when its speech rate changes partway through.
    struct Sentence {
        let range: NSRange
        let isHeading: Bool
        let parts: [Part]
    }
    let sentences: [Sentence]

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
        let layout = try SpeechLayout(String(decoding: reader.input, as: UTF16.self), headingStarts: reader.headingStarts)
        sentences = try Self.map(layout, onto: reader.runs)
    }

    private struct Run {
        let span: NSRange, prosody: Prosody, source: NSRange

        // An entity or normalized CRLF is one decoded character. Expat
        // reports its whole lexical spelling as a separate character event.
        func original(_ segment: NSRange) -> NSRange {
            guard span.length == source.length else { return source }
            return NSRange(location: source.location + segment.location - span.location, length: segment.length)
        }
    }

    private static func map(_ layout: SpeechLayout, onto runs: [Run]) throws -> [Sentence] {
        var index = 0
        return try layout.sentences.map { sentence in
            var original: NSRange?
            var parts: [Part] = []
            var previousEnd = sentence.body.location
            while index < runs.count && runs[index].span.location < NSMaxRange(sentence.highlight) {
                let run = runs[index]
                let segment = NSIntersectionRange(sentence.highlight, run.span)
                if segment.length > 0 {
                    let source = run.original(segment)
                    original = original.map { NSUnionRange($0, source) } ?? source
                }
                let body = NSIntersectionRange(sentence.body, run.span)
                if body.length > 0 {
                    let spoken = layout.spoken(in: body)
                    if !parts.isEmpty && (parts.last?.prosody == run.prosody || spoken.allSatisfy(\.isWhitespace)) {
                        if previousEnd < body.location { parts[parts.count - 1].text += " " }
                        parts[parts.count - 1].text += spoken
                    } else if !spoken.allSatisfy(\.isWhitespace) {
                        parts.append(Part(text: spoken, prosody: run.prosody))
                    }
                    previousEnd = NSMaxRange(body)
                }
                if NSMaxRange(run.span) > NSMaxRange(sentence.highlight) { break }
                index += 1
            }
            guard let original, !parts.isEmpty else { throw ProviderError.invalidSSML }
            for i in parts.indices {
                parts[i].text = parts[i].text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            parts[0].text = sentence.kind.introduction + parts[0].text
            if let last = parts.last?.text.last, last.isLetter || last.isNumber {
                parts[parts.count - 1].text.append(".")
            }
            return Sentence(range: original, isHeading: sentence.kind.isHeading, parts: parts)
        }
    }

    private final class Reader {
        let parser: XML_Parser
        let offsets: [Int]
        var runs: [Run] = [], stack: [Prosody] = []
        var speak = false, boundary = true
        var headingStarts = IndexSet()
        var input = [UInt16]()
        private var heading = false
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
            // Layout separators have no SSML character range. Only decoded
            // character events below enter the highlight map.
            if boundary && !input.isEmpty { input.append(0x2029) }
            boundary = false
            if heading, let first = text.firstIndex(where: { !$0.isWhitespace }) {
                headingStarts.insert(input.count + first.utf16Offset(in: text))
                heading = false
            }
            let startOffset = input.count
            input.append(contentsOf: text.utf16)
            runs.append(Run(span: NSRange(location: startOffset, length: input.count - startOffset),
                            prosody: prosody, source: source))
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
