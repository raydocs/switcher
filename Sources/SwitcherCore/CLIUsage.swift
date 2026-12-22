import Foundation

// What the CLI quota means at a glance: how much room an account has, which account has the most,
// how far a window is from an even pace, and a machine-readable report (`cli usage --json`).
// Everything here is plain arithmetic over readings already in the cache, plus a few `stat`
// calls: no network, no process, no keychain.

/// How much room one account has left in its tightest main window.
public struct CLIHeadroom: Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case ok, low, out, unknown
    }

    public var status: Status
    /// The main window (5-hour, weekly, or Codex's own) closest to its limit, after resets.
    public var tightest: CLIQuotaWindow?
    /// 100 − the tightest window's use. Nil when unknown.
    public var percentLeft: Double?
    /// A model- or feature-scoped window (`week (Opus)`, a second Codex bucket) at 90 % or more.
    public var scopedWarning: CLIQuotaWindow?

    public static let unknown = CLIHeadroom(status: .unknown, tightest: nil, percentLeft: nil, scopedWarning: nil)
}

public enum CLIUsage {
    /// A window this full is `low`.
    public static let lowAt: Double = 80
    public static let scopedWarnAt: Double = 90
    /// A reading older than this is shown with its age and marked stale.
    public static let staleAfter: TimeInterval = 30 * 60

    /// The 5-hour, weekly, and 30-day windows, and Codex's unprefixed ones (`300m`, `30d`, …). Model-scoped windows
    /// (`week (Opus)`) and other Codex/Antigravity buckets (`<name> 5h`, `Claude week`, …) are not main windows.
    public static func isMain(_ w: CLIQuotaWindow) -> Bool {
        if w.label == "5h" || w.label == "week" || w.label == "30d" { return true }
        if w.label.hasSuffix("m"), let m = Int(w.label.dropLast()) { return m > 0 }
        if w.label.hasSuffix("d"), let d = Int(w.label.dropLast()) { return d > 0 }
        return false
    }

    /// How long a window lasts, from its label.
    public static func duration(_ w: CLIQuotaWindow) -> TimeInterval? {
        let trimmed = w.label.trimmingCharacters(in: .whitespaces)
        let last = trimmed.split(separator: " ").last.map(String.init) ?? trimmed
        switch last {
        case "5h": return 5 * 3600
        case "week": return 7 * 86400
        case "30d": return 30 * 86400
        default:
            if trimmed.hasPrefix("week") { return 7 * 86400 }
            if last.hasSuffix("m"), let m = Int(last.dropLast()), m > 0 { return TimeInterval(m) * 60 }
            if last.hasSuffix("d"), let d = Int(last.dropLast()), d > 0 { return TimeInterval(d) * 86400 }
            return nil
        }
    }

    /// A non-main quota window split into its bucket/model name and window suffix.
    public struct ScopeParts: Equatable, Sendable {
        public var name: String
        public var window: String?
        /// True only for Claude's `"week (<model>)"` scoped weekly windows.
        public var isWeeklyModel: Bool

        public init(name: String, window: String?, isWeeklyModel: Bool) {
            self.name = name
            self.window = window
            self.isWeeklyModel = isWeeklyModel
        }
    }

