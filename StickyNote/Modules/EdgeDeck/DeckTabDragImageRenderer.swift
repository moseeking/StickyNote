import AppKit
import CoreGraphics

/// Renders a crisp miniature physical Post-it card preview for native `NSDraggingSession` drags.
@MainActor
enum DeckTabDragImageRenderer {
    static let cardSize = CGSize(width: 152, height: 112)
    static let shadowPadding: CGFloat = 12
    static let imageSize = CGSize(
        width: cardSize.width + shadowPadding * 2,
        height: cardSize.height + shadowPadding * 2
    )

    static func frame(at pointer: CGPoint, flipped: Bool = false) -> CGRect {
        CGRect(x: pointer.x - imageSize.width * 0.5,
               y: pointer.y - imageSize.height * (flipped ? 0.58 : 0.42),
               width: imageSize.width, height: imageSize.height)
    }

    static func makePreviewImage(
        title: String,
        snippet: String,
        isLocked: Bool,
        tokens: ThemeSurfaceTokens
    ) -> NSImage {
        let type = AppTypography.Deck(scale: 1)
        let totalSize = imageSize
        let cardRect = CGRect(
            x: shadowPadding,
            y: shadowPadding,
            width: cardSize.width,
            height: cardSize.height
        )

        let title = AppTypography.previewText(title)
        let snippet = isLocked ? "" : AppTypography.previewText(snippet)
        let image = NSImage(size: totalSize, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }

            let paperPath = NSBezierPath(roundedRect: cardRect, xRadius: 13, yRadius: 13)

            // Grounded floating paper drop shadow.
            context.saveGState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = 9
            shadow.shadowOffset = NSSize(width: 0, height: -4)
            shadow.set()
            tokens.surfaceFill.nsColor.setFill()
            paperPath.fill()
            context.restoreGState()

            // Clip the coloured header strip and text inside the cut-paper silhouette.
            context.saveGState()
            paperPath.addClip()

            let headerHeight = DeckPaperFormat.tab.seamCenter(1)
            let headerRect = CGRect(
                x: cardRect.minX,
                y: cardRect.minY,
                width: cardRect.width,
                height: headerHeight
            )
            tokens.headerFill.nsColor.setFill()
            headerRect.fill()

            context.saveGState()
            context.setStrokeColor(tokens.dashedDivider.nsColor.cgColor)
            context.setLineWidth(0.85)
            context.setLineCap(.round)
            context.setLineDash(phase: 0, lengths: [1.6, 3.2])
            context.move(to: CGPoint(x: cardRect.minX + 5, y: headerRect.maxY))
            context.addLine(to: CGPoint(x: cardRect.maxX - 5, y: headerRect.maxY))
            context.strokePath()
            context.restoreGState()

            // Title in top adhesive header.
            let titleParagraph = NSMutableParagraphStyle()
            titleParagraph.lineBreakMode = .byTruncatingTail
            let titleAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: type.titleSize, weight: .semibold),
                .foregroundColor: tokens.primaryText.nsColor,
                .paragraphStyle: titleParagraph,
            ]
            let titleText = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? localized("无标题便签") : title
            let titleRect = CGRect(
                x: cardRect.minX + 9,
                y: cardRect.minY + (headerHeight - 20) / 2,
                width: cardRect.width - 18,
                height: 20
            )
            (titleText as NSString).draw(in: titleRect, withAttributes: titleAttributes)

            // Body snippet preview.
            let bodyParagraph = NSMutableParagraphStyle()
            bodyParagraph.lineBreakMode = .byWordWrapping
            bodyParagraph.lineBreakStrategy = .standard
            bodyParagraph.lineSpacing = type.summarySpacing
            let bodyAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: type.summarySize),
                .foregroundColor: tokens.secondaryText.nsColor,
                .paragraphStyle: bodyParagraph,
            ]
            let trimmedSnippet = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            let bodyText = if isLocked {
                localized("已加锁备忘录")
            } else if trimmedSnippet.isEmpty {
                localized("拖入文本框粘贴内容，拖入废纸篓删除，拖到空白处独立浮窗")
            } else {
                trimmedSnippet
            }
            let bodyRect = CGRect(
                x: cardRect.minX + 9,
                y: headerRect.maxY + 7,
                width: cardRect.width - 18,
                height: cardRect.height - headerHeight - 14
            )
            (bodyText as NSString).draw(
                with: bodyRect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: bodyAttributes
            )
            context.restoreGState()

            // Crisp paper border stroke.
            tokens.border.nsColor.withAlphaComponent(0.45).setStroke()
            paperPath.lineWidth = 1.0
            paperPath.stroke()

            return true
        }
        image.isTemplate = false
        return image
    }
}
