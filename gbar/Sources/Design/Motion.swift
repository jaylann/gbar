import SwiftUI

/// Motion tokens. The rule for a menu-bar tool: the only things that move are state
/// changes the user should notice (a row lighting under the pointer, CI going from
/// running to done, an item becoming seen). Everything else is instant. Every value
/// is ≤200ms and everything that travels becomes a plain fade when Reduce Motion is on,
/// so the always-on utility stays calm for motion-sensitive users.
///
/// Which helper to use, with `reduceMotion` read from `\.accessibilityReduceMotion`:
/// - color or opacity changes: `respecting`
/// - anything that shifts layout (rows closing a gap, a pill sliding): `moving`
/// - a view coming or going: `reveal`, `revealInGap` if others have to make room for it, or
///   `transition` for a custom one
/// - a fixed drift: `offset`
/// - a changing number: `counting`
enum Motion {
    /// Row/control hover highlight. Fast enough to feel live, soft enough not to
    /// flicker while scanning a list.
    static let hover: Animation = .easeOut(duration: 0.13)

    /// Segment switches and row expand/collapse. One gentle bounce, no slow slide.
    static let spring: Animation = .spring(response: 0.2, dampingFraction: 0.85)

    /// Tab-content swap. A short easeOut (no spring settle tail) so switching feels immediate
    /// even into a long list — the flourish is over before the incoming list's build cost can
    /// read as lag.
    static let tabSwitch: Animation = .easeOut(duration: 0.18)

    /// The fade of the page a tab switch leaves behind.
    static let tabLeave: Animation = .easeOut(duration: 0.09)

    /// Unseen-dot fade-out, rows leaving a list, and other quiet acknowledgments.
    static let fade: Animation = .easeInOut(duration: 0.2)

    /// The gentle opacity pulse on a *running* CI indicator (autoreversed forever).
    static let pulse: Animation = .easeInOut(duration: 1.0).repeatForever(autoreverses: true)

    /// How long a success checkmark stays before its row settles or leaves. The one deliberate
    /// exception to the 200ms limit: it is a pause to read, nothing moves during it.
    static let confirmation: Duration = .milliseconds(600)

    /// What everything collapses to under Reduce Motion.
    private static let reducedDuration = 0.08

    /// How long a view needs to finish `respecting(true, …)`, for callers that sequence on it.
    static let reducedFade: Duration = .milliseconds(80)

    /// How far content drifts as it slides in/out — small enough to read as a soft settle,
    /// not a full page turn (a menu-bar panel shouldn't feel like it's paging).
    static let slideDistance: CGFloat = 12

    /// For color and opacity changes: `animation` normally, or a near-instant fade when the user
    /// has asked for less motion.
    static func respecting(_ reduceMotion: Bool, _ animation: Animation) -> Animation {
        reduceMotion ? .easeInOut(duration: reducedDuration) : animation
    }

    /// For changes that shift layout: `animation` normally, `nil` (snap into place) under Reduce
    /// Motion. A shorter animation would still move, only faster. Views that come or go in the
    /// same change keep their fade, because `transition` carries its own animation.
    static func moving(_ reduceMotion: Bool, _ animation: Animation) -> Animation? {
        reduceMotion ? nil : animation
    }

    /// `transition` normally, a plain fade under Reduce Motion. The fade brings its own animation
    /// so it also plays inside a `moving` change, whose animation is `nil` then.
    static func transition(_ reduceMotion: Bool, _ transition: AnyTransition) -> AnyTransition {
        reduceMotion ? .opacity.animation(.easeInOut(duration: reducedDuration)) : transition
    }

    /// The app's usual way for something to appear: a fade with a short drift in from `edge`
    /// (cards and hints from `.top`, inline controls from `.trailing`, the menu's status strip from
    /// `.bottom`, where it sits).
    static func reveal(_ reduceMotion: Bool, from edge: Edge = .top) -> AnyTransition {
        let drift = switch edge {
        case .top: CGSize(width: 0, height: -slideDistance)
        case .bottom: CGSize(width: 0, height: slideDistance)
        case .leading: CGSize(width: -slideDistance, height: 0)
        case .trailing: CGSize(width: slideDistance, height: 0)
        }
        return transition(reduceMotion, .offset(drift).combined(with: .opacity))
    }

    /// `reveal` from the top for something that others have to make room for, like a card between two
    /// buttons: it waits until they are nearly out of the way and is gone before they come back, so
    /// they never slide through it. Room is made with `moving(…, spring)`.
    static func revealInGap(_ reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return reveal(true) }
        return .asymmetric(
            insertion: reveal(false).animation(.easeOut(duration: 0.1).delay(0.1)),
            removal: .opacity.animation(.easeOut(duration: 0.06))
        )
    }

    /// `distance` normally, zero under Reduce Motion.
    static func offset(_ reduceMotion: Bool, _ distance: CGFloat) -> CGFloat {
        reduceMotion ? 0 : distance
    }

    /// Rolls the digits of a changing count, or cross-fades them under Reduce Motion. Needs an
    /// `.animation(…, value: count)` on the same text to play.
    static func counting(_ reduceMotion: Bool) -> ContentTransition {
        reduceMotion ? .opacity : .numericText()
    }
}
