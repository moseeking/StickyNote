import AppKit
import Foundation

/// Keep each explicitly chosen trait on or off across caret moves and new
/// paragraphs. Other properties still come from the surrounding text.
@MainActor
struct NoteTypingStyle {
    var decorations: [NoteDecoration: Bool] = [:]
    private var explicit: NSFontTraitMask = []
    private var active: NSFontTraitMask = []

    mutating func set(_ trait: NSFontTraitMask, enabled: Bool) {
        explicit.insert(trait)
        if enabled { active.insert(trait) } else { active.remove(trait) }
    }

    func applying(to attributes: [NSAttributedString.Key: Any], strikeColor: NSColor) -> [NSAttributedString.Key: Any] {
        var result = attributes
        for (decoration, enabled) in decorations {
            decoration.apply(enabled, to: &result, strikeColor: strikeColor)
        }
        if let source = result.removeValue(forKey: .noteSourceFont) as? NSFont { result[.font] = source }
        let hasSlant = result.removeValue(forKey: .obliqueness) != nil
        guard hasSlant || !explicit.isEmpty, var font = result[.font] as? NSFont else { return result }
        if hasSlant { font = NoteTypography.setting(.italicFontMask, enabled: true, on: font) }
        // Turning off body bold must not remove the weight of a new heading.
        let block = (result[.noteBlockStyle] as? String).flatMap(NoteBlockStyle.init(rawValue:)) ?? .body
        result[.font] = applying(to: font, keepWeight: block.isHeading)
        return result
    }

    private func applying(to font: NSFont, keepWeight: Bool = false) -> NSFont {
        var updated = font
        for trait in [NSFontTraitMask.boldFontMask, .italicFontMask] where explicit.contains(trait) {
            if keepWeight && trait == .boldFontMask { continue }
            updated = NoteTypography.setting(trait, enabled: active.contains(trait), on: updated)
        }
        return updated
    }

    // Attributed commits from an input method can supply their own regular
    // font and bypass typingAttributes. Preserve all other input metadata.
    func applying(to text: NSAttributedString, fallback: NSFont, block: NoteBlockStyle,
                  strikeColor: NSColor = .secondaryLabelColor) -> NSAttributedString {
        let updateFont = block.isHeading || !explicit.isEmpty
        guard updateFont || !decorations.isEmpty else { return text }
        let result = NSMutableAttributedString(attributedString: text)
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            var updated = attributes
            for (decoration, enabled) in decorations {
                decoration.apply(enabled, to: &updated, strikeColor: strikeColor)
            }
            if updateFont {
                let supplied = (attributes[.noteBlockStyle] as? String).flatMap(NoteBlockStyle.init(rawValue:))
                // Plain IME runs inherit the heading face. Styled runs can supply their own face.
                let font = block.isHeading && supplied == nil ? fallback : (attributes[.font] as? NSFont ?? fallback)
                updated[.font] = applying(to: font, keepWeight: (supplied ?? block).isHeading)
            }
            result.setAttributes(updated, range: range)
        }
        return result
    }
}

