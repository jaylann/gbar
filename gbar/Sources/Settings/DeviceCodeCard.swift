import AppKit
import SwiftUI

/// The device-flow user code as its own card: large, spaced monospace with a copy button,
/// so it's legible at a glance and easy to paste into the browser prompt.
struct DeviceCodeCard: View {
    let code: String
    /// Where to enter it.
    let host: String
    /// Set to offer a way out right here.
    var onCancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text("Enter this code on \(host)")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: Theme.Spacing.sm) {
                Text(code)
                    .font(Theme.Typography.deviceCode)
                    .tracking(3)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(GBButtonStyle(variant: .icon))
                .gbTooltip("Copy code")
                .accessibilityLabel("Copy device code")
                if let onCancel {
                    Button("Cancel", action: onCancel)
                        .buttonStyle(GBButtonStyle(variant: .secondary))
                }
            }
        }
        .padding(Theme.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Surface.controlFill, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
    }
}

#if DEBUG
#Preview("DeviceCodeCard") {
    VStack(spacing: Theme.Spacing.md) {
        DeviceCodeCard(code: "ABCD-1234", host: "github.com")
        DeviceCodeCard(code: "ABCD-1234", host: "ghe.example.com") {}
    }
    .padding(Theme.Spacing.lg)
    .frame(width: 420)
}
#endif
