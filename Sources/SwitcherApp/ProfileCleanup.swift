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
    func cleanupLabel(_ item: CleanupItem, includeApp: Bool = true) -> (title: String, detail: String) {
        let label = switch item.target {
        case let .desktop(_, row): displayLabel(row.slot)
        case let .terminal(row): displayCLILabel(row)
        }
        let number = switch item.target {
        case let .desktop(_, row): row.slot.number
        case let .terminal(row): row.number
        }
        return (label.title, [includeApp ? item.app : "#\(number)", label.subtitle].compactMap { $0 }.joined(separator: " · "))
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
    private let close: (() -> Void)?

    init(model: AppModel, reviewing items: [CleanupItem] = [], close: (() -> Void)? = nil, previewReview: Bool? = nil) {
        self.model = model
        self.close = close
        if previewReview != nil || !items.isEmpty {
            let initial = previewReview == nil ? items : model.cleanupItems.filter { !$0.protected && $0.needsLogin }
            _selected = State(initialValue: Dictionary(uniqueKeysWithValues: initial.map { ($0.id, $0) }))
            _review = State(initialValue: previewReview ?? true)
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
                HStack(spacing: 8) {
                    Text(L.t("Manage accounts", "整理账号")).font(.title2.bold())
                    Text("\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField(L.t("Account or app", "搜索账号或应用"), text: $query).textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(L.t("Clear search", "清除搜索"))
                        }
                    }
                    .padding(.horizontal, 9).frame(width: 208, height: 28)
                    .background(Fill.card, in: RoundedRectangle(cornerRadius: Metrics.radius))
                }
                Picker(L.t("Filter accounts", "筛选账号"), selection: $filter) {
                    Text(L.t("Unarchived", "未归档")).tag(Filter.all)
                    Text(L.t("Needs sign-in", "需要登录")).tag(Filter.missing)
                    Text(L.t("May be expired", "可能过期")).tag(Filter.expired)
                    Text(L.t("Duplicate CLI", "重复终端账号")).tag(Filter.duplicates)
                    Text(L.t("Archived · \(archivedCount)", "已归档 · \(archivedCount)")).tag(Filter.archived)
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                .onChange(of: filter) { selected.removeAll(); query = "" }
            }
            Group {
                if !rows.isEmpty {
                    ScrollView { list(rows) }.scrollBounceBehavior(.basedOnSize)
                        .id(review)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: review ? "checkmark.circle" : (restoring && query.isEmpty ? "archivebox" : "magnifyingglass"))
                            .font(.system(size: 28)).foregroundStyle(review ? Color.green : .secondary)
                        Text(review ? L.t("Removal complete", "移除完成") : (restoring && query.isEmpty ? L.t("No archived accounts", "还没有归档账号") : L.t("No matching accounts", "没有符合条件的账号")))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Fill.track, lineWidth: 0.5).allowsHitTesting(false) }
            if !review {
                Label(restoring ? L.t("Restore returns accounts to the menu. It can’t undo removal.", "恢复后账号会重新出现在菜单中。已移除的账号无法恢复。") :
                    L.t("Archive skips these accounts in the menu and Next Account. Sign-ins, history and CLI access stay intact.", "归档后，菜单和“下一个账号”会跳过这些账号。登录信息、历史和命令行访问保留。"), systemImage: restoring ? "arrow.uturn.backward" : "archivebox")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if !review {
                    Text(L.t("\(selected.count) selected", "已选 \(selected.count) 个")).foregroundStyle(.secondary)
                    if !selected.isEmpty {
                        Button(L.t("Clear", "清空选择")) { selected.removeAll() }.buttonStyle(.link)
                    }
                }
                Spacer()
                if failures != nil {
                    Button(L.t("Done", "完成")) { if let close { close() } else { dismiss() } }.keyboardShortcut(.defaultAction)
                } else if running {
                    ProgressView().controlSize(.small)
                    Text(L.t("Removing…", "正在移除…"))
                } else if review {
                    Button(close != nil ? L.t("Cancel", "取消") : L.t("Back", "返回")) {
                        if let close { close() } else { review = false }
                    }.keyboardShortcut(.cancelAction)
                    Button(L.t("Remove", "确认移除")) {
                        running = true
                        model.cleanUp(rows) { failures = $0; running = false }
                    }.buttonStyle(SoftButtonStyle(kind: .destructive, compact: true)).disabled(model.isBusy)
                } else {
                    Button(L.t("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    if !restoring {
                        Button { review = true } label: { Label(L.t("Remove…", "移除…"), systemImage: "trash") }
                            .disabled(selected.isEmpty || !selected.values.allSatisfy(\.canRemove))
                            .help(L.t("Remove signed-in CLI accounts individually.", "已登录的终端账号请在账号页单独移除。"))
                    }
                    Button(restoring ? L.t("Restore", "恢复") : L.t("Archive", "归档")) {
                        model.setArchived(Array(selected.values), archived: !restoring)
                        selected.removeAll()
                        query = ""
                    }.buttonStyle(SoftButtonStyle(kind: .tinted, compact: true)).disabled(selected.isEmpty || model.isBusy)
                }
            }.frame(height: Metrics.control)
        }
        .padding(Metrics.settingsPad).frame(width: Metrics.settingsWidth, height: 520).interactiveDismissDisabled(running)
        .onChange(of: model.hideEmails) { query = "" }
    }

    private func list(_ rows: [CleanupItem]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(rows) { item in
                let label = model.cleanupLabel(item)
                let checked = selected[item.id] != nil
                let locked = filter != .archived && item.protected
                let content = HStack(spacing: 10) {
                    Avatar(label: label.title, seed: item.id)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label.title).fontWeight(.medium)
                        Text(label.detail).font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.middle).help("\(label.title) · \(label.detail)")
                    Spacer(minLength: 4)
                    Text(item.status).font(.callout).foregroundStyle(item.needsLogin && !locked ? Color.orange : .secondary).fixedSize()
                }.frame(height: 51).contentShape(Rectangle())
                Group {
                    if review {
                        content
                    } else if locked && !checked {
                        HStack(spacing: 10) {
                            Image(systemName: "lock.fill").frame(width: 16).foregroundStyle(.secondary)
                            content
                        }
                    } else {
                        Toggle(isOn: Binding(get: { selected[item.id] != nil }, set: { selected[item.id] = $0 ? item : nil })) {
                            content.padding(.leading, 5).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                        }.toggleStyle(.checkbox)
                    }
                }
                .padding(.horizontal, Metrics.cardPad)
                .background(checked && !review ? Fill.tint : .clear)
                .overlay(alignment: .bottom) {
                    if item.id != rows.last?.id { Divider().padding(.leading, review ? 50 : 74) }
                }
            }
        }
    }
}
