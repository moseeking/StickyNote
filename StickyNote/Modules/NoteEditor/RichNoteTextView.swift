import AppKit
import SwiftUI

/// SwiftUI `NSViewRepresentable` host for `RichNoteNSTextView`.
struct RichNoteTextView: NSViewRepresentable {
    @Environment(AppSettings.self) private var appSettings
    let noteID: NoteID
    let promotedFromNoteID: NoteID?
    let attributedText: NSAttributedString
    let documentVersion: Int
    let isEditable: Bool
    let tokens: ThemeSurfaceTokens
    let baseFontSize: Double
    let findQuery: String
    let activeFindMatchIndex: Int
    var findNavigationToken = 0
    let focusRestoreToken: Int

    let onTextEdited: () -> Void
    let onWillReplaceDocument: ((NoteID, RichNoteNSTextView) -> Void)?
    let onRegisterEditor: (RichNoteTextViewCoordinator) -> Void
    let onMatchesUpdated: (Int) -> Void
    let onRequestFind: () -> Void
    let onAdjustFontSize: (Double) -> Void
    let onCompositionStateChanged: (Bool) -> Void

    func makeCoordinator() -> RichNoteTextViewCoordinator {
        RichNoteTextViewCoordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = RichNoteNSTextView(editorFrame: .zero)
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NoteTypography.textInset
        textView.textContainer?.lineFragmentPadding = NoteTypography.linePadding
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )

        scrollView.documentView = textView
        context.coordinator.textView = textView
        textView.textStorage?.delegate = context.coordinator
        context.coordinator.lastAppliedFocusRestoreToken = focusRestoreToken
        onRegisterEditor(context.coordinator)
        applyState(to: textView, coordinator: context.coordinator)
        return scrollView
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: RichNoteTextViewCoordinator) {
        // SwiftUI can dismantle the NSTextView before NoteEditorView.onDisappear
        // drains its pending edit. Capture it while the editor still owns it.
        if let id = coordinator.lastAppliedNoteID, let textView = coordinator.textView {
            coordinator.onWillReplaceDocument?(id, textView)
        }
        coordinator.textView?.clearDocumentUndo()
        coordinator.textView = nil
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? RichNoteNSTextView else { return }
        // Only the empty-state hint is drawn in AppKit. Never replace the
        // text storage or end marked text to change its language.
        if textView.showsEmptyHint, context.coordinator.hintLocale != context.environment.locale {
            context.coordinator.hintLocale = context.environment.locale
            textView.setNeedsDisplay(textView.visibleRect)
        }
        applyState(to: textView, coordinator: context.coordinator)
    }

    private func applyState(
        to textView: RichNoteNSTextView,
        coordinator: RichNoteTextViewCoordinator
    ) {
        // A newer revision can already be installed by a synchronous remote delivery.
        if coordinator.lastAppliedNoteID == noteID, coordinator.lastAppliedDocumentVersion > documentVersion { return }
        let tokensChanged = coordinator.lastAppliedTokens != tokens
        let fontSizeChanged = coordinator.lastAppliedFontSize != baseFontSize
        let typography: NoteTypography
        if tokensChanged || fontSizeChanged {
            typography = NoteTypography(tokens: tokens, baseFontSize: baseFontSize)
            textView.typography = typography
            textView.insertionPointColor = typography.accentColor
            textView.linkTextAttributes = [
                .foregroundColor: typography.accentColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand,
            ]
        } else {
            typography = textView.typography
        }

        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }

        textView.shortcutSettings = appSettings
        textView.onRequestFind = onRequestFind
        textView.onAdjustFontSize = onAdjustFontSize
        textView.onCompositionStateChanged = onCompositionStateChanged
        coordinator.onTextEdited = onTextEdited
        coordinator.onWillReplaceDocument = onWillReplaceDocument
        coordinator.onMatchesUpdated = onMatchesUpdated

        if coordinator.lastAppliedDocumentVersion != documentVersion || coordinator.lastAppliedNoteID != noteID {
            let isSwitchingNotes = coordinator.lastAppliedNoteID != noteID
            let isSeamlessDraftPromotion = isSwitchingNotes
                && coordinator.lastAppliedDocumentVersion == documentVersion
                && promotedFromNoteID != nil
                && coordinator.lastAppliedNoteID == promotedFromNoteID

            if isSeamlessDraftPromotion {
                // Optimistic draft promoted to its real Apple Notes ID: adopt seamlessly without
                // disturbing live typing, cursor selection, IME composition, or the undo stack.
                coordinator.lastAppliedNoteID = noteID
                coordinator.lastAppliedDocumentVersion = documentVersion
            } else {
                coordinator.installDocument(attributedText, in: textView, for: noteID, version: documentVersion)
                coordinator.lastAppliedTokens = tokens
                coordinator.lastAppliedFontSize = baseFontSize

                // Focus on initial load / note switch without stealing focus from Find Bar on external reload.
                if isSwitchingNotes && isEditable {
                    if let window = textView.window, window.isKeyWindow, window.firstResponder !== textView {
                        window.makeFirstResponder(textView)
                    } else {
                        textView.shouldFocusOnWindowAttach = true
                    }
                }
            }
        }
        // A promotion adopts the native document in place. Unlike an install,
        // it still needs any theme and size changes from this same update.
        if coordinator.lastAppliedTokens != tokens || coordinator.lastAppliedFontSize != baseFontSize {
            if let storage = textView.textStorage {
                coordinator.isUpdatingFromSwiftUI = true
                typography.restyle(storage)
                textView.typingAttributes = typography.restyledTypingAttributes(from: textView.typingAttributes)
                coordinator.lastAppliedTokens = tokens
                coordinator.lastAppliedFontSize = baseFontSize
                textView.setNeedsDisplay(textView.visibleRect)
                coordinator.isUpdatingFromSwiftUI = false
            }
        }

        if coordinator.lastAppliedFocusRestoreToken != focusRestoreToken {
            coordinator.lastAppliedFocusRestoreToken = focusRestoreToken
            if let window = textView.window, window.isKeyWindow, window.firstResponder !== textView {
                window.makeFirstResponder(textView)
            }
        }

        coordinator.refreshInlineTraits()
        let documentReloaded = coordinator.documentNeedsFindRefresh
        coordinator.documentNeedsFindRefresh = false
        // Editing can reset the index without a navigation request. Conversely,
        // Next should still reveal the only result when the index stays zero.
        let navigate = coordinator.lastAppliedFindQuery != findQuery
            || coordinator.lastFindNavigationToken != findNavigationToken
        coordinator.lastFindNavigationToken = findNavigationToken
        if navigate || coordinator.lastAppliedActiveMatchIndex != activeFindMatchIndex
            || (tokensChanged && !findQuery.isEmpty) || documentReloaded {
            coordinator.updateFindHighlights(
                query: findQuery,
                activeMatchIndex: activeFindMatchIndex,
                deferMatchCallback: true,
                scrollToActiveMatch: navigate && !documentReloaded,
                forceReport: documentReloaded && !findQuery.isEmpty
            )
        }
    }
}
