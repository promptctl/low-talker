import Foundation
import NaturalLanguage

enum PackError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String {
        switch self { case .invalid(let message): "Pocket TTS: \(message)" }
    }
}

/// The pinned pack uses SentencePiece unigram with identity normalization, a
/// dummy space prefix and byte fallback. Read its ModelProto directly so the
/// runtime uses exactly the vocabulary that indexes the text embedding table.
struct Tokenizer {
    struct Piece {
        let id: Int
        let score: Float
    }
    private let pieces: [[Unicode.Scalar]: Piece]
    private let maxLength: Int
    private let bytes: [UInt8: Int]
    private let unknownScore: Float
    let count: Int

    init(model: Data) throws {
        var model = Proto(data: model)
        var normal: [[Unicode.Scalar]: Piece] = [:], bytes: [UInt8: Int] = [:]
        var count = 0
        while let field = try model.next() {
            guard case .bytes(1, let record) = field else { continue }
            var proto = Proto(data: record)
            var text: String?, score: Float = 0, kind: UInt64 = 1
            while let field = try proto.next() {
                switch field {
                case .bytes(1, let value): text = String(data: value, encoding: .utf8)
                case .fixed(2, let bits): score = Float(bitPattern: bits)
                case .integer(3, let type): kind = type
                default: continue
                }
            }
            guard let text, !text.isEmpty, score.isFinite else { throw PackError.invalid("invalid tokenizer piece") }
            switch kind {
            case 1: normal[Array(text.unicodeScalars)] = Piece(id: count, score: score)
            case 6:
                guard text.count == 6, text.hasPrefix("<0x"), text.last == ">",
                      let byte = UInt8(text.dropFirst(3).dropLast(), radix: 16) else { throw PackError.invalid("invalid byte token") }
                bytes[byte] = count
            default: break
            }
            count += 1
        }
        guard bytes.count == 256, let lowest = normal.values.map(\.score).min(),
              let maxLength = normal.keys.map(\.count).max() else {
            throw PackError.invalid("incomplete unigram vocabulary")
        }
        self.count = count
        self.maxLength = maxLength
        self.unknownScore = lowest - 10
        self.pieces = normal
        self.bytes = bytes
    }

    func encode(_ text: String) -> [Int] {
        guard !text.isEmpty else { return [] }
        let scalars = Array(("▁" + text.replacingOccurrences(of: " ", with: "▁")).unicodeScalars)
        var scores = Array(repeating: -Float.infinity, count: scalars.count + 1)
        var previous = Array(repeating: 0, count: scores.count)
        var ids = Array(repeating: -1, count: scores.count)
        scores[0] = 0
        for start in scalars.indices {
            var spelling: [Unicode.Scalar] = []
            var hasSingle = false
            for end in (start + 1)...min(start + maxLength, scalars.count) {
                spelling.append(scalars[end - 1])
                guard let piece = pieces[spelling] else { continue }
                if end == start + 1 { hasSingle = true }
                let score = scores[start] + piece.score
                if score > scores[end] {
                    scores[end] = score
                    previous[end] = start
                    ids[end] = piece.id
                }
            }
            if !hasSingle, scores[start] + unknownScore > scores[start + 1] {
                scores[start + 1] = scores[start] + unknownScore
                previous[start + 1] = start
                ids[start + 1] = -1
            }
        }
        var result: [Int] = []
        var end = scalars.count
        while end > 0 {
            if ids[end] >= 0 { result.append(ids[end]) }
            else { result += String(scalars[end - 1]).utf8.reversed().map { bytes[$0]! } }
            end = previous[end]
        }
        return result.reversed()
    }
}

/// Length-delimited, varint and float fields used by SentencePiece's protobuf.
private struct Proto {
    let data: Data
    var offset = 0
    enum Field { case bytes(Int, Data), integer(Int, UInt64), fixed(Int, UInt32), skipped }

    mutating func next() throws -> Field? {
        guard offset < data.count else { return nil }
        let key = try varint()
        let number = Int(key >> 3)
        switch key & 7 {
        case 0: return .integer(number, try varint())
        case 1: _ = try take(8); return .skipped
        case 2:
            guard let count = Int(exactly: try varint()) else { throw PackError.invalid("oversized tokenizer field") }
            return .bytes(number, try take(count))
        case 5: return .fixed(number, try take(4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        default: throw PackError.invalid("unsupported tokenizer field")
        }
    }

    mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 7) {
            guard offset < data.count else { break }
            let byte = data[offset]
            offset += 1
            if shift == 63, byte > 1 { break }
            value |= UInt64(byte & 127) << shift
            if byte < 128 { return value }
        }
        throw PackError.invalid("invalid tokenizer integer")
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count <= data.count - offset else { throw PackError.invalid("truncated tokenizer field") }
        defer { offset += count }
        return data.subdata(in: offset..<offset + count)
    }
}
