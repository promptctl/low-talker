import Foundation
import os
import SpeechSynthesis

/// A cancelled speech request can leave a cold model load immediately. The
/// load itself still serves future requests after the OS interrupts speech.
actor PreparedSynthesizer {
    // [LAW:types-are-the-program] Only a successful load lives beyond its
    // waiters. After an error the next request starts one shared retry.
    private enum State {
        case loading, retryable, ready(any Synthesizer)
    }
    private var state = State.loading
    private let load: @Sendable () async throws -> any Synthesizer
    private var waiting: [UUID: CheckedContinuation<any Synthesizer, Error>] = [:]

    init(load: @escaping @Sendable () async throws -> any Synthesizer) {
        self.load = load
        Task { await prepare() }
    }

    private func prepare() async {
        ProviderMemory.sample("before_model")
        let result: Result<any Synthesizer, Error>
        do {
            let model = try await load()
            ProviderMemory.sample("model_ready")
            state = .ready(model)
            result = .success(model)
        } catch {
            Logger(subsystem: "ai.promptctl.low-talker", category: "system-speech")
                .error("model_load_failed code=\((error as NSError).code)")
            state = .retryable
            result = .failure(error)
        }
        for waiter in waiting.values { waiter.resume(with: result) }
        waiting.removeAll()
    }

    func get() async throws -> any Synthesizer {
        try Task.checkCancellation()
        switch state {
        case .ready(let model): return model
        case .loading: break
        case .retryable:
            state = .loading
            Task { await prepare() }
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in waiting[id] = continuation }
        } onCancel: { Task { await self.cancel(id) } }
    }

    private func cancel(_ id: UUID) { waiting.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
}
