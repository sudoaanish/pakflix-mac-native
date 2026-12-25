import Foundation
import Security

/// Storage identity is independent of a future release bundle identifier. The old
/// com.pakflix.desktop.session item and Compose plaintext file are never deleted.
enum NativeSessionStorage {
    static var service: String { AppEnvironment.current.keychainService }
    static var account: String { AppEnvironment.current.keychainAccount }
    static func live() -> SessionPersisting { AppEnvironment.current.persistence() }
}

enum AuthenticationState: Equatable {
    case neverAuthenticated, legacyEligible, active, migrated, signedOut, expired, persistenceFailure
}

enum CredentialFailure: LocalizedError {
    case keychain(String, OSStatus), corruptCredential, missingCredential, unreadableLegacy, interruptedSave, journal
    var errorDescription: String? {
        switch self {
        case .keychain(let operation, let status): return "Secure credential storage could not \(operation) (status \(status)). Retry or sign in again."
        case .corruptCredential: return "The saved credential could not be read. Sign in again to replace it."
        case .missingCredential: return "The saved credential is unavailable. Sign in again; legacy credentials will not be imported again."
        case .unreadableLegacy: return "The older saved session could not be read. Retry or sign in again."
        case .interruptedSave: return "A previous sign-in did not finish saving. Sign in again to repair secure storage."
        case .journal: return "The authentication recovery record could not be saved or read. Retry before quitting; sign-out may not be durable."
        }
    }
}

protocol CredentialStore: AnyObject {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func delete() throws
}
protocol KeychainOperations {
    func copy(_ query: [String: Any]) -> (OSStatus, Data?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ entry: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}
struct SystemKeychainOperations: KeychainOperations {
    func copy(_ query: [String: Any]) -> (OSStatus, Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { SecItemUpdate(query as CFDictionary, attributes as CFDictionary) }
    func add(_ entry: [String: Any]) -> OSStatus { SecItemAdd(entry as CFDictionary, nil) }
    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}
final class KeychainCredentialStore: CredentialStore {
    private let operations: KeychainOperations
    private let key: [String: Any]
    init(operations: KeychainOperations = SystemKeychainOperations(), service: String = NativeSessionStorage.service, account: String = NativeSessionStorage.account) {
        self.operations = operations
        // The ad-hoc release uses the classic per-user keychain and its ACLs.
        // Data-protection access groups require a different signing/provisioning policy.
        key = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: false]
    }
    func read() throws -> Data? {
        var query = key; query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = operations.copy(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialFailure.keychain("read", status) }
        guard let data else { throw CredentialFailure.corruptCredential }
        return data
    }
    func write(_ data: Data) throws {
        let attributes: [String: Any] = [kSecValueData as String: data]
        var status = operations.update(key, attributes: attributes)
        if status == errSecItemNotFound {
            var entry = key
            entry[kSecValueData as String] = data
            status = operations.add(entry)
            if status == errSecDuplicateItem { status = operations.update(key, attributes: attributes) }
        }
        guard status == errSecSuccess else { throw CredentialFailure.keychain("save", status) }
    }
    func delete() throws {
        let status = operations.delete(key)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialFailure.keychain("remove", status) }
    }
}

struct SessionJournalRecord: Codable, Equatable {
    enum State: String, Codable { case neverAuthenticated, pendingSave, active, signedOut, expired }
    let version: Int
    let state: State
    init(_ state: State) { self.version = 1; self.state = state }
}
protocol SessionJournal: AnyObject {
    func read() throws -> SessionJournalRecord?
    func write(_ record: SessionJournalRecord) throws
}
final class FileSessionJournal: SessionJournal {
    let url: URL
    init(url: URL) { self.url = url }
    func read() throws -> SessionJournalRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let record = try JSONDecoder().decode(SessionJournalRecord.self, from: Data(contentsOf: url))
            guard record.version == 1 else { throw CredentialFailure.journal }
            return record
        } catch { throw CredentialFailure.journal }
    }
    func write(_ record: SessionJournalRecord) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(record).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { throw CredentialFailure.journal }
    }
}
enum LegacySessionFile {
    static func read(_ url: URL) throws -> Session? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do { return try SessionPersistence.decode(Data(contentsOf: url)) }
        catch { throw CredentialFailure.unreadableLegacy }
    }
}
protocol SessionPersisting: AnyObject {
    var state: AuthenticationState { get }
    func load() throws -> Session?
    func save(_ session: Session) throws
    func signOut() throws
    func expire() throws
}
final class SessionPersistence: SessionPersisting {
    private let credentials: CredentialStore
    private let journal: SessionJournal
    private let legacy: () throws -> Session?
    private(set) var state: AuthenticationState = .neverAuthenticated
    init(credentials: CredentialStore, journal: SessionJournal, legacy: @escaping () throws -> Session?) {
        self.credentials = credentials; self.journal = journal; self.legacy = legacy
    }
    static func decode(_ data: Data) throws -> Session {
        guard let session = try? JSONDecoder().decode(Session.self, from: data),
              !session.accessToken.isEmpty, !session.userId.isEmpty,
              let url = URL(string: session.serverUrl), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { throw CredentialFailure.corruptCredential }
        return session
    }
    func load() throws -> Session? {
        do {
            let record = try journal.read()
            if record?.state == .signedOut { state = .signedOut; return nil }
            if record?.state == .expired { state = .expired; return nil }
            if record?.state == .pendingSave { throw CredentialFailure.interruptedSave }
            // Any error or corrupt payload is an error, never "not found".
            if let data = try credentials.read() {
                let session = try Self.decode(data)
                if record == nil || record?.state == .neverAuthenticated { try journal.write(SessionJournalRecord(.active)) }
                state = .active; return session
            }
            guard record == nil || record?.state == .neverAuthenticated else { throw CredentialFailure.missingCredential }
            guard let session = try legacy() else { state = .neverAuthenticated; return nil }
            state = .legacyEligible
            // A crash between these writes is recovered by reading Keychain above.
            try credentials.write(JSONEncoder().encode(session))
            try journal.write(SessionJournalRecord(.active))
            state = .migrated; return session
        } catch { state = .persistenceFailure; throw error }
    }
    func save(_ session: Session) throws {
        do {
            let data = try JSONEncoder().encode(session); _ = try Self.decode(data)
            let previous: SessionJournalRecord
            do { previous = try journal.read() ?? SessionJournalRecord(.neverAuthenticated) }
            catch {
                // Explicit authenticated replacement can repair a corrupt marker.
                // If credential replacement then fails, remain durably signed out.
                previous = SessionJournalRecord(.signedOut)
            }
            // A failed journal commit must not make a failed login silently
            // become the restored identity on next launch.
            try journal.write(SessionJournalRecord(.pendingSave))
            do { try credentials.write(data) }
            catch { try? journal.write(previous); throw error }
            try journal.write(SessionJournalRecord(.active))
            state = .active
        } catch { state = .persistenceFailure; throw error }
    }
    func signOut() throws {
        do {
            // Durable denial precedes deletion: even a denied delete cannot revive
            // the credential or reimport the retained legacy file at next launch.
            try journal.write(SessionJournalRecord(.signedOut))
            state = .signedOut
            try credentials.delete()
        } catch { state = .persistenceFailure; throw error }
    }
    func expire() throws {
        do { try journal.write(SessionJournalRecord(.expired)); state = .expired }
        catch { state = .persistenceFailure; throw error }
    }
}
