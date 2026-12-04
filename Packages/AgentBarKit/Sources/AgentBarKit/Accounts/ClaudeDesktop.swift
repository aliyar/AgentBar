import CommonCrypto
import Foundation
import LocalAuthentication
import Security

/// Claude's desktop app and the claude.ai session it keeps, for the people who use Claude
/// there and seldom or never in Claude Code.
///
/// The app is Electron: it keeps its cookies in Chromium's SQLite store, each value
/// encrypted with a key that lives in the login Keychain as "Claude Safe Storage". That
/// item belongs to Claude, so reading it is a question macOS puts to the person once
/// ("Always Allow" answers it for good). The app asks it only when the person presses
/// Allow in the panel; every other read is made with prompts forbidden and reads "needs
/// access" instead. The cookie and the key are held only for the request they are used for.
///
/// Usage then comes from claude.ai's own usage address, which answers in the same shape as
/// Claude Code's (`ClaudeReader.reading(from:)`). The format is Chromium's and the address
/// claude.ai's; neither is documented, both are CodexBar's too (HEAD `a26ca57`).
public enum ClaudeDesktop {
    public struct Session: Sendable {
        let sessionKey: String
        /// The organization claude.ai last had open, when its cookie says so.
        let organization: String?
    }

    public enum Access: Error, Equatable, Sendable {
        /// The app is not signed in to claude.ai, or is not on this Mac.
        case notSignedIn
        /// Signed in, but the Keychain will not hand over the key without asking.
        case needsPermission
        /// The Keychain refused, or the cookie could not be read.
        case unreadable
    }

    static let safeStorageService = "Claude Safe Storage"
    static let safeStorageAccount = "Claude"

    static func cookieStores(home: URL = HomeDirectory.url) -> [URL] {
        let support = home.appendingPathComponent("Library/Application Support/Claude")
        return [support.appendingPathComponent("Cookies"), support.appendingPathComponent("Network/Cookies")]
    }

    /// Whether the desktop app has signed in to claude.ai here. Reads no secret and asks
    /// nothing: the cookie's row is there or it is not.
    public static func isSignedIn(home: URL = HomeDirectory.url) -> Bool {
        encryptedCookies(home: home) != nil
    }

    /// The claude.ai session, decrypted. `allowPrompt` lets macOS ask for the key.
    public static func session(allowPrompt: Bool, home: URL = HomeDirectory.url) -> Result<Session, Access> {
        guard let cookies = encryptedCookies(home: home) else { return .failure(.notSignedIn) }
        let password: Data
        switch safeStoragePassword(allowPrompt: allowPrompt) {
        case .success(let found): password = found
        case .failure(let access): return .failure(access)
        }
        guard let key = derivedKey(password: password),
              let sessionKey = decrypt(cookies.sessionKey, key: key, hashPrefixed: cookies.version >= 24),
              !sessionKey.isEmpty else { return .failure(.unreadable) }
        let organization = cookies.organization.flatMap { decrypt($0, key: key, hashPrefixed: cookies.version >= 24) }
        return .success(Session(sessionKey: sessionKey, organization: organization.flatMap { $0.isEmpty ? nil : $0 }))
    }

    // MARK: The cookie store

    struct EncryptedCookies {
        let sessionKey: Data
        let organization: Data?
        /// The store's schema version. From 24, each plaintext starts with the SHA-256 of
        /// the cookie's host, which binds the value to the site it was set for.
        let version: Int
    }

    static func encryptedCookies(home: URL) -> EncryptedCookies? {
        for store in cookieStores(home: home) where FileManager.default.fileExists(atPath: store.path) {
            guard let db = SQLiteReader(reading: store) else { continue }
            defer { db.close() }
            let query = "select encrypted_value from cookies where host_key in ('.claude.ai', 'claude.ai') and name = ? order by expires_utc desc limit 1"
            guard let session = db.firstRow(query, arguments: ["sessionKey"])?.first, !session.isEmpty else { continue }
            let organization = db.firstRow(query, arguments: ["lastActiveOrg"])?.first
            let version = db.value(in: "meta", key: "version").flatMap(Int.init) ?? 0
            return EncryptedCookies(sessionKey: session, organization: organization?.isEmpty == false ? organization : nil,
                                    version: version)
        }
        return nil
    }

