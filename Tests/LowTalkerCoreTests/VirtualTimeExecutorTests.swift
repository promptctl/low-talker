import Darwin
import Testing
import TestProbes
import Uptime

/// Virtual time's own contract, proven here because every suite that runs timed, concurrent work
/// in it reads its verdict off this: the clock moves only when nothing is ready, sleepers wake in
/// an order the test wrote, and a run that could not have stayed in virtual time fails rather
/// than reading whatever the machine made of it. [LAW:no-silent-failure]
@Suite struct VirtualTimeExecutorTests {
    /// A job that holds the thread for real time does not let the clock move: a sleeper due a
    /// millisecond in wakes after work that was ready, however long that work really took.
    @Test func timeStandsStillWhileAnyJobIsReady() async throws {
        let clock = ManualHostClock()
        let time = VirtualTimeExecutor(advancing: clock)
        let start = clock.now
        let finished = try await time.run {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await clock.clock.sleep(until: start + .milliseconds(1))
                    return "slept until \(clock.now - start)"
                }
                group.addTask {
                    usleep(10_000)
                    return "stalled at \(clock.now - start)"
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        #expect(finished == ["stalled at \(Duration.zero)", "slept until \(Duration.milliseconds(1))"])
    }

    /// Earliest deadline first, and those due at one moment in the order they began to sleep.
    @Test func sleepersWakeByDeadlineThenInTheOrderTheySlept() async throws {
        let clock = ManualHostClock()
        let time = VirtualTimeExecutor(advancing: clock)
        let start = clock.now
        let woke = try await time.run {
            try await withThrowingTaskGroup(of: String.self) { group in
                for (name, after) in [("a", 2), ("b", 1), ("c", 2), ("d", 1), ("e", 2), ("f", 1)] {
                    group.addTask {
                        try await clock.clock.sleep(until: start + .seconds(after))
                        return name
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        #expect(woke == ["b", "d", "f", "a", "c", "e"])
        #expect(clock.now == start + .seconds(2))
    }

    /// Work waiting on something no job will ever do is a stall, named with the moment it
    /// stalled at, not a run that hangs.
    @Test func aRunWithNothingReadyAndNothingAsleepStalls() async throws {
        let clock = ManualHostClock()
        let time = VirtualTimeExecutor(advancing: clock)
        let start = clock.now
        await #expect(throws: VirtualTimeFailure.stalled(at: start)) {
            try await time.run { await Gate().wait() }
        }
    }

    /// A `Task {}` takes no executor preference, so it runs on the global executor; when it
    /// hands the run's task back its value, the run fails. A sleeper kept a second ahead holds
    /// the run open until then, and the outside task's own sleep keeps it from finishing before
    /// the run's task awaits it.
    @Test func aJobHandedBackFromOutsideFailsTheRun() async throws {
        let clock = ManualHostClock()
        let time = VirtualTimeExecutor(advancing: clock)
        await #expect {
            try await time.run {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { while true { try await clock.clock.sleep(until: clock.now + .seconds(1)) } }
                    try await Task { try await clock.clock.sleep(until: clock.now + .seconds(1)) }.value
                }
            }
        } throws: { failure in
            guard case .escaped = failure as? VirtualTimeFailure else { return false }
            return true
        }
    }
}
