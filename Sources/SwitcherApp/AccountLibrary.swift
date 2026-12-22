import Foundation
import SwitcherCore

struct LibrarySelection {
    let items: [CleanupItem]

    init(rows: [CleanupItem], keys: Set<String>) {
        items = rows.filter { keys.contains($0.archiveKey) }
    }

    var canArchive: Bool { !items.isEmpty && !items.contains(where: \.protected) }
    var canReview: Bool { !items.isEmpty && items.allSatisfy(\.canRemove) }
}

enum LibrarySection: Hashable {
    case all, favorites, attention, missing, duplicates, archived, idle, tool(ToolID), group(String)

    var title: String {
        switch self {
        case .all: L.t("All Accounts", "所有账号")
        case .favorites: L.t("Favorites", "收藏")
        case .attention: L.t("Needs Attention", "需要处理")
        case .missing: L.t("Needs Sign-in", "需要登录")
        case .duplicates: L.t("Duplicate CLI", "重复终端账号")
        case .archived: L.t("Archived", "已归档")
        case .idle: L.t("Not chosen in 30d", "30 天未选用")
        case .tool(let tool): tool.displayName
        case .group(let name): name
        }
    }

    var symbol: String {
        switch self {
        case .all: "person.2"
        case .favorites: "star"
        case .attention: "exclamationmark.circle"
        case .missing: "person.crop.circle.badge.questionmark"
        case .duplicates: "square.on.square"
        case .archived: "archivebox"
        case .idle: "clock"
        case .tool(let tool): tool.symbol
        case .group: "folder"
        }
    }
}

enum AccountHealth {
    case ready, missing, expired, uncertain, exhausted, readFailed, rateLimited, interrupted

    var title: String {
        switch self {
        case .ready: L.t("Ready", "可用")
        case .missing: L.t("Needs sign-in", "需要登录")
        case .expired: L.t("Sign-in expired", "登录已失效")
        case .uncertain: L.t("May have expired", "可能已过期")
        case .exhausted: L.t("Quota exhausted", "额度已用完")
        case .readFailed: L.t("Quota unavailable", "额度读取失败")
        case .rateLimited: L.t("Rate limited", "读取受限")
        case .interrupted: L.t("Switch interrupted", "切换中断")
        }
    }
}

extension CLIRow {
    var libraryKey: String? { isDefault ? "default/\(kind.rawValue)" : cleanupIdentity?.archiveKey }
    var actionKey: String { archiveKey + "/" + (credentialFingerprint ?? accountKey ?? "") }
}

extension CleanupItem {
    var libraryKey: String? {
        switch target {
        case .desktop: archiveKey
        case .terminal(let row): row.libraryKey
        }
    }

    var tool: ToolID {
        switch target {
        case .desktop(let p, _): p == .claude ? .claude : .antigravity
        case .terminal(let row):
            switch row.kind {
            case .claude: .claudeCode
            case .codex: .codex
            case .agy: .agy
            }
        }
    }

    var current: Bool {
        switch target {
        case .desktop(_, let row): row.isCurrent
        case .terminal(let row): row.isActive
        }
    }

    var health: AccountHealth {
        switch target {
        case .desktop(_, let row):
            if protected && !current { return .interrupted }
            if needsLogin { return .missing }
            if possiblyExpired { return .uncertain }
            if row.quota?.problem != nil { return .readFailed }
            if row.quota?.status() == .out { return .exhausted }
            if let usage = row.usage, !usage.isStale(), max(usage.fiveHour ?? 0, usage.weekly ?? 0) >= 100 { return .exhausted }
        case .terminal(let row):
            if needsLogin || row.quotaError == .signedOut { return .missing }
            if row.quotaError == .signInExpired { return .expired }
            if case .good(let until?) = row.signIn, until <= Date() { return .expired }
            if let error = row.quotaError { return error.isRateLimited ? .rateLimited : .readFailed }
            if row.headroom.status == .out { return .exhausted }
        }
        return .ready
    }
}

extension AppModel {
    func matches(_ item: CleanupItem, section: LibrarySection) -> Bool {
        if archive.contains(item.archiveKey) { return section == .archived }
        switch section {
        case .all: return true
        case .favorites: return item.libraryKey.map(favorites.contains) == true
        case .attention: return item.health != .ready
        case .missing: return item.needsLogin
        case .duplicates: return item.duplicate
        case .archived: return false
        case .idle:
            guard !item.current, let date = item.libraryKey.flatMap({ lastChosen[$0] }) else { return false }
            return Date().timeIntervalSince(date) >= 30 * 86400
        case .tool(let tool): return item.tool == tool
        case .group(let group): return item.libraryKey.flatMap { profileGroups[$0] } == group
        }
    }

    func accounts(in section: LibrarySection, query: String = "", from source: [CleanupItem]? = nil) -> [CleanupItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var pinned = [CleanupItem](), others = [CleanupItem]()
        for item in source ?? cleanupItems where matches(item, section: section) {
            let key = item.libraryKey
            if !text.isEmpty {
                let label = cleanupLabel(item)
                let group = visibleText(key.flatMap { profileGroups[$0] } ?? "")
                guard "\(label.title) \(label.detail) \(group)".localizedCaseInsensitiveContains(text) else { continue }
            }
            if key.map(favorites.contains) == true { pinned.append(item) } else { others.append(item) }
        }
        return pinned + others
    }
}
