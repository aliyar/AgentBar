import Foundation

/// Asks an agent's own account how much of each window is used - the only source that
/// knows about the other machines and the time the agent was not running. One GET per
/// agent, read-only, with the sign-in the agent already keeps on this Mac.
///
/// The endpoints are the ones the agents' own tools and the well-known menu bar apps use
/// (CodexBar, Blume); none is documented, so every accessor is defensive and a shape that
/// is not understood reads as a problem, never a crash.
public enum AccountUsage {
    public enum Problem: Error, Equatable, Sendable {
        case notSignedIn
        case unauthorized
        /// Claude Code's sign-in has lapsed, and running Claude Code did not renew it.
        case lapsed
        /// Claude's desktop app is signed in, and the Keychain wants a yes before its
        /// session can be read.
        case needsAccess
        case offline(String)
        /// 429: asked too often. `retryAfter` is the server's own word on when to ask
        /// again, when it gave one.
        case rateLimited(retryAfter: Date?)
        case badResponse(Int)
        case unreadable

        /// A few words for the panel.
        public var description: String {
            switch self {
            case .notSignedIn: "not signed in"
            case .unauthorized: "sign in again"
            case .lapsed: "sign-in lapsed"
            case .needsAccess: "needs your OK"
            case .offline: "offline"
            case .rateLimited: "asked too often"
            case .badResponse(let code): "no answer (\(code))"
            case .unreadable: "unexpected answer"
            }
        }

        /// What a person can do about it from the panel, when there is something.
        public var action: AccountAction? {
            switch self {
            case .lapsed: .renewClaudeCode
            case .needsAccess: .allowClaudeDesktop
            default: nil
            }
        }
    }