/// Custom `NSTextView` tailored for StickyNote's lightweight rich text & Markdown-triggered editing.
@MainActor
final class RichNoteNSTextView: NSTextView {
    // AppKit's undo commands can mutate storage without shouldChangeText.
    // Keep the stack with this document and hide it while reading.
    private lazy var documentUndo: UndoManager = {
        let manager = UndoManager()
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undoFinished), name: name, object: manager)
        }
        return manager
    }()

    // A nonactivating panel can receive an undo storage edit without the
    // matching NSText.didChangeNotification. Deliver only the missing change.
    var needsUndoNotification = false
    private var pendingUndoSelection: NSRange?

    // AppKit puts the caret after the replaced paragraph, including its
    // newline. Restore the logical selection once the entire group is done.
    func registerParagraphSelection(before: NSRange, after: NSRange) {
        guard allowsUndo else { return }
        undoManager?.registerUndo(withTarget: self) { view in
            view.pendingUndoSelection = before
            view.registerParagraphSelection(before: after, after: before)
        }
    }

    @objc private func undoFinished(_ notification: Notification) {
        let selection = pendingUndoSelection
        pendingUndoSelection = nil
        guard isEditable, !hasMarkedText() else { return }
        if needsUndoNotification { didChangeText() }
        if let selection, let storage = textStorage, NSMaxRange(selection) <= storage.length {
            setSelectedRange(selection)
        }
    }

    override var undoManager: UndoManager? { isEditable ? documentUndo : nil }

    @objc(undo:) func undoEdit(_ sender: Any?) {
        if !hasMarkedText() { undoManager?.undo() }
    }

    @objc(redo:) func redoEdit(_ sender: Any?) {
        if !hasMarkedText() { undoManager?.redo() }
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undoEdit(_:)): return !hasMarkedText() && undoManager?.canUndo == true
        case #selector(redoEdit(_:)): return !hasMarkedText() && undoManager?.canRedo == true
        default: return super.validateMenuItem(item)
        }
    }

    func clearDocumentUndo() {
        pendingUndoSelection = nil
        needsUndoNotification = false
        documentUndo.removeAllActions()
    }

    weak var shortcutSettings: AppSettings?
    private var editorContent: NoteTextContentStorage?

    convenience init(editorFrame frame: NSRect) {
        let content = NoteTextContentStorage()
        let layout = NoteTextLayoutManager()
        content.addTextLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: frame.width, height: CGFloat.greatestFiniteMagnitude))
        layout.textContainer = container
        self.init(frame: frame, textContainer: container)
        editorContent = content
        // With an explicit text container AppKit caps the view at the
        // initial viewport size, preventing scrolling to later paragraphs.
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }

    var typingStyle = NoteTypingStyle()
    private(set) var isCancellingMarkedInsertion = false
    private var composition: (range: NSRange, original: NSAttributedString)?

    /// Save the part that was already committed, even when teardown or a save
    /// deadline lands in the middle of a later composition over a selection.
    func committedSnapshot() -> NSAttributedString? {
        guard hasMarkedText() else { return NSAttributedString(attributedString: attributedString()) }
        guard let composition, let textStorage, composition.range.length >= 0,
              NSMaxRange(composition.range) <= textStorage.length,
              NSUnionRange(composition.range, markedRange()) == composition.range else { return nil }
        let committed = NSMutableAttributedString(attributedString: textStorage)
        committed.replaceCharacters(in: composition.range, with: composition.original)
        return committed
    }

    /// Reconversion can expand or shift the replacement range between IME
    /// updates. Keep the committed text across the entire affected span,
    /// copying only newly covered text when the span grows.
    private func originalCompositionSpan(replacing replacement: NSRange) -> (range: NSRange, original: NSAttributedString)? {
        guard let textStorage else { return nil }
        let marked = hasMarkedText()
        let range = replacement.location == NSNotFound ? (marked ? markedRange() : selectedRange()) : replacement
        guard range.location >= 0, range.location <= textStorage.length,
              range.length >= 0, range.length <= textStorage.length - range.location else { return nil }
        guard marked else { return (range, textStorage.attributedSubstring(from: range)) }
        guard let composition, NSMaxRange(composition.range) <= textStorage.length else { return nil }
        let span = NSUnionRange(composition.range, range)
        if span == composition.range { return composition }
        let original = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: span))
        let previous = NSRange(location: composition.range.location - span.location, length: composition.range.length)
        original.replaceCharacters(in: previous, with: composition.original)
        return (span, original)
    }

    func styledTypingAttributes(_ attributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var source = attributes
        source[.noteImportedItalic] = nil
        source[.noteListBreak] = nil
        source[.noteDashMarker] = nil
        source[.noteBulletMarker] = nil
        typography.clearNumberMarker(in: &source)
        return typingStyle.applying(to: source, strikeColor: typography.secondaryTextColor)
    }

    /// NSTextView can derive a new caret font directly from a laid-out run,
    /// bypassing shouldChangeTypingAttributes after a move or document reload.
    func restoreTypingStyle() {
        guard isEditable, selectedRange().length == 0, !hasMarkedText() else { return }
        let current = typingAttributes
        let styled = styledTypingAttributes(current)
        if current[.noteSourceFont] != nil || current[.obliqueness] != nil || current[.noteImportedItalic] != nil
            || current[.noteListBreak] != nil || current[.noteNumberMarker] != nil
            || current[.noteDashMarker] != nil || current[.noteBulletMarker] != nil
            || current[.strikethroughStyle] as? Int != styled[.strikethroughStyle] as? Int
            || current[.underlineStyle] as? Int != styled[.underlineStyle] as? Int
            || current[.font] as? NSFont != styled[.font] as? NSFont {
            typingAttributes = styled
        }
    }

    // NSTextView.init(frame:) reenters the designated initializer. Keep
    // owned styles out of stored defaults so AppKit cannot overwrite them.
    private static let defaultTypography = NoteTypography(
        tokens: PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false),
        baseFontSize: AppSettings.defaultEditorFontSize
    )
    private var configuredTypography: NoteTypography?
    var typography: NoteTypography {
        get { configuredTypography ?? Self.defaultTypography }
        set {
            let previousFill = typography.tokens.surfaceFill
            configuredTypography = newValue
            updateReadingMargins()
            if previousFill != newValue.tokens.surfaceFill {
                updateFloatingPaper()
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previousWidth = frame.width
        super.setFrameSize(newSize)
        if frame.width != previousWidth { updateReadingMargins() }
    }

    var showsEmptyHint: Bool {
        isEditable && textStorage?.length == 0 && !hasMarkedText()
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if showsEmptyHint {
            let origin = textContainerOrigin
            let start = CGPoint(x: origin.x + (textContainer?.lineFragmentPadding ?? 0), y: origin.y)
            let ink = typography.secondaryTextColor
            (localized("开始记录便签…") as NSString).draw(at: start, withAttributes: [
                .font: typography.font(for: .body),
                .foregroundColor: ink.withAlphaComponent(ink.alphaComponent * 0.84)
            ])
        } else {
            drawQuoteBlocks(in: rect)
        }
    }

    // Selection paints over text backgrounds, including the highlight when
    // the whole line is selected. Keep a click-through outline above it.
    private final class FindOutline: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let editor = superview as? RichNoteNSTextView, let layout = editor.textLayoutManager,
                  var target = (editor.delegate as? RichNoteTextViewCoordinator)?.outlinedMatch(in: layout) else { return }
            // A short document can have an empty viewport range between layout passes.
            if let viewport = layout.textViewportLayoutController.viewportRange, !viewport.isEmpty {
                guard let visible = target.intersection(viewport) else { return }
                target = visible
            }
            let origin = convert(editor.textContainerOrigin, from: editor)
            layout.enumerateTextSegments(in: target, type: .highlight, options: [.rangeNotRequired]) { _, frame, _, _ in
                let box = frame.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -0.5, dy: -1)
                if box.intersects(dirtyRect) {
                    let path = NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2)
                    NSColor.white.setStroke()
                    path.lineWidth = 2
                    path.stroke()
                    editor.typography.primaryTextColor.setStroke()
                    path.lineWidth = 1.5
                    path.stroke()
                }
                return true
            }
        }
    }

    private var findOutline: FindOutline?

    // AppKit can report an infinite visibleRect before the editor is
    // attached to a scroll view. A subview always needs a finite frame.
    private var findOutlineFrame: NSRect {
        let clipped = bounds.intersection(visibleRect)
        return clipped.isEmpty ? .zero : clipped
    }

    func showFindOutline(_ visible: Bool) {
        if !visible {
            findOutline?.removeFromSuperview()
            findOutline = nil
        } else if let findOutline {
            findOutline.frame = findOutlineFrame
            findOutline.needsDisplay = true
        } else {
            let outline = FindOutline(frame: findOutlineFrame)
            addSubview(outline)
            findOutline = outline
        }
    }

    override func layout() {
        super.layout()
        (delegate as? RichNoteTextViewCoordinator)?.refreshFindViewport()
        findOutline?.frame = findOutlineFrame
        findOutline?.needsDisplay = true
    }

    // Keep scrolling and selection active across the entire window, including its margins.
    private func updateReadingMargins() {
        let extra = max(0, frame.width - NoteTypography.columnWidth(for: typography.baseFontSize))
        var inset = NoteTypography.textInset
        inset.width += floor(extra / 2)
        if textContainerInset != inset { textContainerInset = inset }
    }

    var onRequestFind: (() -> Void)?
    var onAdjustFontSize: ((Double) -> Void)?
    var onCompositionStateChanged: ((Bool) -> Void)?
    var onEditorFocus: (() -> Void)?
    var shouldFocusOnWindowAttach = false

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        // AppKit's pasteAsPlainText still checks the legacy type name before
        // reading. Advertise both names for plain text, never HTML or RTF.
        [.string, .init("NSStringPboardType")]
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onEditorFocus?()
        return true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    // AppKit composites the floating scroll layer separately during landing.
    // An opaque paper fill keeps empty lines clickable and prevents a white
    // rectangle from showing through the writing area.
    private func updateFloatingPaper() {
        guard window is FloatingNotePanel, let scroll = enclosingScrollView else { return }
        scroll.drawsBackground = true
        scroll.backgroundColor = typography.tokens.surfaceFill.nsColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeInputPosition()
        updateFloatingPaper()
        guard shouldFocusOnWindowAttach, isEditable, let window else { return }
        // The paper animation can attach the editor before this nonactivating panel
        // becomes key. Select its local responder without activating the app.
        let waitingForKey = (window as? DeckPanel)?.allowsKeyFocus == true && window.firstResponder === window
        guard window.isKeyWindow || waitingForKey else { return }
        shouldFocusOnWindowAttach = false
        if window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
    }

    // An IME can ask about a previous composition or a long marked range
    // whose first line has scrolled away. NSTextView returns .zero in both
    // cases, placing the candidate window at the bottom-left of the display.
    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let length = textStorage?.length ?? 0
        if (0...length).contains(range.location), range.length >= 0 {
            let bounded = NSRange(location: range.location, length: min(range.length, length - range.location))
            var rect = super.firstRect(forCharacterRange: bounded, actualRange: actualRange)
            if rect.height > 0, rect.origin.x.isFinite, rect.origin.y.isFinite {
                // TextKit 2 omits the hanging indent for zero-length
                // requests on wrapped lines. The live selection segment
                // uses the same origin as the marked glyphs.
                if bounded.length == 0, length > 0, textLayoutManager != nil, let window,
                   let style = textStorage?.attribute(.paragraphStyle, at: min(bounded.location, length - 1),
                                                      effectiveRange: nil) as? NSParagraphStyle,
                   style.headIndent != 0 {
                    let segment = insertionRect(in: bounded)
                    if segment.height > 0 {
                        let point = NSPoint(x: segment.minX + textContainerOrigin.x, y: 0)
                        rect.origin.x = window.convertPoint(toScreen: convert(point, to: nil)).x
                    }
                }
                // Some input methods discard a zero-width caret as empty.
                if rect.size.width == 0 { rect.size.width = 1 }
                return rect
            }
        }

        // Resolve the current UTF-16 insertion point against the live text
        // container so scrolling, insets and screen offsets apply exactly once.
        let selection = selectedRange()
        let location = selection.location == NSNotFound ? markedRange().location : selection.location
        let caret = NSRange(location: max(0, min(location, length)), length: 0)
        guard let window else {
            return super.firstRect(forCharacterRange: caret, actualRange: actualRange)
        }
        var rect = insertionRect(in: caret)
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        rect.size.width = 1
        if rect.height <= 0 { rect.size.height = typography.paragraphStyle(for: .body).minimumLineHeight }
        let viewport = visibleRect
        if !viewport.isEmpty {
            rect.size.height = min(rect.height, viewport.height)
            rect.origin.x = max(viewport.minX, min(rect.minX, viewport.maxX - rect.width))
            rect.origin.y = max(viewport.minY, min(rect.minY, viewport.maxY - rect.height))
        }
        actualRange?.pointee = caret
        return window.convertToScreen(convert(rect, to: nil))
    }

    /// Snapshot only a visible caret. The IME fallback deliberately clamps
    /// offscreen positions and would pull a reader back to the old selection.
    func caretRestorationForResize() -> (() -> Void)? {
        let caret = selectedRange()
        guard isEditable, !hasMarkedText(), selectedRanges.count == 1, caret.length == 0,
              let window, let noteID = (delegate as? RichNoteTextViewCoordinator)?.lastAppliedNoteID,
              let layout = textLayoutManager, let viewport = layout.textViewportLayoutController.viewportRange,
              let location = layout.location(layout.documentRange.location, offsetBy: caret.location),
              viewport.location.compare(location) != .orderedDescending,
              viewport.endLocation.compare(location) != .orderedAscending else { return nil }
        let rect = insertionRect(in: caret)
        let y = rect.midY + textContainerOrigin.y
        guard rect.height > 0, visibleRect.minY <= y, y < visibleRect.maxY else { return nil }
        return { [weak self, weak window] in
            guard let self, let window, self.window === window, window.firstResponder === self,
                  (delegate as? RichNoteTextViewCoordinator)?.lastAppliedNoteID == noteID,
                  isEditable, !hasMarkedText(), selectedRanges.count == 1, selectedRange() == caret else { return }
            scrollRangeToVisible(caret)
        }
    }

    private func insertionRect(in caret: NSRange) -> CGRect {
        // Accessing layoutManager on a TextKit 2 editor changes layout
        // engines and silently commits the text currently being composed.
        if let manager = textLayoutManager {
            guard let content = manager.textContentManager,
                  let location = content.location(content.documentRange.location, offsetBy: caret.location) else {
                return .zero
            }
            var result = CGRect.zero
            manager.enumerateTextSegments(in: NSTextRange(location: location), type: .selection, options: .rangeNotRequired) {
                _, frame, _, _ in
                result = frame
                return false
            }
            return result
        }
        guard let layoutManager, let textContainer else { return .zero }
        layoutManager.ensureLayout(forCharacterRange: caret)
        let glyphs = layoutManager.glyphRange(forCharacterRange: caret, actualCharacterRange: nil)
        return layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
    }

    private var positionObservers: [NSObjectProtocol] = []

    isolated deinit {
        for token in positionObservers { NotificationCenter.default.removeObserver(token) }
    }

    // Window movement and scrolling can move the insertion point without
    // a key event or selection change to invalidate the input context.
    private func observeInputPosition() {
        let center = NotificationCenter.default
        for token in positionObservers { center.removeObserver(token) }
        positionObservers.removeAll()
        guard let window else { return }
        func observe(_ name: Notification.Name, _ object: NSObject) {
            positionObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.hasMarkedText() else { return }
                    self.inputContext?.invalidateCharacterCoordinates()
                }
            })
        }
        observe(NSWindow.didMoveNotification, window)
        observe(NSWindow.didResizeNotification, window)
        if let clip = enclosingScrollView?.contentView {
            observe(NSView.boundsDidChangeNotification, clip)
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard isEditable else { return }
        // Input methods can start composition directly, without a window keyDown.
        // Reveal the live insertion point before AppKit asks for its screen rect.
        (window as? DeckPanel)?.tabFlight?.finish()
        (window as? FloatingNotePanel)?.arrival?.finish()
        let oldLength = textStorage?.length ?? 0
        var span = originalCompositionSpan(replacing: replacementRange)
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        span?.range.length += (textStorage?.length ?? 0) - oldLength
        composition = hasMarkedText() ? span : nil
        onCompositionStateChanged?(hasMarkedText())
    }

    override func unmarkText() {
        let marked = markedRange()
        let hadMarkedText = hasMarkedText()
        super.unmarkText()
        let stillMarked = hasMarkedText()
        if !stillMarked { composition = nil }
        onCompositionStateChanged?(stillMarked)
        if hadMarkedText && !stillMarked {
            if let storage = textStorage, marked.location != NSNotFound, NSMaxRange(marked) <= storage.length {
                storage.beginEditing()
                NoteTypography.keepChineseUpright(in: storage, range: marked)
                storage.endEditing()
            }
            // Ensure committed IME composition is picked up by the delegate after markedText clears.
            didChangeText()
        }
    }

    // The public clipboard stays plain text. On copies between StickyNote
    // editors carry just the UTF-16 positions of generated dash prefixes.
    private static let dashOffsets = NSPasteboard.PasteboardType("com.stickynote.dash-offsets")

    override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard super.writeSelection(to: board, types: types) else { return false }
        let selection = selectedRange()
        guard selectedRanges.count == 1, selection.length >= 2, let storage = textStorage else { return true }
        var offsets: [Int] = []
        storage.enumerateAttribute(.noteDashMarker, in: selection) { marker, range, _ in
            if marker != nil && range.length >= 2 { offsets.append(range.location - selection.location) }
        }
        if !offsets.isEmpty {
            board.addTypes([Self.dashOffsets], owner: nil)
            board.setPropertyList(offsets, forType: Self.dashOffsets)
        }
        return true
    }

    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard isEditable else { return false }
        // AppKit can copy hidden attributes from either side of a plain
        // paste. Use the cleaned typing style next to imported italics too.
        let range = selectedRange()
        func importedItalic(at index: Int, in storage: NSTextStorage) -> Bool {
            index >= 0 && index < storage.length && storage.attribute(.noteImportedItalic, at: index, effectiveRange: nil) != nil
        }
        guard !hasMarkedText(), selectedRanges.count == 1, let storage = textStorage,
              readablePasteboardTypes.contains(type), let value = board.string(forType: .string),
              value.contains("– ") || value.contains("• ") || importedItalic(at: range.location, in: storage) ||
              importedItalic(at: range.location - 1, in: storage) else {
            return super.readSelection(from: board, type: type)
        }
        let offsets = board.propertyList(forType: Self.dashOffsets) as? [Int] ?? []
        let atStart = storage.mutableString.lineRange(for: NSRange(location: range.location, length: 0)).location == range.location
        let copy = NSMutableAttributedString(string: value, attributes: styledTypingAttributes(typingAttributes))
        let text = copy.mutableString
        var label = typography.attributes()
        label[.noteDashMarker] = true
        for offset in offsets.prefix(text.length / 2) where offset >= 0 && offset <= text.length - 2 {
            guard text.character(at: offset) == 0x2013, text.character(at: offset + 1) == 32,
                  offset == 0 ? atStart : text.character(at: offset - 1) == 10 else { continue }
            copy.setAttributes(label, range: NSRange(location: offset, length: 2))
        }
        guard shouldChangeText(in: range, replacementString: value) else { return false }
        storage.replaceCharacters(in: range, with: copy)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + text.length, length: 0))
        return true
    }

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        // Strip foreign web/app styles on paste to keep Apple Notes HTML clean and theme-consistent.
        pasteAsPlainText(sender)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard isEditable else { return }
        let insertedText: String?
        if let plain = string as? String {
            insertedText = plain
        } else if let attributed = string as? NSAttributedString {
            insertedText = attributed.string
        } else {
            insertedText = nil
        }

        // AppKit calls textDidChange even when an empty commit only removes
        // the IME's provisional insertion. A replaced selection or a larger
        // deletion, on the other hand, is a real edit.
        if insertedText == "", hasMarkedText(), let composition, composition.original.length == 0,
           (replacementRange.location == NSNotFound ? markedRange() : replacementRange) == composition.range {
            isCancellingMarkedInsertion = true
        }
        defer { isCancellingMarkedInsertion = false }

        if let text = string as? NSAttributedString {
            let attributes = typingAttributes
            let block = (attributes[.noteBlockStyle] as? String).flatMap(NoteBlockStyle.init(rawValue:)) ?? .body
            let font = attributes[.font] as? NSFont ?? typography.font(for: block)
            let input = typingStyle.applying(to: text, fallback: font, block: block, strikeColor: typography.secondaryTextColor)
            let target = replacementRange.location == NSNotFound
                ? (hasMarkedText() ? markedRange() : selectedRange()) : replacementRange
            super.insertText(input, replacementRange: replacementRange)
            restoreRunSizes(in: input, at: target.location)
        } else {
            super.insertText(string, replacementRange: replacementRange)
        }
        // Always re-sync composition state because CJK IME commits often call insertText without unmarkText.
        if !hasMarkedText() { composition = nil }
        onCompositionStateChanged?(hasMarkedText())

        guard isEditable, !hasMarkedText(), insertedText == " " else { return }
        applyLineStartMarkdownTriggerIfMatched()
    }

    // NSTextView scales attributed runs to the caret size. Restore our explicit
    // code and regular runs without changing the style of the next keystroke.
    private func restoreRunSizes(in input: NSAttributedString, at start: Int) {
        guard let storage = textStorage, input.length > 0, !hasMarkedText(),
              start >= 0, start <= storage.length - input.length,
              selectedRange().location == start + input.length else { return }
        let range = NSRange(location: start, length: input.length)
        guard storage.mutableString.substring(with: range).utf16.elementsEqual(input.string.utf16) else { return }
        storage.beginEditing()
        input.enumerateAttributes(in: NSRange(location: 0, length: input.length)) { attributes, run, _ in
            let index = start + run.location
            guard attributes[.noteBlockStyle] != nil,
                  let font = NoteTypography.sourceFont(in: attributes),
                  let actual = storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont,
                  actual.pointSize != font.pointSize else { return }
            // Rebuild CJK fallback and slant at the corrected size. An explicit
            // regular run must not inherit the caret's code tag during export.
            let span = NSRange(location: index, length: run.length)
            storage.removeAttribute(.noteSourceFont, range: span)
            if attributes[.noteMonospace] == nil { storage.removeAttribute(.noteMonospace, range: span) }
            storage.addAttribute(.font, value: font, range: span)
        }
        storage.endEditing()
    }

    override func insertNewline(_ sender: Any?) {
        guard isEditable else { return }
        guard !hasMarkedText(), let storage = textStorage else {
            super.insertNewline(sender)
            return
        }

        let selection = selectedRange()
        let nsString = storage.string as NSString
        let clampedLocation = min(selection.location, nsString.length)
        let lineRange = nsString.lineRange(for: NSRange(location: clampedLocation, length: 0))
        let contentRange = FormattingCommands.trimmedLineEndingRange(lineRange, in: nsString)

        let previousBlockRaw = lineRange.length > 0
            ? storage.attribute(.noteBlockStyle, at: lineRange.location, effectiveRange: nil) as? String
            : typingAttributes[.noteBlockStyle] as? String
        let previousBlock = previousBlockRaw.flatMap(NoteBlockStyle.init(rawValue:)) ?? .body

        // Only evaluate list continuation when the cursor is at the end of the line (with no selection).
        if selection.length == 0, selection.location == NSMaxRange(contentRange),
           previousBlock == .body, contentRange.length > 0, !storage.isListContinuation(at: contentRange.location),
           storage.paragraphMarker(in: contentRange) != nil,
           storage.attribute(.link, at: contentRange.location, effectiveRange: nil) == nil,
           storage.attribute(.noteMonospace, at: contentRange.location, effectiveRange: nil) == nil {
            switch MarkdownInputRules.evaluateReturnKey(currentLine: nsString.substring(with: contentRange)) {
            case .exitList:
                // Remove the entire empty list item (prefix + any trailing spaces) in one clean edit.
                if shouldChangeText(in: contentRange, replacementString: "") {
                    storage.beginEditing()
                    storage.deleteCharacters(in: contentRange)
                    storage.endEditing()
                    didChangeText()
                    typingAttributes = typography.attributes(for: .body)
                }
                return

            case .continueWithPrefix(let nextPrefix):
                let undo = undoManager
                undo?.beginUndoGrouping()
                defer { undo?.endUndoGrouping() }

                let combined = "\n" + nextPrefix
                let insertRange = NSRange(location: selection.location, length: 0)
                if shouldChangeText(in: insertRange, replacementString: combined) {
                    let bodyAttrs = typography.attributes(for: .body)
                    storage.beginEditing()
                    let addition = NSMutableAttributedString(string: combined, attributes: bodyAttrs)
                    if nextPrefix == "– " {
                        addition.addAttribute(.noteDashMarker, value: true, range: NSRange(location: 1, length: 2))
                    }
                    storage.insert(addition, at: selection.location)
                    storage.endEditing()
                    didChangeText()
                    setSelectedRange(NSRange(location: selection.location + combined.utf16.count, length: 0))
                    typingAttributes = bodyAttrs
                }
                return

            case .none:
                break
            }
        }

        super.insertNewline(sender)

        // Continue a heading in a new body paragraph.
        if previousBlock.isHeading {
            FormattingCommands.applyBlockStyle(.body, toLineAt: selectedRange().location, in: self, typography: typography)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           let index = characterIndexAtPoint(convert(event.locationInWindow, from: nil)),
           let url = safeLinkURL(at: index) {
            NSWorkspace.shared.open(url)
            return
        }
        super.mouseDown(with: event)
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        guard NSApp.currentEvent?.modifierFlags.contains(.command) == true else {
            // Require ⌘+Click to follow links so plain clicking places the cursor for editing.
            setSelectedRange(NSRange(location: charIndex, length: 0))
            return
        }

        let resolvedURL: URL?
        if let url = link as? URL {
            resolvedURL = url
        } else if let raw = link as? String {
            resolvedURL = URL(string: raw)
        } else {
            resolvedURL = nil
        }

        if let safeURL = resolvedURL, ContentSafetyInspector.isSafeLinkURL(safeURL) {
            NSWorkspace.shared.open(safeURL)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleEditorShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // A nonactivating panel can receive the keystroke directly without
        // AppKit trying the menu or the view's key equivalent first.
        if handleEditorShortcut(event) { return }
        super.keyDown(with: event)
    }

    private func handleEditorShortcut(_ event: NSEvent) -> Bool {
        guard !event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              window?.firstResponder === self else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .command {
            switch key {
            case "c":
                copy(nil)
                return true
            case "x":
                if isEditable && !hasMarkedText() { cut(nil) }
                return true
            case "v":
                if isEditable && !hasMarkedText() { paste(nil) }
                return true
            case "a":
                selectAll(nil)
                return true
            case "z":
                undoEdit(nil)
                return true
            default:
                break
            }
        }

        if flags == [.command, .shift], key == "z" {
            redoEdit(nil)
            return true
        }

        let pressed = HotKeyShortcut.from(event)
        func matches(_ command: ShortcutCommand) -> Bool {
            command.binding(in: shortcutSettings)?.accepts(pressed) == true
        }

        if matches(.togglePin) {
            return (window as? NotePinShortcutTarget)?.handlePinShortcut(event) ?? false
        } else if matches(.find) {
            onRequestFind?()
        } else if matches(.increaseFontSize) {
            onAdjustFontSize?(1)
        } else if matches(.decreaseFontSize) {
            onAdjustFontSize?(-1)
        } else if matches(.bold) {
            if isEditable && !hasMarkedText() { FormattingCommands.toggleBold(in: self, typography: typography) }
        } else if matches(.italic) {
            if isEditable && !hasMarkedText() { FormattingCommands.toggleItalic(in: self, typography: typography) }
        } else if matches(.underline) {
            FormattingCommands.toggleUnderline(in: self)
        } else if matches(.strikethrough) {
            if isEditable && !hasMarkedText() { FormattingCommands.toggleStrikethrough(in: self, typography: typography) }
        } else {
            return false
        }
        return true
    }

    // MARK: - Private Helpers

    private func applyLineStartMarkdownTriggerIfMatched() {
        guard let storage = textStorage else { return }
        let selection = selectedRange()
        guard selection.length == 0 else { return }

        let nsString = storage.string as NSString
        let lineRange = nsString.lineRange(for: NSRange(location: min(selection.location, nsString.length), length: 0))
        let prefixLength = selection.location - lineRange.location
        // The longest possible trigger is six digits followed by ". ".
        guard prefixLength > 0, prefixLength <= 8,
              selection.location <= nsString.length,
              !isQuote(at: lineRange.location) else { return }

        let replaceRange = NSRange(location: lineRange.location, length: prefixLength)
        let lineUpToCursor = nsString.substring(with: replaceRange)
        guard let action = MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: lineUpToCursor) else { return }
        switch action {
        case .applyTitle:
            replacePrefix(in: replaceRange, with: "", blockStyle: .title)
        case .applyHeading:
            replacePrefix(in: replaceRange, with: "", blockStyle: .heading)
        case .insertDash:
            replacePrefix(in: replaceRange, with: "– ", blockStyle: .body)
        case .insertOrdered(let number):
            replacePrefix(in: replaceRange, with: "\(number). ", blockStyle: .body)
        }
    }

    private func replacePrefix(in range: NSRange, with replacement: String, blockStyle: NoteBlockStyle) {
        guard let storage = textStorage else { return }
        let undo = undoManager
        undo?.beginUndoGrouping()
        defer { undo?.endUndoGrouping() }

        var attrs = typography.attributes(for: blockStyle)
        if replacement == "– " { attrs[.noteDashMarker] = true }
        let result = NSMutableAttributedString(string: replacement, attributes: attrs)
        // Replace the marker and restyle the rest of the line together so
        // layout, undo and the save observer all receive one complete edit.
        var edit = storage.mutableString.lineRange(for: range)
        let remainder = NSRange(location: NSMaxRange(range), length: NSMaxRange(edit) - NSMaxRange(range))
        if remainder.length > 0 {
            result.append(storage.attributedSubstring(from: remainder))
            typography.restyle(result, as: blockStyle)
        }
        if let boundary = FormattingCommands.listBoundary(before: range.location, in: storage) {
            result.insert(boundary, at: 0)
            edit = NSRange(location: edit.location - 1, length: edit.length + 1)
        }
        guard shouldChangeText(in: edit, replacementString: result.string) else { return }

        storage.replaceCharacters(in: edit, with: result)
        didChangeText()
        let caret = NSRange(location: range.location + replacement.utf16.count, length: 0)
        setSelectedRange(caret)
        registerParagraphSelection(before: NSRange(location: range.location, length: 0), after: caret)
        typingAttributes = typography.attributes(for: blockStyle)
    }

    func characterIndexAtPoint(_ pointInView: NSPoint) -> Int? {
        guard let window, let storage = textStorage, storage.length > 0 else { return nil }
        // Native hit testing works with both TextKit engines. Reject the
        // nearest character returned for clicks in the empty margins.
        let point = window.convertPoint(toScreen: convert(pointInView, to: nil))
        let index = characterIndex(for: point)
        guard index >= 0, index < storage.length else { return nil }
        let glyph = super.firstRect(forCharacterRange: storage.mutableString.rangeOfComposedCharacterSequence(at: index), actualRange: nil)
        return !glyph.isEmpty && glyph.insetBy(dx: -4, dy: -2).contains(point) ? index : nil
    }

    private func safeLinkURL(at charIndex: Int) -> URL? {
        guard let storage = textStorage, charIndex >= 0, charIndex < storage.length else { return nil }
        guard let value = storage.attribute(.link, at: charIndex, effectiveRange: nil) else { return nil }
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        guard let url, ContentSafetyInspector.isSafeLinkURL(url) else { return nil }
        return url
    }
}
