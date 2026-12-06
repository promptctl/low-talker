import Synchronization
import Uptime

/// `HostClock`'s one fake: the moment, and everything asleep until a later one, woken earliest
/// deadline first and those due at one moment in the order they began to sleep. Whatever moves it,
/// a test by hand (`ManualHostClock`) or a run in virtual time (`VirtualTimeExecutor`), keeps what
/// else it needs beside it as `driver`, under the same lock. [LAW:one-source-of-truth]
///
/// [LAW:no-ambient-temporal-coupling] A sleeper is filed and woken under the one lock, so no wake
/// is lost, and a cancelled sleep comes back rather than staying parked.
final class FakeHostClock<Driver>: Sendable {
    typealias Waker = CheckedContinuation<Void, any Error>

    struct State {
        private(set) var now: HostTime
        var driver: Driver
        /// In the order they wake.
        private var sleepers: [(ticket: Int, deadline: HostTime, waker: Waker)] = []
        private var tickets = 0

        fileprivate init(now: HostTime, driver: sending Driver) {
            self.now = now
            self.driver = driver
        }

        /// The earliest moment anything sleeps until, or nil while nothing sleeps.
        var nextDeadline: HostTime? { sleepers.first?.deadline }

        /// Moves `now` to `moment`, which may not be earlier, and takes the sleepers due by then,
        /// in the order they wake.
        mutating func move(to moment: HostTime) -> [Waker] {
            precondition(moment >= now, "the host clock never goes back; \(moment.uptime) is before \(now.uptime)")
            now = moment
            let due = sleepers.prefix { $0.deadline <= moment }.map(\.waker)
            sleepers.removeFirst(due.count)
            return due
        }

        /// Takes every sleeper, for a clock nothing will move again.
        mutating func takeAll() -> [Waker] {
            defer { sleepers = [] }
            return sleepers.map(\.waker)
        }

        fileprivate mutating func ticket() -> Int {
            defer { tickets += 1 }
            return tickets
        }

        /// Files a sleep, or says what to resume it with at once: a cancelled task is thrown out,
        /// and a deadline already reached is no wait at all.
        fileprivate mutating func file(_ ticket: Int, until deadline: HostTime, _ waker: Waker) -> Result<Void, any Error>? {
            if Task.isCancelled { return .failure(CancellationError()) }
            if now >= deadline { return .success(()) }
            let at = sleepers.firstIndex { ($0.deadline, $0.ticket) > (deadline, ticket) } ?? sleepers.endIndex
            sleepers.insert((ticket, deadline, waker), at: at)
            return nil
        }

        fileprivate mutating func cancel(_ ticket: Int) -> Waker? {
            sleepers.firstIndex { $0.ticket == ticket }.map { sleepers.remove(at: $0).waker }
        }
    }

    let state: Mutex<State>
    /// Whether a sleep may be filed, asked under the lock as it is: an error to throw out at
    /// once if not.
    private let admitting: @Sendable (inout State) -> (any Error)?

    init(now: HostTime, driver: sending Driver, admitting: @escaping @Sendable (inout State) -> (any Error)?) {
        state = Mutex(State(now: now, driver: driver))
        self.admitting = admitting
    }

    /// A clock reading and sleeping on this one. Each read makes a clock of its own, so its owner
    /// keeps the one it hands out.
    var clock: HostClock {
        HostClock(now: { self.state.withLock { $0.now } }, sleepUntil: { try await self.sleep(until: $0) })
    }

    private func sleep(until deadline: HostTime) async throws {
        let ticket = state.withLock { $0.ticket() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waker: Waker) in
                // Under the lock the cancellation handler also takes, so a cancel either lands
                // before this and is seen here, or after and finds the sleeper.
                let resumeNow = state.withLock { state -> Result<Void, any Error>? in
                    if let refused = admitting(&state) { return .failure(refused) }
                    return state.file(ticket, until: deadline, waker)
                }
                if let resumeNow { waker.resume(with: resumeNow) }
            }
        } onCancel: {
            state.withLock { $0.cancel(ticket) }?.resume(throwing: CancellationError())
        }
    }
}
