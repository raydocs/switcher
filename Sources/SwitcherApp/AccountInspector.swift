import SwiftUI
import SwitcherCore

extension CleanupItem {
    var usedPercent: Int? {
        switch target {
        case .desktop(_, let row):
            if let quota = row.quota { return quota.tightest()?.used }
            return [row.usage?.fiveHour, row.usage?.weekly].compactMap { $0 }.max()
        case .terminal(let row): return row.headroom.percentLeft.map { Int((100 - $0).rounded()) }
        }
    }

    var folder: CLIProfiles.CleanupIdentity? {
        if case .terminal(let row) = target { return row.cleanupIdentity }
        return nil
    }
}

struct AccountInspector: View {
    let model: AppModel
    let items: [CleanupItem]
    let groups: [String]
    let archived: Bool
    let organize: () -> Void
    let review: () -> Void
    let close: () -> Void
    @State private var draft = ""
    @State private var grouping = false
    @State private var editingAlias = false
    @State private var removing: String?
    @State private var measuring = false
    @State private var measured: String?

    private var pinned: Bool { items.allSatisfy { $0.libraryKey.map(model.favorites.contains) == true } }
    private var protected: Bool { items.contains(where: \.protected) }
    private var singleCLI: CLIRow? {
        guard items.count == 1, case .terminal(let row) = items.first?.target, row.signIn != .out else { return nil }
        return row
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button(action: close) { Image(systemName: "xmark").frame(width: 26, height: 26) }
                    .help(L.t("Close details", "关闭详情")).keyboardShortcut(.cancelAction)
                Text(L.t("Details", "详情")).font(.headline).foregroundStyle(.secondary)
                Spacer()
                Button { model.favorite(items, enabled: !pinned) } label: {
                    Image(systemName: pinned ? "star.fill" : "star").foregroundStyle(pinned ? Color.yellow : .secondary)
                }.help(pinned ? L.t("Unfavorite", "取消收藏") : L.t("Favorite", "收藏"))
                    .disabled(items.contains { $0.libraryKey == nil })
                Menu {
                    ForEach(groups, id: \.self) { name in Button(model.visibleText(name)) { model.organize(items, group: name) } }
                    Button(L.t("New Group…", "新建分组…")) { draft = ""; grouping = true }
                    if items.contains(where: { $0.libraryKey.flatMap { model.profileGroups[$0] } != nil }) {
                        Divider()
                        Button(L.t("Remove from Group", "移出分组")) { model.organize(items, group: "") }
                    }
                } label: { Label(L.t("Group", "分组"), systemImage: "folder") }
                .fixedSize().disabled(items.contains { $0.libraryKey == nil })
            }
            .buttonStyle(LibraryButton())
            .frame(height: 56).padding(.horizontal, 22)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if items.count == 1, let item = items.first {
                        profile(item)
                    } else {
                        batch
                    }
                    storage
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.bottom, 16)
            }
            Divider()
            bottom.padding(16)
        }
        .alert(L.t("New Group", "新建分组"), isPresented: $grouping) {
            TextField(L.t("Group name", "分组名称"), text: $draft)
            Button(L.t("Cancel", "取消"), role: .cancel) {}
            Button(L.t("Create", "创建")) { model.organize(items, group: draft) }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func profile(_ item: CleanupItem) -> some View {
        let label = model.cleanupLabel(item)
        let alias = switch item.target {
        case .desktop(_, let row): row.slot.alias
        case .terminal(let row): row.alias
        }
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ToolMark(tool: item.tool).scaleEffect(1.25).frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(label.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                    Text(label.detail).foregroundStyle(.secondary).font(.callout)
                }.lineLimit(2).truncationMode(.middle)
                Spacer(minLength: 0)
                Button { draft = alias ?? ""; editingAlias = true } label: { Image(systemName: "pencil") }
                    .buttonStyle(.plain).help(L.t("Edit alias", "编辑别名"))
                    .alert(L.t("Edit alias", "编辑别名"), isPresented: $editingAlias) {
                        TextField(L.t("Alias", "别名"), text: $draft)
                        Button(L.t("Cancel", "取消"), role: .cancel) {}
                        Button(L.t("Save", "保存")) {
                            let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !model.isPreview else { return }
                            switch item.target {
                            case .desktop(let p, let row): model.setAlias(p, row.id, value.isEmpty ? nil : value)
                            case .terminal(let row): model.setCLIAlias(row, value.isEmpty ? nil : value)
                            }
                        }
                    }
            }
            if !archived { controls(item) }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent(L.t("Status", "状态")) {
                    let ready = item.health == .ready
                    Label(ready && item.current ? L.t("Active", "使用中") : item.health.title,
                          systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(ready ? Color.green : .orange)
                }
                if let key = item.libraryKey {
                    LabeledContent(L.t("Group", "分组"), value: model.visibleText(model.profileGroups[key] ?? L.t("Ungrouped", "未分组")))
                    LabeledContent(L.t("Last chosen here", "上次在此选用"), value: model.lastChosen[key].map { L.ago($0) } ?? L.t("Not recorded", "暂无记录"))
                }
                switch item.target {
                case .desktop(let provider, let row):
                    if let date = row.setAsideAt { LabeledContent(L.t("Sign-in saved", "保存登录"), value: date.formatted(date: .abbreviated, time: .omitted)) }
                    if !archived {
                        Toggle(L.t("Include in Next Account", "参与“下一个账号”"), isOn: Binding(get: { !row.slot.disabled }, set: {
                            if !model.isPreview { model.setDisabled(provider, row.id, !$0) }
                        })).toggleStyle(.switch).controlSize(.small)
                    }
                case .terminal(let row):
                    if let plan = row.plan { LabeledContent(L.t("Plan", "套餐"), value: plan) }
                    if row.isDefault { LabeledContent(L.t("Profile", "配置"), value: L.t("Default", "默认")) }
                    else if let mode = row.sharing { LabeledContent(L.t("Sharing", "共享方式"), value: mode.title) }
                    if case .good(let until?) = row.signIn {
                        LabeledContent(L.t("Sign-in expires", "登录到期"), value: until.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            }
            Divider()
            quota(item)
        }
    }

    @ViewBuilder private func controls(_ item: CleanupItem) -> some View {
        switch item.target {
        case .desktop(let provider, let row):
            if !row.isCurrent && row.canSwitch {
                Button { model.switchTo(provider, row) } label: {
                    Label(L.t("Switch Account", "切换到此账号"), systemImage: "arrow.left.arrow.right")
                }.buttonStyle(SoftButtonStyle(kind: .tinted)).disabled(item.protected || model.board(provider)?.installed != true)
                Text(L.t("Switching restarts \(provider.displayName).", "切换会重新启动 \(provider.displayName)。"))
                    .font(.callout).foregroundStyle(.secondary)
            } else if item.needsLogin {
                Text(L.t("Choose Add, then sign in to this account in \(provider.displayName).", "点「添加」，在 \(provider.displayName) 中重新登录此账号。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
        case .terminal(let row):
            HStack {
                if row.signIn.isGood && item.health != .expired {
                    if !row.isActive {
                        Button(L.t("Use Account", "选用账号")) { model.useCLI(row) }.buttonStyle(SoftButtonStyle(kind: .tinted))
                    }
                    Button { if !model.isPreview { model.openTerminalForCLI(row) } } label: {
                        Label(L.t("Open Terminal", "打开终端"), systemImage: "terminal")
                    }.buttonStyle(SoftButtonStyle())
                } else {
                    Button(L.t("Sign In…", "登录…")) { model.signInCLI(row) }.buttonStyle(SoftButtonStyle(kind: .tinted))
                        .disabled(model.cliBoard(row.kind)?.commandFound != true)
                }
            }.disabled(model.isCLIProfileBusy(row.kind, name: row.name) || model.cliStarting.contains(row.kind))
        }
    }

    private func quota(_ item: CleanupItem) -> some View {
        let mode = model.quotaDisplayMode
        let reading = item.reading
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(mode == .used ? L.t("Quota used", "已用额度") : L.t("Quota remaining", "剩余额度")).font(.headline)
                Spacer()
                if let date = reading.date { Text(L.ago(date)).font(.caption).foregroundStyle(.secondary) }
            }
            if reading.values.isEmpty {
                Text(L.t("No quota reading", "暂无额度记录")).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Array(reading.values.enumerated()), id: \.offset) { _, value in
                let shown = mode.shownPercent(used: value.used)
                VStack(spacing: 5) {
                    HStack {
                        Text(value.name)
                        Spacer()
                        if let reset = value.reset { Text(L.resets(reset)).foregroundStyle(.secondary).font(.caption) }
                        Text("\(shown)%").monospacedDigit().fontWeight(.medium)
                    }
                    ProgressView(value: Double(shown), total: 100).tint(value.used >= 90 ? Fill.usage(value.used) : .accentColor)
                }
            }
        }
    }

    private var batch: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.t("\(items.count) accounts selected", "已选 \(items.count) 个账号")).font(.title2.bold())
            ForEach(ToolID.allCases) { tool in
                let count = items.filter { $0.tool == tool }.count
                if count > 0 { LabeledContent(tool.displayName, value: String(count)) }
            }
            Divider()
            if protected && !archived {
                Label(L.t("Deselect current, default or busy accounts to archive or remove the rest.", "请取消选择当前、默认或正在处理的账号，再归档或移除其余账号。"), systemImage: "lock")
            } else if !archived && !items.allSatisfy(\.canRemove) {
                Text(L.t("Remove signed-in CLI accounts individually.", "已登录的终端账号需要单独移除。"))
            } else if !archived {
                Label(L.t("Archive hides accounts and keeps their files. You can undo it.", "归档会隐藏账号，保留登录和文件，可以撤销。"), systemImage: "archivebox")
                Label(L.t("Review the list before removing local data. Removal can’t be undone here.", "移除前会列出清单供你核对。移除后无法在这里恢复。"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder private var storage: some View {
        let folders = items.compactMap(\.folder)
        if !folders.isEmpty {
            HStack {
                Text(L.t("Private CLI files", "终端独立文件"))
                Spacer()
                if measuring { ProgressView().controlSize(.small) }
                else if let measured { Text(measured).foregroundStyle(.secondary) }
                else { Button(L.t("Estimate", "估算")) { measuring = true }.buttonStyle(.link) }
            }
            .help(L.t("Logical size excluding links. Moving to Trash does not immediately free space.", "按文件大小估算，不计共享链接。移入废纸篓不会立即释放空间。"))
            .task(id: measuring) {
                guard measuring else { return }
                let size = await model.privateBytes(folders)
                guard !Task.isCancelled else { return }
                measured = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? L.t("Unknown", "未知")
                measuring = false
            }
        }
    }

    @ViewBuilder private var bottom: some View {
        if let row = singleCLI, removing == row.actionKey {
            VStack(alignment: .leading, spacing: 10) {
                Text(L.cliRemoveExplained(row.kind)).font(.callout)
                RemovalActions(removing: $removing, key: row.actionKey, allowed: !protected && model.canRemoveCLI(row)) {
                    model.removeCLI(row, reviewed: true, completion: $0)
                }
            }
        } else {
            HStack {
                Button(action: organize) {
                    Label(archived ? L.t("Restore", "恢复") : L.t("Archive", "归档"), systemImage: archived ? "arrow.uturn.backward" : "archivebox")
                }.buttonStyle(SoftButtonStyle(kind: .tinted, compact: true)).disabled(!archived && protected)
                Spacer()
                if !archived {
                    Button {
                        if let row = singleCLI { removing = row.actionKey } else { review() }
                    } label: { Label(L.t("Remove…", "移除…"), systemImage: "trash") }
                    .buttonStyle(SoftButtonStyle(kind: .destructive, compact: true))
                    .disabled(protected || (singleCLI == nil && !items.allSatisfy(\.canRemove)))
                }
            }
        }
    }
}

extension CleanupItem {
    struct Meter {
        let name: String
        let used: Int
        var reset: Date?
    }

    var reading: (date: Date?, values: [Meter]) {
        switch target {
        case .desktop(_, let row):
            if let q = row.quota {
                return (q.fetchedAt, q.buckets.compactMap { bucket in
                    guard bucket.resetsAt.map({ $0 > Date() }) ?? true else { return nil }
                    return Meter(name: L.poolName(bucket.pool), used: bucket.used, reset: bucket.resetsAt)
                })
            }
            guard let usage = row.usage else { return (nil, []) }
            return (usage.sampledAt, [usage.fiveHour.map { Meter(name: L.fiveHour, used: $0) },
                                      usage.weekly.map { Meter(name: L.week, used: $0) }].compactMap { $0 })
        case .terminal(let row):
            guard let q = row.quota else { return (nil, []) }
            return (q.observedAt, q.windows.map { Meter(name: L.cliWindowFull($0.label), used: Int($0.usedPercent.rounded()), reset: $0.resetsAt) })
        }
    }
}
