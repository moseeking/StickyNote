import SwiftUI

/// Keep upright characters on a common pitch. A pair of digits shares one
/// cell, while longer Latin runs read sideways as a single word.
struct VerticalNoteTitleView: View {
    let title: String
    let textColor: Color
    let maxCharacters: Int
    let edge: DeckEdge
    let size: CGFloat
    let pitch: CGFloat

    struct Cell: Equatable {
        let text: String
        let slots: Int
        var sideways: Bool { slots > 1 }
    }

    static func cells(for title: String, limit: Int) -> [Cell] {
        guard limit > 0 else { return [] }
        var remaining = title[...]
        var available = limit
        var cells = [Cell]()
        while let first = remaining.first {
            if first.isWhitespace {
                remaining.removeFirst()
                continue
            }
            let run = remaining.prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
            let pair = run.count == 2 && run.allSatisfy(\.isNumber)
            let word = run.count > 1 && !pair
            let text = run.isEmpty ? String(first) : String(run)
            remaining = remaining.dropFirst(text.count)
            let needed = word ? max(2, (text.count + 1) / 2) : 1
            if needed > available || (needed == available && !remaining.isEmpty) {
                if word && available >= (remaining.isEmpty ? 2 : 3) {
                    cells.append(Cell(text: text, slots: available - (remaining.isEmpty ? 0 : 1)))
                    if remaining.isEmpty { break }
                }
                cells.append(Cell(text: "⋮", slots: 1))
                break
            }
            cells.append(Cell(text: text, slots: needed))
            available -= needed
        }
        return cells
    }

    var body: some View {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmed.isEmpty ? localized("便签") : trimmed
        let isDigitPair = label.prefix(3).count == 2 && label.allSatisfy(\.isNumber)
        // A shortened Latin title still occupies one sideways line.
        let isLatin = !isDigitPair && label.unicodeScalars.allSatisfy {
            $0.value < 0x0250 || $0.properties.isWhitespace || $0 == "…"
        }
        Group {
            if isLatin {
                rotated(label)
                    .frame(maxHeight: pitch * CGFloat(maxCharacters), alignment: .top)
            } else {
                VStack(spacing: 0) {
                    ForEach(Self.cells(for: label, limit: maxCharacters).enumerated(), id: \.offset) { _, cell in
                        Group {
                            if cell.sideways {
                                rotated(cell.text)
                            } else {
                                Text(cell.text)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }
                        .frame(height: pitch * CGFloat(cell.slots))
                    }
                }
            }
        }
        .font(.system(size: size, weight: .medium))
        .foregroundStyle(textColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private func rotated(_ text: String) -> some View {
        RotatedVerticalLayout {
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.92)
                .rotationEffect(.degrees(edge == .right ? -90 : 90))
        }
    }
}
