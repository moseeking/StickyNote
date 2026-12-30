import AppKit
import Foundation

/// AppKit `NSTextViewDelegate` coordinator synchronizing edits, theme restyling, and find highlights.
@MainActor
final class RichNoteTextViewCoordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
    weak var textView: RichNoteNSTextView?
    var lastAppliedNoteID: NoteID?
    var lastAppliedDocumentVersion: Int = -1
    var documentNeedsFindRefresh = false
    var hintLocale: Locale?
    var lastAppliedTokens: ThemeSurfaceTokens?
    var lastAppliedFontSize: Double = 0
    var lastAppliedFindQuery: String = ""
    var lastAppliedActiveMatchIndex: Int = -1
    var lastFindNavigationToken = 0
    var lastAppliedFocusRestoreToken: Int = 0
    var lastReportedMatches: [NSRange] = []
    private var highlightedTokens: ThemeSurfaceTokens?
    private var usesFindInk = false
    private var selectedHits = [NSRange]()
    private var highlightedIndices = 0..<0
    private var pendingFind: Task<Void, Never>?
    var isUpdatingFromSwiftUI = false

    var onTextEdited: (() -> Void)?
    var onWillReplaceSelection: ((NoteID) -> Void)?
    var onWillReplaceDocument: ((NoteID, RichNoteNSTextView) -> Void)?
    var onMatchesUpdated: ((Int) -> Void)?
    var onFormattingChanged: ((NoteInlineStyle, NoteParagraphFormat) -> Void)?
    private var pendingListRange: NSRange?
    private var aligningList = false
    private var lastParagraph: NoteParagraphFormat?
    private var lastInlineStyle: NoteInlineStyle?

    /// The native document and the version guarding the next save must
    /// change in the same turn, including deliveries between SwiftUI frames.
    func installDocument(_ attributedText: NSAttributedString, in textView: RichNoteNSTextView,
                         for noteID: NoteID, version documentVersion: Int) {
        let isSwitchingNotes = lastAppliedNoteID != noteID
        pendingFind?.cancel()
        pendingFind = nil
        isUpdatingFromSwiftUI = true
        if isSwitchingNotes { textView.typingStyle = NoteTypingStyle() }
        if isSwitchingNotes, let previousNoteID = lastAppliedNoteID {
            onWillReplaceDocument?(previousNoteID, textView)
        }
        if textView.hasMarkedText() {
            // AppKit may reenter setMarkedText and insertText while unmarking.
            // The note switch already resets composition. Do not feed the old
            // document's callbacks into SwiftUI during updateNSView.
            let observer = textView.onCompositionStateChanged
            textView.onCompositionStateChanged = nil
            defer { textView.onCompositionStateChanged = observer }
            textView.unmarkText()
        }
        let previousSelection = textView.selectedRange()
        textView.textStorage?.setAttributedString(attributedText)
        textView.typingAttributes = textView.typography.attributes(for: .body)

        let targetLocation: Int
        if isSwitchingNotes || previousSelection.location == NSNotFound {
            targetLocation = 0
        } else {
            targetLocation = min(previousSelection.location, (textView.string as NSString).length)
        }
        textView.setSelectedRange(NSRange(location: targetLocation, length: 0))
        if isSwitchingNotes {
            // SwiftUI can reuse the same scroll view for two long notes.
            // Moving the caret alone leaves the previous viewport at the bottom.
            if lastAppliedNoteID != nil { textView.scroll(.zero) }
        } else {
            textView.restoreTypingStyle()
        }
        textView.clearDocumentUndo()

        lastAppliedNoteID = noteID
        lastAppliedDocumentVersion = documentVersion
        lastAppliedFindQuery = ""
        lastAppliedActiveMatchIndex = -1
        lastReportedMatches = []
        highlightedTokens = nil
        documentNeedsFindRefresh = true
        textView.setNeedsDisplay(textView.visibleRect)
        isUpdatingFromSwiftUI = false
    }

    func textView(
        _ textView: NSTextView,
        shouldChangeTypingAttributes oldTypingAttributes: [String: Any],
        toAttributes newTypingAttributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any] {
        var attributes = self.textView?.styledTypingAttributes(newTypingAttributes) ?? newTypingAttributes
        attributes.removeValue(forKey: .noteTrailingQuote)
        return attributes
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        if !isUpdatingFromSwiftUI {
            textView?.restoreTypingStyle()
            refreshSelectedHits()
        }
        refreshInlineTraits()
    }

    func textViewDidChangeTypingAttributes(_ notification: Notification) {
        refreshInlineTraits()
    }

    func refreshInlineTraits() {
        guard !isUpdatingFromSwiftUI, let textView, !textView.hasMarkedText(), onFormattingChanged != nil else { return }
        let current = FormattingCommands.paragraphFormat(in: textView)
        let style = FormattingCommands.inlineStyle(in: textView)
        guard current != lastParagraph || style != lastInlineStyle else { return }
        lastParagraph = current
        lastInlineStyle = style
        // AppKit can notify during updateNSView. Deliver both toolbar states in
        // one transaction only while the same formatting is still current.
        Task { @MainActor [weak self] in
            guard let self, self.textView != nil, self.lastParagraph == current, self.lastInlineStyle == style else { return }
            self.onFormattingChanged?(style, current)
        }
    }

    func textStorage(
        _ textStorage: NSTextStorage,
        willProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        if editedMask.contains(.editedCharacters) {
            highlightedTokens = nil
            // The hint extends beyond the first edited glyph's dirty rect.
            if textStorage.length == 0 || textStorage.length == delta, let textView {
                textView.setNeedsDisplay(textView.visibleRect)
            }
        }
        guard let textView, !textView.hasMarkedText(), !aligningList else { return }
        var reconcileMarkers = !isUpdatingFromSwiftUI && editedMask.contains(.editedCharacters)
        if !isUpdatingFromSwiftUI, let undo = textView.undoManager, undo.isUndoing || undo.isRedoing {
            textView.needsUndoNotification = true
            textView.typography.restyle(textStorage, editedRange: editedRange)
            pendingListRange = nil
            reconcileMarkers = false
        }
        if !isUpdatingFromSwiftUI {
            NoteTypography.keepChineseUpright(in: textStorage, range: editedRange)
        }
        if isUpdatingFromSwiftUI || pendingListRange == nil {
            textView.typography.alignListItems(in: textStorage, editedRange: editedRange, reconcileMarkers: reconcileMarkers)
        } else if editedMask.contains(.editedCharacters) {
            pendingListRange = editedRange
        }
        textView.typography.resolveEmphasis(in: textStorage, editedRange: editedRange)
    }

    /// Run toolbar actions from the button event. Executing them in updateNSView
    /// would send textDidChange back into SwiftUI during the same update.
    func perform(_ command: NoteEditorCommand, for noteID: NoteID) {
        guard lastAppliedNoteID == noteID, !isUpdatingFromSwiftUI,
              let textView, textView.isEditable, !textView.hasMarkedText() else { return }
        if let window = textView.window, window.canBecomeKey {
            if !window.isKeyWindow { window.makeKey() }
            if window.firstResponder !== textView { window.makeFirstResponder(textView) }
        }
        let typography = textView.typography
        switch command {
        case .toggleList(let choice), .chooseList(let choice):
            FormattingCommands.formatList(choice, toggle: command == .toggleList(choice),
                                          in: textView, typography: typography)
        case .setBlockStyle(let style):
            guard style != .quote else { return }
            FormattingCommands.setBlockStyle(style, in: textView, typography: typography)
        case .toggleBold:
            FormattingCommands.toggleBold(in: textView, typography: typography)
        case .toggleItalic:
            FormattingCommands.toggleItalic(in: textView, typography: typography)
        case .toggleUnderline:
            FormattingCommands.toggleUnderline(in: textView)
        case .toggleStrikethrough:
            FormattingCommands.toggleStrikethrough(in: textView, typography: typography)
        }
        refreshInlineTraits()
    }

    /// Returns a freshly copied `NSAttributedString` only when the mounted text view still owns `noteID`.
    func snapshot(for noteID: NoteID) -> NSAttributedString? {
        guard lastAppliedNoteID == noteID, let textView else { return nil }
        return textView.committedSnapshot()
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard textView.isEditable || isUpdatingFromSwiftUI else { return false }
        if !isUpdatingFromSwiftUI, replacementString != nil, range.location != NSNotFound {
            // The storage delegate supplies the final post-edit range.
            pendingListRange = NSRange(location: range.location, length: 0)
        }
        if !isUpdatingFromSwiftUI, !textView.hasMarkedText(), replacementString != nil, range.length > 0,
           (textView.selectedRange().length > 0 || range.length == textView.textStorage?.length),
           let id = lastAppliedNoteID {
            onWillReplaceSelection?(id)
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        textView?.needsUndoNotification = false
        let pendingRange = pendingListRange
        pendingListRange = nil
        guard !isUpdatingFromSwiftUI, let textView else { return }
        // Never persist uncommitted IME marked text (whose temporary underline would serialize as `<u>...</u>`).
        guard !textView.hasMarkedText() else { return }

        // Expanding a character edit to the whole paragraph moves AppKit's
        // caret to its end. Apply the list attributes as a separate transaction.
        if let pendingRange, let storage = textView.textStorage {
            aligningList = true
            storage.beginEditing()
            textView.typography.alignListItems(in: storage, editedRange: pendingRange, reconcileMarkers: true)
            storage.endEditing()
            aligningList = false
        }

        // Reset stale strikethrough/link typing attributes when the user clears the entire note.
        if textView.textStorage?.length == 0 {
            textView.typingAttributes = textView.typography.attributes(for: .body)
            textView.setNeedsDisplay(textView.visibleRect)
        }
        refreshInlineTraits()

        // Notify in O(1) without deep-copying the full text storage on every keystroke.
        if !textView.isCancellingMarkedInsertion { onTextEdited?() }

        if !lastAppliedFindQuery.isEmpty {
            highlightedTokens = nil
            pendingFind?.cancel()
            if (textView.textStorage?.length ?? 0) > 8_192 {
                // Coalesce whole-document highlighting during bursts of input.
                // Explicit navigation and query changes always run immediately.
                pendingFind = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                    guard let self, self.textView?.hasMarkedText() == false else { return }
                    self.refreshFindAfterEdit()
                }
            } else {
                refreshFindAfterEdit()
            }
        }
    }

    private func refreshFindAfterEdit() {
        updateFindHighlights(
            query: lastAppliedFindQuery,
            activeMatchIndex: lastAppliedActiveMatchIndex,
            scrollToActiveMatch: false
        )
    }

    /// Recomputes and applies temporary background highlights for the active find query.
    func updateFindHighlights(
        query: String,
        activeMatchIndex: Int,
        deferMatchCallback: Bool = false,
        scrollToActiveMatch: Bool = true,
        forceReport: Bool = false
    ) {
        pendingFind?.cancel()
        pendingFind = nil
        guard let textView else { return }
        let tokens = textView.typography.tokens
        defer { textView.showFindOutline(tokens.findMatchFill != nil && !lastReportedMatches.isEmpty) }
        let oldIndex = lastAppliedActiveMatchIndex
        lastAppliedActiveMatchIndex = activeMatchIndex

        // Reading layoutManager on a TextKit 2 editor permanently switches it
        // to TextKit 1. Keep search decoration out of the editable document.
        let layout = textView.textLayoutManager

        // A next/previous operation changes exactly two highlight colours.
        // Any character edit invalidates all cached UTF-16 positions.
        if !query.isEmpty, !forceReport, query == lastAppliedFindQuery, highlightedTokens == tokens {
            let colors = findColors(in: textView)
            if oldIndex != activeMatchIndex, highlightedIndices.contains(oldIndex), lastReportedMatches.indices.contains(oldIndex) {
                highlight(lastReportedMatches[oldIndex], colors.other, in: textView)
            }
            if lastReportedMatches.indices.contains(activeMatchIndex) {
                let range = lastReportedMatches[activeMatchIndex]
                if highlightedIndices.contains(activeMatchIndex) {
                    highlight(range, colors.current, in: textView)
                }
                if scrollToActiveMatch { textView.scrollRangeToVisible(range) }
            }
            return
        }
        lastAppliedFindQuery = query
        highlightedTokens = tokens
        let fullLength = textView.textStorage?.length ?? 0
        let fullRange = NSRange(location: 0, length: fullLength)

        if !highlightedIndices.isEmpty {
            highlightedIndices = 0..<0
            if let layout {
                clearHighlights(in: layout)
            } else if fullLength > 0 {
                textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
            }
        }

        let matches = MarkdownInputRules.findMatchRanges(of: query, in: textView.string)
        if forceReport || matches != lastReportedMatches {
            lastReportedMatches = matches
            if deferMatchCallback {
                Task { @MainActor [weak self] in
                    guard let self, self.textView != nil, lastReportedMatches == matches else { return }
                    onMatchesUpdated?(matches.count)
                }
            } else {
                onMatchesUpdated?(matches.count)
            }
        }

        guard !matches.isEmpty else { return }
        if canLimitHighlights {
            refreshFindViewport()
        } else {
            drawMatches(matches.indices, in: textView)
        }

        if scrollToActiveMatch, matches.indices.contains(activeMatchIndex) {
            textView.scrollRangeToVisible(matches[activeMatchIndex])
        }
    }

    private var canLimitHighlights: Bool {
        lastReportedMatches.count > 256 && textView?.enclosingScrollView != nil && textView?.textLayoutManager != nil
    }

    /// Keep every match for navigation, but only decorate the laid-out region
    /// plus a buffer. TextKit 2 otherwise tracks thousands of offscreen runs.
    func refreshFindViewport() {
        guard canLimitHighlights, let textView, highlightedTokens != nil,
              let layout = textView.textLayoutManager, let content = layout.textContentManager,
              let viewport = layout.textViewportLayoutController.viewportRange else { return }
        let origin = content.documentRange.location
        let length = textView.textStorage?.length ?? 0
        var start = content.offset(from: origin, to: viewport.location)
        var end = content.offset(from: origin, to: viewport.endLocation)
        // During document replacement the preceding viewport can survive
        // for one layout pass. Wait for TextKit's new range in that case.
        guard start >= 0, start <= end, end <= length else { return }
        // Viewport boundaries are whole paragraphs. A long unbroken paste
        // can span thousands of lines inside a single layout fragment.
        if end - start > 4_096, !textView.visibleRect.isEmpty {
            let visible = textView.visibleRect.offsetBy(dx: -textView.textContainerOrigin.x,
                                                        dy: -textView.textContainerOrigin.y)
            func line(at y: CGFloat) -> NSRange? {
                guard let fragment = layout.textLayoutFragment(for: CGPoint(x: visible.midX, y: y)),
                      let line = fragment.textLineFragment(forVerticalOffset: y - fragment.layoutFragmentFrame.minY,
                                                           requiresExactMatch: false) else { return nil }
                let offset = content.offset(from: origin, to: fragment.rangeInElement.location)
                guard (0...length).contains(offset), (0...(length - offset)).contains(line.characterRange.location),
                      line.characterRange.length <= length - offset - line.characterRange.location else { return nil }
                return NSRange(location: offset + line.characterRange.location, length: line.characterRange.length)
            }
            let top = line(at: visible.minY - 32)?.location ?? start
            let bottom = line(at: visible.maxY + 32).map(NSMaxRange) ?? end
            if start <= top, top < bottom, bottom <= end {
                start = top
                end = bottom
            }
        }
        let matches = lastReportedMatches
        func firstEndingAfter(_ offset: Int) -> Int {
            var low = 0, high = matches.count
            while low < high {
                let mid = (low + high) / 2
                if NSMaxRange(matches[mid]) <= offset { low = mid + 1 } else { high = mid }
            }
            return low
        }
        let first = firstEndingAfter(start)
        let limit = min(matches.count, firstEndingAfter(end) + 1)
        guard first < highlightedIndices.lowerBound || limit > highlightedIndices.upperBound else { return }
        if !highlightedIndices.isEmpty {
            clearHighlights(in: layout)
        }
        let padded = max(0, first - 32)..<min(matches.count, limit + 32)
        drawMatches(padded, in: textView)
    }

    private func clearHighlights(in layout: NSTextLayoutManager) {
        layout.removeRenderingAttribute(.backgroundColor, for: layout.documentRange)
        if usesFindInk {
            layout.removeRenderingAttribute(.foregroundColor, for: layout.documentRange)
            usesFindInk = false
            selectedHits.removeAll()
        }
    }

    private func findColors(in textView: RichNoteNSTextView) -> (current: NSColor, other: NSColor) {
        let typography = textView.typography
        if textView.textLayoutManager != nil, let fill = typography.tokens.findMatchFill {
            return (typography.primaryTextColor, fill.nsColor)
        }
        return (typography.accentColor.withAlphaComponent(0.50), typography.accentColor.withAlphaComponent(0.24))
    }

    private func drawMatches(_ indices: Range<Int>, in textView: RichNoteNSTextView) {
        highlightedIndices = indices
        usesFindInk = textView.textLayoutManager != nil && textView.typography.tokens.findMatchFill != nil
        let colors = findColors(in: textView)
        for index in indices {
            let fill = index == lastAppliedActiveMatchIndex ? colors.current : colors.other
            highlight(lastReportedMatches[index], fill, in: textView, invertInk: usesFindInk)
        }
        refreshSelectedHits()
    }

    private func highlight(_ range: NSRange, _ fill: NSColor, in textView: RichNoteNSTextView, invertInk: Bool = false) {
        if let layout = textView.textLayoutManager {
            guard let target = textRange(range, in: layout) else { return }
            layout.addRenderingAttribute(.backgroundColor, value: fill, for: target)
            if invertInk { layout.addRenderingAttribute(.foregroundColor, value: NSColor.white, for: target) }
        } else {
            textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: fill, forCharacterRange: range)
        }
    }

    // AppKit replaces the background under a selection, but not our temporary
    // white ink. Restore the native text colour just where the two overlap.
    private func refreshSelectedHits() {
        guard usesFindInk, highlightedTokens != nil, let textView, let layout = textView.textLayoutManager else { return }
        for hit in selectedHits {
            if let range = textRange(hit, in: layout) {
                layout.addRenderingAttribute(.foregroundColor, value: NSColor.white, for: range)
            }
        }
        selectedHits.removeAll()
        for selection in textView.selectedRanges.map(\.rangeValue) where selection.length > 0 {
            for index in highlightedIndices {
                let match = lastReportedMatches[index]
                if match.location >= NSMaxRange(selection) { break }
                let hit = NSIntersectionRange(selection, match)
                if hit.length > 0, let range = textRange(hit, in: layout) {
                    layout.removeRenderingAttribute(.foregroundColor, for: range)
                    selectedHits.append(hit)
                }
            }
        }
    }

    func outlinedMatch(in layout: NSTextLayoutManager) -> NSTextRange? {
        let index = lastAppliedActiveMatchIndex
        guard usesFindInk, highlightedTokens != nil, highlightedIndices.contains(index) else { return nil }
        return textRange(lastReportedMatches[index], in: layout)
    }

    private func textRange(_ range: NSRange, in layout: NSTextLayoutManager) -> NSTextRange? {
        guard let content = layout.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }
}
