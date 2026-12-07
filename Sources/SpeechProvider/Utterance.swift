import Foundation

struct Utterance {
    struct Prosody: Equatable {
        var rate = 1.0
        var pitch: String?
        var volume: String?
    }
    struct Part {
        var text: String
        let prosody: Prosody
    }
    let parts: [Part]

    init(ssml: String) throws {
        let parser = XMLParser(data: Data(ssml.utf8))
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = true
        let reader = Reader()
        parser.delegate = reader
        guard !ssml.contains("<!DOCTYPE"), parser.parse(), reader.speak else { throw ProviderError.invalidSSML }
        parts = reader.parts.filter { !$0.text.allSatisfy(\.isWhitespace) }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var parts: [Part] = [], stack: [Prosody] = []
        var speak = false
        private var boundary = true

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            if stack.isEmpty { speak = name == "speak" }
            var prosody = stack.last ?? Prosody()
            if name == "prosody" {
                if let value = attributes["rate"] { prosody.rate *= Self.factor(value) }
                prosody.pitch = attributes["pitch"] ?? prosody.pitch
                prosody.volume = attributes["volume"] ?? prosody.volume
            }
            if name == "p" || name == "s" { boundary = true }
            stack.append(prosody)
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            _ = stack.popLast()
            if name == "p" || name == "s" { boundary = true }
        }
        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard let prosody = stack.last else { return }
            if !boundary, parts.last?.prosody == prosody { parts[parts.count - 1].text += text }
            else { parts.append(Part(text: text, prosody: prosody)) }
            boundary = false
        }
        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            if let text = String(data: data, encoding: .utf8) { self.parser(parser, foundCharacters: text) }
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
