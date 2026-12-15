import Foundation
import XCTest

final class LiveSettingsTests: XCTestCase {
    private let endpoint = "https://models.example/v1"
    private let httpEndpoint = "http://models.example/v1"
    private let oldKey = "fixture-old-credential"
    private let newKey = "fixture-new-credential"

    func testRotationStagesReplacementAndSelectsNewRevisionOnRelaunch() throws {
        try withStore { store, credentials in
            let original = try save(store, endpoint, key: oldKey)
            let (updated, stagedKey) = try store.save(endpoint: endpoint, modelID: "fixture-model",
                                                      newKey: newKey, approval: nil,
                                                      previous: original) { next, key in
                XCTAssertEqual(try store.load(), original)
                XCTAssertNotEqual(next.credentialRevision, original.credentialRevision)
                XCTAssertEqual(try store.readCredential(for: original), oldKey)
                return key
            }
            XCTAssertEqual(stagedKey, newKey)
            XCTAssertEqual(try store.load(), updated)
            XCTAssertEqual(try store.readCredential(for: updated), newKey)
            XCTAssertEqual(credentials.count, 1)
            XCTAssertFalse(try String(contentsOf: store.file, encoding: .utf8).contains(newKey))
        }
    }

    func testEquivalentDestinationAndModelEditKeepSelectedCredential() throws {
        try withStore { store, credentials in
            let original = try save(store, endpoint, key: oldKey)
            let (updated, stagedKey) = try store.save(endpoint: endpoint + "/", modelID: "another-model",
                                                      newKey: "", approval: SharingTarget(destination: endpoint, modelID: "another-model"),
                                                      previous: original) { _, key in key }
            XCTAssertEqual(updated.modelID, "another-model")
            XCTAssertEqual(updated.destination, original.destination)
            XCTAssertEqual(updated.credentialRevision, original.credentialRevision)
            XCTAssertEqual(stagedKey, oldKey)
            XCTAssertEqual(credentials.count, 1)
        }
    }

    func testDestinationChangeRequiresANewCredentialEvenWithAnExistingKeychainEntry() throws {
        try withStore { store, credentials in
            let original = try save(store, endpoint, key: oldKey)
            let changedEndpoint = "https://models.example/v2"
            try credentials.write(newKey, destination: changedEndpoint, revision: original.credentialRevision)

            XCTAssertThrowsError(try save(store, changedEndpoint, key: "", previous: original)) {
                XCTAssertEqual($0 as? LiveSettingsError, .missingCredential)
            }
            XCTAssertEqual(try store.load(), original)

            let updated = try save(store, changedEndpoint, key: newKey, previous: original)
            XCTAssertEqual(updated.destination, changedEndpoint)
            XCTAssertEqual(try store.readCredential(for: updated), newKey)
        }
    }

    func testChangingModelRequiresNewApproval() throws {
        try withStore { store, _ in
            let original = try save(store, endpoint, key: oldKey)
            XCTAssertThrowsError(try store.save(endpoint: endpoint, modelID: "another-model", newKey: "",
                                                approval: original.approvedTarget, previous: original) { _, _ in }) {
                XCTAssertEqual($0 as? LiveSettingsError, .sharingApprovalRequired)
            }
            XCTAssertEqual(try store.load(), original)
        }
    }

    func testHTTPApprovalIsScopedToTheCanonicalDestination() throws {
        try withStore { store, _ in
            XCTAssertThrowsError(try save(store, httpEndpoint, key: oldKey, approval: endpoint)) {
                XCTAssertEqual($0 as? LiveSettingsError, .sharingApprovalRequired)
            }
            let approved = try save(store, httpEndpoint + "/", key: oldKey, approval: httpEndpoint)
            XCTAssertTrue(approved.allowHTTP)
            let rotated = try save(store, httpEndpoint, key: newKey, previous: approved)
            XCTAssertTrue(rotated.allowHTTP)

            XCTAssertThrowsError(try save(store, "http://models.example:8000/v1", key: oldKey,
                                          approval: httpEndpoint, previous: rotated)) {
                XCTAssertEqual($0 as? LiveSettingsError, .sharingApprovalRequired)
            }
            XCTAssertEqual(try store.load(), rotated)
        }
    }

    func testStagingAndKeychainFailuresKeepPriorSelection() throws {
        try withStore { store, credentials in
            let original = try save(store, endpoint, key: oldKey)

            XCTAssertThrowsError(try save(store, endpoint, key: newKey, previous: original) {
                throw LiveSettingsError.sessionUnavailable
            })
            credentials.failWrites = true
            XCTAssertThrowsError(try save(store, endpoint, key: newKey, previous: original))
            XCTAssertEqual(try store.load(), original)
            XCTAssertEqual(try store.readCredential(for: original), oldKey)
            XCTAssertEqual(credentials.count, 1)
        }
    }

