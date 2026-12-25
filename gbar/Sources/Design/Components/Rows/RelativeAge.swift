import SwiftUI

/// The age in a row's meta line. Redraws itself every minute, because a row whose data doesn't
/// change is never redrawn otherwise and would still say "now" hours later.
struct RelativeAge: View {
    let date: Date
    /// What happened then, e.g. "Updated", for ages that could mean more than one thing. The tooltip
    /// and VoiceOver say it; the row has no space for it.
    var event: String?

    var body: some View {
        if let event {
            age(spokenAs: event)
                .gbTooltip("\(event) \(date.formatted(date: .abbreviated, time: .shortened))")
        } else {
            age(spokenAs: nil)
        }
    }

    private func age(spokenAs event: String?) -> some View {
        TimelineView(.everyMinute) { context in
            // The timeline's date is the start of the current minute, which can be up to a minute
            // behind when the row is drawn between two ticks.
            let text = Text(verbatim: date.compactAgo(relativeTo: max(context.date, .now)))
            if let event {
                text.accessibilityLabel("\(event) \(date.formatted(.relative(presentation: .numeric)))")
            } else {
                text
            }
        }
    }
}

extension Date {
    /// Compact "time ago" for row metadata: `now`, `5m`, `3h`, `2d`, `6w`, `1y`.
    /// Tighter than `RelativeDateTimeFormatter` so it fits a dense meta line.
    func compactAgo(relativeTo now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(self))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        case ..<604_800: return "\(Int(seconds / 86400))d"
        case ..<2_629_800: return "\(Int(seconds / 604_800))w"
        case ..<31_557_600: return "\(Int(seconds / 2_629_800))mo"
        default: return "\(Int(seconds / 31_557_600))y"
        }
    }
}
