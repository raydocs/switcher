import SwiftUI
import SwitcherCore

struct LibraryRow: View {
    let model: AppModel
    let item: CleanupItem
    @Binding var selection: Set<String>
    let inspect: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false

    private var checked: Bool { selection.contains(item.archiveKey) }

    var body: some View {
        let label = model.cleanupLabel(item, includeApp: false)
        let pinned = item.libraryKey.map(model.favorites.contains) == true
        HStack(spacing: 12) {
            Button {
                if checked { selection.remove(item.archiveKey) } else { selection.insert(item.archiveKey) }
            } label: {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15)).foregroundStyle(checked ? Color.libraryAccent : .secondary)
                    .frame(width: 24, height: 30)
            }
            .buttonStyle(LibraryButton())
            .accessibilityLabel(label.title).accessibilityAddTraits(checked ? .isSelected : [])
            ToolMark(tool: item.tool)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(label.title).font(.system(size: 14, weight: .semibold))
                    if pinned { Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange) }
                }
                Text(label.detail).font(.callout).foregroundStyle(.secondary)
            }.truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Text(item.tool.displayName).frame(width: 116, alignment: .leading)
            meter.frame(width: 110, alignment: .leading)
            status.frame(width: 125, alignment: .leading)
            Button(action: inspect) {
                Image(systemName: "sidebar.right").frame(width: 28, height: 28)
                    .foregroundStyle(hover ? Color.libraryAccent : .secondary)
            }.buttonStyle(LibraryButton()).help(L.t("Show Details", "显示详情"))
                .accessibilityLabel(L.t("Details for \(label.title)", "\(label.title) 的详情"))
        }
        .lineLimit(1).padding(.horizontal, 10).frame(height: 60).contentShape(Rectangle())
        .background(Color.primary.opacity(hover ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 9))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hover)
        .onHover { hover = $0 }.help("\(label.title) · \(label.detail)")
    }

    @ViewBuilder private var meter: some View {
        if let used = item.usedPercent, !item.needsLogin {
            let percent = model.quotaDisplayMode.shownPercent(used: used)
            HStack(spacing: 8) {
                Capsule().fill(Fill.track).frame(width: 52, height: 5)
                    .overlay(alignment: .leading) {
                        Capsule().fill(used >= 90 ? warning : Color.libraryAccent.opacity(0.78))
                            .frame(width: 52 * CGFloat(min(100, max(0, percent))) / 100)
                    }
                Text("\(percent)%").monospacedDigit().font(.callout)
            }
        } else { Text("—").foregroundStyle(.secondary) }
    }

    private var warning: Color { scheme == .dark ? .orange : Color(red: 0.65, green: 0.31, blue: 0.01) }

    private var status: some View {
        HStack(spacing: 6) {
            if item.current { Image(systemName: "checkmark.circle.fill") }
            Text(item.health == .ready && item.current ? L.t("Active", "使用中") : item.health.title)
        }.font(.callout.weight(.medium))
            .foregroundStyle(item.health != .ready ? warning : item.current ? Color.libraryAccent : .secondary)
    }
}
