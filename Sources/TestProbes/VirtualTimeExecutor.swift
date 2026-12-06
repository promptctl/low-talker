import Darwin
import Synchronization
import Uptime

/// Runs async work in virtual time. Every job runs on one thread, one at a time, in the order it
/// became ready, and the run's clock moves only when no job is ready, straight to the next moment
/// anything sleeps until. What a test reads off concurrent, timed work is then set by the times it
/// chose and the order the work was written in; how fast the machine ran it, and any stall along
/// the way, changes nothing. [LAW:no-ambient-temporal-coupling]
///
/// [LAW:one-source-of-truth] The run's clock is `HostClock`'s one fake, `FakeHostClock`, and the
/// run keeps its ready jobs beside it under the clock's lock, so whether the run is over, stalled
/// or escaped is read from one snapshot of both.
///
/// Work arrives here as a task executor preference: `run` starts its operation here, and that
/// task's children (`async let`, task groups) follow it. An unstructured `Task {}` takes no
/// preference from its caller, so a part that starts one takes the executor to start it on, as
/// `EngineTurns(decodingOn:)` does. Work running anywhere else fails the run as `.escaped` once it
/// sleeps on the run's clock or hands a job back here. Work elsewhere that does neither, such as a
/// `Task {}` nothing awaits that never sleeps, goes unseen. [LAW:no-silent-failure]
public final class VirtualTimeExecutor: TaskExecutor {
    private enum Phase {
        /// Not driven yet: the operation's first job is handed in from the caller's thread.
        case starting
        /// Every job runs on `thread`.
        case driving(thread: UInt64)
        /// The run fails for this, and its work is yet to be cancelled.
        case stopping(any Error)
        /// The run's work is cancelled, and what that freed runs before the run fails for this.
        case draining(any Error)
        /// The run ended with nothing of it left: a job or a sleep now is work bound to the run
        /// that outlived it, and stops the process.
        case ended
        /// The run failed and said so: what its work hands back now is kept, never run, and a
        /// sleep is thrown out at once.
        case failed
    }

    /// What the run keeps beside its clock.
    private struct Run {
        var phase = Phase.starting
        var ready: [UnownedJob] = []
        /// Whether the operation has returned or thrown.
        var operationFinished = false
    }

    /// What the driver does next.
    private enum Step {
        case run(UnownedJob)
        case wake([FakeHostClock<Run>.Waker])
        /// Cancel the operation and throw these sleepers out: the run is failing.
        case cancel([FakeHostClock<Run>.Waker])
        case end
        case fail(any Error)
    }

    private let time = FakeHostClock(now: HostTime(uptime: .zero), driver: Run()) { VirtualTimeExecutor.admit(&$0) }

