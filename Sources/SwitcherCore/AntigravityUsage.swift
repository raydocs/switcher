import Foundation

/// One Antigravity quota pool, as Google's Cloud Code service reports it.
public struct QuotaBucket: Codable, Equatable, Sendable, Identifiable {
    public enum Pool: String, Codable, CaseIterable, Sendable {
        case gemini5h, geminiWeekly, argonWeekly, claude5h, claudeWeekly

        /// Window length in seconds (5 hours or 7 days).
        public var duration: TimeInterval {
            switch self {
            case .gemini5h, .claude5h: 5 * 3600
            case .geminiWeekly, .claudeWeekly, .argonWeekly: 7 * 86400
            }
        }

        public var isWeekly: Bool {
            switch self {
            case .geminiWeekly, .claudeWeekly, .argonWeekly: true
            case .gemini5h, .claude5h: false
            }
        }

        public var isCore: Bool { self != .argonWeekly }
    }

    public var pool: Pool
    /// Percent used, 0–100.
    public var used: Int
    public var resetsAt: Date?

    public var id: Pool { pool }

    public init(pool: Pool, used: Int, resetsAt: Date? = nil) {
        self.pool = pool
        self.used = used
        self.resetsAt = resetsAt
    }

    /// Even-pace mark (0–100% used) for weekly pools when `resetsAt` is in the future.
    public func pace(now: Date = Date()) -> Double? {
        guard pool.isWeekly, let reset = resetsAt, reset > now else { return nil }
        let length = pool.duration
        let gone = length - reset.timeIntervalSince(now)
        return min(100, max(0, gone / length * 100))
    }
}

public struct AntigravityQuota: Codable, Equatable, Sendable {
    /// "Google AI Pro", "Google AI Ultra", …
    public var plan: String?
    public var buckets: [QuotaBucket]
    public var fetchedAt: Date
    /// Why the last read failed, when it did (the numbers above are then the previous ones).
    public var problem: String?

    public init(plan: String?, buckets: [QuotaBucket], fetchedAt: Date, problem: String? = nil) {
        self.plan = plan
        self.buckets = buckets
        self.fetchedAt = fetchedAt
        self.problem = problem
    }

    public func bucket(_ pool: QuotaBucket.Pool) -> QuotaBucket? { buckets.first { $0.pool == pool } }

    /// The core bucket (Gemini or Claude 5h/weekly) closest to its limit, ignoring windows past reset.
    public func tightest(now: Date = Date()) -> QuotaBucket? {
        let active = buckets.filter { b in
            guard b.pool.isCore else { return false }
            if let reset = b.resetsAt, reset <= now { return false }
            return true
        }
        return active.max { $0.used < $1.used }
    }

    /// Remaining room (0–100) in the tightest active core bucket, or nil when unknown.
    public func percentLeft(now: Date = Date()) -> Int? {
        tightest(now: now).map { max(0, 100 - $0.used) }
    }

    /// Overall headroom status matching `CLIHeadroom.Status` thresholds (80% low, 100% out).
    public func status(now: Date = Date()) -> CLIHeadroom.Status {
        guard let tight = tightest(now: now) else { return .unknown }
        if tight.used >= 100 { return .out }
        if Double(tight.used) >= CLIUsage.lowAt { return .low }
        return .ok
    }

    /// The account with the most remaining room among `candidates`, skipping unknown or exhausted accounts.
    public static func bestAccount<ID>(_ candidates: [(id: ID, quota: AntigravityQuota?)], now: Date = Date()) -> ID? {
        var pick: (id: ID, left: Int)?
        for c in candidates {
            guard let quota = c.quota else { continue }
            let st = quota.status(now: now)
            guard (st == .ok || st == .low), let left = quota.percentLeft(now: now) else { continue }
            if pick == nil || left > pick!.left { pick = (c.id, left) }
        }
        return pick?.id
    }

    /// Reconciles windows whose `resetsAt` has already passed: resets idle/saved accounts to `0%`,
    /// while dropping passed buckets on a running current account until Google is polled again.
    public func current(now: Date, activeInRunningApp: Bool) -> AntigravityQuota {
        var out = self
        out.buckets = buckets.compactMap { b in
            guard let reset = b.resetsAt, reset <= now else { return b }
            return activeInRunningApp ? nil : QuotaBucket(pool: b.pool, used: 0, resetsAt: nil)
        }
        return out
    }

