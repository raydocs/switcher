import AppKit
import SwiftUI
import SwitcherCore

/// Search only the same labels and filtered boards the user can see in the tool tabs.
struct QuickSearch: View {
    let model: AppModel
    let close: () -> Void
    @State private var query: String
    @State private var selection: String?
    @State private var hovered: String?
    @Environment(\.staticRender) private var staticRender

    static var prompt: String { L.t("Search all accounts…", "搜索所有账号…") }

    init(model: AppModel, initialQuery: String, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _query = State(initialValue: initialQuery)
    }

    private struct Match: Identifiable {
        let id: String
        let tool: ToolID
        let label: (title: String, subtitle: String?)
        let current: Bool
        let available: Bool
        let activate: () -> Void

        var detail: String { [tool.displayName, label.subtitle].compactMap { $0 }.joined(separator: " · ") }
    }

    private var matches: [Match] {
        let words = query.split(whereSeparator: \.isWhitespace)
        let boards = model.boards, cliBoards = model.cliBoards
        return ToolID.allCases.filter(model.isToolVisible).flatMap { tool -> [Match] in
            if let provider = tool.desktopProvider, let board = boards.first(where: { $0.provider == provider }) {
                return board.rows.map { row in
                    Match(id: row.slot.archiveKey(provider), tool: tool, label: model.displayLabel(row.slot),
                          current: row.isCurrent,
                          available: board.installed && !board.interrupted && !row.isCurrent && row.canSwitch
                              && !row.slot.disabled && !row.probablyExpired) {
                        model.switchTo(provider, row)
                    }
                }
            }
            guard let kind = tool.cliKind, let board = cliBoards.first(where: { $0.kind == kind }) else { return [] }
            return board.rows.map { row in
                Match(id: row.actionKey, tool: tool, label: model.displayCLILabel(row),
                      current: row.isActive,
                      available: board.commandFound && board.shimInstalled && !row.isActive && row.signIn.isGood
                          && model.cliSigningIn[kind] == nil && !model.cliStarting.contains(kind)
                          && !model.cliRemoving.contains(row.id) && !model.cliRenewing.contains(row.id)) {
                    model.useCLI(row)
                }
            }
        }.filter { match in
            let text = "\(match.label.title) \(match.detail) \(MenuTab(match.tool).title)"
            return words.allSatisfy { text.localizedStandardContains(String($0)) }
        }
    }

    private func choose(_ id: String?) {
        // A refresh can remove a result or change its sign-in while the field is focused.
        guard !model.isBusy, let match = matches.first(where: { $0.id == id }), match.available else { return }
        close()
        model.selectedTab = MenuTab(match.tool)
        match.activate()
    }

    var body: some View {
        let rows = matches
        let choices = rows.filter(\.available).map(\.id)
        let selected = selection ?? choices.first
        VStack(spacing: Metrics.gap) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.accentColor)
                if staticRender {
                    Text(query.isEmpty ? Self.prompt : query).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    SearchInput(query: $query, placeholder: Self.prompt, move: { delta in
                        guard !choices.isEmpty else { return }
                        let index = choices.firstIndex { $0 == selected } ?? -1
                        selection = choices[max(0, min(index + delta, choices.count - 1))]
                    }, submit: { choose(selected) }, cancel: close)
                }
                Button("esc", action: close)
                    .font(.callout).buttonStyle(SoftButtonStyle(compact: true))
                    .accessibilityLabel(L.t("Close search", "退出搜索"))
            }
            .font(.system(size: 15))
            .padding(.horizontal, Metrics.rowH)
            .frame(height: 30)
            Divider()
            HStack {
                Text(L.t("Accounts", "账号") + " · \(rows.count)").monospacedDigit()
                Spacer()
                if !choices.isEmpty { Text(L.t("↑↓ Select    ↩ Switch", "↑↓ 选择    ↩ 切换")) }
            }
            .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, Metrics.rowH)
            Group {
                if rows.isEmpty {
                    EmptyState(symbol: "magnifyingglass", title: L.t("No matching accounts", "没有匹配的账号"),
                               text: L.t("Try a different name or tool.", "试试其他名称或工具。"))
                        .frame(maxHeight: .infinity)
                } else if staticRender {
                    VStack(spacing: 0) { ForEach(rows.prefix(6)) { row($0, selected: $0.id == selected) } }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) { ForEach(rows) { row($0, selected: $0.id == selected) } }
                        }
                        .onChange(of: selected, initial: true) { if let selected { proxy.scrollTo(selected) } }
                        .onChange(of: query) { if let first = choices.first ?? rows.first?.id { proxy.scrollTo(first) } }
                    }
                }
            }
            .frame(height: 276, alignment: .top)
        }
        .onChange(of: model.hideEmails) { query = "" }
        .onChange(of: query, initial: true) { selection = choices.first }
    }

    private func row(_ match: Match, selected: Bool) -> some View {
        Button { choose(match.id) } label: {
            HStack(spacing: 10) {
                Image(systemName: match.tool.symbol).frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(match.label.title).font(.body.weight(.medium)).truncationMode(.middle)
                    Text(match.detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if match.current {
                    Text(L.t("Current", "当前使用"))
                } else if !match.available {
                    Text(L.t("Unavailable", "不可用"))
                } else if selected || hovered == match.id {
                    Image(systemName: "return").foregroundStyle(Color.accentColor)
                }
            }
            .lineLimit(1).font(.callout)
            .padding(.horizontal, Metrics.rowH).frame(height: 46)
            .background(selected ? Fill.tint : (hovered == match.id ? Fill.hover : .clear),
                        in: RoundedRectangle(cornerRadius: Metrics.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle(highlighted: false, current: false, focused: false))
        .foregroundStyle(match.available ? Color.primary : .secondary)
        .disabled(!match.available)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { inside in
            if inside { hovered = match.id } else if hovered == match.id { hovered = nil }
        }
    }
}

/// Let the field editor handle composition and editing before interpreting navigation commands.
private struct SearchInput: NSViewRepresentable {
    @Binding var query: String
    let placeholder: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: query)
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 15)
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.input = self
        field.placeholderString = placeholder
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: SearchInput
        init(_ input: SearchInput) { self.input = input }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { input.query = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveDown(_:)): input.move(1)
            case #selector(NSResponder.moveUp(_:)): input.move(-1)
            case #selector(NSResponder.cancelOperation(_:)): input.cancel()
            case #selector(NSResponder.insertNewline(_:)):
                if NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                    input.submit()
                }
            default: return false
            }
            return true
        }
    }
}
