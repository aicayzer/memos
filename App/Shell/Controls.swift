import SwiftUI

// Borderless buttons show no hover on macOS. Wrapping the label keeps the button style, whose replacement drops
// the accessibility name.
struct HoverHighlight<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @State private var hovering = false

    var body: some View {
        content()
            .background(.primary.opacity(hovering ? 0.08 : 0), in: .rect(cornerRadius: 6))
            .onHover { hovering = $0 }
    }
}

enum Chrome {
    static let rowHeight: CGFloat = 52
    static let cornerRadius: CGFloat = 24
    static let paneWidth: CGFloat = 220
    static let maximumPaneWidth: CGFloat = 400
}

struct ChromeMetrics: Equatable {
    let pillHeight: CGFloat
    let iconSize: CGFloat
    let findIconSize: CGFloat
    let buttonWidth: CGFloat
    let buttonHeight: CGFloat
    let circleSize: CGFloat
    let barHeight: CGFloat
    let minWidth: CGFloat

    var barButtonHeight: CGFloat { buttonHeight + 2 }

    static let compact = ChromeMetrics(
        pillHeight: 30, iconSize: 15, findIconSize: 12, buttonWidth: 28, buttonHeight: 24, circleSize: 30, barHeight: 32,
        minWidth: 400
    )
    static let standard = ChromeMetrics(
        pillHeight: 34, iconSize: 17, findIconSize: 13, buttonWidth: 32, buttonHeight: 28, circleSize: 34, barHeight: 36,
        minWidth: 440
    )
}

extension EnvironmentValues {
    @Entry var chrome: ChromeMetrics = .compact
}

struct DevelopmentBadge: View {
    var body: some View {
        #if DEBUG
        Text("DEV")
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
            .accessibilityLabel("Development build")
        #endif
    }
}
