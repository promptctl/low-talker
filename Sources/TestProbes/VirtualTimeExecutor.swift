import Darwin
import Synchronization
import Uptime

/// Runs async work in virtual time. Every job runs on one thread, one at a time, in the order it
/// became ready, and `clock` moves only when no job is ready, straight to the next moment anything
/// sleeps until. What a test reads off concurrent, timed work is then set by the times it chose
/// and the order the work was written in; how fast the machine ran it, and any stall along the
/// way, changes nothing. [LAW:no-ambient-temporal-coupling]
///
/// Work arrives here as a task executor preference: `run` starts its operation here, and that
/// task's children (`async let`, task groups) follow it. An unstructured `Task {}` takes no
/// preference from its caller, so a part that starts one takes the executor to start it on, as
/// `EngineTurns(decodingOn:)` does. Work that ran anywhere else and then hands a job back here
/// fails the run as `.escaped`, since the clock may have moved while it ran. Work elsewhere that
/// never hands a job back, such as a `Task {}` nothing awaits, goes unseen, and the machine times
/// whatever it does. [LAW:no-silent-failure]
public final class VirtualTimeExecutor: TaskExecutor {
    private enum Phase {
        /// Not driven yet: the operation's first job is handed in from the caller's thread.
        case starting
        /// Every job runs on `thread`; one handed in from any other ran outside virtual time.
        case driving(thread: UInt64)
        /// The run is over: a job handed in now is work bound to virtual time that outlived it.
        case ended
        /// The run failed and said so: what its work hands back now is kept, never run.
        case failed
    }

    private struct State {
        var phase = Phase.starting
        var ready: [UnownedJob] = []
        var escaped = false
        var cancelled = false
        /// Whether the operation has returned or thrown.
        var ended = false
    }

    private let clock: ManualHostClock
    private let state = Mutex(State())

    private init(advancing clock: ManualHostClock) {
        self.clock = clock
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let thread = currentThread
        let late = state.withLock { state in
            switch state.phase {
            case .driving(let driver) where driver != thread: state.escaped = true
            case .starting, .driving, .failed: break
            case .ended: return true
            }
            state.ready.append(job)
            return false
        }
        precondition(!late, "a job came to a run in virtual time after it ended: work bound to the run outlived it")
    }

    /// Runs `operation` to its end in virtual time, on an executor of this run's own that it is
    /// handed, and returns what it returned. A run that fails, or whose caller is cancelled,
    /// cancels the operation and runs what that frees before it throws, so the operation is not
    /// left waiting on an executor nothing drives. A job handed to the executor once the run has
    /// ended stops the process.
    public static func run<T: Sendable>(advancing clock: ManualHostClock, _ operation: sending @escaping (VirtualTimeExecutor) async throws -> T) async throws -> T {
        let executor = VirtualTimeExecutor(advancing: clock)
        let task = Task(executorPreference: executor) {
            defer { executor.state.withLock { $0.ended = true } }
            return try await operation(executor)
        }
        try await withTaskCancellationHandler {
            try await onAThreadOfItsOwn { try executor.drive(cancelling: task.cancel) }
        } onCancel: {
            executor.state.withLock { $0.cancelled = true }
        }
        return try await task.value
    }

    /// Runs every job on this thread until the operation has ended and none is ready. A failure
    /// cancels the operation from this thread, so the jobs the cancel frees are handed in by the
    /// run's own thread rather than taken for escapes, and runs them before it throws.
    private func drive(cancelling operation: () -> Void) throws {
        state.withLock { $0.phase = .driving(thread: currentThread) }
        do {
            while let job = try next() { job.runSynchronously(on: asUnownedTaskExecutor()) }
            state.withLock { $0.phase = .ended }
        } catch {
            operation()
            while let job = state.withLock({ $0.ready.isEmpty ? nil : $0.ready.removeFirst() }) {
                job.runSynchronously(on: asUnownedTaskExecutor())
            }
            state.withLock { $0.phase = .failed }
            throw error
        }
    }

    /// The next job to run, the clock moved to the next moment anything sleeps until while none
    /// is ready; nil once the operation has ended and none is.
    private func next() throws -> UnownedJob? {
        while true {
            let (cancelled, escaped) = state.withLock { ($0.cancelled, $0.escaped) }
            if cancelled { throw CancellationError() }
            if escaped { throw VirtualTimeFailure.escaped(at: clock.now) }
            let (job, ended) = state.withLock { state in (state.ready.isEmpty ? nil : state.ready.removeFirst(), state.ended) }
            if let job { return job }
            if ended { return nil }
            guard let deadline = clock.nextDeadline else { throw VirtualTimeFailure.stalled(at: clock.now) }
            clock.set(to: deadline)
        }
    }
}

/// Why a run in virtual time cannot be trusted to have run in it.
public enum VirtualTimeFailure: Error, Equatable {
    /// A job was handed back from another thread: some of the work ran outside virtual time,
    /// most often in a `Task {}` started with no executor preference. The clock may have moved
    /// before the job came back, so the moment is when the run saw it, not when it left.
    case escaped(at: HostTime)
    /// No job was ready and nothing slept on the clock, yet the work had not ended: it waits on
    /// something no job here will ever do, or on work outside virtual time that has not yet
    /// handed a job back.
    case stalled(at: HostTime)
}

private var currentThread: UInt64 {
    var id: UInt64 = 0
    precondition(pthread_threadid_np(nil, &id) == 0, "the calling thread has no id")
    return id
}