    // MARK: The key

    /// The Safe Storage password, through the Security framework so that "Always Allow"
    /// trusts AgentBar alone, and not every program that runs `security`.
    static func safeStoragePassword(allowPrompt: Bool) -> Result<Data, Access> {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: safeStorageService,
            kSecAttrAccount as String: safeStorageAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if !allowPrompt {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
            // The context alone still lets a login-Keychain item put up its Allow/Deny
            // prompt; the older "fail rather than ask" does not. Spelled out, since the
            // constants (`kSecUseAuthenticationUI`, `...UIFail`) are deprecated by name.
            query["u_AuthUI"] = "u_AuthUIF"
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, !data.isEmpty else { return .failure(.unreadable) }
            return .success(data)
        case errSecInteractionNotAllowed, errSecAuthFailed:
            return .failure(allowPrompt ? .unreadable : .needsPermission)
        case errSecItemNotFound:
            return .failure(.notSignedIn)
        default:
            // Denied at the prompt (errSecUserCanceled) and the rest: not this time.
            return .failure(allowPrompt ? .unreadable : .needsPermission)
        }
    }

    /// Chromium on macOS: PBKDF2-HMAC-SHA1 of the password, "saltysalt", 1003 rounds, 16 bytes.
    static func derivedKey(password: Data) -> Data? {
        let salt = Array("saltysalt".utf8)
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let status = password.withUnsafeBytes { raw in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), raw.bindMemory(to: CChar.self).baseAddress, password.count,
                                 salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                 &key, key.count)
        }
        return status == kCCSuccess ? Data(key) : nil
    }

    /// A "v10" value: AES-128-CBC with an IV of sixteen spaces, PKCS#7 padded.
    static func decrypt(_ value: Data, key: Data, hashPrefixed: Bool) -> String? {
        guard value.count > 3, value.prefix(3) == Data("v10".utf8) else { return nil }
        let cipher = value.dropFirst(3)
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var plain = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        var written = 0
        let status = key.withUnsafeBytes { keyBytes in
            cipher.withUnsafeBytes { cipherBytes in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress, key.count, iv, cipherBytes.baseAddress, cipher.count,
                        &plain, plain.count, &written)
            }
        }
        guard status == kCCSuccess else { return nil }
        var bytes = plain.prefix(written)
        if hashPrefixed {
            guard bytes.count >= 32 else { return nil }
            bytes = bytes.dropFirst(32)
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    // MARK: claude.ai

    /// The trailing slash matters: the addresses below are resolved against it.
    static let base = URL(string: "https://claude.ai/api/")!

    /// The usage request for the session's organization; the organization is looked up
    /// when the cookie did not name it.
    static func usageRequest(for session: Session, using urlSession: URLSession) async -> URLRequest? {
        var organization = session.organization
        if organization == nil {
            organization = await self.organization(for: session, using: urlSession)
        }
        guard let organization,
              let url = URL(string: "organizations/\(organization)/usage?cedar_ember=1", relativeTo: base) else { return nil }
        return request(url, session: session)
    }

    static func request(_ url: URL, session: Session) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("sessionKey=\(session.sessionKey)", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        return request
    }

    /// The organization to read: one that chats, before one that only has API access.
    private static func organization(for session: Session, using urlSession: URLSession) async -> String? {
        struct Organization: Decodable {
            let uuid: String
            let capabilities: [String]?
        }
        guard let url = URL(string: "organizations", relativeTo: base),
              let (data, response) = try? await urlSession.data(for: request(url, session: session)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let organizations = try? JSONDecoder().decode([FailableDecodable<Organization>].self, from: data)
                .compactMap(\.value) else { return nil }
        let chat = organizations.first { ($0.capabilities ?? []).contains("chat") }
        return (chat ?? organizations.first)?.uuid
    }
}
