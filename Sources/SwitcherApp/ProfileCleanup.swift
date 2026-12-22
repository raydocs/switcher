import SwiftUI
import SwitcherCore

struct CleanupItem: Identifiable {
    enum Target {
        case desktop(ProviderID, AccountRow)
        case terminal(CLIRow)
    }
    let id: String
    let target: Target
    let app: String
    let status: String
    let needsLogin: Bool
    let protected: Bool
    var duplicate = false

    var archiveKey: String {
        switch target {
        case let .desktop(provider, row): row.slot.archiveKey(provider)
        case let .terminal(row): row.archiveKey
        }
    }

    var canRemove: Bool {
        if case .terminal(let row) = target { return !protected && row.signIn == .out }
        return !protected
    }

    var possiblyExpired: Bool {
        if case .desktop(_, let row) = target { return !row.isCurrent && row.canSwitch && row.probablyExpired }
        return false
    }
}

extension AppModel {
    func cleanupLabel(_ item: CleanupItem) -> (title: String, detail: String) {
        let label = switch item.target {
        case let .desktop(_, row): displayLabel(row.slot)
        case let .terminal(row): displayCLILabel(row)
        }
        return (label.title, [item.app, label.subtitle].compactMap { $0 }.joined(separator: " · "))
    }

    var cleanupItems: [CleanupItem] {
        var result = [CleanupItem]()
        for board in allBoards {
            for row in board.rows {
                let missing = !row.isCurrent && !row.canSwitch
                let status = if row.isCurrent { L.t("Current", "当前使用") }
                    else if board.interrupted { L.t("Switch interrupted", "切换中断") }
                    else if missing { L.t("Needs sign-in", "需要登录") }
                    else if row.probablyExpired { L.t("May have expired", "可能已过期") }
                    else if let date = row.setAsideAt { L.t("Saved ", "保存于 ") + date.formatted(.dateTime.year().month().day().locale(Locale(identifier: L.zh ? "zh_CN" : "en_US"))) }
                    else { L.t("Saved", "已保存") }
                let app = "\(board.provider.displayName) · #\(row.slot.number)"
                result.append(CleanupItem(id: "desktop/\(board.provider.rawValue)/\(row.id)", target: .desktop(board.provider, row),
                    app: app,
                    status: status, needsLogin: missing, protected: board.interrupted || row.isCurrent))
            }
        }
        for board in allCLIBoards where !board.isAbsent {
            let counts = Dictionary(grouping: board.rows.filter {
                !archive.contains($0.archiveKey)
            }.compactMap(\.accountKey).filter { !$0.isEmpty }, by: { $0 })
            for row in board.rows {
                let unavailable = row.cleanupIdentity == nil && !isPreview
                let busy = cliStarting.contains(row.kind) || cliReading.contains(row.kind) || isCLIProfileBusy(row.kind, name: row.name)
                let status = if row.isActive { L.t("Current", "当前使用") }
                    else if row.isDefault { L.t("Default", "默认账号") }
                    else if busy { L.t("Busy", "处理中") }
                    else if row.signIn == .out && !unavailable { L.t("Needs sign-in", "需要登录") }
                    else if unavailable { L.t("Refresh needed", "等待刷新") }
                    else if archive.contains(row.archiveKey) { L.t("Archived", "已归档") }
                    else { L.t("Archive only", "仅可归档") }
                let app = "\(row.kind.displayName) · #\(row.number)"
                result.append(CleanupItem(id: "cli/\(row.id)", target: .terminal(row), app: app, status: status,
                    needsLogin: row.signIn == .out, protected: row.isActive || row.isDefault || busy || unavailable,
                    duplicate: (counts[row.accountKey ?? ""]?.count ?? 0) > 1))
            }
        }
        return result
    }
}

