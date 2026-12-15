import XCTest

final class ModelWaitFaceTests: XCTestCase {
    func testReducerStartsHiddenAndCyclesThroughExactFrames() {
        var state = ModelWaitFaceState()
        XCTAssertNil(state.frame)
        XCTAssertEqual(state.delayUntilNextFrame, .seconds(1))

        for frame in ["╵[-_-]╵", "╶[o_o]╴", "╷[O_O]╷", "╴[o_o]╶", "╵[-_-]╵"] {
            state.advance()
            XCTAssertEqual(state.frame, frame)
            XCTAssertEqual(state.delayUntilNextFrame, .milliseconds(250))
        }
    }

    @MainActor
    func testStoppingBeforeFirstFrameCannotAffectNextWait() async throws {
        let clock = ManualClock()
        var frames: [String] = []
        let firstWait = Task {
            await ModelWaitFaceState.animate(sleep: clock.sleep) { frames.append($0) }
        }

        let firstDelay = try await clock.nextSleep()
        XCTAssertEqual(firstDelay.duration, .seconds(1))
        firstWait.cancel()

        let secondWait = Task {
            await ModelWaitFaceState.animate(sleep: clock.sleep) { frames.append($0) }
        }
        let secondDelay = try await clock.nextSleep()
        XCTAssertEqual(secondDelay.duration, .seconds(1))

        firstDelay.resume()
        await firstWait.value
        XCTAssertTrue(frames.isEmpty)

        secondDelay.resume()
        let tick = try await clock.nextSleep()
        XCTAssertEqual(tick.duration, .milliseconds(250))
        XCTAssertEqual(frames, ["╵[-_-]╵"])

        secondWait.cancel()
        tick.resume()
        await secondWait.value
        XCTAssertEqual(frames, ["╵[-_-]╵"])
    }

    @MainActor
    func testClockDrivesFullCycleAndRestartAfterVisibleWait() async throws {
        let clock = ManualClock()
        var frames: [String] = []
        let wait = Task {
            await ModelWaitFaceState.animate(sleep: clock.sleep) { frames.append($0) }
        }

        var sleep = try await clock.nextSleep()
        XCTAssertEqual(sleep.duration, .seconds(1))
        XCTAssertTrue(frames.isEmpty)

        var expectedFrames: [String] = []
        for frame in ["╵[-_-]╵", "╶[o_o]╴", "╷[O_O]╷", "╴[o_o]╶", "╵[-_-]╵", "╶[o_o]╴"] {
            sleep.resume()
            sleep = try await clock.nextSleep()
            expectedFrames.append(frame)
            XCTAssertEqual(frames, expectedFrames)
            XCTAssertEqual(sleep.duration, .milliseconds(250))
        }

        wait.cancel()
        sleep.resume()
        await wait.value
        XCTAssertEqual(frames, expectedFrames)

        let restartedWait = Task {
            await ModelWaitFaceState.animate(sleep: clock.sleep) { frames.append($0) }
        }
        let restartDelay = try await clock.nextSleep()
        XCTAssertEqual(restartDelay.duration, .seconds(1))
        XCTAssertEqual(frames, expectedFrames)
        restartDelay.resume()
        let restartTick = try await clock.nextSleep()
        expectedFrames.append("╵[-_-]╵")
        XCTAssertEqual(frames, expectedFrames)

        restartedWait.cancel()
        restartTick.resume()
        await restartedWait.value
    }
}

@MainActor
private final class ManualClock {
    struct Sleep {
        let duration: Duration
        let continuation: CheckedContinuation<Void, Never>

        func resume() {
            continuation.resume()
        }
    }

    private let sleeps = AsyncStream<Sleep>.makeStream()
    private lazy var iterator = sleeps.stream.makeAsyncIterator()

    func sleep(for duration: Duration) async {
        // Let the test deliver a late wakeup even after the task was canceled.
        await withCheckedContinuation { continuation in
            sleeps.continuation.yield(Sleep(duration: duration, continuation: continuation))
        }
    }

    func nextSleep() async throws -> Sleep {
        var iterator = self.iterator
        let sleep = await iterator.next(isolation: MainActor.shared)
        self.iterator = iterator
        return try XCTUnwrap(sleep)
    }
}
