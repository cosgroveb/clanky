import Foundation
import Security

struct SharingTarget: Equatable {
    let destination: String
    let modelID: String
}

struct LiveSettings: Codable, Equatable {
    let endpoint: String
    let destination: String
    let modelID: String
    let credentialRevision: UUID
    let allowHTTP: Bool
    // Existing installations must approve sharing before their first message.
    var sharingAllowed: Bool?

    var approvedTarget: SharingTarget? {
        sharingAllowed == true ? SharingTarget(destination: destination, modelID: modelID) : nil
    }
}

protocol LiveCredentialStore {
    func read(destination: String, revision: UUID) throws -> String
    func write(_ key: String, destination: String, revision: UUID) throws
    func remove(destination: String, revision: UUID) throws
}

struct LiveKeychain: LiveCredentialStore {
    private let service = "ai.clanky.ios.live-model"

    func read(destination: String, revision: UUID) throws -> String {
        var query = item(destination, revision)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8)
        else { throw LiveSettingsError.credentialUnavailable }
        return key
    }

    func write(_ key: String, destination: String, revision: UUID) throws {
        var query = item(destination, revision)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecValueData as String] = Data(key.utf8)
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
            throw LiveSettingsError.credentialUnavailable
        }
    }

    func remove(destination: String, revision: UUID) throws {
        let status = SecItemDelete(item(destination, revision) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw LiveSettingsError.credentialUnavailable
        }
    }

    private func item(_ destination: String, _ revision: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(revision.uuidString) \(destination)",
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true
        ]
    }
}

enum LiveSettingsError: LocalizedError {
    case invalidEndpoint, missingModel, missingCredential, sharingApprovalRequired
    case credentialInSettings, credentialUnavailable, saveFailed, sessionUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Enter a valid API base URL starting with https:// or http://."
        case .missingModel: "Enter a model ID."
        case .missingCredential: "Enter an API key for this endpoint."
        case .sharingApprovalRequired: "Approve sharing with this server and model before saving."
        case .credentialInSettings: "Enter the API key only in the API key field."
        case .credentialUnavailable: "The API key is unavailable in Keychain."
        case .saveFailed: "Could not save model settings."
        case .sessionUnavailable: "Could not create a model session. Check the endpoint, model ID, and API key."
        }
    }
}

struct LiveSettingsStore {
    let file: URL
    let credentials: any LiveCredentialStore
    let canonicalize: (String) throws -> String

    func load() throws -> LiveSettings? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let settings = try JSONDecoder().decode(LiveSettings.self, from: data)
        guard try canonicalize(settings.endpoint) == settings.destination,
              settings.allowHTTP == settings.destination.hasPrefix("http://") else {
            throw LiveSettingsError.invalidEndpoint
        }
        return settings
    }

    func readCredential(for settings: LiveSettings) throws -> String {
        try credentials.read(destination: settings.destination, revision: settings.credentialRevision)
    }

    func stopSharing(_ settings: LiveSettings) throws -> LiveSettings {
        var paused = settings
        paused.sharingAllowed = false
        try JSONEncoder().encode(paused).write(to: file, options: .atomic)
        return paused
    }

    func save<Session>(
        endpoint: String,
        modelID: String,
        newKey: String,
        approval: SharingTarget?,
        previous: LiveSettings?,
        stage: (LiveSettings, String) throws -> Session
    ) throws -> (LiveSettings, Session) {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = try canonicalize(endpoint)
        guard !modelID.isEmpty else { throw LiveSettingsError.missingModel }

        let usesHTTP = destination.hasPrefix("http://")
        let target = SharingTarget(destination: destination, modelID: modelID)
        guard approval == target || previous?.approvedTarget == target else {
            throw LiveSettingsError.sharingApprovalRequired
        }

        let replacing = !newKey.isEmpty
        let revision: UUID
        let key: String
        if replacing {
            revision = UUID()
            key = newKey
        } else {
            guard let previous, previous.destination == destination else {
                throw LiveSettingsError.missingCredential
            }
            revision = previous.credentialRevision
            key = try readCredential(for: previous)
        }
        guard !key.isEmpty else { throw LiveSettingsError.missingCredential }
        let nonsecretFields = [endpoint, destination, modelID]
        let previousKey = replacing ? previous.flatMap { try? readCredential(for: $0) } : nil
        for credential in [key, previousKey].compactMap({ $0 }) where !credential.isEmpty {
            guard !nonsecretFields.contains(where: { $0.contains(credential) }) else {
                throw LiveSettingsError.credentialInSettings
            }
        }

        let settings = LiveSettings(endpoint: endpoint, destination: destination, modelID: modelID,
                                    credentialRevision: revision, allowHTTP: usesHTTP, sharingAllowed: true)
        let session = try stage(settings, key)
        if replacing {
            try credentials.write(key, destination: destination, revision: revision)
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(settings).write(to: file, options: .atomic)
        } catch {
            if replacing { try? credentials.remove(destination: destination, revision: revision) }
            throw LiveSettingsError.saveFailed
        }
        if replacing, let previous {
            try? credentials.remove(destination: previous.destination, revision: previous.credentialRevision)
        }
        return (settings, session)
    }
}
