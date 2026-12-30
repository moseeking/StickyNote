import AppKit

extension NSAttributedString {
    var trailingQuote: Bool? {
        guard length > 0, (string as NSString).character(at: length - 1) == 10 else { return nil }
        return attribute(.noteTrailingQuote, at: length - 1, effectiveRange: nil) as? Bool
    }
}

extension RichNoteNSTextView {
    func isQuote(at index: Int) -> Bool {
        guard let storage = textStorage, index >= 0, index < storage.length else { return false }
        return storage.attribute(.noteBlockStyle, at: index, effectiveRange: nil) as? String == NoteBlockStyle.quote.rawValue
    }

    /// Draw behind selection, composition and find highlights. A fragment's
    /// horizontal extent is ink only, so use the unindented reading column.
    func drawQuoteBlocks(in rect: NSRect) {
        guard let layout = textLayoutManager, let content = layout.textContentManager,
              let viewport = layout.textViewportLayoutController.viewportRange,
              let storage = textStorage else { return }
        let origin = textContainerOrigin
        let inset = origin.x + (textContainer?.lineFragmentPadding ?? 0)
        let width = bounds.width - 2 * inset
        guard width > 0 else { return }
        let trailingQuote = storage.trailingQuote == true
        var block = CGRect.null
        func fillBlock() {
            guard !block.isNull else { return }
            defer { block = .null }
            let box = block.insetBy(dx: 0, dy: -3)
            guard rect.intersects(box) else { return }
            typography.primaryTextColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            let rule = CGRect(x: box.minX + 4, y: box.minY + 4, width: 2, height: box.height - 8)
            typography.primaryTextColor.withAlphaComponent(0.44).setFill()
            NSBezierPath(roundedRect: rule, xRadius: 1, yRadius: 1).fill()
        }
        let visible = visibleRect.insetBy(dx: 0, dy: -8)

        layout.enumerateTextLayoutFragments(from: viewport.location) { fragment in
            // Unlaid fragments can report zero-height frames. Stop at the
            // viewport boundary before asking for offscreen geometry.
            if fragment.rangeInElement.location.compare(viewport.endLocation) != .orderedAscending { return false }
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            if frame.minY > visible.maxY { return false }
            let index = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            let quoted = self.isQuote(at: index)
            if !quoted { fillBlock() }
            guard quoted || trailingQuote else { return true }

            // Only the first and last line bound a wrapped paragraph, even
            // for a very long quotation. A trailing empty line belongs to
            // the last fragment, its style stored on the preceding newline.
            let lines = fragment.textLineFragments
            guard let first = lines.first, let last = lines.last else { return true }
            let extra = last.characterRange.length == 0
            if quoted, !extra || lines.count > 1 {
                let end = extra ? lines[lines.count - 2] : last
                var top = frame.minY + first.typographicBounds.minY
                var bottom = frame.minY + end.typographicBounds.maxY
                // Continue the rule past the viewport without rounding it
                // at an arbitrary scroll boundary.
                if block.isNull, top <= visible.minY + 16, self.isQuote(at: index - 1) {
                    top = min(top, visible.minY)
                }
                if frame.maxY + 16 >= visible.maxY,
                   self.isQuote(at: content.offset(from: content.documentRange.location, to: fragment.rangeInElement.endLocation)) {
                    bottom = max(bottom, visible.maxY)
                }
                block = block.union(CGRect(x: inset, y: top, width: width, height: bottom - top))
            }
            if extra, trailingQuote {
                let y = frame.minY + last.typographicBounds.minY
                block = block.union(CGRect(x: inset, y: y, width: width, height: last.typographicBounds.height))
            }
            return true
        }
        fillBlock()
    }
}
