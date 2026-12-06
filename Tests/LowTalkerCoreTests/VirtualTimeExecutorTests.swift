import Darwin
import Testing
import TestProbes
import Uptime

/// Virtual time's own contract, proven here because every suite that runs timed, concurrent work
/// in it reads its verdict off this: the clock moves only when nothing is ready, sleepers wake in
/// an order the test wrote, work outside virtual time that sleeps on the run's clock or hands a
/// job back fails the run, and a run that fails or is cancelled cancels its work rather than leave
/// it waiting on an executor nothing drives. [LAW:no-silent-failure]
///
/// A run that never runs out of work spins rather than stalls; the limit cancels it.
@Suite(.timeLimit(.minutes(1))) struct VirtualTimeExecutorTests {
    static let start = HostTime(uptime: .zero)

    /// A job that holds the thread for real time does not let the clock move: a sleeper due a
    /// millisecond in wakes after work that was ready, however long that work really took.
    @Test func timeStandsStillWhileAnyJobIsReady() async throws {
        let finished = try await VirtualTimeExecutor.run { _, clock in
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await clock.sleep(until: Self.start + .milliseconds(1))
                    return "slept until \(clock.now - Self.start)"
                }
                group.addTask {
                    usleep(10_000)
                    return "held the thread at \(clock.now - Self.start)"
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        #expect(finished == ["held the thread at \(Duration.zero)", "slept until \(Duration.milliseconds(1))"])
    }

    /// Earliest deadline first, and those due at one moment in the order they began to sleep.
    @Test func sleepersWakeByDeadlineThenInTheOrderTheySlept() async throws {
        let (woke, end) = try await VirtualTimeExecutor.run { _, clock in
            let woke = try await withThrowingTaskGroup(of: String.self) { group in
                for (name, after) in [("a", 2), ("b", 1), ("c", 2), ("d", 1), ("e", 2), ("f", 1)] {
                    group.addTask {
                        try await clock.sleep(until: Self.start + .seconds(after))
                        return name
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            return (woke, clock.now)
        }
        #expect(woke == ["b", "d", "f", "a", "c", "e"])
        #expect(end == Self.start + .seconds(2))
    }

    /// Work waiting on something no job will ever do is a stall, named with the moment it
    /// stalled at, not a run that hangs; and the stall cancels the wait, so the work ends.
    @Test func aRunWithNothingReadyAndNothingAsleepStalls() async throws {
        let ended = Flag()
        await #expect(throws: VirtualTimeFailure.stalled(at: Self.start)) {
            try await VirtualTimeExecutor.run { _, _ in
                defer { ended.raise() }
                await Gate().wait()
            }
        }
        #expect(ended.raised)
    }

    /// Work the operation started and left asleep never ran to its end, so the run fails at the
    /// moment the operation ended, and throws the sleep out so that work ends too.
    @Test func workLeftAsleepWhenTheOperationEndsFailsTheRun() async throws {
        let left = Flag()
        await #expect(throws: VirtualTimeFailure.abandoned(at: Self.start + .seconds(1))) {
            try await VirtualTimeExecutor.run { time, clock in
                _ = Task(executorPreference: time) {
                    defer { left.raise() }
                    try await clock.sleep(for: .seconds(2))
                }
                try await clock.sleep(for: .seconds(1))
            }
        }
        #expect(left.raised)
    }

    /// A `Task {}` takes no executor preference, so it runs on the global executor; when it hands
    /// the run's task back its value, the run fails. The outside task waits on a gate opened a
    /// second in, so it cannot finish before the run's task awaits it, and the sleeper that opens
    /// the gate keeps the run open until the value comes back.
    @Test func aJobHandedBackFromOutsideFailsTheRun() async throws {
        let ended = Flag()
        await #expect {
            try await VirtualTimeExecutor.run { _, clock in
                defer { ended.raise() }
                let gate = Gate()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        while true {
                            try await clock.sleep(for: .seconds(1))
                            gate.open()
                        }
                    }
                    await Task { await gate.wait() }.value
                }
            }
        } throws: { failure in
            guard case .escaped = failure as? VirtualTimeFailure else { return false }
            return true
        }
        #expect(ended.raised)
    }

    /// Work outside virtual time that sleeps on the run's clock fails the run, though it hands no
    /// job back: the clock would wake it on the machine's threads, beside the run's own jobs. The
    /// run's own sleeper keeps it open until the outside sleep is filed.
    @Test func aSleepFromOutsideFailsTheRun() async throws {
        let ended = Flag()
        await #expect {
            try await VirtualTimeExecutor.run { _, clock in
                defer { ended.raise() }
                _ = Task { try await clock.sleep(for: .seconds(1)) }
                while true { try await clock.sleep(for: .seconds(1)) }
            }
        } throws: { failure in
            guard case .escaped = failure as? VirtualTimeFailure else { return false }
            return true
        }
        #expect(ended.raised)
    }

    /// A caller cancelled before the run begins gets a run that cancels its work at once, work
    /// that would otherwise sleep forever.
    @Test func aCallerCancelledBeforeTheRunBeginsEndsIt() async throws {
        let ended = Flag()
        let caller = Task {
            // Comes back only once the caller is cancelled.
            await Gate().wait()
            try await VirtualTimeExecutor.run { _, clock in
                defer { ended.raise() }
                while true { try await clock.sleep(for: .seconds(1)) }
            }
        }
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        #expect(ended.raised)
    }

    /// A caller cancelled while the run drives ends it: the run cancels its work, which would
    /// otherwise sleep forever.
    @Test func aCallerCancelledWhileTheRunDrivesEndsIt() async throws {
        let ended = Flag()
        let driving = Flag()
        let caller = Task {
            try await VirtualTimeExecutor.run { _, clock in
                defer { ended.raise() }
                try await clock.sleep(for: .seconds(1))
                driving.raise()
                while true { try await clock.sleep(for: .seconds(1)) }
            }
        }
        await driving.changed.settled { driving.raised }
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        #expect(ended.raised)
    }

    /// A job handed in once the run has ended belongs to work that outlived the only thread
    /// driving it, so the process stops and says so, rather than leave that work waiting forever.
    @Test func aJobAfterTheRunHasEndedStopsTheProcess() async {
        let exit = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let time = try await VirtualTimeExecutor.run { time, _ in time }
            await Task(executorPreference: time) {}.value
        }
        #expect(exit.map { String(decoding: $0.standardErrorContent, as: UTF8.self).contains("a job came to a run in virtual time after it ended") } == true)
    }

    /// So does a sleep on the run's clock once the run has ended: nothing will move that clock
    /// again.
    @Test func aSleepAfterTheRunHasEndedStopsTheProcess() async {
        let exit = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let clock = try await VirtualTimeExecutor.run { _, clock in clock }
            try await clock.sleep(for: .seconds(1))
        }
        #expect(exit.map { String(decoding: $0.standardErrorContent, as: UTF8.self).contains("work slept on the clock of a run in virtual time after it ended") } == true)
    }
}
