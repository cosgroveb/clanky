import Foundation
#if BRIDGE_TESTS
import MobileTest
#else
import Mobile
#endif

struct TurnEvent: Decodable {
    enum Kind: String, Decodable {
        case modelWaitStarted = "model_wait_started"
        case modelWaitFinished = "model_wait_finished"
        case commandStarted = "command_started"
        case commandFinished = "command_finished"
        case protocolFailure = "protocol_failure"
        case guestCleanupFailed = "guest_cleanup_failed"
        case setupRequired = "setup_required"
        case clarification
        case completed, cancelled, failed

        var isTerminal: Bool {
            self == .completed || self == .cancelled || self == .failed || self == .guestCleanupFailed || self == .setupRequired || self == .clarification
        }
    }

    struct Outcome: Decodable {
        let type: String
        let exitCode: Int?
        let reason: String?
        let message: String?

        enum CodingKeys: String, CodingKey {
            case type, reason, message
            case exitCode = "exit_code"
        }
    }

    let kind: Kind
    let waitID: Int64?
    let text: String?
    let choices: [String]?
    let redirectURL: String?
    let command: String?
    let directory: Data?
    let stdout: String?
    let stderr: String?
    let outcome: Outcome?

    enum CodingKeys: String, CodingKey {
        case kind, text, choices, command, directory, stdout, stderr, outcome
        case redirectURL = "destination"
        case waitID = "wait_id"
    }
}

final class TurnEventSink: NSObject, MobileEventSinkProtocol {
    @MainActor var receive: ((Int64, TurnEvent) -> Void)?

    func event(_ turnID: Int64, eventJSON: String?) {
        guard let eventJSON,
              let event = try? JSONDecoder().decode(TurnEvent.self, from: Data(eventJSON.utf8))
        else { return }

        DispatchQueue.main.async { [weak self] in
            self?.receive?(turnID, event)
        }
    }
}

@MainActor
final class TurnController {
    enum StartError: Error {
        case unavailable, activeTurn, turnIDExhausted
    }

    private let sink = TurnEventSink()
    private let session: MobileSession?
    private var lastTurnID: Int64 = 0
    private(set) var activeTurnID: Int64?
    var isAvailable: Bool { session != nil }
    var onEvent: ((Int64, TurnEvent) -> Void)?

    init(makeSession: (any MobileEventSinkProtocol) -> MobileSession?) {
        session = makeSession(sink)
        sink.receive = { [weak self] id, event in
            self?.receive(id, event)
        }
    }

    @discardableResult
    func start(_ prompt: String) throws -> Int64 {
        guard let session else { throw StartError.unavailable }
        guard activeTurnID == nil else { throw StartError.activeTurn }
        guard lastTurnID < Int64.max else { throw StartError.turnIDExhausted }

        lastTurnID += 1
        activeTurnID = lastTurnID
        do {
            try session.start(lastTurnID, prompt: prompt)
        } catch {
            activeTurnID = nil
            throw error
        }
        return lastTurnID
    }

    func cancel() {
        if let activeTurnID {
            session?.cancel(activeTurnID)
        }
    }

    func stageLiveUpdate(endpoint: String, modelID: String, key: String, allowHTTP: Bool) throws -> MobileLiveUpdate {
        guard let session, activeTurnID == nil else { throw StartError.unavailable }
        return try session.stageLiveUpdate(endpoint, modelID: modelID, apiKey: key, allowHTTP: allowHTTP)
    }

    private func receive(_ id: Int64, _ event: TurnEvent) {
        guard id == activeTurnID else { return }
        if event.kind.isTerminal {
            activeTurnID = nil
        }
        onEvent?(id, event)
    }
}
