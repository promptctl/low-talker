import Foundation
import SpeechSynthesis

/// A cancelled speech request can leave a cold model load immediately. The
/// load itself still serves future requests after the OS interrupts speech.
actor PreparedSynthesizer {
    private var result: Result<any Synthesizer, Error>?
    private var waiting: [UUID: CheckedContinuation<any Synthesizer, Error>] = [:]

    func complete(_ result: Result<any Synthesizer, Error>) {
        self.result = result
        for waiter in waiting.values { waiter.resume(with: result) }
        waiting.removeAll()
    }

    func get() async throws -> any Synthesizer {
        try Task.checkCancellation()
        if let result { return try result.get() }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in waiting[id] = continuation }
        } onCancel: { Task { await self.cancel(id) } }
    }

    private func cancel(_ id: UUID) { waiting.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
}
