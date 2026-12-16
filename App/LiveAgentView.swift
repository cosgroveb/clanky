import SwiftUI

// Use the SwiftUI property wrapper on SDKs that also export a State macro.
private typealias StateProperty<Value> = State<Value>

struct LiveAgentView: View {
    @StateObject private var model = LiveAgentModel()
    @StateProperty private var editingSettings = false
    @StateProperty private var developerMode = false
    @StateProperty private var invitation: FamilySetup?
    @FocusState private var editingPrompt: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(model.history.indices, id: \.self) { index in
                        let exchange = model.history[index]
                        question(exchange.question)
                        Text(verbatim: exchange.reply).textSelection(.enabled)
                    }
                    if !model.question.isEmpty { question(model.question) }
                    if !model.status.isEmpty {
                        Text(verbatim: model.status)
                            .accessibilityIdentifier("turn-status")
                    }
                    ModelWaitFace(waitID: model.waitID)
                    GuestSetupView(model: model)

                    if model.redirect != nil {
                        Button("Review model settings") { editingSettings = true }
                        Button("Keep current endpoint") { model.declineRedirect() }
                    }

                    if developerMode { commandDetails }

                    if let answer = model.answer, !answer.isEmpty {
                        Text(verbatim: answer)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("final-answer")
                        if model.prompt.isEmpty && !model.needsSetup {
                            ForEach(model.choices.indices, id: \.self) { index in
                                let choice = model.choices[index]
                                Button {
                                    guard model.prompt.isEmpty else { return }
                                    model.prompt = choice
                                    editingPrompt = true
                                } label: {
                                    Text(verbatim: choice)
                                }
                                .buttonStyle(.bordered)
                                .accessibilityHint("Fills the message field for you to edit.")
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .navigationTitle("Clanky")
            .toolbar {
                Button {
                    developerMode.toggle()
                } label: {
                    Label("Developer Mode", systemImage: developerMode ? "terminal.fill" : "terminal")
                }
                .accessibilityValue(developerMode ? "On" : "Off")
                .accessibilityIdentifier("developer-mode")
                Button {
                    editingPrompt = false
                    invitation = nil
                    editingSettings = true
                } label: {
                    Label("Model settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("model-settings")
                .disabled(model.running)
            }
            .safeAreaInset(edge: .bottom) { composer }
            .sheet(isPresented: $editingSettings, onDismiss: { invitation = nil }) {
                LiveModelSettingsView(model: model, invitation: invitation).id(invitation)
            }
            .onOpenURL { url in
                guard !model.running, let setup = FamilySetup(url) else { return }
                invitation = setup
                editingSettings = true
            }
            .task {
                if model.settings == nil { editingSettings = true }
                await model.prepareGuest()
                if model.guestState == .ready && model.needsSetup { editingSettings = true }
            }
            .onChange(of: model.redirect) { _, target in
                if target != nil { editingSettings = true }
            }
        }
    }

    private func question(_ text: String) -> some View {
        Text(verbatim: text)
            .padding(10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private var commandDetails: some View {
        if let event = model.activeCommand {
            if let command = event.command {
                output("Running command", command, id: "active-command")
            }
            if let directory = event.directory {
                output("Working directory", String(decoding: directory, as: UTF8.self), id: "active-directory")
            }
        }

        ForEach(model.results.indices, id: \.self) { index in
            let result = model.results[index]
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
                    let label = outcome.exitCode.map { "Exit status \($0)" } ?? outcome.type.capitalized
                    Text(verbatim: label).accessibilityIdentifier("outcome-\(index)")
                    if let reason = outcome.reason, !reason.isEmpty {
                        Text(verbatim: reason)
                    }
                    if let message = outcome.message, !message.isEmpty {
                        Text(verbatim: message)
                    }
                }
            }
            .textSelection(.enabled)
        }
    }

    private var composer: some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextField("Message Clanky", text: $model.prompt, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
                .focused($editingPrompt)
                .accessibilityIdentifier("prompt")
                .disabled(model.running)
            HStack {
                Button("Send") {
                    editingPrompt = false
                    model.run()
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("run")
                .disabled(!model.canSubmit)

                Button("Stop") { model.cancel() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("cancel")
                    .disabled(!model.running || model.cancelling)
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func output(_ title: String, _ text: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption)
            Text(verbatim: text)
                .monospaced()
                .accessibilityIdentifier(id)
        }
    }
}

private struct FamilySetup: Hashable {
    let endpoint: URL
    let modelID: String

    init?(_ url: URL) {
        guard let link = URLComponents(url: url, resolvingAgainstBaseURL: false),
              link.scheme == "clanky", link.host == "setup", link.path.isEmpty,
              link.user == nil, link.password == nil, link.port == nil, link.fragment == nil,
              let items = link.queryItems, items.count == 2,
              let base = items.first(where: { $0.name == "endpoint" })?.value,
              let parts = URLComponents(string: base), parts.scheme == "https",
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let endpoint = parts.url,
              let modelID = items.first(where: { $0.name == "model" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !modelID.isEmpty else { return nil }
        self.endpoint = endpoint
        self.modelID = modelID
    }
}

private final class NoSetupRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct LiveModelSettingsView: View {
    @ObservedObject var model: LiveAgentModel
    @Environment(\.dismiss) private var dismiss
    @StateProperty private var endpoint: String
    @StateProperty private var modelID: String
    @StateProperty private var key = ""
    @StateProperty private var credentialInputID = UUID()
    @StateProperty private var updatingKey = false
    @StateProperty private var pendingTarget: SharingTarget?
    @StateProperty private var showSharingApproval = false
    @StateProperty private var issue: String?

    let invitation: FamilySetup?
    @StateProperty private var checking = false

    init(model: LiveAgentModel, invitation: FamilySetup?) {
        self.invitation = invitation
        self.model = model
        _endpoint = State(initialValue: invitation?.endpoint.absoluteString ?? (model.redirect == nil
                          ? model.settings?.endpoint ?? "https://" : "https://"))
        _modelID = State(initialValue: invitation?.modelID ?? model.settings?.modelID ?? "")
    }

    private var destination: String? { try? LiveAgentModel.canonicalDestination(endpoint) }
    private var sharingTarget: SharingTarget? {
        destination.map { SharingTarget(destination: $0, modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    private var requiresKey: Bool {
        invitation != nil || model.needsCredential || destination != model.settings?.destination
    }
    private var endpointBinding: Binding<String> {
        Binding(get: { endpoint }, set: { updated in
            let next = try? LiveAgentModel.canonicalDestination(updated)
            if next != destination {
                credentialInputID = UUID()
                key = ""
                pendingTarget = nil
            }
            endpoint = updated
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                if let redirect = model.redirect {
                    Section("Model redirect") {
                        if let target = redirect.target {
                            Text(verbatim: target)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("redirect-url")
                        }
                        Text("Enter the new API base URL and an API key. To send the prompt again, tap Send after you save.")
                    }
                }

                if let invitation {
                    Section("Family setup") {
                        Text("Clanky will send your messages and API key to this server.")
                        Text(verbatim: invitation.endpoint.absoluteString)
                        Text(verbatim: invitation.modelID)
                    }
                } else {
                    Section("Model") {
                        TextField("API base URL", text: endpointBinding)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("endpoint")
                        TextField("Model ID", text: $modelID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("model-id")
                    }
                }

                Section {
                    Text("Your API key is a private code that lets Clanky connect. Your provider can give you the server address, model ID and key.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if requiresKey || updatingKey {
                        credentialFields(inputID: credentialInputID)
                    } else {
                        Button("Update API key") { updatingKey = true }
                            .accessibilityIdentifier("update-api-key")
                    }
                } header: {
                    Text("API key")
                }

                Section {
                    NavigationLink("Privacy Policy") { PrivacyPolicyView() }
                        .accessibilityIdentifier("privacy-policy")
                    NavigationLink("Licenses and Source") { LicensesView() }
                        .accessibilityIdentifier("licenses-and-source")
                    if invitation == nil, model.settings?.sharingAllowed == true {
                        Button("Stop sharing with the model") {
                            do {
                                try model.stopSharing()
                                dismiss()
                            } catch {
                                issue = "Could not save your sharing preference. Try again."
                            }
                        }
                        .accessibilityIdentifier("stop-sharing")
                    }
                }

                if model.guestState != .ready {
                    Section("Command environment") {
                        GuestSetupView(model: model)
                    }
                }

                if let issue {
                    Text(verbatim: issue).foregroundStyle(.red)
                        .accessibilityIdentifier("setup-error")
                }
            }
            .disabled(checking)
            .interactiveDismissDisabled(checking)
            .navigationTitle(invitation == nil ? "Model settings" : "Connect to Clanky")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(checking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(invitation == nil ? "Save" : (checking ? "Connecting…" : "Connect")) {
                        requestSave()
                    }
                        .accessibilityIdentifier("save-settings")
                        .disabled(checking || model.guestState != .ready || ((updatingKey || invitation != nil) && key.isEmpty))
                }
            }
            .task(id: checking) {
                if checking, let invitation { await connect(invitation) }
            }
            .alert("Share with this AI server?", isPresented: $showSharingApproval) {
                Button("Allow sharing") {
                    guard let pendingTarget, pendingTarget == sharingTarget else { return }
                    if invitation != nil {
                        checking = true
                    } else {
                        save(approval: pendingTarget)
                    }
                }
                .accessibilityIdentifier("approve-sharing")
                Button("Cancel", role: .cancel) { pendingTarget = nil }
            } message: {
                Text(verbatim: sharingNotice)
            }
        }
    }

    private func credentialFields(inputID: UUID) -> some View {
        let input = Binding(get: { key }, set: { value in
            if credentialInputID == inputID { key = value }
        })
        return Group {
            SecureField("API key", text: input)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                .accessibilityIdentifier("api-key")

            PasteButton(payloadType: String.self) { values in
                if let value = values.first { input.wrappedValue = value }
            }
        }
        .disabled(destination == nil)
        .id(inputID)
    }

    @MainActor private func connect(_ setup: FamilySetup) async {
        defer { checking = false }
        issue = nil
        let session = URLSession(configuration: .ephemeral, delegate: NoSetupRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: setup.endpoint.appendingPathComponent("models"))
        request.timeoutInterval = 12
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        struct Listing: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if [401, 403].contains(http.statusCode) {
                issue = "The server rejected this API key."
                return
            }
            guard http.statusCode == 200,
                  try JSONDecoder().decode(Listing.self, from: data).data.contains(where: { $0.id == setup.modelID }) else {
                issue = "The server did not confirm access to the selected model."
                return
            }
            guard !Task.isCancelled else { return }
            save(approval: pendingTarget)
        } catch {
            issue = setup.endpoint.host?.hasSuffix(".ts.net") == true
                ? "Could not connect. Check that Tailscale is connected to the family network and try again."
                : "Could not check the model. Check your connection and try again."
        }
    }

    private var sharingNotice: String {
        guard let pendingTarget else { return "" }
        let server = pendingTarget.destination
        let warning = server.hasPrefix("http://") ? "\n\nHTTP sends this information without encryption." : ""
        return "\(server)\nModel: \(pendingTarget.modelID)\n\nClanky sends this server your API key, chat, current folder path and command results. Results can include file contents.\n\nThe AI can run commands without asking again. Commands can change workspace files and contact other servers. You can stop sharing in Model settings." + warning
    }

    private func requestSave() {
        issue = nil
        guard let sharingTarget else {
            issue = LiveSettingsError.invalidEndpoint.localizedDescription
            return
        }
        if sharingTarget.modelID.isEmpty {
            issue = LiveSettingsError.missingModel.localizedDescription
            return
        }
        if requiresKey && key.isEmpty {
            issue = LiveSettingsError.missingCredential.localizedDescription
            return
        }
        if invitation != nil || model.settings?.approvedTarget != sharingTarget {
            pendingTarget = sharingTarget
            showSharingApproval = true
        } else {
            save(approval: nil)
        }
    }

    private func save(approval: SharingTarget?) {
        do {
            try model.saveSettings(endpoint: endpoint, modelID: modelID, key: key, approval: approval)
            key = ""
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
        pendingTarget = nil
    }
}

private struct LicensesView: View {
    private static let notices = [
        ("GNU GPL version 3", "OpenMinis-LICENSE"),
        ("GNU GPL version 2", "BusyBox-LICENSE"),
        ("Apache License 2.0", "clnkr-LICENSE"),
        ("Mozilla Public License 2.0", "MPL-2.0"),
        ("iSH", "LICENSE.md"),
        ("iSH on the App Store", "LICENSE.IOS"),
        ("Go and Go mobile", "Go-LICENSE"),
        ("libapps", "libapps-LICENSE"),
        ("libarchive", "libarchive-COPYING"),
        ("Alpine Linux", "Alpine-3.21.0-packages.tsv"),
        ("Bash and its dependencies", "Alpine-Bash-packages.tsv"),
        ("Alpine library notices", "Alpine-LICENSES"),
    ]

    var body: some View {
        List {
            Section {
                Text("Copyright 2026 Brian Cosgrove")
                Text("The GNU General Public License, version 3, covers Clanky combined with iSH and OpenMinis code. Clanky’s original code is also available under the Apache License, version 2.0. Each Alpine Linux package keeps its own license. Clanky comes without warranty.")
                if let archive = Self.resource("Clanky-Source.zip") {
                    ShareLink(item: archive) { Label("Share source code", systemImage: "square.and.arrow.up") }
                        .accessibilityIdentifier("share-source")
                }
                Link("View project on GitHub", destination: URL(string: "https://github.com/cosgroveb/clanky")!)
                    .accessibilityIdentifier("project-source")
            }
            Section("Licenses and notices") {
                ForEach(Self.notices, id: \.1) { title, name in
                    NavigationLink(title) {
                        ScrollView {
                            Text(verbatim: Self.notice(name))
                                .font(.callout)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("license-text")
                                .padding()
                        }
                        .navigationTitle(title)
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
        }
        .navigationTitle("Licenses and Source")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func resource(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "Notices")
    }

    private static func notice(_ name: String) -> String {
        guard let url = resource(name), let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "Could not open this notice. See Guest/Notices on GitHub."
        }
        return text
    }
}

private struct PrivacyPolicyView: View {
    var body: some View {
        List {
            Section("Your AI server") {
                Text("You choose the server that answers your questions. Clanky sends your API key to that server to connect. If you use a family setup link, Clanky checks whether the server offers the selected model after you allow sharing.")
                Text("When you send a message, Clanky sends your conversation, the path to your current folder and command results to the server. Results can include file contents. The server may keep your messages or send them to other AI providers. Ask the server operator how long they keep your data and how to delete it.")
            }
            Section("On your iPhone") {
                Text("Clanky stores your API key in Keychain, your iPhone’s secure storage. It saves the server address, model settings and workspace files on your iPhone. Clanky keeps its local copy of your chat in memory while the app runs.")
                Text("The AI can run commands in Clanky’s Linux workspace without asking again. Commands can change files and contact other servers. Developer Mode shows the commands and their results. Clanky does not use advertising or analytics trackers.")
            }
            Section("Your choices") {
                Text("To prevent new requests, open Model settings and tap Stop sharing with the model. This keeps your settings and files. To restart sharing, save your settings and confirm the server.")
                Text("Delete the app to remove its local files. Revoke the API key with its issuer to disable access. Contact the server operator to delete data already sent.")
            }
        }
        .navigationTitle("Privacy Policy")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct GuestSetupView: View {
    @ObservedObject var model: LiveAgentModel

    var body: some View {
        switch model.guestState {
        case .idle, .preparing:
            ProgressView("Preparing the Linux environment")
        case .needsBash:
            Text("Bash is required to run commands.")
            if model.canInstallBash {
                Button("Install Bash") { prepare(install: true) }
            }
        case .failed(let message):
            Text(verbatim: message)
            Button("Retry setup") {
                prepare(install: false)
            }
        case .restartRequired:
            Text("Restart the app to run commands again.")
        case .ready:
            EmptyView()
        }
    }

    private func prepare(install: Bool) {
        Task { await model.prepareGuest(installBash: install) }
    }
}
