import AppKit
import SwiftUI
import XCTest
@testable import gbar

/// Guards the design rules that a small edit can break without anything looking wrong at first:
/// text contrast on the amber accent, and everything standing still under Reduce Motion.
@MainActor
final class DesignTokensTests: XCTestCase {
    // MARK: Contrast (WCAG 2.1, 4.5:1 for text)

    func testAccentTextIsReadableOnTheCanvasAndOnATintedChip() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let canvas = rgb(Surface.canvas, appearance)
            let text = rgb(Theme.Palette.accentText, appearance)
            let chip = blend(rgb(Theme.Palette.accent, appearance), over: canvas, opacity: 0.14)
            XCTAssertGreaterThanOrEqual(contrast(text, canvas), 5, "\(appearance.rawValue), canvas")
            XCTAssertGreaterThanOrEqual(contrast(text, chip), 4.5, "\(appearance.rawValue), chip")
        }
    }

    /// Shapes that carry meaning (the star, the tab underline) need 3:1.
    func testAccentGlyphIsVisibleOnTheCanvas() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let glyph = rgb(Theme.Palette.accentGlyph, appearance)
            XCTAssertGreaterThanOrEqual(contrast(glyph, rgb(Surface.canvas, appearance)), 3, appearance.rawValue)
        }
    }

    func testTextOnTheAccentFillIsReadableInEveryButtonState() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let canvas = rgb(Surface.canvas, appearance)
            let accent = rgb(Theme.Palette.accent, appearance)
            let text = rgb(Theme.Palette.onAccent, appearance)
            // Resting, hovered and pressed fill opacity of `GBButtonStyle`.
            for opacity in [1, 0.92, 0.8] {
                let fill = blend(accent, over: canvas, opacity: opacity)
                XCTAssertGreaterThanOrEqual(contrast(text, fill), 4.5, "\(appearance.rawValue), \(opacity)")
            }
        }
    }

    // MARK: Motion

    func testNothingMovesUnderReduceMotion() {
        XCTAssertNil(Motion.moving(true, Motion.spring))
        XCTAssertEqual(Motion.offset(true, Motion.slideDistance), 0)
        XCTAssertNotNil(Motion.moving(false, Motion.spring))
        XCTAssertEqual(Motion.offset(false, Motion.slideDistance), Motion.slideDistance)
    }

    func testTabPagesRestAShortDriftAwayHoweverFarTheTabIs() {
        func offset(_ tab: Int, selection: Int, reduceMotion: Bool = false) -> CGFloat {
            TabPager<Int, EmptyView>.restingOffset(
                of: tab, selection: selection, in: [1, 2, 3, 4, 5], reduceMotion: reduceMotion
            )
        }
        XCTAssertEqual(offset(3, selection: 3), 0)
        XCTAssertEqual(offset(4, selection: 3), Motion.slideDistance)
        XCTAssertEqual(offset(5, selection: 1), Motion.slideDistance)
        XCTAssertEqual(offset(1, selection: 5), -Motion.slideDistance)
        XCTAssertEqual(offset(5, selection: 1, reduceMotion: true), 0)
    }

    // MARK: Tooltip placement

    func testTooltipStaysInsideItsContainer() {
        let container = CGSize(width: 480, height: 600)
        let size = CGSize(width: 80, height: 20)
        func origin(_ target: CGRect, _ edge: VerticalEdge) -> CGPoint {
            TooltipLayout.origin(of: size, target: target, edge: edge, in: container)
        }

        // Room on every side: centered on the control, on the side asked for.
        let middle = CGRect(x: 200, y: 300, width: 28, height: 28)
        XCTAssertEqual(origin(middle, .top), CGPoint(x: 174, y: 276))
        XCTAssertEqual(origin(middle, .bottom), CGPoint(x: 174, y: 332))

        // At the right and left edge: pushed in, not cut off.
        XCTAssertEqual(origin(CGRect(x: 444, y: 300, width: 28, height: 28), .top).x, 480 - 4 - 80)
        XCTAssertEqual(origin(CGRect(x: 8, y: 300, width: 20, height: 20), .top).x, 4)

        // No room on the side asked for: the other side.
        XCTAssertEqual(origin(CGRect(x: 200, y: 6, width: 28, height: 28), .top).y, 38)
        XCTAssertEqual(origin(CGRect(x: 200, y: 570, width: 28, height: 28), .bottom).y, 546)
    }

    // MARK: Meta line

    func testIssueNumberHasNoDigitGrouping() {
        XCTAssertEqual(MetaLine.label(forNumber: 48213), "#48213")
    }

    // MARK: Helpers

    private typealias RGB = (r: Double, g: Double, b: Double)

    private func rgb(_ color: Color, _ name: NSAppearance.Name) -> RGB {
        var result: RGB = (0, 0, 0)
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            guard let color = NSColor(color).usingColorSpace(.sRGB) else { return }
            result = (Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent))
        }
        return result
    }

    private func blend(_ top: RGB, over bottom: RGB, opacity: Double) -> RGB {
        func mix(_ top: Double, _ bottom: Double) -> Double {
            top * opacity + bottom * (1 - opacity)
        }
        return (mix(top.r, bottom.r), mix(top.g, bottom.g), mix(top.b, bottom.b))
    }

    private func contrast(_ first: RGB, _ second: RGB) -> Double {
        let lighter = max(luminance(first), luminance(second))
        let darker = min(luminance(first), luminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }

    private func luminance(_ color: RGB) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
    }
}