    public func asCLIQuota() -> CLIQuota? {
        guard problem == nil, !buckets.isEmpty else { return nil }
        let windows = buckets.map { CLIQuotaWindow(label: AgyCLIQuota.windowLabel($0.pool), usedPercent: Double($0.used), resetsAt: $0.resetsAt) }
        return CLIQuota(windows: windows, source: "google cloud code", observedAt: fetchedAt, plan: plan)
    }

    public static func fromCLIQuota(_ quota: CLIQuota) -> AntigravityQuota? {
        let buckets: [QuotaBucket] = quota.windows.compactMap { w in
            guard let pool = AgyCLIQuota.bucketPool(w.label) else { return nil }
            return QuotaBucket(pool: pool, used: Int(w.usedPercent.rounded()), resetsAt: w.resetsAt)
        }
        guard !buckets.isEmpty else { return nil }
        return AntigravityQuota(plan: quota.plan, buckets: buckets, fetchedAt: quota.observedAt, problem: nil)
    }
}

/// Reads each Antigravity account's quota the way the Antigravity app does (`loadCodeAssist`, then
/// `retrieveUserQuotaSummary`), with that account's own Google sign-in.
///
/// The tokens come from the keychain items Switcher already keeps: the live one Antigravity uses and
/// the copies of accounts set aside. An expired access token is renewed with the refresh token, in
/// memory only. Google does not rotate refresh tokens on renewal, so reading never disturbs a saved
/// sign-in. Tokens go only to Google; results are cached in `<state>/antigravity-usage.json`.
/// Approach after openusage (robinebers/openusage).
public final class AntigravityUsage: @unchecked Sendable {
    public typealias Send = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    /// The Google OAuth "installed application" client Antigravity ships with. Google does not treat an
    /// installed app's secret as confidential, and the refresh grant needs it.
    static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    static let clientSecret = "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"
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    // agy 1.5+ and Antigravity Desktop use daily-cloudcode-pa for Gemini quota tracking;
    // cloudcode-pa stays as fallback when daily is unreachable or omits pools.
    static let bases = ["https://daily-cloudcode-pa.googleapis.com", "https://cloudcode-pa.googleapis.com"]
    static let fallbackAgyVersion = "1.5.9"
    static func cliUserAgent(version: String = fallbackAgyVersion) -> String {
        #if arch(arm64)
        "antigravity/cli/\(version) (aidev_client; os_type=darwin; arch=arm64)"
        #else
        "antigravity/cli/\(version) (aidev_client; os_type=darwin; arch=amd64)"
        #endif
    }
    static let userAgent = cliUserAgent()

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    let env: Env
    let send: Send
    private let lock = NSLock()
    /// Renewed access tokens by account, in memory only.
    private var accessTokens: [String: (token: String, expires: Date)] = [:]
    private var projects: [String: String] = [:]

