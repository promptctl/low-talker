import Darwin
import Testing
import TestProbes
import Uptime

/// Virtual time's own contract, proven here because every suite that runs timed, concurrent work
/// in it reads its verdict off this: the clock moves only when nothing is ready, sleepers wake in
/// an order the test wrote, a job handed back from outside virtual time fails the run, and a run
/// that fails or is cancelled cancels its work rather than leave it waiting on an executor
/// nothing drives. [LAW:no-silent-failure]
///
/// A run that never runs out of work spins rather than stalls; the limit cancels it.
@Suite(.timeLimit(.minutes(1))) struct VirtualTimeExecutorTests {
    /// A job that holds the thread for real time does not let the clock move: a sleeper due a
    /// millisecond in wakes after work that was ready, however long that work really took.
    @Test func timeStandsStillWhileAnyJobIsReady() async throws {
        let clock = ManualHostClock()
        let start = clock.now
        let finished = try await VirtualTimeExecutor.run(advancing: clock) { _ in
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await clock.clock.sleep(until: start + .milliseconds(1))
                    return "slept until \(clock.now - start)"
                }
                group.addTask {
                    usleep(10_000)
                    return "held the thread at \(clock.now - start)"
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        #expect(finished == ["held the thread at \(Duration.zero)", "slept until \(Duration.milliseconds(1))"])
    }

    /// Earliest deadline first, and those due at one moment in the order they began to sleep.
    @Test func sleepersWakeByDeadlineThenInTheOrderTheySlept() async throws {
        let clock = ManualHostClock()
        let start = clock.now
        let woke = try await VirtualTimeExecutor.run(advancing: clock) { _ in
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
    /// stalled at, not a run that hangs; and the stall cancels the wait, so the work ends.
    @Test func aRunWithNothingReadyAndNothingAsleepStalls() async throws {
        let clock = ManualHostClock()
        let ended = Flag()
        await #expect(throws: VirtualTimeFailure.stalled(at: clock.now)) {
            try await VirtualTimeExecutor.run(advancing: clock) { _ in
                defer { ended.raise() }
                await Gate().wait()
            }
        }
        #expect(ended.raised)
    }

    /// A `Task {}` takes no executor preference, so it runs on the global executor; when it
    /// hands the run's task back its value, the run fails. A sleeper kept a second ahead holds
    /// the run open until then, and the outside task's own sleep keeps it from finishing before
    /// the run's task awaits it.
    @Test func aJobHandedBackFromOutsideFailsTheRun() async throws {
        let clock = ManualHostClock()
        let ended = Flag()
        await #expect {
            try await VirtualTimeExecutor.run(advancing: clock) { _ in
                defer { ended.raise() }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { while true { try await clock.clock.sleep(until: clock.now + .seconds(1)) } }
                    try await Task { try await clock.clock.sleep(until: clock.now + .seconds(1)) }.value
                }
            }
        } throws: { failure in
            guard case .escaped = failure as? VirtualTimeFailure else { return false }
            return true
        }
        #expect(ended.raised)
    }

    /// Cancelling the caller cancels the run's work, which would otherwise sleep forever, and the
    /// run ends with it, whether the cancel lands before the run begins or while it drives.
    @Test func cancellingTheCallerEndsTheRun() async throws {
        let clock = ManualHostClock()
        let ended = Flag()
        let caller = Task {
            try await VirtualTimeExecutor.run(advancing: clock) { _ in
                defer { ended.raise() }
                while true { try await clock.clock.sleep(until: clock.now + .seconds(1)) }
            }
        }
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        #expect(ended.raised)
    }

    /// A job handed in once the run has ended belongs to work that outlived the only thread
    /// driving it, so the process stops and says so, rather than leave that work waiting forever.
    @Test func aJobAfterTheRunHasEndedStopsTheProcess() async {
        let exit = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let time = try await VirtualTimeExecutor.run(advancing: ManualHostClock()) { $0 }
            await Task(executorPreference: time) {}.value
        }
        #expect(exit.map { String(decoding: $0.standardErrorContent, as: UTF8.self).contains("after it ended") } == true)
    }
}
