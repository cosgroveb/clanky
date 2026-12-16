import Foundation
import Mobile
import SwiftUI

@MainActor
final class LiveAgentModel: ObservableObject {
    enum GuestState: Equatable {
        case idle, preparing, ready, needsBash, failed(String), restartRequired
    }

    struct Redirect: Equatable {
        let target: String?
    }

    struct Exchange {
        let question: String
        let reply: String
    }

    @Published private(set) var history: [Exchange] = []
    @Published private(set) var question = ""
    @Published var prompt = ""
    @Published private(set) var settings: LiveSettings?
    @Published private(set) var guestState = GuestState.idle
    @Published private(set) var status = "Set up a model to start."
    @Published private(set) var running = false
    @Published private(set) var cancelling = false
    @Published private(set) var waitID: Int64?
    @Published private(set) var activeCommand: TurnEvent?
    @Published private(set) var results: [TurnEvent] = []
    @Published private(set) var answer: String?
    @Published private(set) var choices: [String] = []
    @Published private(set) var redirect: Redirect?
    @Published private var credentialUnavailable = false

    private let directory: URL
    private let store: LiveSettingsStore
    private let runner = GuestMobileRunner()
    private var initialState: String?
    private var controller: TurnController?
    let canInstallBash: Bool

    init() {
        let support = URL.applicationSupportDirectory
        #if DEBUG && targetEnvironment(simulator)
        let process = ProcessInfo.processInfo
        if process.arguments.contains("--live-ui-test") {
            let testID = process.environment["CLANKY_LIVE_UI_TEST_ID"].flatMap(UUID.init(uuidString:)) ?? UUID()
            directory = support.appendingPathComponent("LiveUITests/" + testID.uuidString, isDirectory: true)
            canInstallBash = false
        } else {
            directory = support.appendingPathComponent("LiveAgent", isDirectory: true)
            canInstallBash = true
        }
        #else
        directory = support.appendingPathComponent("LiveAgent", isDirectory: true)
        canInstallBash = true
        #endif
        store = LiveSettingsStore(file: directory.appendingPathComponent("model-settings.json"),
                                  credentials: LiveKeychain(), canonicalize: Self.canonicalDestination)
        do {
            settings = try store.load()
        } catch {
            status = "Could not load model settings."
        }
    }

    var needsSetup: Bool { controller == nil || settings?.sharingAllowed != true }
    var needsCredential: Bool { settings == nil || credentialUnavailable || redirect != nil }
    var canSubmit: Bool {
        !needsSetup && !running && redirect == nil
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated static func canonicalDestination(_ endpoint: String) throws -> String {
        var error: NSError?
        let destination = MobileCanonicalDestination(
            endpoint.trimmingCharacters(in: .whitespacesAndNewlines), &error
        )
        guard error == nil, !destination.isEmpty else { throw LiveSettingsError.invalidEndpoint }
        return destination
    }

    func prepareGuest(installBash: Bool = false) async {
        guard guestState != .preparing, guestState != .ready, guestState != .restartRequired,
              !installBash || canInstallBash else { return }
        guestState = .preparing
        do {
            let directory = directory
            let root = try await Task.detached(priority: .userInitiated) {
                try Self.installRoot(in: directory)
            }.value
            // The runner serializes setup and the model blocks turns until setup completes.
            nonisolated(unsafe) let runner = runner
            let state: String = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = runner.boot(withRootPath: root)
                    guard result == 0 else {
                        continuation.resume(throwing: GuestSetupError.boot(result))
                        return
                    }
                    runner.prepareAllowingInstallation(installBash) { state, error in
                        if let state {
                            continuation.resume(returning: state)
                        } else if error?.localizedDescription == "Guest launch failed (-2)." {
                            continuation.resume(throwing: GuestSetupError.missingBash)
                        } else {
                            continuation.resume(throwing: error ?? GuestSetupError.missingState)
                        }
                    }
                }
            }
            initialState = state
            guestState = .ready
        } catch GuestSetupError.missingBash {
            guestState = .needsBash
            return
        } catch {
            guestState = .failed(error.localizedDescription)
            return
        }