struct ProfileCleanup: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private enum Filter { case all, missing, expired, duplicates, archived }
    @State private var filter = Filter.all
    @State private var selected: [String: CleanupItem] = [:]
    @State private var review = false
    @State private var running = false
    @State private var failures: [CleanupItem]?

    init(model: AppModel, previewReview: Bool? = nil) {
        self.model = model
        if let previewReview {
            let items = model.cleanupItems.filter { !$0.protected && $0.needsLogin }
            _selected = State(initialValue: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
            _review = State(initialValue: previewReview)
        }
    }

    private func visible(_ items: [CleanupItem]) -> [CleanupItem] {
        if let failures { return failures }
        if review { return selected.values.sorted { $0.app.localizedStandardCompare($1.app) == .orderedAscending } }
        return items.filter { item in
            guard model.archive.contains(item.archiveKey) == (filter == .archived) else { return false }
            switch filter {
            case .missing where !item.needsLogin, .expired where !item.possiblyExpired, .duplicates where !item.duplicate: return false
            default: break
            }
            let label = model.cleanupLabel(item)
            return query.isEmpty || "\(label.title) \(label.detail)".localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let items = model.cleanupItems
        let rows = visible(items)
        let archivedCount = items.filter { model.archive.contains($0.archiveKey) }.count
        let restoring = filter == .archived
        VStack(alignment: .leading, spacing: 12) {
            if let failures {
                let count = selected.count - failures.count
                Text(L.t("Removed \(count) · \(failures.count) incomplete", "已移除 \(count) 个，未完成 \(failures.count) 个")).font(.title2.bold())
                if !failures.isEmpty {
                    Text(L.t("Check these accounts individually. They may be busy, changed or still hold credentials.", "请逐个核对下列账号。账号可能正在使用、状态已变，或仍有登录凭据。"))
                }
            } else if review {
                Text(L.t("Remove \(rows.count) accounts?", "移除这 \(rows.count) 个账号？")).font(.title2.bold())
                Text(L.t("Switcher forgets saved desktop sign-ins. Close terminals using selected profiles first. CLI folders and private history move to Trash. Shared files and online accounts stay intact.", "Switcher 会清除桌面账号的已保存登录信息。请先关闭使用所选配置的终端，配置文件夹和独立历史会移到废纸篓。共享文件和线上账号不受影响。"))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L.t("Manage accounts", "整理账号")).font(.title2.bold())
                Picker("", selection: $filter) {
                    Text(L.t("Unarchived", "未归档")).tag(Filter.all)
                    Text(L.t("Needs sign-in", "需要登录")).tag(Filter.missing)
                    Text(L.t("Possibly expired", "可能过期")).tag(Filter.expired)
                    Text(L.t("Duplicate CLI", "重复终端账号")).tag(Filter.duplicates)
                    Text(L.t("Archived · \(archivedCount)", "已归档 · \(archivedCount)")).tag(Filter.archived)
                }
                .pickerStyle(.segmented).labelsHidden()
                .onChange(of: filter) { selected.removeAll(); query = "" }
                TextField(L.t("Search by account or app", "搜索账号或应用"), text: $query).textFieldStyle(.roundedBorder)
                Text(restoring ? L.t("Restore to the menu without changing sign-in. This cannot undo removal.", "恢复到菜单，不改变登录状态。已移除的账号无法在这里恢复。") :
                    L.t("Archive hides profiles from the menu and Next Account. Sign-ins, history and CLI access stay intact.", "归档后，菜单和“下一个账号”会跳过这些账号。登录信息、历史记录和命令行访问保留。"))
                    .foregroundStyle(.secondary).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !rows.isEmpty {
                ScrollView { list(rows) }.frame(height: min(310, CGFloat(rows.count) * 52))
                    .background(.background, in: RoundedRectangle(cornerRadius: 9))
            } else if !review {
                Text(L.t("No matching accounts", "没有符合条件的账号"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 88)
            }
            HStack {
                if !review {
                    Text(L.t("\(selected.count) selected", "已选 \(selected.count) 个")).foregroundStyle(.secondary)
                    Button(L.t("Clear", "清空选择")) { selected.removeAll() }.buttonStyle(.link).disabled(selected.isEmpty)
                }
                Spacer()
                if failures != nil {
                    Button(L.t("Done", "完成")) { dismiss() }.keyboardShortcut(.defaultAction)
                } else if running {
                    ProgressView().controlSize(.small)
                    Text(L.t("Removing…", "正在移除…"))
                } else if review {
                    Button(L.t("Back", "返回")) { review = false }.keyboardShortcut(.cancelAction)
                    Button(L.t("Remove", "确认移除")) {
                        running = true
                        model.cleanUp(rows) { failures = $0; running = false }
                    }.buttonStyle(SoftButtonStyle(kind: .destructive, compact: true)).disabled(model.isBusy)
                } else {
                    Button(L.t("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    if !restoring {
                        Button(L.t("Remove…", "移除…")) { review = true }
                            .disabled(selected.isEmpty || !selected.values.allSatisfy(\.canRemove))
                            .help(L.t("Remove signed-in CLI accounts individually.", "已登录的终端账号请在账号页单独移除。"))
                    }
                    Button(restoring ? L.t("Restore", "恢复") : L.t("Archive", "归档")) {
                        model.setArchived(Array(selected.values), archived: !restoring)
                        selected.removeAll()
                        query = ""
                    }.buttonStyle(SoftButtonStyle(kind: .tinted, compact: true)).disabled(selected.isEmpty || model.isBusy)
                }
            }
        }
        .padding(20).frame(width: 520).interactiveDismissDisabled(running)
        .onChange(of: model.hideEmails) { query = "" }
    }

    private func list(_ rows: [CleanupItem]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { item in
                let label = model.cleanupLabel(item)
                HStack(spacing: 10) {
                    if !review {
                        Toggle(label.title, isOn: Binding(get: { selected[item.id] != nil }, set: { selected[item.id] = $0 ? item : nil }))
                            .labelsHidden().toggleStyle(.checkbox).disabled(filter != .archived && item.protected && selected[item.id] == nil)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label.title).fontWeight(.medium)
                        Text(label.detail).font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1).help("\(label.title) · \(label.detail)")
                    Spacer(minLength: 4)
                    if item.protected && filter != .archived { Image(systemName: "lock.fill").foregroundStyle(.secondary).font(.caption) }
                    Text(item.status).font(.callout).foregroundStyle(item.needsLogin && !item.protected ? Color.orange : .secondary)
                }.padding(.horizontal, 12).frame(height: 51)
                if item.id != rows.last?.id { Divider().padding(.leading, 12) }
            }
        }
    }
}
