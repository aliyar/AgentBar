import CommonCrypto
import Foundation
import Testing
@testable import AgentBarKit

/// The two ways the app reaches Claude's account beyond a current Claude Code token: a
/// lapsed token Claude Code is asked to renew, and Claude Desktop's claude.ai session.
@Suite("Claude sign-in")
struct ClaudeSignInTests {
    @Test func theTokenExpiryIsRead() throws {
        let json = #"{"claudeAiOauth":{"accessToken":"t","expiresAt":1796410067818,"subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}"#
        let signIn = try #require(Credentials.claude(in: Data(json.utf8)))
        let expiry = try #require(signIn.expiresAt)
        #expect(abs(expiry.timeIntervalSince1970 - 1796410067.818) < 0.001)
        #expect(!signIn.isExpired(at: expiry.addingTimeInterval(-3600)))
        // A minute's margin: a token about to lapse is not sent.
        #expect(signIn.isExpired(at: expiry.addingTimeInterval(-30)))
        #expect(signIn.isExpired(at: expiry.addingTimeInterval(60)))
        #expect(signIn.plan == "Max 5x")
    }

    @Test func aTokenWithNoExpiryIsNeverCalledLapsed() throws {
        let signIn = try #require(Credentials.claude(in: Data(#"{"claudeAiOauth":{"accessToken":"t"}}"#.utf8)))
        #expect(signIn.expiresAt == nil)
        #expect(!signIn.isExpired(at: .distantFuture))
    }

    @Test func onlyTheProblemsAPersonCanFixOfferAButton() {
        #expect(AccountUsage.Problem.lapsed.action == .renewClaudeCode)
        #expect(AccountUsage.Problem.needsAccess.action == .allowClaudeDesktop)
        #expect(AccountUsage.Problem.unauthorized.action == nil)
        #expect(AccountUsage.Problem.notSignedIn.action == nil)
        #expect(AccountUsage.Problem.rateLimited(retryAfter: nil).action == nil)
    }

    /// A record written before buttons existed still reads, with none.
    @Test func anOlderRecordStillReads() throws {
        let json = #"{"claude":{"problem":"sign in again","schedule":{"refusals":0}}}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = try decoder.decode([Agent: AccountRecord].self, from: Data(json.utf8))
        #expect(records[.claude]?.problem == "sign in again")
        #expect(records[.claude]?.action == nil)
    }

    // MARK: Chromium's cookie encryption, as Claude Desktop stores it

    @Test func aDesktopCookieDecrypts() throws {
        let key = try #require(ClaudeDesktop.derivedKey(password: Data("peanuts".utf8)))
        #expect(key.count == 16)
        let host = Array(repeating: UInt8(7), count: 32)
        // Schema 24 and later: the host's hash, then the value.
        let current = try Self.encrypt(host + Array("sk-ant-sid01-abc".utf8), key: key)
        #expect(ClaudeDesktop.decrypt(current, key: key, hashPrefixed: true) == "sk-ant-sid01-abc")
        // Older stores: the value alone.
        let older = try Self.encrypt(Array("org-uuid".utf8), key: key)
        #expect(ClaudeDesktop.decrypt(older, key: key, hashPrefixed: false) == "org-uuid")
        // Not Chromium's prefix, or the wrong key: nothing, never garbage.
        #expect(ClaudeDesktop.decrypt(Data("v11xxxxxxxxxxxxxxxx".utf8), key: key, hashPrefixed: false) == nil)
        let other = try #require(ClaudeDesktop.derivedKey(password: Data("walnuts".utf8)))
        #expect(ClaudeDesktop.decrypt(current, key: other, hashPrefixed: true) != "sk-ant-sid01-abc")
    }

    /// claude.ai's usage address, under `/api/`: resolved against a base without its
    /// trailing slash, it lost `/api` and claude.ai answered with its web page.
    @Test func theDesktopSessionAsksClaudeAisUsageAddress() async throws {
        let session = ClaudeDesktop.Session(sessionKey: "sk-ant-sid01-x", organization: "org-1")
        let request = try #require(await ClaudeDesktop.usageRequest(for: session, using: .shared))
        #expect(request.url?.absoluteString == "https://claude.ai/api/organizations/org-1/usage?cedar_ember=1")
        #expect(request.value(forHTTPHeaderField: "Cookie") == "sessionKey=sk-ant-sid01-x")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        // Without the inventory question it is the same address, and the same client.
        let plain = try #require(AccountUsage.withoutResetInventory(request, version: "2.1.0"))
        #expect(plain.url?.absoluteString == "https://claude.ai/api/organizations/org-1/usage")
        #expect(plain.value(forHTTPHeaderField: "User-Agent") == nil)
    }

    /// Chromium's "v10" encryption, the inverse of what the app reads.
    static func encrypt(_ plain: [UInt8], key: Data) throws -> Data {
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
        var written = 0
        let status = key.withUnsafeBytes { keyBytes in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    keyBytes.baseAddress, key.count, iv, plain, plain.count, &out, out.count, &written)
        }
        try #require(status == kCCSuccess)
        return Data("v10".utf8) + Data(out.prefix(written))
    }

    // MARK: Finding claude

    @Test func theUsualPlacesAreLookedAtNewestNodeFirst() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        for version in ["v18.2.0", "v24.21.0", "v9.0.0"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".nvm/versions/node/\(version)/bin"),
                                                    withIntermediateDirectories: true)
        }
        let paths = ClaudeCodeRenewal.candidates(home: home).map(\.path)
        #expect(paths.first == home.appendingPathComponent(".local/bin/claude").path)
        let nvm = paths.filter { $0.contains(".nvm") }
        #expect(nvm.map { URL(fileURLWithPath: $0).deletingLastPathComponent().deletingLastPathComponent().lastPathComponent }
                == ["v24.21.0", "v18.2.0", "v9.0.0"])
    }

    /// The renewal never asks the model for more than a word, and never leaves a session
    /// behind for the panel to list as a conversation.
    @Test func theRenewalStaysOutOfSight() throws {
        let prompt = try #require(ClaudeCodeRenewal.attempts.last)
        #expect(prompt.contains("--no-session-persistence"))
        #expect(prompt.contains("haiku"))
        #expect(ClaudeCodeRenewal.attempts.first == ["auth", "status", "--json"])
    }
}