    /// Split a window label into its scope name and trailing main-window token (`"5h"`, `"week"`, `"<N>m"`),
    /// keeping `"week (<model>)"` distinct from unparsed labels without fabricating a weekly window.
    public static func scopeParts(_ label: String) -> ScopeParts {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ScopeParts(name: "", window: nil, isWeeklyModel: false) }
        if trimmed.hasPrefix("week ("), trimmed.hasSuffix(")") {
            let scope = trimmed.dropFirst(6).dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
            return ScopeParts(name: scope.isEmpty ? "scoped" : scope, window: nil, isWeeklyModel: true)
        }
        guard let space = trimmed.lastIndex(of: " ") else {
            return ScopeParts(name: trimmed, window: nil, isWeeklyModel: false)
        }
        let prefix = trimmed[..<space].trimmingCharacters(in: .whitespaces)
        let suffix = String(trimmed[trimmed.index(after: space)...])
        guard !prefix.isEmpty, isMain(CLIQuotaWindow(label: suffix, usedPercent: 0, resetsAt: nil)) else {
            return ScopeParts(name: trimmed, window: nil, isWeeklyModel: false)
        }
        return ScopeParts(name: prefix, window: suffix, isWeeklyModel: false)
    }

    /// The windows as they stand now. A window whose reset time has passed is back to 0 % when
    /// nothing ran since that reset (`lastActivity` for the active account, or `switchedAt` when an
    /// inactive account was last pointed to); otherwise the window is dropped rather than guessed.
    public static func current(_ quota: CLIQuota, now: Date, lastActivity: Date?,
                               isActive: Bool = true, switchedAt: Date? = nil) -> [CLIQuotaWindow] {
        quota.windows.compactMap { current($0, now: now, lastActivity: lastActivity, isActive: isActive, switchedAt: switchedAt) }
    }

    public static func current(_ w: CLIQuotaWindow, now: Date, lastActivity: Date?,
                               isActive: Bool = true, switchedAt: Date? = nil) -> CLIQuotaWindow? {
        guard let reset = w.resetsAt, reset <= now else { return w }
        if !isActive {
            let pointerMovedSinceReset = switchedAt.map { $0 >= reset } ?? false
            if !pointerMovedSinceReset {
                return CLIQuotaWindow(label: w.label, usedPercent: 0, resetsAt: nil)
            }
            if let last = lastActivity, last < reset {
                return CLIQuotaWindow(label: w.label, usedPercent: 0, resetsAt: nil)
            }
            return nil
        }
        guard let last = lastActivity, last < reset else { return nil }
        return CLIQuotaWindow(label: w.label, usedPercent: 0, resetsAt: nil)
    }

    public static func headroom(_ quota: CLIQuota?, signedIn: Bool, now: Date, lastActivity: Date?,
                                isActive: Bool = true, switchedAt: Date? = nil) -> CLIHeadroom {
        guard signedIn, let quota else { return .unknown }
        let windows = current(quota, now: now, lastActivity: lastActivity, isActive: isActive, switchedAt: switchedAt)
        let scoped = windows.filter { !isMain($0) && $0.usedPercent >= scopedWarnAt }.max { $0.usedPercent < $1.usedPercent }
        guard let tight = windows.filter(isMain).max(by: { $0.usedPercent < $1.usedPercent }) else {
            return CLIHeadroom(status: .unknown, tightest: nil, percentLeft: nil, scopedWarning: scoped)
        }
        let status: CLIHeadroom.Status = tight.usedPercent >= 100 ? .out : tight.usedPercent >= lowAt ? .low : .ok
        return CLIHeadroom(status: status, tightest: tight, percentLeft: max(0, 100 - tight.usedPercent), scopedWarning: scoped)
    }

    /// Where use would be now if the window were spent evenly: the share of the window gone by, in
    /// percent. Nil without a reset time or a known length.
    public static func pace(_ w: CLIQuotaWindow, now: Date) -> Double? {
        guard let reset = w.resetsAt, let length = duration(w), reset > now else { return nil }
        let gone = length - reset.timeIntervalSince(now)
        return min(100, max(0, gone / length * 100))
    }

    /// The account with the most room among `candidates` (id, headroom): never an unknown or used-up
    /// one. Ties go to the earlier candidate (list order).
    public static func best<ID>(_ candidates: [(id: ID, headroom: CLIHeadroom)]) -> ID? {
        var pick: (id: ID, left: Double)?
        for c in candidates where c.headroom.status == .ok || c.headroom.status == .low {
            guard let left = c.headroom.percentLeft else { continue }
            if pick == nil || left > pick!.left { pick = (c.id, left) }
        }
        return pick?.id
    }

    public static func pointerChangedAt(_ kind: CLIKind, env: CLIEnv) -> Date? {
        FS.mtime(URL(fileURLWithPath: env.pointer(kind)))
    }

    /// When this CLI last did anything, by the modification time of files it writes on every
    /// prompt or turn. They are shared by every account (links into the default folder), so this
    /// is when any account last ran. Only `stat`s; nothing is read.
    /// Claude: `history.jsonl`. Codex: `history.jsonl` and the newest session file of today and
    /// yesterday (`sessions/YYYY/MM/DD`, local dates). Antigravity CLI: `antigravity-cli/conversations`,
    /// `antigravity-cli/cache/projects.json`, plus `antigravity/conversations` when `default` shares
    /// the login keychain with Antigravity Desktop.
    public static func lastActivity(_ kind: CLIKind, env: CLIEnv, now: Date = Date()) -> Date? {
        let root = env.defaultFolder(kind)
        var dates: [Date] = []
        func collectDirectoryMtimes(_ dir: String) {
            if let d = FS.mtime(URL(fileURLWithPath: dir)) { dates.append(d) }
            if let names = try? FileManager.default.contentsOfDirectory(atPath: dir) {
                for n in names where !n.hasPrefix(".") {
                    if let d = FS.mtime(URL(fileURLWithPath: dir + "/" + n)) { dates.append(d) }
                }
            }
        }
        switch kind {
        case .claude:
            if let d = FS.mtime(URL(fileURLWithPath: root + "/history.jsonl")) { dates.append(d) }
        case .codex:
            if let d = FS.mtime(URL(fileURLWithPath: root + "/history.jsonl")) { dates.append(d) }
            let cal = Calendar.current
            for back in [0, -1] {
                guard let day = cal.date(byAdding: .day, value: back, to: now) else { continue }
                let c = cal.dateComponents([.year, .month, .day], from: day)
                let dir = String(format: "%@/sessions/%04d/%02d/%02d", root, c.year ?? 0, c.month ?? 0, c.day ?? 0)
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
                for n in names where n.hasSuffix(".jsonl") {
                    if let d = FS.mtime(URL(fileURLWithPath: dir + "/" + n)) { dates.append(d) }
                }
            }
        case .agy:
            var folders = [root]
            let active = CLIProfiles(env: env).active(.agy)
            if !active.isDefault { folders.append(active.path) }
            for folder in folders {
                if let d = FS.mtime(URL(fileURLWithPath: folder + "/antigravity-cli/cache/projects.json")) { dates.append(d) }
                collectDirectoryMtimes(folder + "/antigravity-cli/conversations")
            }
            if active.isDefault {
                let marker = root + "/antigravity-cli/cache/antigravity-keyring-unavailable"
                let isolatedCLI = FS.mtime(URL(fileURLWithPath: marker)).map { abs(now.timeIntervalSince($0)) < 3600 } ?? false
                if !isolatedCLI {
                    collectDirectoryMtimes(root + "/antigravity/conversations")
                }
            }
        }
        return dates.max()
    }

    /// Non-expired saved limit-reset passes, else whether `.claude.json` reports an unused reset without breakdown.
    public static func activeResets(_ quota: CLIQuota?, now: Date) -> (passes: [CLIResetPass], hasUnattributedReset: Bool) {
        guard let quota else { return ([], false) }
        let active = (quota.resetPasses ?? []).filter { $0.count > 0 && ($0.expiresAt.map { $0 > now } ?? true) }
        if !active.isEmpty { return (active, false) }
        if quota.resetPasses != nil { return ([], false) }
        return ([], quota.unusedResetValidUntil.map { $0 > now } ?? false)
    }
}

