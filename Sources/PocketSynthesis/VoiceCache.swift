import CoreML
import Foundation
import SpeechSynthesis

/// Portable safetensors KV snapshot used by every Pocket TTS voice.
struct VoiceCache {
    struct Tensor: Codable {
        let dtype: String
        let shape: [Int]
        let data_offsets: [Int]
    }
    static let layers = 6
    static let capacity = 512
    static let width = 1024
    let positions: [Int]
    let caches: [Data]

    init(_ voice: VoiceConditioning) throws {
        let data = voice.snapshot
        guard data.count >= 8 else { throw PackError.invalid("short voice snapshot") }
        let length = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard length <= data.count - 8 else { throw PackError.invalid("invalid voice header size") }
        let base = Int(length) + 8
        let tensors = try JSONDecoder().decode([String: Tensor].self, from: data.subdata(in: 8..<base))
        func read(_ key: String, type: String, shape: [Int]) throws -> Data {
            guard let tensor = tensors[key], tensor.dtype == type, tensor.shape == shape,
                  tensor.data_offsets.count == 2 else { throw PackError.invalid("invalid voice tensor \(key)") }
            let first = tensor.data_offsets[0], end = tensor.data_offsets[1]
            guard first >= 0, end >= first, end <= data.count - base,
                  end - first == shape.reduce(1, *) * (type == "I64" ? 8 : 4) else { throw PackError.invalid("invalid voice tensor extent") }
            return data.subdata(in: base+first..<base+end)
        }
        var positions: [Int] = [], caches: [Data] = []
        for layer in 0..<Self.layers {
            let prefix = "transformer.layers.\(layer).self_attn/"
            let offset = try read(prefix + "offset", type: "I64", shape: [1]).withUnsafeBytes { Int(littleEndian: $0.loadUnaligned(as: Int.self)) }
            guard (1...256).contains(offset), positions.first.map({ $0 == offset }) ?? true else { throw PackError.invalid("invalid voice cache length") }
            let cache = try read(prefix + "cache", type: "F32", shape: [2, 1, offset, 16, 64])
            positions.append(offset)
            caches.append(cache)
        }
        self.positions = positions
        self.caches = caches
    }

    func expanded() throws -> [String: MLMultiArray] {
        var state: [String: MLMultiArray] = [:]
        for layer in 0..<Self.layers {
            let count = positions[layer] * Self.width
            let array = try tensor([2, 1, Self.capacity, 16, 64])
            array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                caches[layer].withUnsafeBytes { data in
                    let target = UnsafeMutableRawPointer(buffer.baseAddress!)
                    target.copyMemory(from: data.baseAddress!, byteCount: count * 4)
                    target.advanced(by: Self.capacity * Self.width * 4).copyMemory(from: data.baseAddress!.advanced(by: count * 4), byteCount: count * 4)
                }
            }
            state["cache\(layer)"] = array
            state["position\(layer)"] = try tensor([1], initial: Float(positions[layer]))
        }
        return state
    }
}

func tensor(_ shape: [Int], initial: Float = 0) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: .float32)
    array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in buffer.update(repeating: initial) }
    return array
}

func tensor(_ values: [Float], shape: [Int]) throws -> MLMultiArray {
    let array = try tensor(shape)
    guard array.count == values.count else { throw PackError.invalid("wrong number of tensor elements") }
    array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
        _ = buffer.update(from: values)
    }
    return array
}

func floats(_ array: MLMultiArray, count: Int) throws -> [Float] {
    guard array.dataType == .float32, array.count == count else { throw PackError.invalid("unexpected Core ML output shape \(array.shape)") }
    // The linear subscript honors strides on outputs Core ML owns.
    return (0..<count).map { array[$0].floatValue }
}

extension MLFeatureProvider {
    func array(_ name: String) throws -> MLMultiArray {
        guard let array = featureValue(for: name)?.multiArrayValue else { throw PackError.invalid("missing Core ML output \(name)") }
        return array
    }
}