    static let defaultSend: Send = { request in
        // No disk cache, no cookies, no redirects: a token goes to the Google address it was meant for, and nowhere is it kept.
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    public init(env: Env, send: Send? = nil) {
        self.env = env
        self.send = send ?? Self.defaultSend
    }

    // MARK: Cache

    var cacheURL: URL { env.state.appendingPathComponent("antigravity-usage.json") }

    public func cached() -> [String: AntigravityQuota] {
        guard let data = try? Data(contentsOf: cacheURL) else { return [:] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return (try? dec.decode([String: AntigravityQuota].self, from: data)) ?? [:]
    }

    func store(_ id: String, _ quota: AntigravityQuota) {
        lock.lock()
        defer { lock.unlock() }
        writeCacheEntry(id, quota)
    }

    private func writeCacheEntry(_ id: String, _ quota: AntigravityQuota) {
        var all = cached()
        all[id] = quota
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(all) { try? FS.atomicWrite(data, to: cacheURL) }
    }

    /// Latest reset timestamp crossed since its reading (with `CLIRefreshPlan.resetGrace` buffer).
    public func crossedReset(now: Date) -> Date? {
        cached().values.compactMap { q in
            q.buckets.compactMap(\.resetsAt)
                .filter { q.fetchedAt < $0 && $0.addingTimeInterval(CLIRefreshPlan.resetGrace) <= now }
                .max()
        }.max()
    }

    /// Backfills an Antigravity Desktop cache entry from a fresher `agy` CLI reading when Desktop already tracks accounts.
    public func syncFromCLI(email: String, quota: CLIQuota) {
        let id = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard id.contains("@"), let converted = AntigravityQuota.fromCLIQuota(quota) else { return }
        let cacheExists = FileManager.default.fileExists(atPath: cacheURL.path)
        let rosterSlots = Roster.load(env).slots(.antigravity)
        guard cacheExists || rosterSlots.contains(where: { $0.account.lowercased() == id }) else { return }
        lock.lock()
        defer { lock.unlock() }
        let existing = cached()
        let key = existing.keys.first(where: { $0.lowercased() == id })
            ?? rosterSlots.first(where: { $0.account.lowercased() == id })?.account
            ?? id
        if let prev = existing[key], prev.fetchedAt >= converted.fetchedAt { return }
        writeCacheEntry(key, converted)
    }

    // MARK: Reading

    /// A keychain value (`go-keyring-base64:<JSON>`) or a file-backed OAuth token JSON
    /// (either `{"token": {...}}` or flat `{"access_token": ..., "refresh_token": ...}`).
    struct Credential {
        var accessToken: String?
        var refreshToken: String?
        var expiry: Date?

        init?(keyring value: String) {
            guard let body = AntigravityFiles.decodeKeyringBody(value.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
            let token = (obj["token"] as? [String: Any]) ?? obj
            let access = (token["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let refresh = (token["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            accessToken = access?.isEmpty == false ? access : nil
            refreshToken = refresh?.isEmpty == false ? refresh : nil
            if let e = token["expiry"] as? String {
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                expiry = f.date(from: e) ?? ISO8601DateFormatter().date(from: e)
            } else if let n = (token["expiry_date"] as? NSNumber)?.doubleValue ?? (token["expiry"] as? NSNumber)?.doubleValue, n > 0 {
                // Google OAuth JS libraries store epoch ms (> 1e12); Go/Python sometimes store epoch seconds.
                expiry = Date(timeIntervalSince1970: n > 1e12 ? n / 1000.0 : n)
            }
            if refreshToken == nil && accessToken == nil { return nil }
        }
    }

    /// Extracts an account email from a file-backed or keyring Antigravity OAuth token payload
    /// (`id_token_email`, or the `email` claim inside an `id_token` JWT).
    public static func extractEmail(fromTokenPayload raw: String) -> String? {
        var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "go-keyring-base64:"
        if body.hasPrefix(prefix) {
            guard let data = Data(base64Encoded: String(body.dropFirst(prefix.count))) else { return nil }
            body = String(decoding: data, as: UTF8.self)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
        let nested = obj["token"] as? [String: Any]
        for candidate in [obj["id_token_email"] as? String, nested?["id_token_email"] as? String, obj["email"] as? String] {
            if let email = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), email.contains("@") {
                return email
            }
        }
        for jwt in [obj["id_token"] as? String, nested?["id_token"] as? String] {
            if let jwt, let email = decodeJWTEmail(jwt) { return email }
        }
        return nil
    }

    private static func decodeJWTEmail(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = claims["email"] as? String, email.contains("@") else { return nil }
        return email
    }

    /// Read `account`'s quota with its keychain value, cache it, and return it. A failure keeps the
    /// previous numbers and says why.
    public func refresh(account id: String, keyring value: String, now: Date = Date()) async -> AntigravityQuota {
        let previous = cached()[id]
        do {
            guard let credential = Credential(keyring: value) else { throw SwitcherError.message(L10n.t("Its saved sign-in can't be read.", "无法读取它保存的登录。")) }
            var token = try await accessToken(id, credential, now: now, forceRenew: false)
            let result: Read
            do {
                result = try await read(id, token: token)
            } catch is Refused {
                // Refused: renew once and try again.
                token = try await accessToken(id, credential, now: now, forceRenew: true)
                do {
                    result = try await read(id, token: token)
                } catch is Refused {
                    throw SwitcherError.message(L10n.t("Google no longer accepts this sign-in. Sign in to it again in Antigravity.", "Google 已不接受这个登录，请在 Antigravity 里重新登录。"))
                }
            }
            let quota = AntigravityQuota(plan: result.plan ?? previous?.plan, buckets: result.buckets, fetchedAt: now, problem: nil)
            store(id, quota)
            return quota
        } catch {
            var quota = previous ?? AntigravityQuota(plan: nil, buckets: [], fetchedAt: now, problem: nil)
            quota.problem = error.localizedDescription
            store(id, quota)
            return quota
        }
    }

    func accessToken(_ id: String, _ c: Credential, now: Date, forceRenew: Bool) async throws -> String {
        if !forceRenew {
            let renewed = lock.withLock { accessTokens[id] }
            if let renewed, renewed.expires > now.addingTimeInterval(60) { return renewed.token }
            if let t = c.accessToken, let e = c.expiry, e > now.addingTimeInterval(60) { return t }
        }
        guard let refresh = c.refreshToken else { throw SwitcherError.message(L10n.t("Sign in to it again in Antigravity.", "请在 Antigravity 里重新登录它。")) }
        var req = URLRequest(url: Self.tokenURL, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = ["client_id": Self.clientID, "client_secret": Self.clientSecret, "refresh_token": refresh, "grant_type": "refresh_token"]
        req.httpBody = Data(form.map { "\($0.key)=\(Self.formEncode($0.value))" }.joined(separator: "&").utf8)
        let (data, response) = try await send(req)
        guard (200..<300).contains(response.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = obj["access_token"] as? String else {
            if response.statusCode == 400 || response.statusCode == 401 {
                throw SwitcherError.message(L10n.t("Google no longer accepts this sign-in. Sign in to it again in Antigravity.", "Google 已不接受这个登录，请在 Antigravity 里重新登录。"))
            }
            throw SwitcherError.message(L10n.t("Google didn't answer (\(response.statusCode)).", "Google 没有响应（\(response.statusCode)）。"))
        }
        let expires = now.addingTimeInterval((obj["expires_in"] as? Double) ?? 3600)
        lock.withLock { accessTokens[id] = (token, expires) }
        return token
    }

    struct Read {
        var plan: String?
        var buckets: [QuotaBucket]
    }

    struct Refused: Error {}

    func read(_ id: String, token: String) async throws -> Read {
        var plan: String?
        var project = lock.withLock { projects[id] }
        if let body = try await post(Self.loadCodeAssistPath, token: token, body: Data(#"{"metadata":{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#.utf8)).data {
            if let reason = Self.parseIneligibleReason(body) {
                throw SwitcherError.message(reason)
            }
            plan = Self.parsePlan(body)
            if let p = Self.parseProject(body) {
                project = p
                lock.withLock { projects[id] = p }
            }
        }
        let payload = try JSONSerialization.data(withJSONObject: project.map { ["project": $0] } ?? [:])
        let quotaResp = try await post(Self.quotaPath, token: token, body: payload, wantComplete: true)
        guard let body = quotaResp.data else {
            if let err = quotaResp.lastError {
                if let msg = err.message, !msg.isEmpty {
                    throw SwitcherError.message(msg)
                }
                throw SwitcherError.message(L10n.t("The quota service answered \(err.status).", "配额服务返回了 \(err.status)。"))
            }
            throw SwitcherError.message(L10n.t("Antigravity's quota is unavailable right now.", "暂时读不到 Antigravity 额度。"))
        }
        return Read(plan: plan, buckets: Self.parseBuckets(body))
    }

    static let loadCodeAssistPath = "/v1internal:loadCodeAssist"
    static let quotaPath = "/v1internal:retrieveUserQuotaSummary"

    /// POST to each base in turn; the first good answer (for the quota, the first with every pool).
    /// A 401 means the token was refused.
    func post(_ path: String, token: String, body: Data, wantComplete: Bool = false) async throws -> (data: Data?, lastError: (status: Int, message: String?)?) {
        var good: Data?
        var lastError: (status: Int, message: String?)?
        for base in Self.bases {
            var req = URLRequest(url: URL(string: base + path)!, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.httpBody = body
            for (k, v) in ["Accept": "application/json", "Content-Type": "application/json", "Authorization": "Bearer \(token)", "User-Agent": Self.userAgent] {
                req.setValue(v, forHTTPHeaderField: k)
            }
            guard let (data, response) = try? await send(req) else { continue }
            if response.statusCode == 401 { throw Refused() }
            guard (200..<300).contains(response.statusCode) else {
                lastError = (response.statusCode, Self.parseErrorMessage(data))
                continue
            }
            if good == nil { good = data }
            if !wantComplete || Self.parseBuckets(data).filter({ $0.pool != .argonWeekly }).count == 4 { return (data, lastError) }
        }
        return (good, lastError)
    }

    // MARK: Parsing

    static let bucketPools: [String: QuotaBucket.Pool] = [
        "gemini-5h": .gemini5h,
        "gemini-weekly": .geminiWeekly,
        "gemini-argon-wtu-weekly": .argonWeekly,
        "3p-5h": .claude5h,
        "3p-weekly": .claudeWeekly,
    ]
    static let argonGroup = "Gemini 4 Argon"

    static func parseBuckets(_ data: Data) -> [QuotaBucket] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let groups = ((obj["response"] as? [String: Any])?["groups"] ?? obj["groups"]) as? [[String: Any]] ?? []
        var out: [QuotaBucket.Pool: QuotaBucket] = [:]
        for g in groups {
            let isArgon = g["displayName"] as? String == argonGroup
            for b in g["buckets"] as? [[String: Any]] ?? [] {
                guard b["disabled"] as? Bool != true else { continue }
                guard let fraction = (b["remainingFraction"] as? NSNumber)?.doubleValue, fraction.isFinite else { continue }
                let pool: QuotaBucket.Pool
                if let id = b["bucketId"] as? String, let p = bucketPools[id] {
                    pool = p
                } else if isArgon, b["window"] as? String == "weekly" {
                    pool = .argonWeekly
                } else {
                    continue
                }
                if out[pool] != nil { continue }
                let clamped = max(0, min(1, fraction))
                let used = Int(((1 - clamped) * 100).rounded())
                // Suppress placeholder resetTime on unused 100% remaining pools.
                let reset = clamped >= 1 ? nil : (b["resetTime"] as? String).flatMap(parseDate)
                out[pool] = QuotaBucket(pool: pool, used: used, resetsAt: reset)
            }
        }
        return QuotaBucket.Pool.allCases.compactMap { out[$0] }
    }

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    private static func trimmed(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    static func parseProject(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let p = trimmed(obj["cloudaicompanionProject"]) { return p }
        if let map = obj["cloudaicompanionProject"] as? [String: Any] {
            return trimmed(map["id"]) ?? trimmed(map["projectId"])
        }
        return nil
    }

    static let paidTiers = [
        "g1-pro-tier": "Google AI Pro",
        "g1-ultra-tier": "Google AI Ultra 20x",
        "g1-ultra-lite-tier": "Google AI Ultra 5x",
        "free-tier": "Free",
    ]

    static func withUltraVariant(_ name: String, tierID: String?) -> String {
        let variant: String
        switch tierID {
        case "g1-ultra-lite-tier": variant = "5x"
        case "g1-ultra-tier": variant = "20x"
        default: return name
        }
        let lower = name.lowercased()
        if !lower.contains("ultra") || lower.contains("5x") || lower.contains("20x") {
            return name
        }
        return "\(name) \(variant)"
    }

    static func parsePlan(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let paid = obj["paidTier"] as? [String: Any], current = obj["currentTier"] as? [String: Any]
        let paidID = trimmed(paid?["id"])
        if let paidName = trimmed(paid?["name"]) {
            return withUltraVariant(paidName, tierID: paidID)
        }
        if let paidID, let plan = paidTiers[paidID] {
            return plan
        }
        let curID = trimmed(current?["id"])
        if curID == "free-tier" { return "Free" }
        if curID == "standard-tier" { return "Paid" }
        if let curName = trimmed(current?["name"]) {
            let lower = curName.lowercased()
            if lower.contains("ultra lite") { return "Google AI Ultra 5x" }
            if lower.contains("ultra") { return withUltraVariant("Google AI Ultra", tierID: curID) }
            if lower.contains("pro") { return "Google AI Pro" }
            return withUltraVariant(curName, tierID: curID)
        }
        if let curID, let plan = paidTiers[curID] {
            return plan
        }
        return nil
    }

    /// Region-lock, age-restriction or license ineligibility reported by `loadCodeAssist`.
    static func parseIneligibleReason(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ineligible = obj["ineligibleTiers"] as? [[String: Any]], !ineligible.isEmpty else { return nil }
        let current = obj["currentTier"] as? [String: Any]
        let paid = obj["paidTier"] as? [String: Any]
        let allowed = obj["allowedTiers"] as? [[String: Any]] ?? []
        let gcpManaged = obj["gcpManaged"] as? Bool == true
        let hasFreeTier = trimmed(current?["id"]) == "free-tier"
            || allowed.contains { trimmed($0["id"]) == "free-tier" }
        if !gcpManaged && !hasFreeTier {
            if let reason = ineligible.lazy
                .filter({ trimmed($0["tierId"]) == "free-tier" })
                .compactMap({ trimmed($0["reasonMessage"]) })
                .first {
                return reason
            }
        }
        if current != nil || paid != nil { return nil }
        return ineligible.lazy.compactMap { trimmed($0["reasonMessage"]) }.first
    }

    static func parseErrorMessage(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? [String: Any],
              let msg = trimmed(err["message"]) else { return nil }
        return String(msg.prefix(200))
    }

    static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