// MARK: - When to read again

/// What the background refresh knows about one account.
public struct CLIRefreshState: Equatable, Sendable {
    public var id: String
    public var isActive: Bool
    public var signedIn: Bool
    /// When the cached reading was taken.
    public var observedAt: Date?
    public var lastAttempt: Date?
    /// Failed reads in a row. A rate limit (HTTP 429) counts as many, so it waits the longest.
    public var failures: Int
    /// Latest window `resetsAt` crossed since `observedAt`, once `resetGrace` has elapsed.
    public var crossedResetAt: Date?

    public init(id: String, isActive: Bool, signedIn: Bool, observedAt: Date?, lastAttempt: Date? = nil, failures: Int = 0, crossedResetAt: Date? = nil) {
        self.id = id
        self.isActive = isActive
        self.signedIn = signedIn
        self.observedAt = observedAt
        self.lastAttempt = lastAttempt
        self.failures = failures
        self.crossedResetAt = crossedResetAt
    }
}

/// Which accounts to read in the background. The rule keeps reads (a request, or a `codex
/// app-server` process) to when the numbers can have changed:
/// - only the active account, and only when this CLI ran since its reading, or the reading is
///   older than `maxAge` (the same account may be used on another computer), or a cached reset passed;
/// - the other accounts only while the active one is low or out (to show where to go), at most
///   every `maxAge` or once after a cached reset passes;
/// - never twice within `minSpacing` unless a reset boundary just passed, and after failures 5 min doubling to an hour.
/// Low Power Mode doubles every interval.
public enum CLIRefreshPlan {
    public static let minSpacing: TimeInterval = 5 * 60
    public static let maxAge: TimeInterval = 30 * 60
    public static let backoffBase: TimeInterval = 5 * 60
    public static let backoffMax: TimeInterval = 60 * 60
    /// Small buffer past `resetsAt` so upstream clock skew does not return pre-reset numbers.
    public static let resetGrace: TimeInterval = 5
    /// The failure count a rate limit sets: its backoff is the maximum.
    public static let rateLimitedFailures = 8

