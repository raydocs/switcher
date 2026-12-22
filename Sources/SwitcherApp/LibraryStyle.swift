import SwiftUI
import SwitcherCore

extension Color {
    static let libraryAccent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.36, green: 0.85, blue: 0.75, alpha: 1)
            : NSColor(srgbRed: 0.01, green: 0.43, blue: 0.37, alpha: 1)
    })
}

struct ToolMark: View {
    let tool: ToolID

    private static let icons: [ToolID: NSImage] = {
        var result = [ToolID: NSImage]()
        for (tool, app) in [(ToolID.claude, MacApp.claude), (.antigravity, MacApp.antigravity)] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) {
                result[tool] = NSWorkspace.shared.icon(forFile: url.path)
            }
        }
        return result
    }()

    var body: some View {
        Group {
            if let image = Self.icons[tool] {
                Image(nsImage: image).resizable()
            } else {
                let color: Color = switch tool {
                case .claude, .claudeCode: .orange
                case .codex: .indigo
                case .agy, .antigravity: .blue
                }
                Image(systemName: tool.symbol).font(.system(size: 15, weight: .medium))
                    .foregroundStyle(color).frame(width: 28, height: 28)
                    .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
            }
        }.frame(width: 32, height: 32).accessibilityHidden(true)
    }
}

struct LibraryButton: ButtonStyle {
    var selected = false
    var padded = false
    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration, selected: selected, padded: padded)
    }

    private struct Surface: View {
        let configuration: Configuration
        let selected: Bool
        let padded: Bool
        @State private var hover = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let active = enabled && hover
            let tint = selected ? Color.libraryAccent : .primary
            configuration.label
                .padding(.horizontal, padded ? 4 : 0)
                .frame(minHeight: padded ? 30 : nil)
                .contentShape(Rectangle())
                .background(tint.opacity(configuration.isPressed ? 0.2 : selected ? (active ? 0.19 : 0.12) : active ? 0.07 : 0),
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if contrast == .increased && (active || selected) {
                        RoundedRectangle(cornerRadius: 8).strokeBorder(tint.opacity(0.65)).allowsHitTesting(false)
                    }
                }
                .opacity(enabled || !padded ? 1 : 0.45)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
                .onHover { hover = $0 }
        }
    }
}