    /// `Retry-After` as a moment: a number of seconds, or an HTTP date. Nil when absent
    /// or unreadable.
    static func retryAfter(_ value: String?, now: Date) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return seconds >= 0 ? now.addingTimeInterval(seconds) : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }

    /// What the account reports, or why it could not be asked.
    ///
    /// `manual` is a person asking (the refresh button, or Renew): Claude Code may then be
    /// run to renew its sign-in however recently that last failed. `allowPrompt` lets
    /// macOS ask for the key to Claude Desktop's session; only the panel's Allow sets it.
    public static func fetch(_ agent: Agent, session: URLSession = .shared, now: Date = .now,
                             manual: Bool = false, allowPrompt: Bool = false) async -> Result<Reading, Problem> {
        if agent == .claude {
            return await claude(session: session, now: now, manual: manual, allowPrompt: allowPrompt)
        }
        guard let request = request(for: agent, now: now) else { return .failure(.notSignedIn) }
        return await answer(agent, to: request, session: session, now: now)
    }

    /// Claude, from whichever sign-in this Mac has: Claude Code's, renewed by Claude Code
    /// when it has lapsed, or else the desktop app's claude.ai session.
    static func claude(session: URLSession, now: Date, manual: Bool, allowPrompt: Bool) async -> Result<Reading, Problem> {
        var code = Credentials.claude()
        if let lapsed = code, lapsed.isExpired(at: now) {
            code = await ClaudeCodeRenewal.renew(manual: manual) ?? lapsed
        }
        if let code, !code.isExpired(at: Date()), let request = request(for: .claude, now: now, claude: code) {
            let result = await answer(.claude, to: request, session: session, now: now, plan: code.plan)
            // A token Claude Code still holds but the account no longer takes: the
            // desktop app's session may still answer.
            if case .failure(.unauthorized) = result, ClaudeDesktop.isSignedIn(),
               case .success(let reading) = await desktop(session: session, now: now, allowPrompt: allowPrompt) {
                return .success(reading)
            }
            return result
        }
        if ClaudeDesktop.isSignedIn() {
            return await desktop(session: session, now: now, allowPrompt: allowPrompt)
        }
        return .failure(code == nil ? .notSignedIn : .lapsed)
    }

    /// Claude through the desktop app's claude.ai session.
    static func desktop(session: URLSession, now: Date, allowPrompt: Bool) async -> Result<Reading, Problem> {
        let signIn: ClaudeDesktop.Session
        switch ClaudeDesktop.session(allowPrompt: allowPrompt) {
        case .success(let found): signIn = found
        case .failure(.notSignedIn): return .failure(.notSignedIn)
        // Refused at the prompt, or not asked yet: either way the next step is the
        // person's, so the panel offers Allow again.
        case .failure(.needsPermission), .failure(.unreadable): return .failure(.needsAccess)
        }
        guard let request = await ClaudeDesktop.usageRequest(for: signIn, using: session) else {
            return .failure(.unauthorized)
        }
        return await answer(.claude, to: request, session: session, now: now)
    }

    /// Sends one usage request and reads its answer.
    static func answer(_ agent: Agent, to request: URLRequest, session: URLSession, now: Date,
                       plan: String? = nil) async -> Result<Reading, Problem> {
        // Asked beside the usage, not after it: a second round trip would double the wait
        // for figures that do not depend on it.
        async let resets = resetCredits(for: agent, session: session, now: now)
        var data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
            // Claude's reset inventory is asked for in the same request. An account that
            // will not answer that question (400, 403) is asked once more without it, so
            // the question never costs the windows; a 401 or 429 is no such refusal.
            if agent == .claude, let code = (response as? HTTPURLResponse)?.statusCode, code == 400 || code == 403,
               let plain = withoutResetInventory(request) {
                (data, response) = try await session.data(for: plain)
            }
        } catch {
            return .failure(.offline(error.localizedDescription))
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 401 || status == 403 { return .failure(.unauthorized) }
        if status == 429 {
            return .failure(.rateLimited(retryAfter: retryAfter(http?.value(forHTTPHeaderField: "Retry-After"), now: now)))
        }
        guard (200..<300).contains(status) else { return .failure(.badResponse(status)) }
        var reading: Reading = switch agent {
        case .claude: ClaudeReader.reading(from: data, now: now)
        case .codex: codexReading(from: data)
        case .cursor: cursorReading(from: data)
        }
        // Claude states no plan in its usage answer; Claude Code's sign-in does.
        if let plan { reading.identity.plan = plan }
        guard !reading.isEmpty else { return .failure(.unreadable) }
        // Codex lists its resets at an address of their own; Claude's came in the answer.
        if let resets = await resets { reading.resetCredits = resets }
        return .success(reading)
    }

    /// Claude's usage address asks for the reset inventory too.
    static let claudeUsageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!

    /// The same request without the inventory question, and with the plainer identity
    /// CodexBar retries with; nil when it had no such question.
    static func withoutResetInventory(_ request: URLRequest, version: String = claudeVersion()) -> URLRequest? {
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.queryItems?.contains(where: { $0.name == "cedar_ember" }) == true else { return nil }
        parts.queryItems = parts.queryItems?.filter { $0.name != "cedar_ember" }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        var plain = request
        plain.url = parts.url
        // claude.ai's own address (the desktop session) is asked as it was; only Claude
        // Code's takes the plainer client name.
        if url.host == claudeUsageURL.host {
            plain.setValue(claudeLegacyUserAgent(version: version), forHTTPHeaderField: "User-Agent")
        }
        return plain
    }

    /// The reset credits, for the one agent whose account lists them. Best effort: a
    /// failure here is no reason to lose the usage that came back beside it, so every
    /// problem reads as nil and the panel keeps the last list it had.
    static func resetCredits(for agent: Agent, session: URLSession, now: Date) async -> ResetCredits? {
        guard agent == .codex, let request = resetCreditsRequest(now: now),
              let answer = try? await session.data(for: request),
              let status = (answer.1 as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return nil }
        return codexResetCredits(from: answer.0)
    }

    static func request(for agent: Agent, now: Date, claude: Credentials.Claude? = nil) -> URLRequest? {
        var request: URLRequest
        switch agent {
        case .claude:
            guard let token = (claude ?? Credentials.claude())?.accessToken else { return nil }
            // Never cached: the answer holds the handles that redeem each limit reset.
            request = URLRequest(url: claudeUsageURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        case .codex:
            guard let codex = codexRequest("https://chatgpt.com/backend-api/wham/usage", now: now) else { return nil }
            request = codex
        case .cursor:
            guard let cookie = Credentials.cursorSessionCookie(now: now) else { return nil }
            request = URLRequest(url: URL(string: "https://cursor.com/api/usage-summary")!)
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        request.setValue(agent == .claude ? claudeUserAgent(version: claudeVersion()) : "AgentBar (macOS)",
                         forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        return request
    }

    /// The Claude Code version to name, when no session file names one. CodexBar's.
    static let fallbackClaudeVersion = "2.1.0"

    static func claudeVersion(root: URL = Agent.claude.defaultURL) -> String {
        ClaudeReader.version(in: root) ?? fallbackClaudeVersion
    }

    /// Claude's usage answer carries the reset inventory only for a client that names
    /// itself the way Claude's own tools do, marked as an outside one. The form is
    /// CodexBar's (HEAD `1f6da9b`), and the one Claude Code status line scripts use.
    static func claudeUserAgent(version: String) -> String {
        "claude-cli/\(version) (external, cli)"
    }

    /// What CodexBar falls back to when the inventory question is refused.
    static func claudeLegacyUserAgent(version: String) -> String {
        "claude-code/\(version)"
    }

    static func resetCreditsRequest(now: Date) -> URLRequest? {
        guard var request = codexRequest("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits", now: now) else { return nil }
        request.setValue("AgentBar (macOS)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        return request
    }

    /// A GET to Codex's account with the sign-in Codex keeps, scoped to its workspace.
    private static func codexRequest(_ address: String, now: Date) -> URLRequest? {
        guard let codex = Credentials.codex(now: now) else { return nil }
        var request = URLRequest(url: URL(string: address)!)
        request.setValue("Bearer \(codex.accessToken)", forHTTPHeaderField: "Authorization")
        if let account = codex.accountID { request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id") }
        return request
    }

    // MARK: Codex - chatgpt.com/backend-api/wham/rate-limit-reset-credits (shape of 11 Sep 2026)

    struct CodexResetCredits: Decodable {
        struct Credit: Decodable {
            let status: String?
            let expires_at: String?
            let granted_at: String?
        }
        let credits: [FailableDecodable<Credit>]
    }

    /// The credits the account calls available. Nil when the answer is not the inventory
    /// at all, so a shape that changed reads as "not answered", not as "none left".
    public static func codexResetCredits(from data: Data) -> ResetCredits? {
        guard let answer = try? JSONDecoder().decode(CodexResetCredits.self, from: data) else { return nil }
        let available = answer.credits.compactMap(\.value).filter { $0.status?.lowercased() == "available" }
        return ResetCredits(credits: available.map {
            ResetCredits.Credit(expiresAt: ISODate.parse($0.expires_at), grantedAt: ISODate.parse($0.granted_at))
        })
    }

    // MARK: Codex - chatgpt.com/backend-api/wham/usage (shape of 3 Sep 2026)

    struct CodexUsage: Decodable {
        struct Window: Decodable {
            let used_percent: Double?
            let limit_window_seconds: Double?
            let reset_at: Double?
        }
        struct RateLimit: Decodable {
            let primary_window: Window?
            let secondary_window: Window?
        }
        /// A limit of its own alongside the plan's windows, named for what it meters:
        /// a model with its own allowance (Codex Spark) has one of these.
        struct AdditionalRateLimit: Decodable {
            let limit_name: String?
            let metered_feature: String?
            let rate_limit: RateLimit?
        }
        struct Credits: Decodable {
            let has_credits: Bool?
            let unlimited: Bool?
            let balance: Flexible<Double>?
        }
        let plan_type: String?
        let rate_limit: RateLimit?
        let credits: Credits?
        let additional_rate_limits: [FailableDecodable<AdditionalRateLimit>]?
    }

    public static func codexReading(from data: Data) -> Reading {
        guard let usage = try? JSONDecoder().decode(CodexUsage.self, from: data) else { return Reading() }
        var limits = windows(of: usage.rate_limit)
        // The named limits sit beside the plan's windows, never in place of them; a
        // malformed one is dropped and its siblings still count.
        for extra in (usage.additional_rate_limits ?? []).compactMap(\.value) {
            let name = (extra.limit_name ?? extra.metered_feature)?.trimmingCharacters(in: .whitespaces)
            guard let name, !name.isEmpty else { continue }
            let short = Prose.limitName(name)
            limits += windows(of: extra.rate_limit).map {
                UsageLimit(agent: .codex, title: "\($0.title) \u{00B7} \(short)", percentUsed: $0.percentUsed,
                           resetsAt: $0.resetsAt, windowLength: $0.windowLength,
                           fullName: short == name ? nil : name)
            }
        }
        return Reading(limits: limits.sortedByWindow(), credits: credits(from: usage.credits),
                       identity: Identity(plan: Reading.planName(usage.plan_type)))
    }

    /// The primary and secondary windows of one limit, named by how long they run and
    /// ordered shortest first - `primary` is not always the shorter of the two.
    private static func windows(of limit: CodexUsage.RateLimit?) -> [UsageLimit] {
        [limit?.primary_window, limit?.secondary_window].compactMap { window -> UsageLimit? in
            guard let window, let used = window.used_percent else { return nil }
            let minutes = window.limit_window_seconds.map { $0 / 60 }
            return UsageLimit(agent: .codex, title: CodexReader.title(minutes: minutes), percentUsed: used,
                              resetsAt: window.reset_at.map { Date(timeIntervalSince1970: $0) },
                              windowLength: window.limit_window_seconds.flatMap { $0 > 0 ? $0 : nil })
        }
    }

    private static func credits(from reported: CodexUsage.Credits?) -> Credits? {
        guard let reported else { return nil }
        let unlimited = reported.unlimited == true
        let balance = reported.balance?.value
        guard unlimited || (balance ?? 0) > 0 else { return nil }
        return Credits(balance: balance, isUnlimited: unlimited)
    }

    // MARK: Cursor - cursor.com/api/usage-summary (shape of 3 Sep 2026)

    struct CursorUsage: Decodable {
        /// Every figure below is in minor units: 2000 is $20.00.
        struct Bucket: Decodable {
            let enabled: Bool?
            let used: Double?
            let limit: Double?
        }
        struct Plan: Decodable {
            let enabled: Bool?
            let used: Double?
            let limit: Double?
            let totalPercentUsed: Double?
            let autoPercentUsed: Double?
            let apiPercentUsed: Double?
        }
        struct Individual: Decodable {
            let plan: Plan?
            let onDemand: Bucket?
            /// The personal cap a team or enterprise member spends against, reported
            /// instead of `plan` on those accounts.
            let overall: Bucket?
        }
        struct Team: Decodable {
            let onDemand: Bucket?
            /// The pool the whole team spends from.
            let pooled: Bucket?
        }
        let billingCycleStart: String?
        let billingCycleEnd: String?
        let membershipType: String?
        let isUnlimited: Bool?
        let individualUsage: Individual?
        let teamUsage: Team?
    }

    public static func cursorReading(from data: Data) -> Reading {
        guard let usage = try? JSONDecoder().decode(CursorUsage.self, from: data) else { return Reading() }
        let start = ISODate.parse(usage.billingCycleStart)
        let end = ISODate.parse(usage.billingCycleEnd)
        let length = zip(start, end).map { $1.timeIntervalSince($0) }
        let plan = Reading.planName(usage.membershipType)

        // An unlimited plan has no ceiling to fill, so a percentage of it would be a
        // number about nothing. The account is still shown - as unlimited.
        if usage.isUnlimited == true {
            return Reading(limits: [], credits: Credits(balance: nil, isUnlimited: true),
                           identity: Identity(plan: plan))
        }

        var limits: [UsageLimit] = []
        if let percent = planPercent(in: usage) {
            limits.append(UsageLimit(agent: .cursor, title: "Monthly", percentUsed: percent,
                                     resetsAt: end, windowLength: length))
        }
        for (title, bucket) in [("On-demand", usage.individualUsage?.onDemand),
                                ("Team on-demand", usage.teamUsage?.onDemand)] {
            guard let bucket, bucket.enabled == true,
                  let used = bucket.used, let limit = bucket.limit, limit > 0 else { continue }
            limits.append(UsageLimit(agent: .cursor, title: title, percentUsed: used / limit * 100,
                                     resetsAt: end, windowLength: length))
        }
        return Reading(limits: limits, identity: Identity(plan: plan))
    }

    /// What the headline monthly bar shows, from whichever figure the account reports.
    ///
    /// Cursor answers differently by plan: an individual gets `plan`, a team member gets
    /// a personal cap under `overall`, and an account with neither spends from the team's
    /// pool. Reading only the first of those left the other two with an empty panel.
    private static func planPercent(in usage: CursorUsage) -> Double? {
        if let plan = usage.individualUsage?.plan, plan.enabled != false {
            if let total = plan.totalPercentUsed { return total }
            // The two lanes are the same window measured apart; their mean is the window.
            if let auto = plan.autoPercentUsed, let api = plan.apiPercentUsed { return (auto + api) / 2 }
            if let lane = plan.apiPercentUsed ?? plan.autoPercentUsed { return lane }
            if let used = plan.used, let limit = plan.limit, limit > 0 { return used / limit * 100 }
        }
        for bucket in [usage.individualUsage?.overall, usage.teamUsage?.pooled] {
            guard let bucket, bucket.enabled != false,
                  let used = bucket.used, let limit = bucket.limit, limit > 0 else { continue }
            return used / limit * 100
        }
        return nil
    }
}

private func zip<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
    guard let a, let b else { return nil }
    return (a, b)
}

/// Something a person can do from the panel about an account that did not answer.
public enum AccountAction: String, Codable, Sendable {
    /// Run Claude Code so it renews its sign-in.
    case renewClaudeCode
    /// Let macOS ask for the key to Claude Desktop's session.
    case allowClaudeDesktop

    public var title: String {
        switch self {
        case .renewClaudeCode: "Renew"
        case .allowClaudeDesktop: "Allow"
        }
    }

    /// What happened and what the button does, for the panel when there are no figures.
    public var explanation: String {
        switch self {
        case .renewClaudeCode:
            "Claude Code's sign-in has lapsed and could not be renewed. Renew runs Claude Code once to renew it; so does running claude in Terminal."
        case .allowClaudeDesktop:
            "Claude's desktop app is signed in. To read its usage, AgentBar needs your OK: press Allow, then Always Allow when macOS asks."
        }
    }
}