    public static func crossedReset(in quota: CLIQuota?, now: Date) -> Date? {
        guard let quota else { return nil }
        return quota.windows.compactMap(\.resetsAt)
            .filter { quota.observedAt < $0 && $0.addingTimeInterval(resetGrace) <= now }
            .max()
    }

    public static func resetReady(crossedResetAt: Date?, lastAttempt: Date?, now: Date) -> Bool {
        guard let r = crossedResetAt else { return false }
        let readyAt = r.addingTimeInterval(resetGrace)
        guard readyAt <= now else { return false }
        return lastAttempt.map { $0 < readyAt } ?? true
    }

    public static func backoff(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(backoffMax, backoffBase * pow(2, Double(min(failures, 10) - 1)))
    }

    /// Still waiting out the backoff of earlier failures: no automatic read of any kind until then.
    public static func backingOff(lastAttempt: Date?, failures: Int, lowPower: Bool = false, now: Date) -> Bool {
        guard let lastAttempt, failures > 0 else { return false }
        let elapsed = max(0, now.timeIntervalSince(lastAttempt))
        return elapsed < backoff(failures: failures) * (lowPower ? 2 : 1)
    }

    public static func due(_ accounts: [CLIRefreshState], activeStatus: CLIHeadroom.Status, lastActivity: Date?,
                           lowPower: Bool, now: Date) -> [String] {
        let factor: Double = lowPower ? 2 : 1
        return accounts.filter { a in
            guard a.signedIn else { return false }
            if backingOff(lastAttempt: a.lastAttempt, failures: a.failures, lowPower: lowPower, now: now) { return false }
            let crossedReady = resetReady(crossedResetAt: a.crossedResetAt, lastAttempt: a.lastAttempt, now: now)
            if !crossedReady, let last = a.lastAttempt, max(0, now.timeIntervalSince(last)) < minSpacing * factor { return false }
            guard let seen = a.observedAt else { return a.isActive || activeStatus == .low || activeStatus == .out }
            let old = max(0, now.timeIntervalSince(seen)) >= maxAge * factor
            if a.isActive { return crossedReady || old || (lastActivity.map { $0 > seen } ?? false) }
            return (activeStatus == .low || activeStatus == .out) && (crossedReady || old)
        }.map(\.id)
    }
}

// MARK: - Report

