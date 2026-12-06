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
/// fails the run as `.escaped`, since the clock may have moved while it ran. [LAW:no-silent-failure]
public final class VirtualTimeExecutor: TaskExecutor {
    private struct State {
        var ready: [UnownedJob] = []
        /// The thread running the jobs while a run is under way.
        var driver: UInt64?
        var escaped = false
    }

    private let clock: ManualHostClock
    private let state = Mutex(State())

    public init(advancing clock: ManualHostClock) {
        self.clock = clock
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let thread = currentThread
        state.withLock { state in
            if let driver = state.driver, driver != thread { state.escaped = true }
            state.ready.append(job)
        }
    }

    /// Runs `operation` to its end in virtual time and returns what it returned.
    public func run<T: Sendable>(_ operation: sending @escaping () async throws -> T) async throws -> T {
        let ended = Flag()
        let task = Task(executorPreference: self) {
            defer { ended.raise() }
            return try await operation()
        }
        try await onAThreadOfItsOwn { () throws(VirtualTimeFailure) in try self.drive(until: ended) }
        return try await task.value
    }

    private func drive(until ended: Flag) throws(VirtualTimeFailure) {
        state.withLock { $0.driver = currentThread }
        defer { state.withLock { $0.driver = nil } }
        while true {
            while let job = state.withLock({ $0.ready.isEmpty ? nil : $0.ready.removeFirst() }) {
                job.runSynchronously(on: asUnownedTaskExecutor())
            }
            if state.withLock({ $0.escaped }) { throw .escaped(at: clock.now) }
            if ended.raised { return }
            guard let next = clock.nextDeadline else { throw .stalled(at: clock.now) }
            clock.set(to: next)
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
