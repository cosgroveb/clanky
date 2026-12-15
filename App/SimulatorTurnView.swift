#if DEBUG && CLANKY_SYNTHETIC && targetEnvironment(simulator)
import CryptoKit
import Mobile
import SwiftUI

struct SimulatorTurnView: View {
    @StateObject private var model = SimulatorTurnModel()
    @FocusState private var editingPrompt: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ModelWaitFace(waitID: model.waitID)
                    Text(model.status)
                        .accessibilityIdentifier("turn-status")

                    if let command = model.activeCommand {
                        output("Running command", command, id: "active-command")
                    }

                    ForEach(Array(model.results.enumerated()), id: \.offset) { index, result in
                        VStack(alignment: .leading, spacing: 8) {
                            if let command = result.command {
                                output("Command", command, id: "command-\(index)")
                            }
                            if let stdout = result.stdout, !stdout.isEmpty {
                                output("Standard output", stdout, id: "stdout-\(index)")
                            }
                            if let stderr = result.stderr, !stderr.isEmpty {
                                output("Standard error", stderr, id: "stderr-\(index)")
                            }
                            if let outcome = result.outcome {
                                let label = outcome.exitCode.map { "Exit status \($0)" }
                                    ?? outcome.type.capitalized
                                Text(label)
                                    .accessibilityIdentifier("outcome-\(index)")
                                if let message = outcome.message {
                                    Text(message)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Clanky Simulator")
            .safeAreaInset(edge: .bottom) {
                VStack {
                    TextField("Prompt", text: $model.prompt)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("prompt")
                        .focused($editingPrompt)
                        .disabled(model.running)
                        .onSubmit { submit() }

                    HStack {
                        Menu("Example prompts") {
                            ForEach(SimulatorTurnModel.Scenario.allCases, id: \.self) { scenario in
                                Button(scenario.rawValue) { model.prompt = scenario.rawValue }
                            }
                        }
                        .accessibilityIdentifier("scenario")
                        .disabled(model.running)
                        Button("Run") { submit() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canSubmit)
                        Button("Cancel") { model.cancel() }
                            .buttonStyle(.bordered)
                            .disabled(!model.running || model.cancelling)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
            .task { await model.prepare() }
        }
    }

    private func submit() {
        editingPrompt = false
        model.run()
    }

    private func output(_ title: String, _ text: String, id: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption)
            Text(verbatim: text).monospaced()
                .accessibilityIdentifier(id)
        }
    }
}

@MainActor
private final class SimulatorTurnModel: ObservableObject {
    enum Scenario: String, CaseIterable {
        case state = "Check guest state"
        case child = "Start guest child"
        case cleanup = "Check guest cleanup"
    }

    @Published var prompt = Scenario.state.rawValue
    @Published private(set) var status = "Preparing guest"
    @Published private(set) var activeCommand: String?
    @Published private(set) var waitID: Int64?
    @Published private(set) var results: [TurnEvent] = []
    @Published private(set) var running = false
    @Published private(set) var cancelling = false
    private var submittedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSubmit: Bool { controller != nil && !running && !submittedPrompt.isEmpty }

    private var controller: TurnController?
    private var startedPreparation = false

    func prepare() async {
        guard !startedPreparation else { return }
        startedPreparation = true
        do {
            let rootPath = try await Task.detached(priority: .userInitiated) {
                try Self.installRoot()
            }.value
            let runner = GuestMobileRunner()
            let initialState: String = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = runner.boot(withRootPath: rootPath)
                    guard result == 0 else {
                        continuation.resume(throwing: SetupError.boot(result))
                        return
                    }
                    guard MobileSimulatorGoFaultRecovers() else {
                        continuation.resume(throwing: SetupError.signalForwarding)
                        return
                    }
                    runner.prepareAllowingInstallation(false) { state, error in
                        if let state {
                            continuation.resume(returning: state)
                        } else {
                            continuation.resume(throwing: error ?? SetupError.initialState)
                        }
                    }
                }
            }
            let session = TurnController {
                MobileNewSimulatorSession(runner, $0, initialState)
            }
            guard session.isAvailable else { throw SetupError.initialState }
            session.onEvent = { [weak self] _, event in self?.receive(event) }
            controller = session
            status = "Guest ready"
        } catch {
            status = "Guest setup failed. \(error.localizedDescription)"
        }
    }

    func run() {
        guard let controller, canSubmit else { return }
        let text = submittedPrompt
        guard Scenario(rawValue: text) != nil else {
            status = "The offline model supports the example prompts. Choose one to run."
            return
        }
        results = []
        waitID = nil
        status = "Running turn"
        running = true
        do {
            try controller.start(text)
        } catch {
            status = "Could not start the turn."
            running = false
        }
    }

    func cancel() {
        cancelling = true
        status = "Cancelling turn"
        controller?.cancel()
    }

    private func receive(_ event: TurnEvent) {
        switch event.kind {
        case .modelWaitStarted:
            if !cancelling {
                waitID = event.waitID
                status = "Waiting for model response"
            }
        case .modelWaitFinished:
            if waitID == event.waitID { waitID = nil }
        case .commandStarted:
            activeCommand = event.command
            if !cancelling { status = "Running guest command" }
        case .commandFinished:
            activeCommand = nil
            results.append(event)
            if !cancelling { status = "Command finished" }
        case .protocolFailure:
            status = "Model response failed validation."
        case .completed, .cancelled, .failed, .guestCleanupFailed, .setupRequired, .clarification:
            activeCommand = nil
            running = false
            cancelling = false
            waitID = nil
            switch event.kind {
            case .completed: status = event.text ?? "Turn complete"
            case .cancelled: status = event.text.map { "Turn cancelled. \($0)" } ?? "Turn cancelled"
            case .guestCleanupFailed:
                controller = nil
                status = "Guest cleanup failed. Restart the app before running another turn."
            default: status = event.text ?? "Turn failed"
            }
        }
    }

    private nonisolated static func installRoot() throws -> String {
        let files = FileManager.default
        guard let archive = Bundle.main.url(forResource: "simulator-rootfs", withExtension: "zip") else {
            throw SetupError.missingRoot
        }
        let cache = try files.url(for: .cachesDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true)
        let digest = SHA256.hash(data: try Data(contentsOf: archive, options: .mappedIfSafe))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        let root = cache.appendingPathComponent("clanky-simulator-" + key)
        var error: NSError?
        guard GuestInstallRootfs(archive, root, &error) else {
            throw error ?? SetupError.missingRoot
        }
        return root.path
    }

    private enum SetupError: LocalizedError {
        case missingRoot, boot(Int32), initialState, signalForwarding

        var errorDescription: String? {
            switch self {
            case .missingRoot: "The simulator root filesystem is missing."
            case .boot(let code): "iSH boot returned \(code)."
            case .initialState: "The guest did not return valid initial state."
            case .signalForwarding: "Go could not recover from a fault after iSH boot."
            }
        }
    }
}
#endif
