import Uptime

/// A host clock the test moves by hand: `now` only changes when the test sets or advances it,
/// and a sleep comes back the moment `now` reaches its deadline. So what a decision timed is
/// time the test owns, not the scheduler getting CPU within a window.
///
/// [LAW:no-ambient-temporal-coupling] `HostClock`'s one fake, `FakeHostClock`, moved by hand.
public final class ManualHostClock: Sendable {
    private let fake: FakeHostClock<Void>
    /// The clock to hand a decision: it reads and sleeps on this one, and is the same clock
    /// however often it is asked for.
    public let clock: HostClock

    public init(startingAt start: HostTime = HostTime(uptime: .zero)) {
        fake = FakeHostClock(now: start, driver: ()) { _ in nil }
        clock = fake.clock
    }

    public var now: HostTime { fake.state.withLock { $0.now } }

    /// Moves `now` forward and wakes every sleeper whose deadline it has reached.
    public func advance(by duration: Duration) {
        fake.state.withLock { $0.move(to: $0.now + duration) }.forEach { $0.resume() }
    }

    /// Moves `now` to `moment`, which may not be earlier: the host clock never goes back.
    public func set(to moment: HostTime) {
        fake.state.withLock { $0.move(to: moment) }.forEach { $0.resume() }
    }
}
