import Foundation
import Security

/// Sign-in credentials of one account.
struct StoredSession: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    /// Identifies the account's channel where YouTube distinguishes several per account.
    /// Requests send it back as `X-Goog-Pageid`.
    var pageID: String? = nil

    func isFresh(now: Date) -> Bool {
        now.addingTimeInterval(60) < expiresAt
    }
}

/// Where a client keeps accounts and their sessions.
/// Reads that fail return nothing; writes that fail return `false`.
protocol SessionStore: Sendable {
    func loadAccounts() -> [YouTubeTVAccount]
    func saveAccounts(_ accounts: [YouTubeTVAccount]) -> Bool
    func loadActiveAccountID() -> String?
    func saveActiveAccountID(_ accountID: String?) -> Bool
    func loadSession(accountID: String) -> StoredSession?
    func saveSession(_ session: StoredSession, accountID: String) -> Bool
    func deleteSession(accountID: String)
}

final class InMemorySessionStore: SessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var accounts: [YouTubeTVAccount] = []
    private var activeAccountID: String?
    private var sessions: [String: StoredSession] = [:]

    init() {}

    func loadAccounts() -> [YouTubeTVAccount] {
        lock.withLock { accounts }
    }

    func saveAccounts(_ accounts: [YouTubeTVAccount]) -> Bool {
        lock.withLock { self.accounts = accounts }
        return true
    }

    func loadActiveAccountID() -> String? {
        lock.withLock { activeAccountID }
    }

    func saveActiveAccountID(_ accountID: String?) -> Bool {
        lock.withLock { activeAccountID = accountID }
        return true
    }

    func loadSession(accountID: String) -> StoredSession? {
        lock.withLock { sessions[accountID] }
    }

    func saveSession(_ session: StoredSession, accountID: String) -> Bool {
        lock.withLock { sessions[accountID] = session }
        return true
    }

    func deleteSession(accountID: String) {
        _ = lock.withLock { sessions.removeValue(forKey: accountID) }
    }
}

struct SavedSessionStore: SessionStore {
    let records: any SessionRecords
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(records: any SessionRecords) {
        self.records = records
    }

    func loadAccounts() -> [YouTubeTVAccount] {
        decode([YouTubeTVAccount].self, account: "accounts") ?? []
    }

    func saveAccounts(_ accounts: [YouTubeTVAccount]) -> Bool {
        write(accounts, account: "accounts")
    }

    func loadActiveAccountID() -> String? {
        guard let data = records.read(account: "active_account_id") else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func saveActiveAccountID(_ accountID: String?) -> Bool {
        guard let accountID else {
            records.delete(account: "active_account_id")
            return true
        }
        return records.set(Data(accountID.utf8), account: "active_account_id")
    }

    func loadSession(accountID: String) -> StoredSession? {
        decode(StoredSession.self, account: "session::\(accountID)")
    }

    func saveSession(_ session: StoredSession, accountID: String) -> Bool {
        write(session, account: "session::\(accountID)")
    }

    func deleteSession(accountID: String) {
        records.delete(account: "session::\(accountID)")
    }

    // MARK: - Records

    private func write<T: Encodable>(_ value: T, account: String) -> Bool {
        guard let data = try? encoder.encode(value) else { return false }
        return records.set(data, account: account)
    }

    private func decode<T: Decodable>(_ type: T.Type, account: String) -> T? {
        guard let data = records.read(account: account) else { return nil }
        return try? decoder.decode(type, from: data)
    }
}

protocol SessionRecords: Sendable {
    func set(_ data: Data, account: String) -> Bool
    func read(account: String) -> Data?
    func delete(account: String)
}

/// One file per record, readable only by the user.
struct FileRecords: SessionRecords {
    let directory: URL

    private func file(_ account: String) -> URL {
        directory.appendingPathComponent(account.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? account)
    }

    func set(_ data: Data, account: String) -> Bool {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let new = file(account).appendingPathExtension("new")
        try? manager.removeItem(at: new)
        return manager.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: 0o600])
            && rename(new.path, file(account).path) == 0
    }

    func read(account: String) -> Data? { try? Data(contentsOf: file(account)) }

    func delete(account: String) { try? FileManager.default.removeItem(at: file(account)) }
}

/// Each record is a generic password in the client's service, readable after first unlock and never
/// copied to another device.
struct KeychainRecords: SessionRecords {
    let service: String

    func set(_ data: Data, account: String) -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }
        var addQuery = query
        for (key, value) in attributes { addQuery[key] = value }
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    func read(account: String) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    func delete(account: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
