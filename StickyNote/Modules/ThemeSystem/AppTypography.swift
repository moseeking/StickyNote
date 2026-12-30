import SwiftUI

/// Use the platform's paired Latin and CJK faces. Only the writing surface follows
/// the editor size preference; controls stay usable when a note is zoomed in.
enum AppTypography {
    static let metadata = Font.system(size: 11, weight: .medium)
    static let detail = Font.system(size: 12)
    static let control = Font.system(size: 13)
    static let section = Font.system(size: 14, weight: .semibold)
    static let pageTitle = Font.system(size: 20, weight: .semibold)

    /// The small paper has a fixed footprint. Keep a readable floor at 70%
    /// zoom and let the larger sizes show more content instead of oversized labels.
    struct Deck {
        let scale: CGFloat

        var spineSize: CGFloat { min(15, max(10, (13 * scale).rounded())) }
        var summarySize: CGFloat { min(17, max(11, (13 * scale).rounded())) }
        var titleSize: CGFloat { summarySize + 1 }
        var summaryLines: Int { scale < 0.9 ? 3 : (scale >= 1.5 ? 6 : 4) }
        var summarySpacing: CGFloat { (summarySize * 0.2).rounded() }
        var titleFont: Font { .system(size: titleSize, weight: .semibold) }
        var summaryFont: Font { .system(size: summarySize) }

        var spineSlots: Int { scale < 0.9 ? 3 : 4 }
        var fullSpineSlots: Int { Int((DeckGeometry.sheetHeight - 14) * scale / spinePitch) }
        var spinePitch: CGFloat {
            min(spineSize * 1.22, (DeckGeometry.tabStep - 8) * scale / CGFloat(spineSlots))
        }
    }

    private static let measurement = try? NSRegularExpression(
        pattern: #"([0-9]) (KiB|MiB|GiB|KB|MB|GB|TB|mm|cm|km|kg|mg|mL|ml|Hz|kHz|MHz|GHz|°C|°F|px|pt|g|m|L)(?![a-zA-Z0-9])"#
    )

    /// Wrap measurements together and avoid leaving a final Han character on
    /// a line by itself. These hints never enter the editable or synced text.
    static func previewText(_ text: String) -> String {
        var display = text
        if text.contains(" "), let measurement {
            display = measurement.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1\u{00A0}$2"
            )
        }

        let tail = display.dropLast(display.last?.isPunctuation == true ? 1 : 0).suffix(2)
        if tail.count == 2, tail.allSatisfy({ $0.unicodeScalars.first?.properties.isIdeographic == true }) {
            display.insert("\u{2060}", at: tail.index(before: tail.endIndex))
        }
        return display
    }
}
