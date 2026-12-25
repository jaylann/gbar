import SwiftUI

/// The status of a CI check run. Like `GitHubState`, color is always paired with a
/// shape so it survives color-blindness and menu-bar tinting.
enum CIStatus {
    case success
    case failure
    case pending
    case neutral
    case error

    var color: Color {
        switch self {
        case .success: Theme.Palette.open
        case .error,
             .failure: Theme.Palette.closed
        case .pending: Theme.Palette.pending
        case .neutral: Theme.Palette.draft
        }
    }

    var symbol: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .failure: "xmark.circle.fill"
        case .pending: "circle.dashed"
        case .neutral: "minus.circle.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    var label: String {
        switch self {
        case .success: "Passing"
        case .failure: "Failing"
        case .pending: "Running"
        case .neutral: "Skipped"
        case .error: "Errored"
        }
    }

    var isRunning: Bool {
        self == .pending
    }
}

/// A single CI status glyph. The *running* state gently pulses so motion reads as
/// "something is happening"; passing/failing are static, and a change of state cross-fades.
/// Reduce Motion disables the pulse.
struct CIStatusIndicator: View {
    let status: CIStatus

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // One identity per status: a glyph that turns to running while its row is on screen
            // is a new view, so its `onAppear` starts the pulse, and one that finishes takes the
            // endless pulse animation away with it.
            StatusGlyph(status: status, pulses: status.isRunning && !reduceMotion)
                .id(status)
                .transition(.opacity)
        }
        .animation(Motion.respecting(reduceMotion, Motion.fade), value: status)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.label)
    }
}

private struct StatusGlyph: View {
    let status: CIStatus
    let pulses: Bool

    @State private var pulsing = false

    var body: some View {
        Image(systemName: status.symbol)
            .font(Theme.Typography.caption)
            .foregroundStyle(status.color)
            // Scoped to the opacity. As `.animation(_:value:)` the endless pulse also picked up the
            // glyph's position when it appeared in a row that was just re-laying out, and the dot
            // then drifted back and forth across its neighbor.
            .animation(pulses ? Motion.pulse : nil) { $0.opacity(pulses && pulsing ? 0.45 : 1) }
            .onAppear { pulsing = pulses }
    }
}

#if DEBUG
#Preview("CIStatusIndicator") {
    let all: [CIStatus] = [.success, .failure, .pending, .neutral, .error]
    return HStack(spacing: Theme.Spacing.lg) {
        ForEach(Array(all.enumerated()), id: \.offset) { _, status in
            VStack(spacing: Theme.Spacing.xs) {
                CIStatusIndicator(status: status)
                Text(status.label).font(Theme.Typography.caption).foregroundStyle(.secondary)
            }
        }
    }
    .padding(Theme.Spacing.xl)
}
#endif