    private init() {}

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let thread = currentThread
        time.state.withLock { state in
            switch state.driver.phase {
            case .driving(let owner) where owner != thread: state.driver.phase = .stopping(VirtualTimeFailure.escaped(at: state.now))
            case .ended: preconditionFailure("a job came to a run in virtual time after it ended: work bound to the run outlived it")
            case .starting, .driving, .stopping, .draining, .failed: break
            }
            state.driver.ready.append(job)
        }
    }

    /// Runs `operation` to its end in virtual time and returns what it returned. It is handed the
    /// run's executor, to start unstructured work on, and the run's clock, which starts at uptime
    /// zero. A run that fails, or whose caller is cancelled, cancels the operation, throws every
    /// sleep on its clock out, and runs what that frees before it throws, so the operation is not
    /// left waiting on an executor nothing drives.
    public static func run<T: Sendable>(_ operation: sending @escaping (VirtualTimeExecutor, HostClock) async throws -> T) async throws -> T {
        let executor = VirtualTimeExecutor()
        let clock = executor.time.clock
        let task = Task(executorPreference: executor) {
            defer { executor.time.state.withLock { $0.driver.operationFinished = true } }
            return try await operation(executor, clock)
        }
        try await withTaskCancellationHandler {
            try await onAThreadOfItsOwn { try executor.drive(task) }
        } onCancel: {
            executor.time.state.withLock { state in
                switch state.driver.phase {
                case .starting, .driving: state.driver.phase = .stopping(CancellationError())
                case .stopping, .draining, .ended, .failed: break
                }
            }
        }
        return try await task.value
    }

    private func drive<T>(_ operation: Task<T, any Error>) throws {
        let thread = currentThread
        time.state.withLock { state in
            if case .starting = state.driver.phase { state.driver.phase = .driving(thread: thread) }
        }
        while true {
            switch step() {
            case .run(let job): job.runSynchronously(on: asUnownedTaskExecutor())
            case .wake(let sleepers): sleepers.forEach { $0.resume() }
            case .cancel(let sleepers):
                operation.cancel()
                sleepers.forEach { $0.resume(throwing: CancellationError()) }
            case .end: return
            case .fail(let failure): throw failure
            }
        }
    }

    /// The next step, decided from one snapshot: the first ready job; once none is, the end, a
    /// failure, or the clock moved to the next moment anything sleeps until.
    private func step() -> Step {
        time.state.withLock { state in
            switch state.driver.phase {
            case .stopping(let failure):
                return Self.failing(failure, &state)
            case .draining(let failure):
                if !state.driver.ready.isEmpty { return .run(state.driver.ready.removeFirst()) }
                state.driver.phase = .failed
                return .fail(failure)
            case .driving:
                if !state.driver.ready.isEmpty { return .run(state.driver.ready.removeFirst()) }
                if state.driver.operationFinished {
                    guard state.nextDeadline == nil else { return Self.failing(VirtualTimeFailure.abandoned(at: state.now), &state) }
                    state.driver.phase = .ended
                    return .end
                }
                guard let deadline = state.nextDeadline else { return Self.failing(VirtualTimeFailure.stalled(at: state.now), &state) }
                return .wake(state.move(to: deadline))
            case .starting, .ended, .failed:
                preconditionFailure("a run in virtual time took a step before it was driven or after it was over")
            }
        }
    }

    private static func failing(_ failure: any Error, _ state: inout FakeHostClock<Run>.State) -> Step {
        state.driver.phase = .draining(failure)
        return .cancel(state.takeAll())
    }

    /// Whether a sleep may be filed on the run's clock: only from the thread driving the run. A
    /// sleep from any other is work outside virtual time and fails the run; a failing or failed
    /// run's clock throws every sleep out; and a sleep once the run has ended is work that
    /// outlived it.
    private static func admit(_ state: inout FakeHostClock<Run>.State) -> (any Error)? {
        switch state.driver.phase {
        case .driving(let owner) where owner == currentThread:
            return nil
        case .starting, .driving:
            state.driver.phase = .stopping(VirtualTimeFailure.escaped(at: state.now))
            return CancellationError()
        case .stopping, .draining, .failed:
            return CancellationError()
        case .ended:
            preconditionFailure("work slept on the clock of a run in virtual time after it ended: work bound to the run outlived it")
        }
    }
}

/// Why a run in virtual time cannot be trusted to have run in it.
public enum VirtualTimeFailure: Error, Equatable {
    /// Work running outside virtual time slept on the run's clock or handed a job back here, most
    /// often from a `Task {}` started with no executor preference: it ran while the clock moved.
    case escaped(at: HostTime)
    /// No job was ready and nothing slept on the clock, yet the operation had not ended: it waits
    /// on something no job here will ever do, or on work outside virtual time that has not yet
    /// handed a job back.
    case stalled(at: HostTime)
    /// The operation ended while work it started still slept on the clock, so that work never ran
    /// to its end.
    case abandoned(at: HostTime)
}

private var currentThread: UInt64 {
    var id: UInt64 = 0
    precondition(pthread_threadid_np(nil, &id) == 0, "the calling thread has no id")
    return id
}