    func testInterruptedSettingsWriteLeavesPriorRevisionSelected() throws {
        try withStore { store, credentials in
            let original = try save(store, endpoint, key: oldKey)

            try credentials.write(newKey, destination: original.destination, revision: UUID())
            XCTAssertEqual(try store.load(), original)
            XCTAssertEqual(try store.readCredential(for: original), oldKey)

            let blocked = LiveSettingsStore(file: store.file.appendingPathComponent("blocked"),
                                            credentials: credentials, canonicalize: store.canonicalize)
            XCTAssertThrowsError(try save(blocked, endpoint, key: newKey, previous: original)) {
                XCTAssertEqual($0 as? LiveSettingsError, .saveFailed)
            }
            XCTAssertEqual(try store.load(), original)
            XCTAssertEqual(try store.readCredential(for: original), oldKey)
            XCTAssertEqual(credentials.count, 2)
        }
    }

    func testLegacySetupAndRevokedSharingNeedApproval() throws {
        try withStore { store, _ in
            var original = try save(store, endpoint, key: oldKey)
            XCTAssertEqual(original.sharingAllowed, true)
            original.sharingAllowed = nil
            try JSONEncoder().encode(original).write(to: store.file)
            XCTAssertNil(try store.load()?.sharingAllowed)
            let paused = try store.stopSharing(original)
            XCTAssertEqual(try store.load()?.sharingAllowed, false)
            XCTAssertEqual(try store.readCredential(for: paused), oldKey)
            for unapproved in [original, paused] {
                XCTAssertThrowsError(try store.save(endpoint: endpoint, modelID: "fixture-model",
                                                    newKey: "", approval: nil, previous: unapproved) { _, _ in
                    XCTFail("Do not start a session before approval.")
                }) {
                    XCTAssertEqual($0 as? LiveSettingsError, .sharingApprovalRequired)
                }
            }
            let resumed = try save(store, endpoint, key: "", previous: paused)
            XCTAssertEqual(resumed.sharingAllowed, true)
            XCTAssertEqual(resumed.credentialRevision, paused.credentialRevision)
        }
    }

    func testRotationDoesNotPersistTheOldCredentialInModelSettings() throws {
        try withStore { store, _ in
            let original = try save(store, endpoint, key: oldKey)
            XCTAssertThrowsError(try store.save(endpoint: endpoint, modelID: oldKey,
                                                newKey: newKey, approval: SharingTarget(destination: endpoint, modelID: oldKey),
                                                previous: original) { _, _ in }) {
                XCTAssertEqual($0 as? LiveSettingsError, .credentialInSettings)
            }
            XCTAssertEqual(try store.load(), original)
            XCTAssertEqual(try store.readCredential(for: original), oldKey)
        }
    }

    private func save(_ store: LiveSettingsStore, _ endpoint: String, key: String,
                      approval: String? = nil, previous: LiveSettings? = nil,
                      stage: () throws -> Void = {}) throws -> LiveSettings {
        let (settings, _) = try store.save(endpoint: endpoint, modelID: "fixture-model",
                                           newKey: key, approval: SharingTarget(destination: approval ?? endpoint,
                                                                                modelID: "fixture-model"),
                                           previous: previous) { _, _ in try stage() }
        return settings
    }

    private func withStore(_ test: (LiveSettingsStore, MemoryCredentials) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let credentials = MemoryCredentials()
        let store = LiveSettingsStore(file: folder.appendingPathComponent("settings.json"),
                                      credentials: credentials) { url in
            url.hasSuffix("/") ? String(url.dropLast()) : url
        }
        XCTAssertNil(try store.load())
        try test(store, credentials)
    }
}

private final class MemoryCredentials: LiveCredentialStore {
    private var entries: [String: String] = [:]
    var count: Int { entries.count }
    var failWrites = false

    func read(destination: String, revision: UUID) throws -> String {
        guard let key = entries[account(destination, revision)] else {
            throw LiveSettingsError.credentialUnavailable
        }
        return key
    }

    func write(_ key: String, destination: String, revision: UUID) throws {
        guard !failWrites else { throw LiveSettingsError.credentialUnavailable }
        entries[account(destination, revision)] = key
    }

    func remove(destination: String, revision: UUID) throws {
        entries.removeValue(forKey: account(destination, revision))
    }

    private func account(_ destination: String, _ revision: UUID) -> String {
        "\(revision.uuidString) \(destination)"
    }
}
