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
        for board in boards {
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
        for board in cliBoards where !board.isAbsent {
            for row in board.rows {
                let unavailable = row.cleanupIdentity == nil && !isPreview
                let busy = cliStarting.contains(row.kind) || cliReading.contains(row.kind) || isCLIProfileBusy(row.kind, name: row.name)
                let status = if row.isActive { L.t("Current", "当前使用") }
                    else if row.isDefault { L.t("Default", "默认账号") }
                    else if busy { L.t("Busy", "处理中") }
                    else if row.signIn == .out && !unavailable { L.t("Needs sign-in", "需要登录") }
                    else { L.t("Remove individually", "请单独移除") }
                let app = "\(row.kind.displayName) · #\(row.number)"
                result.append(CleanupItem(id: "cli/\(row.id)", target: .terminal(row), app: app, status: status,
                    needsLogin: row.signIn == .out, protected: row.isActive || row.isDefault || busy || unavailable || row.signIn != .out))
            }
        }
        return result
    }
}

struct ProfileCleanup: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var missingOnly = false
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

    private var visible: [CleanupItem] {
        if let failures { return failures }
        if review { return selected.values.sorted { $0.app.localizedStandardCompare($1.app) == .orderedAscending } }
        return model.cleanupItems.filter { item in
            let label = model.cleanupLabel(item)
            return (!missingOnly || item.needsLogin) && (query.isEmpty || "\(label.title) \(label.detail)".localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        let rows = visible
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
                HStack {
                    TextField(L.t("Search by account or app", "搜索账号或应用"), text: $query)
                        .textFieldStyle(.roundedBorder)
                    Toggle(L.t("Needs sign-in", "只看需要登录"), isOn: $missingOnly).toggleStyle(.checkbox)
                }
                Text(L.t("Current and default accounts are protected. Remove signed-in CLI accounts individually.", "当前和默认账号受保护。已登录的终端账号请在账号页单独移除。"))
                    .foregroundStyle(.secondary).font(.callout)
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
                    Button(L.t("Review…", "核对清单…")) { review = true }.keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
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
                            .labelsHidden().toggleStyle(.checkbox).disabled(item.protected && selected[item.id] == nil)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label.title).fontWeight(.medium)
                        Text(label.detail).font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1).help("\(label.title) · \(label.detail)")
                    Spacer(minLength: 4)
                    if item.protected { Image(systemName: "lock.fill").foregroundStyle(.secondary).font(.caption) }
                    Text(item.status).font(.callout).foregroundStyle(item.needsLogin && !item.protected ? Color.orange : .secondary)
                }.padding(.horizontal, 12).frame(height: 51)
                if item.id != rows.last?.id { Divider().padding(.leading, 12) }
            }
        }
    }
}
