import Foundation
import MobileTest
import XCTest

private final class FixtureGuest: NSObject, MobileGuestRunnerProtocol {
    private struct Variable: Codable, Equatable {
        let name: Data
        let value: Data
    }

    private struct State: Encodable {
        let directory: Data
        let environment: [Variable]
    }

    private struct Request: Decodable {
        let command: Data
        let directory: Data
        let environment: [Variable]
    }

    private struct Result: Encodable {
        struct Outcome: Encodable {
            let type: String
            let exit_code: Int
        }

        let stdout: Data
        let stderr: Data
        let outcome: Outcome
        let state: State?
    }

    private let queue = DispatchQueue(label: "Clanky.tests.guest")
    private var lastCommandID: Int64 = 0

    func launch(_ commandID: Int64, requestJSON: String?, completion: (any MobileGuestCompletionProtocol)?) {
        queue.async {
            do {
                let requestJSON = try XCTUnwrap(requestJSON)
                let completion = try XCTUnwrap(completion)
                let request = try JSONDecoder().decode(Request.self, from: Data(requestJSON.utf8))
                XCTAssertGreaterThan(commandID, self.lastCommandID)
                self.lastCommandID = commandID
                let result = self.result(for: request)
                let payload = try JSONEncoder().encode(result)
                completion.complete(commandID, resultJSON: String(decoding: payload, as: UTF8.self))
            } catch {
                XCTFail("Could not run fixture command: \(error)")
                completion?.complete(commandID, resultJSON: #"{"outcome":{"type":"error"}}"#)
            }
        }
    }

    private func result(for request: Request) -> Result {
        let postState = State(
            directory: Data(Array("/guest/new ".utf8) + [0xfe]),
            environment: [Variable(name: Data([0x4e, 0xfd]), value: Data([0x0a, 0xff]))]
        )

        if request.command == Data("fixture-first".utf8) {
            XCTAssertEqual(request.directory, Data(Array("/guest".utf8) + [0xff]))
            XCTAssertEqual(request.environment.count, 2)
            XCTAssertTrue(request.environment.contains(
                Variable(name: Data(Array("BYTE".utf8) + [0xff]), value: Data(Array("line\n".utf8) + [0xfe]))
            ))
            XCTAssertTrue(request.environment.contains(Variable(name: Data("EMPTY".utf8), value: Data())))
            return Result(
                stdout: Data("fixture first stdout".utf8), stderr: Data(),
                outcome: .init(type: "exit", exit_code: 0), state: postState
            )
        }

        XCTAssertEqual(request.command, Data("fixture-second".utf8))
        XCTAssertEqual(request.directory, postState.directory)
        XCTAssertEqual(request.environment, postState.environment)
        return Result(
            stdout: Data("fixture second stdout".utf8), stderr: Data("fixture stderr".utf8),
            outcome: .init(type: "exit", exit_code: 7), state: nil
        )
    }

    func cancel(_ commandID: Int64) {
        XCTFail("Unexpected cancellation for command \(commandID)")
    }
}

final class BridgeTests: XCTestCase {
    @MainActor
    func testGoCallsNativeGuestAndReceivesResults() async throws {
        let runner = FixtureGuest()
        let controller = TurnController { MobileNewBridgeTestSession(runner, $0) }
        let completed = expectation(description: "Go turn completes")
        var events: [TurnEvent] = []
        controller.onEvent = { id, event in
            XCTAssertEqual(id, 1)
            XCTAssertTrue(Thread.isMainThread)
            events.append(event)
            if event.kind.isTerminal {
                completed.fulfill()
            }
        }

        XCTAssertEqual(try controller.start("synthetic prompt"), 1)
        await fulfillment(of: [completed], timeout: 5)

        XCTAssertNil(controller.activeTurnID)
        XCTAssertEqual(events.map(\.kind), [
            .modelWaitStarted, .modelWaitFinished, .commandStarted, .commandFinished,
            .modelWaitStarted, .modelWaitFinished, .commandStarted, .commandFinished,
            .modelWaitStarted, .modelWaitFinished, .completed
        ])
        XCTAssertEqual(events.compactMap(\.waitID), [1, 1, 2, 2, 3, 3])
        let result = try XCTUnwrap(events.last { $0.kind == .commandFinished })
        XCTAssertEqual(result.stdout, "fixture second stdout")
        XCTAssertEqual(result.stderr, "fixture stderr")
        XCTAssertEqual(result.outcome?.type, "exit")
        XCTAssertEqual(result.outcome?.exitCode, 7)
        XCTAssertEqual(events.last?.text, "Synthetic exchange complete")
    }

    @MainActor
    func testDropsDelayedTerminalBeforeNextTurnsFirstEvent() async throws {
        let runner = FixtureGuest()
        var sink: (any MobileEventSinkProtocol)?
        let controller = TurnController {
            sink = $0
            return MobileNewBridgeTestSession(runner, $0)
        }
        let first = expectation(description: "first turn completes")
        controller.onEvent = { _, event in
            if event.kind.isTerminal {
                XCTAssertEqual(event.kind, .completed)
                first.fulfill()
            }
        }
        XCTAssertEqual(try controller.start("synthetic prompt"), 1)
        await fulfillment(of: [first], timeout: 5)

        let second = expectation(description: "second turn completes")
        controller.onEvent = { id, event in
            XCTAssertEqual(id, 2)
            XCTAssertNotEqual(event.text, "stale")
            if event.kind.isTerminal {
                XCTAssertEqual(event.kind, .completed)
                second.fulfill()
            }
        }

        try XCTUnwrap(sink).event(1, eventJSON: #"{"kind":"model_wait_started","wait_id":99}"#)
        try XCTUnwrap(sink).event(1, eventJSON: #"{"kind":"completed","text":"stale"}"#)
        XCTAssertEqual(try controller.start("second synthetic prompt"), 2)
        await fulfillment(of: [second], timeout: 5)
        XCTAssertNil(controller.activeTurnID)
    }
}