        if let settings {
            do {
                let key = try store.readCredential(for: settings)
                activate(try makeController(settings, key: key))
                status = settings.sharingAllowed == true ? "Ready" : "Review sharing in model settings."
            } catch LiveSettingsError.credentialUnavailable {
                credentialUnavailable = true
                status = "Open model settings to enter an API key."
            } catch {
                status = LiveSettingsError.sessionUnavailable.localizedDescription
            }
        }
    }

    func stopSharing() throws {
        guard let settings, !running else { throw LiveSettingsError.sessionUnavailable }
        self.settings = try store.stopSharing(settings)
        status = "Sharing is off. Open model settings to reconnect."
    }

    func saveSettings(endpoint: String, modelID: String, key: String, approval: SharingTarget?) throws {
        guard !running, guestState == .ready else { throw LiveSettingsError.sessionUnavailable }
        guard !needsCredential || !key.isEmpty else { throw LiveSettingsError.missingCredential }
        let previous = settings
        var update: MobileLiveUpdate?
        defer { update?.discard() }
        let (saved, session) = try store.save(endpoint: endpoint, modelID: modelID, newKey: key,
                                              approval: approval, previous: previous) { next, key in
            if !key.isEmpty, visibleStateContains(key) {
                throw LiveSettingsError.credentialInSettings
            }
            guard let controller else { return try makeController(next, key: key) }
            if next.credentialRevision != previous?.credentialRevision || next.modelID != previous?.modelID {
                update = try controller.stageLiveUpdate(endpoint: next.endpoint, modelID: next.modelID,
                                                        key: key, allowHTTP: next.allowHTTP)
            }
            return controller
        }
        update?.commit()
        if session !== controller { activate(session) }
        settings = saved
        credentialUnavailable = false
        redirect = nil
        if saved.destination != previous?.destination {
            history = []
            question = ""
            results = []
            answer = nil
            choices = []
        }
        status = "Ready"
    }

    private func visibleStateContains(_ key: String) -> Bool {
        if choices.contains(where: { $0.contains(key) }) { return true }
        if history.contains(where: { $0.question.contains(key) || $0.reply.contains(key) }) { return true }
        if [question, prompt, answer, status, redirect?.target].contains(where: { $0?.contains(key) == true }) {
            return true
        }
        return results.contains { result in
            let directory = result.directory.map { String(decoding: $0, as: UTF8.self) }
            return [result.text, result.command, directory, result.stdout, result.stderr,
                    result.outcome?.reason, result.outcome?.message].contains { $0?.contains(key) == true }
        }
    }

    func declineRedirect() {
        guard redirect != nil else { return }
        redirect = nil
        status = "Ready"
    }

    func run() {
        guard canSubmit, let controller else { return }
        do {
            try controller.start(prompt)
        } catch {
            status = "Could not start the turn."
            return
        }
        if !question.isEmpty { history.append(Exchange(question: question, reply: answer ?? status)) }
        question = prompt
        prompt = ""
        results = []
        answer = nil
        choices = []
        running = true
        status = "Working…"
    }

    func cancel() {
        guard running, !cancelling else { return }
        cancelling = true
        waitID = nil
        status = "Stopping…"
        controller?.cancel()
    }

    private func makeController(_ settings: LiveSettings, key: String) throws -> TurnController {
        guard let initialState else { throw LiveSettingsError.sessionUnavailable }
        let controller = TurnController { sink in
            var error: NSError?
            return MobileNewLiveSession(runner, sink, initialState, settings.endpoint, settings.modelID,
                                        key, settings.allowHTTP, &error)
        }
        guard controller.isAvailable else { throw LiveSettingsError.sessionUnavailable }
        return controller
    }

    private func activate(_ controller: TurnController) {
        controller.onEvent = { [weak self] _, event in self?.receive(event) }
        self.controller = controller
    }

    private func receive(_ event: TurnEvent) {
        switch event.kind {
        case .modelWaitStarted:
            if !cancelling {
                waitID = event.waitID
                status = "Waiting for a reply…"
            }
        case .modelWaitFinished:
            if waitID == event.waitID { waitID = nil }
        case .commandStarted:
            activeCommand = event
            if !cancelling { status = "Working…" }
        case .commandFinished:
            activeCommand = nil
            results.append(event)
            if !cancelling { status = "Working…" }
        case .protocolFailure:
            if !cancelling { status = "Waiting for a reply…" }
        case .completed, .cancelled, .failed, .guestCleanupFailed, .setupRequired, .clarification:
            waitID = nil
            activeCommand = nil
            running = false
            cancelling = false
            switch event.kind {
            case .completed:
                if let text = event.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    answer = text
                    status = "Turn complete"
                } else {
                    answer = incompleteReply ?? "Clanky couldn’t finish the reply."
                    status = "Turn ended"
                }
            case .cancelled:
                status = "Stopped"
            case .clarification:
                answer = event.text
                choices = event.choices ?? []
                status = ""
            case .setupRequired:
                let target = event.redirectURL.flatMap { try? Self.canonicalDestination($0) }
                redirect = Redirect(target: target)
                prompt = question
                status = "The model redirected the request. Review model settings."
            case .failed:
                answer = incompleteReply
                status = answer == nil ? (event.text ?? "Clanky couldn’t finish the reply.") : "Turn ended"
            case .guestCleanupFailed:
                answer = incompleteReply
                controller = nil
                guestState = .restartRequired
                status = "Restart Clanky before sending another message."
            default:
                break
            }
        }
    }

    private var incompleteReply: String? {
        for result in results.reversed() {
            let streams = [result.stdout, result.stderr].compactMap { $0 }.filter { !$0.isEmpty }
            if !streams.isEmpty {
                return "Clanky couldn’t finish the reply. Last output:\n" + streams.joined(separator: "\n")
            }
        }
        return nil
    }

    private nonisolated static func installRoot(in directory: URL) throws -> String {
        guard let archive = Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip") else {
            throw GuestSetupError.missingRoot
        }
        let root = directory.appendingPathComponent("Guest", isDirectory: true)
        var error: NSError?
        guard GuestInstallRootfs(archive, root, &error) else {
            throw error ?? GuestSetupError.missingRoot
        }
        return root.path
    }

    private enum GuestSetupError: LocalizedError {
        case missingRoot, boot(Int32), missingBash, missingState

        var errorDescription: String? {
            switch self {
            case .missingRoot: "The app could not open its bundled Linux environment."
            case .boot(let code): "The Linux guest could not start (\(code))."
            case .missingBash: "Bash is required to run commands."
            case .missingState: "The app could not prepare the Linux environment to run commands."
            }
        }
    }
}