/// `switcher cli usage --json`: every account's last reading and what it means now. Versioned;
/// percentages, reset times, plan and the identity `cli list --json` already prints. No tokens.
public struct CLIUsageReport: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public var label: String
        public var usedPercent: Double
        public var resetsAt: Date?
        /// The reset time passed since the reading and nothing ran since: use is back to 0.
        public var resetSinceRead: Bool
        /// Where an even pace would be now, in percent.
        public var pacePercent: Double?
    }

    public struct ResetPass: Codable, Equatable, Sendable {
        public var kind: String
        public var count: Int
        public var expiresAt: Date?
    }

    public struct Account: Codable, Equatable, Sendable {
        public var number: Int
        public var name: String
        public var email: String?
        public var isDefault: Bool
        public var active: Bool
        /// Nil when not checked (`--cached` never asks the keychain).
        public var signedIn: Bool?
        public var plan: String?
        public var source: String?
        public var observedAt: Date?
        public var stale: Bool
        public var error: String?
        public var status: CLIHeadroom.Status
        public var percentLeft: Double?
        public var tightest: String?
        public var scopedWarning: String?
        public var windows: [Window]
        public var resetPasses: [ResetPass]?
        public var holdsUnusedReset: Bool?
    }

    public struct CLI: Codable, Equatable, Sendable {
        public var cli: String
        public var lastActivity: Date?
        /// The name of the account with the most room, if any has room.
        public var best: String?
        public var accounts: [Account]
    }

    public var schema = "switcher.usage.v1"
    public var generatedAt: Date
    public var clis: [CLI]

    /// Built from the cache. `signedIn`: nil to skip the sign-in check (`--cached` never asks the
    /// keychain); file-backed profiles still check their local credential file. `errors`: the newest
    /// failed read per profile id, if any.
    public static func build(profiles: CLIProfiles, kinds: [CLIKind] = CLIKind.allCases, now: Date = Date(),
                             keychain: CLIKeychain? = nil, signedIn: ((CLIProfile) -> Bool)? = nil,
                             errors: [String: String] = [:]) -> CLIUsageReport {
        let cache = CLIQuotaCache(env: profiles.env)
        let snapshot = cache.snapshot()
        let clis = kinds.map { kind -> CLI in
            let activity = CLIUsage.lastActivity(kind, env: profiles.env, now: now)
            let active = profiles.active(kind).path
            let switchedAt = CLIUsage.pointerChangedAt(kind, env: profiles.env)
            var heads: [(id: String, headroom: CLIHeadroom)] = []
            let accounts = profiles.list(kind).enumerated().map { i, p -> Account in
                let identity = profiles.identity(p, keychain: keychain)
                let checked = signedIn?(p)
                let isIn: Bool
                if let checked {
                    isIn = checked
                } else if let keychain {
                    let s = profiles.signIn(p, keychain: keychain)
                    isIn = s.state == .signedIn && (s.refreshExpiresAt.map { $0 > now } ?? true)
                } else {
                    switch p.kind {
                    case .claude:
                        isIn = identity != nil
                    case .codex:
                        isIn = profiles.signIn(p, keychain: MemoryCLIKeychain()).state == .signedIn
                    case .agy:
                        isIn = p.isDefault ? (identity != nil) : (profiles.signIn(p, keychain: MemoryCLIKeychain()).state == .signedIn)
                    }
                }
                let isActive = p.path == active
                let quota: CLIQuota?
                if !isIn { quota = nil }
                else if let key = identity?.accountKey { quota = snapshot.quota(for: p, accountKey: key) }
                else {
                    let fp = keychain.flatMap { profiles.credentialFingerprint(p, keychain: $0) }
                    quota = cache.quota(for: p, accountKey: nil, credentialFingerprint: fp)
                }
                let head = CLIUsage.headroom(quota, signedIn: isIn, now: now, lastActivity: activity, isActive: isActive, switchedAt: switchedAt)
                heads.append((p.name, head))
                let windows = (quota?.windows ?? []).compactMap { read -> Window? in
                    guard let w = CLIUsage.current(read, now: now, lastActivity: activity, isActive: isActive, switchedAt: switchedAt) else { return nil }
                    return Window(label: w.label, usedPercent: w.usedPercent, resetsAt: w.resetsAt,
                                  resetSinceRead: read.resetsAt != nil && w.resetsAt == nil, pacePercent: CLIUsage.pace(w, now: now).map { ($0 * 10).rounded() / 10 })
                }
                let resets = CLIUsage.activeResets(quota, now: now)
                let reportPasses: [ResetPass]? = resets.passes.isEmpty
                    ? nil
                    : resets.passes.map { ResetPass(kind: $0.kind.rawValue, count: $0.count, expiresAt: $0.expiresAt) }
                let holdsReset: Bool? = (!resets.passes.isEmpty || resets.hasUnattributedReset) ? true : nil
                return Account(number: i + 1, name: p.name, email: identity?.email, isDefault: p.isDefault, active: isActive,
                               signedIn: checked, plan: quota?.plan ?? identity?.plan, source: quota?.source,
                               observedAt: quota?.observedAt,
                               stale: quota.map { now.timeIntervalSince($0.observedAt) > CLIUsage.staleAfter } ?? false,
                               error: errors[p.id], status: head.status, percentLeft: head.percentLeft,
                               tightest: head.tightest?.label, scopedWarning: head.scopedWarning?.label, windows: windows,
                               resetPasses: reportPasses, holdsUnusedReset: holdsReset)
            }
            return CLI(cli: kind.rawValue, lastActivity: activity, best: CLIUsage.best(heads), accounts: accounts)
        }
        return CLIUsageReport(generatedAt: now, clis: clis)
    }

    public func json() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        return String(decoding: (try? enc.encode(self)) ?? Data("{}".utf8), as: UTF8.self)
    }
}
