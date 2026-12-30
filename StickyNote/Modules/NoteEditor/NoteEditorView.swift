import AppKit
import SwiftUI

private extension ConflictedNoteDraft {
    func editorContent(for id: NoteID, confirmedAt: Date? = nil) -> NoteContent {
        NoteContent(id: id, title: title, htmlBody: localHTMLBody, plainText: localPlainText,
                    attachmentCount: 0, isLocked: false, modifiedAt: confirmedAt ?? remoteModifiedAt)
    }
}

/// Shared editor for the edge deck and floating windows.
struct NoteEditorView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(ThemeManager.self) private var themeManager
    @Environment(AppSettings.self) private var appSettings
    @Environment(\.deckPaperScheme) private var deckPaperScheme
    @Environment(\.colorScheme) private var colorScheme

    let noteID: NoteID
    let codec: AppleNotesHTMLCodec
    let onDetachToFloating: (() -> Void)?
    let onBeginHeaderDetachDrag: ((HeaderDetachDragContext) -> HeaderDetachDragHandoff?)?
    let onFallbackHeaderDropDetach: ((CGPoint) -> Void)?
    let onHeaderDragStateChanged: ((Bool) -> Void)?
    let onHeaderPullOffsetChanged: ((CGFloat) -> Void)?
    let onClose: (() -> Void)?
    let onNoteRemoved: ((NoteID) -> Void)?
    let onCompositionStateChanged: ((Bool) -> Void)?
    let onUserActivity: (() -> Void)?

    @State private var viewState: EditorViewState
    @State private var renderedText: NSAttributedString = NSAttributedString()
    @State private var debounceBox = NoteEditorDebounceBox()
    @State private var hasPendingLocalEncode: Bool = false
    @State private var documentVersion: Int = 0
    @State private var reloadToken: Int = 0
    @State private var latestConfirmedModifiedAt: Date?
    @State private var isShowingFindBar: Bool = false
    @State private var isShortPaper = false
    @State private var findQuery: String = ""
    @State private var matchCount = 0
    @State private var activeMatchIndex: Int = 0
    @State private var findNavigationToken = 0
    @State private var focusRestoreToken: Int = 0
    @State private var paragraph = NoteParagraphFormat.plain
    @State private var inlineStyle = NoteInlineStyle()
    @State private var transientActionError: AppMessage?
    private enum EditorAction { case reveal, mutation }
    @State private var activeAction: EditorAction?
    private var isPerformingAction: Bool { activeAction != nil }
    @State private var isComposingIME: Bool = false
    @State private var deferredPromotionReview: NoteID?
    @State private var isEditorHovered: Bool = false

    init(
        noteID: NoteID,
        codec: AppleNotesHTMLCodec = AppleNotesHTMLCodec(),
        initialContent: NoteContent? = nil,
        initialListReview: NoteListReview? = nil,
        initialConflictedDraft: ConflictedNoteDraft? = nil,
        initialTokens: ThemeSurfaceTokens? = nil,
        initialFontSize: Double = AppSettings.defaultEditorFontSize,
        onDetachToFloating: (() -> Void)? = nil,
        onBeginHeaderDetachDrag: ((HeaderDetachDragContext) -> HeaderDetachDragHandoff?)? = nil,
        onFallbackHeaderDropDetach: ((CGPoint) -> Void)? = nil,
        onHeaderDragStateChanged: ((Bool) -> Void)? = nil,
        onHeaderPullOffsetChanged: ((CGFloat) -> Void)? = nil,
        onClose: (() -> Void)? = nil,
        onNoteRemoved: ((NoteID) -> Void)? = nil,
        onCompositionStateChanged: ((Bool) -> Void)? = nil,
        onUserActivity: (() -> Void)? = nil
    ) {
        self.noteID = noteID
        self.codec = codec
        self.onDetachToFloating = onDetachToFloating
        self.onBeginHeaderDetachDrag = onBeginHeaderDetachDrag
        self.onFallbackHeaderDropDetach = onFallbackHeaderDropDetach
        self.onHeaderDragStateChanged = onHeaderDragStateChanged
        self.onHeaderPullOffsetChanged = onHeaderPullOffsetChanged
        self.onClose = onClose
        self.onNoteRemoved = onNoteRemoved
        self.onCompositionStateChanged = onCompositionStateChanged
        self.onUserActivity = onUserActivity

        // Render the local draft or cached note on the first frame, before revalidation.
        if let tokens = initialTokens,
           let content = initialConflictedDraft?.editorContent(for: noteID) ?? initialContent,
           content.id == noteID {
            let decoded = codec.decodeToAttributedString(
                content: content,
                tokens: tokens,
                baseFontSize: initialFontSize
            )
            let state = EditorViewState.loaded(content, using: codec)
            // Approval for the remote version never applies to a conflict draft.
            _viewState = State(initialValue: initialConflictedDraft == nil ? state.applyingListReview(initialListReview) : state)
            _renderedText = State(initialValue: decoded)
            _latestConfirmedModifiedAt = State(initialValue: content.modifiedAt)
            _documentVersion = State(initialValue: 1)
        } else {
            _viewState = State(initialValue: .loading)
        }
    }

    private var workspaceNote: WorkspaceNote? {
        workspaceStore.note(for: noteID)
    }

    private var noteColor: NoteColor {
        workspaceNote?.color ?? .yellow
    }

    private var surfaceTokens: ThemeSurfaceTokens {
        if let deckPaperScheme {
            return themeManager.deckPaper(for: noteColor, scheme: deckPaperScheme, expanded: true)
        }
        return themeManager.tokens(for: noteColor, colorScheme: colorScheme)
    }

    private var protection: NoteProtectionReason? {
        if case .readOnly(_, let reason) = viewState { return reason }
        return nil
    }

    // This local preference is independent of the original's format and lock state.
    private var manuallyReadOnly: Bool {
        workspaceNote?.uiState.isReadOnly == true
    }

    private var unlockAction: (() -> Void)? {
        manuallyReadOnly ? { setReadOnly(false) } : nil
    }

    private func setReadOnly(_ value: Bool) {
        guard debounceBox.activeNoteID == noteID, currentLoadedContent?.id == noteID,
              !isPerformingAction, !isComposingIME,
              workspaceStore.setReadOnly(value, for: noteID) else { return }
        // Keep the live text storage, selection and undo stack. renderedText can
        // still be the original snapshot when a recent edit is awaiting a receipt.
        if value, let editor = debounceBox.editor, editor.lastAppliedNoteID == noteID {
            editor.textView?.isEditable = false
        } else if !value, protection == nil {
            focusRestoreToken += 1
        }
    }

    private var canFind: Bool {
        switch viewState {
        case .failed, .readOnly(_, .passwordProtected): false
        default: true
        }
    }

    private var isEditableState: Bool {
        if case .editable = viewState {
            return !manuallyReadOnly
        }
        return false
    }

    private var canRetryRead: Bool {
        workspaceStore.unverifiedReads[noteID] != nil ||
            (workspaceStore.lastLoadErrorRevision != nil && workspaceStore.lastErrorNoteID == noteID)
    }

    private var editorError: String? {
        if let error = workspaceStore.unverifiedReads[noteID] { return error.localizedDescription }
        if canRetryRead {
            return workspaceStore.lastErrorMessage
        }
        return transientActionError?.text
    }

    private var activeConflictDraft: ConflictedNoteDraft? {
        workspaceStore.conflictedDrafts[noteID]
    }

    // Access to the original does not require edit permission. A local draft
    // has no target until Notes supplies its ID, and a deleted one only has history.
    private var openInNotesAction: (() -> Void)? {
        guard !noteID.isLocalDraft, activeConflictDraft?.isDeletedRemotely != true,
              workspaceNote != nil || activeConflictDraft != nil else { return nil }
        return openInNotesApp
    }

    private var canArchive: Bool {
        guard activeConflictDraft == nil, let archiveID = workspaceStore.archiveFolderID else { return false }
        return archiveID != workspaceStore.activeFolderID
    }

    private var loadTaskIdentifier: String {
        // An uncached tab can be opened while its context-menu delete is
        // checking Notes. Retry after that operation without reinstalling
        // an already mounted document or disturbing the user's selection.
        let waiting = currentLoadedContent?.id != noteID && workspaceStore.isRemovingNote(noteID)
        return "\(noteID.rawValue)#\(reloadToken)#\(waiting)"
    }

    private var conflictButton: NoteConflictBannerView? {
        guard let conflictDraft = activeConflictDraft else { return nil }
        return NoteConflictBannerView(
            draft: conflictDraft,
            tokens: surfaceTokens,
            isBusy: isPerformingAction || isComposingIME || hasPendingLocalEncode,
            onUnlock: unlockAction,
            onResolve: resolveConflict,
            onRecreateAsNewNote: recreateDeletedNoteAsNew,
            onDiscardDeletedNote: discardDeletedNote,
            onCopyLocalText: copyLocalEditorTextToPasteboard,
            onOpenInNotes: openInNotesAction,
            onLocateCharacter: {
                guard debounceBox.editor?.lastAppliedNoteID == noteID,
                      let view = debounceBox.editor?.textView, !view.hasMarkedText() else { return }
                let range = (view.string as NSString).rangeOfCharacter(from: ConflictedNoteDraft.unsupportedWhitespace)
                guard range.location != NSNotFound else { return }
                view.setSelectedRange(range)
                view.scrollRangeToVisible(range)
                focusRestoreToken += 1
            }
        )
    }

    private var editorHeader: some View {
        NoteEditorHeaderView(
            noteID: noteID,
            tokens: surfaceTokens,
            isNoteHovered: isEditorHovered,
            hasPendingSave: workspaceStore.isPendingDraftNote(noteID)
                || workspaceStore.pendingSaveNoteIDs.contains(noteID) || hasPendingLocalEncode,
            conflict: conflictButton,
            readOnly: readOnlyButton,
            onLock: isEditableState ? { setReadOnly(true) } : nil,
            canArchive: canArchive,
            isPerformingAction: isPerformingAction || isComposingIME,
            canFind: canFind,
            onToggleFind: toggleFindBar,
            onArchive: { removeNote(.archive) },
            onDetachToFloating: onDetachToFloating,
            onBeginHeaderDetachDrag: onBeginHeaderDetachDrag,
            onFallbackHeaderDropDetach: onFallbackHeaderDropDetach,
            onHeaderDragStateChanged: onHeaderDragStateChanged,
            onHeaderPullOffsetChanged: onHeaderPullOffsetChanged,
            onClose: onClose
        )
    }

    private var readOnlyButton: NoteProtectionBannerView? {
        guard let content = currentLoadedContent, content.id == noteID,
              manuallyReadOnly || protection != nil else { return nil }
        let version = documentVersion
        let reason = protection
        return NoteProtectionBannerView(
            noteID: noteID,
            version: version,
            reason: reason,
            tokens: surfaceTokens,
            isBusy: isPerformingAction || isComposingIME,
            onOpenInNotes: openInNotesAction,
            onUnlock: unlockAction,
            onConfirm: {
                guard let reason, reason.canConfirmEditing, version == documentVersion,
                      debounceBox.activeNoteID == noteID, !isPerformingAction, !manuallyReadOnly,
                      activeConflictDraft == nil, case .readOnly(let visible, let current) = viewState,
                      current == reason, visible.matchesSnapshot(content) else { return }
                guard workspaceStore.confirmEditorList(content, reason: reason) else { return }
                viewState = .editable(content)
                focusRestoreToken += 1
            }
        )
    }

    // Read-only and editable documents share selection and Find. Only the editable
    // view may register a live snapshot or participate in composition and saves.
    private func document(readOnly: Bool) -> some View {
        RichNoteTextView(
            noteID: noteID,
            promotedFromNoteID: workspaceStore.promotedOrigin(for: noteID),
            attributedText: renderedText,
            documentVersion: documentVersion,
            isEditable: !readOnly && !manuallyReadOnly && activeAction != .mutation,
            tokens: surfaceTokens,
            baseFontSize: appSettings.editorFontSize,
            findQuery: isShowingFindBar ? findQuery : "",
            activeFindMatchIndex: activeMatchIndex,
            findNavigationToken: findNavigationToken,
            focusRestoreToken: focusRestoreToken,
            onTextEdited: { if !readOnly { handleTextEdited() } },
            onWillReplaceDocument: { previousID, view in
                guard !readOnly, debounceBox.encodeTask != nil, let previous = view.committedSnapshot() else { return }
                debounceBox.latestSnapshot = (previousID, previous)
            },
            onRegisterEditor: { editor in
                // A panel can keep key status while its text view regains focus.
                editor.textView?.onEditorFocus = { [weak editor, weak store = workspaceStore] in
                    guard let id = editor?.lastAppliedNoteID else { return }
                    store?.editorReturned(to: id, via: .focus)
                }
                guard !readOnly else { return }
                debounceBox.editor = editor
                editor.onWillReplaceSelection = { id in
                    debounceBox.checkpoint(for: id, codec: codec, store: workspaceStore)
                }
                editor.onFormattingChanged = { style, format in
                    if inlineStyle != style { inlineStyle = style }
                    if paragraph != format { paragraph = format }
                }
            },
            onMatchesUpdated: { count in
                if matchCount != count { matchCount = count }
                if activeMatchIndex >= count { activeMatchIndex = 0 }
            },
            onRequestFind: toggleFindBar,
            onAdjustFontSize: { appSettings.editorFontSize += $0 },
            onCompositionStateChanged: { composing in
                guard !readOnly else { return }
                if isComposingIME != composing { isComposingIME = composing }
                onCompositionStateChanged?(composing)
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        NoteEditorFooterBarView(
            noteID: noteID,
            noteColor: noteColor,
            tokens: surfaceTokens,
            isEditable: isEditableState,
            protection: protection,
            isPerformingAction: isPerformingAction,
            onSelectColor: { workspaceStore.setColor($0, for: noteID) },
            currentBlockStyle: {
                guard let view = debounceBox.editor?.textView else { return nil }
                return FormattingCommands.selectableBlockStyle(in: view)
            },
            inlineStyle: inlineStyle,
            paragraph: paragraph,
            onExecuteCommand: triggerEditorCommand,
            deletionRevision: { debounceBox.revision },
            onDelete: { removeNote(.delete) },
            onOpenInNotes: openInNotesAction
        )
    }

    private var findBar: some View {
        HStack(spacing: 0) {
            NoteFindBarView(
                query: Binding(get: { findQuery }, set: {
                    // TextField writes its current value again on Return and focus loss.
                    guard $0 != findQuery else { return }
                    findQuery = $0
                    activeMatchIndex = 0
                }),
                matchCount: matchCount,
                activeMatchIndex: activeMatchIndex,
                tokens: surfaceTokens,
                onPrevious: { stepMatch(-1) },
                onNext: { stepMatch(1) },
                onClose: closeFindBar
            )
            .environment(\.editorIconWidth, isShortPaper ? 21 : EditorToolbarIconButton.size)
            if isShortPaper, let openInNotesAction {
                let label = localized("在 Apple 备忘录中打开")
                EditorToolbarIconButton(title: label, systemImage: "arrow.up.right", tokens: surfaceTokens,
                                        isDisabled: isPerformingAction, help: label, action: openInNotesAction)
                    .padding(.trailing, 7)
                    .padding(.bottom, 4)
            }
        }
        .padding(.top, 4)
        .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: isShortPaper ? 6 : -6)))
    }

    private var paper: some View {
        VStack(spacing: 0) {
            editorHeader

            // A failed read also updates the workspace error. Keep the message
            // in the failure view instead of showing it again above the editor.
            if let transientActionError = editorError, currentLoadedContent != nil,
               activeConflictDraft == nil || activeConflictDraft?.isDeletedRemotely == true {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(workspaceStore.unverifiedReads[noteID] == nil ? transientActionError :
                         localized("显示的是旧版本。新输入将保留为本地草稿。"))
                        .font(AppTypography.detail)
                        .foregroundStyle(surfaceTokens.primaryText.swiftUIColor)
                        .lineLimit(2)
                        .help(Text(verbatim: transientActionError))
                    Spacer()
                    if canRetryRead {
                        Button("重新读取备忘录", systemImage: "arrow.clockwise") {
                            let id = noteID
                            Task {
                                guard debounceBox.activeNoteID == id, !isComposingIME,
                                      !workspaceStore.hasPendingSave(for: id), activeConflictDraft == nil else { return }
                                await readDocument(id, mode: .cached)
                            }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .help("重新读取备忘录")
                        .disabled(isPerformingAction || isComposingIME || hasPendingLocalEncode)
                    }
                    if workspaceStore.unverifiedReads[noteID] == nil {
                        Button("忽略错误", systemImage: "xmark") {
                            self.transientActionError = nil
                            self.workspaceStore.clearError(for: self.noteID)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.14))
                .clipShape(.rect(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.top, 4)
            }

            if isShowingFindBar && canFind && !isShortPaper {
                findBar
            }

            switch viewState {
            case .loading:
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在从备忘录加载…")
                        .font(AppTypography.detail)
                        .foregroundStyle(surfaceTokens.secondaryText.swiftUIColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .editable:
                document(readOnly: false)

            case .readOnly(_, .passwordProtected):
                // No searchable document is available while locked in Notes.
                Text("请在 Apple 备忘录中解锁。")
                    .font(AppTypography.control)
                    .foregroundStyle(surfaceTokens.secondaryText.swiftUIColor)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            case .readOnly:
                document(readOnly: true)

            case .failed(let message):
                VStack(spacing: isShortPaper ? 4 : 10) {
                    if !isShortPaper {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundStyle(surfaceTokens.accent.swiftUIColor)
                    }
                    Text("无法加载便签")
                        .font(AppTypography.section)
                        .foregroundStyle(surfaceTokens.primaryText.swiftUIColor)
                    let detail = Text(verbatim: transientActionError?.text ?? message.text)
                        .font(AppTypography.detail)
                        .foregroundStyle(surfaceTokens.secondaryText.swiftUIColor)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .vertical) {
                        detail.multilineTextAlignment(.center)
                        ScrollView {
                            detail.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 12)
                    .help(Text(verbatim: transientActionError?.text ?? message.text))

                    Button("重试", systemImage: "arrow.clockwise") {
                        transientActionError = nil
                        reloadToken += 1
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if isShowingFindBar && canFind && isShortPaper {
                findBar
            } else {
                footer
            }
        }
    }

    var body: some View {
        paper
        // Keep room for the document and the Notes shortcut while finding on a short sheet.
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.height < 208
        } action: { short in
            isShortPaper = short
        }
        .onHover { hovering in
            guard isEditorHovered != hovering else { return }
            isEditorHovered = hovering
            if hovering { workspaceStore.editorReturned(to: noteID, via: .pointer) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let window = notification.object as? NSWindow,
                  debounceBox.editor?.textView?.window === window else { return }
            workspaceStore.editorReturned(to: noteID, via: .focus)
        }
        .onAppear {
            registerEditorLifecycle(for: noteID)
        }
        .onChange(of: noteID) { previousID, newID in
            if let source = debounceBox.switchSource(to: newID, fallback: previousID) {
                prepareForNoteSwitch(from: source, to: newID)
            }
        }
        .task(id: loadTaskIdentifier) {
            guard !Task.isCancelled else { return }
            // SwiftUI can start the new load task *before* onChange(noteID).
            // Drain the previous document while its version and state still exist.
            if let previousID = debounceBox.switchSource(to: noteID) {
                prepareForNoteSwitch(from: previousID, to: noteID)
            }
            await loadNoteContentIfNeeded()
        }
        .onChange(of: activeConflictDraft != nil) { wasPaused, paused in
            transientActionError = nil
            // A resolution can finish while the user closes and reopens this note.
            if wasPaused, !paused, !isComposingIME, !hasPendingLocalEncode,
               !workspaceStore.hasPendingSave(for: noteID),
               let resolved = workspaceStore.cachedNoteContent(for: noteID),
               !resolved.matchesSnapshot(currentLoadedContent) {
                applyContent(resolved)
            }
        }
        .onChange(of: workspaceNote?.isLocked) { _, locked in
            guard let locked, activeConflictDraft == nil else { return }
            if locked {
                commitPendingEncodedEdit(for: noteID)
                applyLockIfIdle()
            } else if currentLoadedContent?.isLocked != false {
                reloadToken += 1
            }
        }
        .onChange(of: isComposingIME) { _, composing in
            // Notes may have locked the page while we were waiting for the
            // input method. Let AppKit finish delivering any real edit first.
            guard !composing else { return }
            applyLockIfIdle(recheck: true)
            // A cancelled composition produces no edit or new revision. Apply
            // the protection we deferred, without replacing any committed text.
            guard deferredPromotionReview == noteID else { return }
            deferredPromotionReview = nil
            guard case .editable(let content) = viewState, content.id == noteID,
                  activeConflictDraft == nil, !hasPendingLocalEncode,
                  !workspaceStore.hasPendingSave(for: noteID),
                  content.matchesSnapshot(workspaceStore.cachedNoteContent(for: noteID)) else { return }
            applyContent(content)
        }
        .onChange(of: workspaceNote?.modifiedAt) { _, newModifiedAt in
            // Do not advance `latestConfirmedModifiedAt` for externally modified revisions;
            // let `externalChangeRevisions` trigger an in-place reload first.
            if let newModifiedAt,
               workspaceStore.externalChangeRevisions[noteID] != newModifiedAt,
               !workspaceStore.pendingSaveNoteIDs.contains(noteID),
               !hasPendingLocalEncode,
               activeConflictDraft == nil,
               let current = latestConfirmedModifiedAt,
               newModifiedAt > current {
                latestConfirmedModifiedAt = newModifiedAt
            }
        }
        .onChange(of: workspaceStore.externalChangeRevisions[noteID]) { _, newRevision in
            guard let newRevision,
                  activeConflictDraft == nil,
                  !workspaceStore.pendingSaveNoteIDs.contains(noteID),
                  !hasPendingLocalEncode,
                  let currentLoadedDate = latestConfirmedModifiedAt,
                  newRevision > currentLoadedDate else {
                return
            }
            let targetID = noteID
            Task {
                guard debounceBox.activeNoteID == targetID, !isComposingIME,
                      !workspaceStore.hasPendingSave(for: targetID), activeConflictDraft == nil else { return }
                await readDocument(targetID, mode: .external)
            }
        }
        .onChange(of: workspaceStore.lastErrorRevision, initial: true) { _, _ in
            guard workspaceStore.lastLoadErrorRevision == nil,
                  let newError = workspaceStore.lastError, !newError.text.isEmpty else { return }
            if workspaceStore.lastErrorNoteID == noteID, activeConflictDraft == nil {
                transientActionError = newError
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .stickyNoteRemoteContent)) { update in
            guard update.object as? WorkspaceStore === workspaceStore,
                  let content = update.userInfo?["content"] as? NoteContent, content.id == noteID,
                  !isComposingIME, !hasPendingLocalEncode, !workspaceStore.hasPendingSave(for: noteID),
                  activeConflictDraft == nil else { return }
            guard workspaceStore.acceptLoadedContent(content) else { return }
            applyContent(content)
        }
        .onReceive(NotificationCenter.default.publisher(for: .stickyNoteRequestFind)) { notification in
            if let targetID = notification.userInfo?[Notification.stickyNoteFindTargetNoteIDKey] as? NoteID {
                guard targetID == noteID else { return }
            }
            guard let keyWindow = NSApp.keyWindow,
                  (notification.object as? NSWindow) === keyWindow else {
                return
            }
            toggleFindBar()
        }
        .onReceive(NotificationCenter.default.publisher(for: .stickyNoteRequestOpenInNotes)) { notification in
            guard let targetID = notification.userInfo?[Notification.stickyNoteFindTargetNoteIDKey] as? NoteID,
                  targetID == noteID else {
                return
            }
            openInNotesAction?()
        }
        .onDisappear {
            commitPendingEncodedEdit(for: noteID)
            debounceBox.activeNoteID = nil
            debounceBox.revision += 1
            workspaceStore.unregisterPendingEditCommitter(token: debounceBox.committerToken)
            workspaceStore.unregisterOpenEditor(token: debounceBox.committerToken)
            onCompositionStateChanged?(false)
            let store = workspaceStore
            let targetID = noteID
            Task {
                await store.flushSave(noteID: targetID)
            }
        }
    }

    // MARK: - Registration, Loading & Caching

    private func registerEditorLifecycle(for targetID: NoteID) {
        let token = debounceBox.committerToken
        let box = debounceBox
        box.activeNoteID = targetID
        workspaceStore.registerPendingEditCommitter(
            for: targetID,
            token: token,
            isDirty: { box.encodeTask != nil || box.editor?.textView?.hasMarkedText() == true },
            commit: {
                commitPendingEncodedEdit(for: targetID)
            }
        )
        workspaceStore.registerOpenEditor(noteID: targetID, token: token)
    }

    private func prepareForNoteSwitch(from previousID: NoteID, to newID: NoteID) {
        deferredPromotionReview = nil
        if workspaceStore.promotedOrigin(for: newID) == previousID {
            // Optimistic draft note promoted seamlessly to its real Apple Notes ID:
            // keep the live NSTextView untouched and adopt the confirmed ID + modifiedAt in place.
            let hadPendingEncode = debounceBox.encodeTask != nil
            registerEditorLifecycle(for: newID)
            if case .editable(let loaded) = viewState, loaded.id == previousID {
                let confirmedDate = workspaceStore.note(for: newID)?.modifiedAt ?? loaded.modifiedAt
                // The cache contains the creation receipt or the edit drained
                // just before promotion. Adopt that baseline without installing
                // the document again, which discards selection and Undo.
                let promotedContent = workspaceStore.cachedNoteContent(for: newID) ?? NoteContent(
                    id: newID,
                    title: loaded.title,
                    htmlBody: loaded.htmlBody,
                    plainText: loaded.plainText,
                    attachmentCount: loaded.attachmentCount,
                    isLocked: loaded.isLocked,
                    modifiedAt: confirmedDate
                )
                if !hadPendingEncode, case .readOnly = EditorViewState.loaded(promotedContent, using: codec) {
                    if isComposingIME || debounceBox.editor?.textView?.hasMarkedText() == true {
                        deferredPromotionReview = newID
                    } else if !workspaceStore.hasPendingSave(for: newID) {
                        applyContent(promotedContent)
                        return
                    }
                }
                viewState = .editable(promotedContent)
                latestConfirmedModifiedAt = promotedContent.modifiedAt
            }
            if hadPendingEncode {
                commitPendingEncodedEdit(for: newID)
                // If commit returned early (e.g. mid-IME composition), replace the stale
                // `previousID`-bound task with a live `newID`-bound task so encoding cannot wedge.
                if debounceBox.encodeTask != nil {
                    scheduleDebouncedEncode(for: newID)
                }
            }
            return
        }

        // Flush any debounced HTML encoding synchronously into WorkspaceStore before switching notes.
        commitPendingEncodedEdit(for: previousID)
        // Always discard leftover debounce state from the previous note so an early-returning
        // commit can never wedge `hasPendingLocalEncode` and block loading `newID`.
        debounceBox.discardPendingEncode()
        hasPendingLocalEncode = false
        registerEditorLifecycle(for: newID)

        debounceBox.latestSnapshot = nil
        if workspaceStore.lastLoadErrorRevision == nil, workspaceStore.lastErrorNoteID == newID,
           let pendingError = workspaceStore.lastError,
           !pendingError.text.isEmpty,
           workspaceStore.conflictedDrafts[newID] == nil {
            transientActionError = pendingError
        } else {
            transientActionError = nil
        }
        activeAction = nil
        isComposingIME = false
        onCompositionStateChanged?(false)
        closeFindBar()

        latestConfirmedModifiedAt = nil

        let store = workspaceStore
        Task {
            await store.flushSave(noteID: previousID)
        }
    }

    private func loadNoteContentIfNeeded() async {
        let targetID = noteID
        guard !isComposingIME, !hasPendingLocalEncode else { return }
        if workspaceStore.isRemovingNote(targetID) {
            if currentLoadedContent?.id != targetID { viewState = .loading }
            return
        }

        // If this note has an unresolved local conflict draft (e.g. reopened after inspecting Apple Notes),
        // restore the user's local draft instead of overwriting it with remote content.
        if let draft = workspaceStore.conflictedDrafts[targetID] {
            applyContent(draft.editorContent(for: targetID, confirmedAt: latestConfirmedModifiedAt))
            return
        }

        // An editor can also be mounted directly with a preloaded snapshot.
        if case .readOnly(let content, _) = viewState, content.id == targetID {
            viewState = viewState.applyingListReview(workspaceStore.editorListReview(for: targetID))
        }

        // The live editor owns any more recent edit, including a commit made
        // between the creation receipt and the new load task.
        if currentLoadedContent?.id == targetID && workspaceStore.hasPendingSave(for: targetID) { return }

        if currentLoadedContent?.isLocked == true {
            await readDocument(targetID, mode: .external)
            return
        }

        // Show cached text immediately and revalidate even on same-second promotions.
        let cached = workspaceStore.cachedNoteContent(for: targetID)
        if let cached {
            if !cached.matchesSnapshot(currentLoadedContent) { applyContent(cached) }
            workspaceStore.didDisplayCachedContent(cached)
            guard !workspaceStore.isPendingDraftNote(targetID),
                  !workspaceStore.hasPendingSave(for: targetID), !isComposingIME else { return }
        } else {
            viewState = .loading
        }
        await readDocument(targetID, mode: cached == nil ? .initial : .cached)
    }

    private var currentLoadedContent: NoteContent? {
        switch viewState {
        case .editable(let content), .readOnly(let content, _):
            return content
        case .loading, .failed:
            return nil
        }
    }

    private enum ReadMode { case initial, cached, external }

    /// Both opening and external revalidation must reject replies overtaken by typing,
    /// a switch, a pending save or a conflict. Keep visible content on a failed refresh.
    private func readDocument(_ id: NoteID, mode: ReadMode) async {
        let revision = debounceBox.revision
        let failedRead = workspaceStore.lastLoadErrorRevision
        var stillCurrent: Bool {
            !Task.isCancelled && debounceBox.activeNoteID == id && debounceBox.revision == revision
        }
        do {
            let content = try await workspaceStore.loadNoteContent(id: id, forceReload: mode == .external)
            guard stillCurrent, activeConflictDraft == nil, !hasPendingLocalEncode, !isComposingIME,
                  !workspaceStore.hasPendingSave(for: id), workspaceStore.acceptLoadedContent(content) else { return }
            workspaceStore.clearRecoveredLoadError(for: id, revision: failedRead)
            if mode != .cached || !content.matchesSnapshot(currentLoadedContent) { applyContent(content) }
        } catch is CancellationError {
            return
        } catch {
            guard mode == .initial, stillCurrent, activeConflictDraft == nil else { return }
            transientActionError = nil
            viewState = .failed(.describing(error))
        }
    }

    private func applyLockIfIdle(recheck: Bool = false) {
        guard let note = workspaceNote, note.isLocked, currentLoadedContent?.isLocked != true,
              activeConflictDraft == nil, !isComposingIME, !hasPendingLocalEncode,
              !workspaceStore.hasPendingSave(for: noteID) else { return }
        applyContent(NoteContent(id: noteID, title: "", htmlBody: "", plainText: "",
                                 attachmentCount: 0, isLocked: true, modifiedAt: note.modifiedAt))
        // A pending composition pins the locked summary even if Notes has
        // already unlocked it. Keep the old text hidden until a fresh read.
        if recheck { reloadToken += 1 }
    }

    private func applyContent(_ content: NoteContent) {
        // A remote notification may arrive before SwiftUI rebuilds the
        // parent with current quote metadata. Decide and render together.
        let displayCodec = workspaceStore.note(for: content.id).map {
            AppleNotesHTMLCodec(quoteLayout: $0.uiState.quoteLayout)
        } ?? codec
        let state = EditorViewState.loaded(content, using: displayCodec)
            .applyingListReview(workspaceStore.editorListReview(for: content.id))
        debounceBox.revision += 1
        viewState = state
        if content.isLocked && isShowingFindBar { closeFindBar() }
        latestConfirmedModifiedAt = content.modifiedAt
        debounceBox.latestSnapshot = nil
        renderedText = displayCodec.decodeToAttributedString(
            content: content,
            tokens: surfaceTokens,
            baseFontSize: appSettings.editorFontSize
        )
        if isComposingIME {
            isComposingIME = false
            onCompositionStateChanged?(false)
        }
        documentVersion += 1
        // A key or a marked-text event can arrive before updateNSView.
        // Install a revision accepted by this mounted editor immediately.
        if let editor = debounceBox.editor, editor.lastAppliedNoteID == content.id,
           let view = editor.textView {
            // Retire the old text and advance the native version even on a lock.
            // Otherwise a queued update can re-enable the old editor before removal.
            editor.installDocument(renderedText, in: view, for: content.id, version: documentVersion)
            if !isEditableState { view.isEditable = false }
        }
    }

    // MARK: - Zero-Redraw Debounced Encoding & Conflict Resolution

    private func handleTextEdited() {
        // If `updateNSView` already promoted an optimistic draft before `.task(id:)` / `.onChange(of:)`
        // ran, adopt the promoted ID synchronously so no keystroke in that window is ever dropped.
        if case .editable(let loadedContent) = viewState,
           loadedContent.id != noteID,
           workspaceStore.promotedOrigin(for: noteID) == loadedContent.id {
            prepareForNoteSwitch(from: loadedContent.id, to: noteID)
        }
        // The toolbar locks before SwiftUI updates the native editability.
        // Keep every change the editor actually accepted in that interval.
        guard case .editable(let loadedContent) = viewState,
              loadedContent.id == noteID else {
            return
        }
        onUserActivity?()

        debounceBox.revision += 1
        let targetID = noteID
        let deadline = debounceBox.encodeDeadline()
        if deadline <= .now, debounceBox.encodeTask != nil {
            commitPendingEncodedEdit(for: targetID)
            return
        }
        scheduleDebouncedEncode(for: targetID, deadline: deadline)
    }

    private func scheduleDebouncedEncode(
        for targetID: NoteID,
        deadline: ContinuousClock.Instant? = nil
    ) {
        let effectiveDeadline = deadline ?? debounceBox.encodeDeadline()
        debounceBox.encodeTask?.cancel()
        if !hasPendingLocalEncode {
            hasPendingLocalEncode = true
        }
        debounceBox.encodeTask = Task {
            do {
                if workspaceStore.history != nil {
                    let local = debounceBox.recoveryDeadline(for: targetID)
                    if local < effectiveDeadline {
                        if local > .now { try await Task.sleep(until: local, clock: .continuous) }
                        guard !Task.isCancelled else { return }
                        debounceBox.checkpoint(for: targetID, codec: codec, store: workspaceStore)
                    }
                }
                try await Task.sleep(until: effectiveDeadline, clock: .continuous)
            } catch {
                return
            }
            guard !Task.isCancelled, let active = debounceBox.activeNoteID,
                  workspaceStore.resolvedNoteID(for: active) == workspaceStore.resolvedNoteID(for: targetID) else { return }
            commitPendingEncodedEdit(for: targetID)
        }
    }

    /// Synchronously encodes any pending debounced snapshot into `WorkspaceStore` before switching/closing/quitting.
    private func commitPendingEncodedEdit(for targetID: NoteID) {
        // Registered committers and timers can both retain a pre-promotion
        // View. Resolve identity from the store at commit time, not self.noteID.
        let effectiveTargetID = workspaceStore.resolvedNoteID(for: targetID)
        guard case .editable(let loadedContent) = viewState,
              workspaceStore.resolvedNoteID(for: loadedContent.id) == effectiveTargetID,
              let body = debounceBox.takePendingBody(
                  for: effectiveTargetID,
                  acceptedEditorID: workspaceStore.promotedOrigin(for: effectiveTargetID) ?? loadedContent.id,
                  codec: codec
              ) else { return }
        hasPendingLocalEncode = false
        let (title, snippet) = AppleNotesHTMLCodec.extractTitleAndSnippet(from: body.text)
        // scheduleSave routes paused notes to their conflict draft without
        // reopening the writer. Commit and checkpoint use the same HTML.
        workspaceStore.scheduleSave(
            noteID: effectiveTargetID,
            htmlBody: body.html,
            expectedModifiedAt: latestConfirmedModifiedAt ?? loadedContent.modifiedAt,
            optimisticTitle: title,
            optimisticSnippet: snippet,
            optimisticPlainText: body.text
        )
    }

    private func resolveConflict(_ choice: NoteConflictBannerView.Choice, reviewed: NoteContent) async throws {
        let targetID = reviewed.id
        guard debounceBox.activeNoteID == targetID, !isPerformingAction, !isComposingIME,
              !hasPendingLocalEncode else { throw CancellationError() }
        commitPendingEncodedEdit(for: targetID)
        activeAction = .mutation
        defer {
            if debounceBox.activeNoteID == targetID { activeAction = nil }
        }
        switch choice {
        case .remote:
            _ = try await workspaceStore.resolveUsingRemote(reviewed)
        case .local(let reason):
            try await workspaceStore.resolveUsingLocal(reviewed, confirming: reason)
        }
    }

    private func isCurrentEditor(for targetID: NoteID) -> Bool {
        debounceBox.activeNoteID == workspaceStore.resolvedNoteID(for: targetID)
    }

    private func copyLocalEditorTextToPasteboard() -> Bool {
        let text = (debounceBox.captureSnapshot(for: noteID) ?? renderedText).string
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        return pasteboard.setString(text, forType: .string)
    }

    /// A delayed action may complete after a switch or draft promotion.
    /// Only the editor that started it can clear busy state or report errors.
    private func perform(_ action: EditorAction, operation: @escaping (NoteID) async throws -> Void) {
        let id = noteID
        activeAction = action
        Task {
            defer { if isCurrentEditor(for: id) { activeAction = nil } }
            do {
                try await operation(id)
            } catch is CancellationError {
                return
            } catch {
                if isCurrentEditor(for: id) { transientActionError = .describing(error) }
            }
        }
    }

    private func recreateDeletedNoteAsNew() {
        guard !isPerformingAction, !isComposingIME else { return }
        // Keep the newest text in the recoverable draft even if creation fails.
        commitPendingEncodedEdit(for: noteID)
        guard !hasPendingLocalEncode, let draft = activeConflictDraft, draft.isDeletedRemotely else { return }
        transientActionError = nil
        perform(.mutation) { targetID in
            if await workspaceStore.recreateExternallyDeletedNote(
                from: targetID,
                htmlBody: draft.localHTMLBody,
                title: draft.title
            ) != nil {
                onNoteRemoved?(targetID)
            } else if isCurrentEditor(for: targetID) {
                transientActionError = workspaceStore.lastError ?? .resource("另存为新便签失败，请先复制本地草稿。")
            }
        }
    }

    private func discardDeletedNote() {
        guard !isPerformingAction, !isComposingIME, !hasPendingLocalEncode,
              debounceBox.encodeTask == nil, activeConflictDraft?.isDeletedRemotely == true else { return }
        perform(.mutation) { id in
            try await workspaceStore.discardExternallyDeletedNote(id: id)
            onNoteRemoved?(id)
        }
    }

    // MARK: - Header, Footer & Keyboard Actions

    private func triggerEditorCommand(_ command: NoteEditorCommand) {
        guard isEditableState, !isPerformingAction else { return }
        debounceBox.editor?.perform(command, for: noteID)
        onUserActivity?()
    }

    private func toggleFindBar() {
        guard canFind else { return }
        if isShowingFindBar {
            closeFindBar()
        } else {
            withAnimation(reduceMotion ? nil : PaperMotion.hover) {
                isShowingFindBar = true
            }
        }
    }

    private func closeFindBar() {
        let wasShowing = isShowingFindBar
        withAnimation(reduceMotion ? nil : PaperMotion.hover) {
            isShowingFindBar = false
        }
        findQuery = ""
        matchCount = 0
        activeMatchIndex = 0
        if wasShowing {
            focusRestoreToken += 1
        }
    }

    private func stepMatch(_ offset: Int) {
        guard matchCount > 0 else { return }
        activeMatchIndex = (activeMatchIndex + offset + matchCount) % matchCount
        findNavigationToken &+= 1
    }

    private func openInNotesApp() {
        guard !isPerformingAction else { return }
        commitPendingEncodedEdit(for: noteID)
        perform(.reveal) { id in
            if activeConflictDraft == nil { await workspaceStore.flushSave(noteID: id) }
            try await workspaceStore.openInNotesApp(id: id)
        }
    }

    private enum Removal { case archive, delete }

    private func removeNote(_ action: Removal) {
        guard !isPerformingAction, !isComposingIME, activeConflictDraft == nil else { return }
        commitPendingEncodedEdit(for: noteID)
        guard !hasPendingLocalEncode else { return }
        // The document can change even between the confirmation click and
        // the action task getting its first turn on the main actor.
        let revision = debounceBox.revision
        perform(.mutation) { targetID in
            if action == .delete && revision != debounceBox.revision { return }
            do {
                switch action {
                case .archive: try await workspaceStore.archiveNote(id: targetID)
                case .delete: try await workspaceStore.deleteNote(id: targetID)
                }
                onNoteRemoved?(targetID)
            } catch is CancellationError {
                return
            } catch NoteBackendError.conflictDetected where action == .delete {
                // The store distinguishes a cancelled deletion from a paused save.
                return
            } catch is HistoryError where action == .delete {
                if isCurrentEditor(for: targetID) {
                    transientActionError = .resource("未能写入本地恢复记录，已取消删除。")
                }
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
private func editorPreview(_ id: NoteID, color: NoteColor, scheme: ColorScheme) -> some View {
    let env = AppEnvironment.makePreview()
    let tokens = env.themeManager.deckPaper(for: color, scheme: scheme, expanded: true)
    return DeckPaperSurface(tokens: tokens, edge: .right, scale: 1, format: .editor) {
        EditorPaperSpine(noteID: id, tokens: tokens, edge: .right, scale: 1, attached: true) { $0 }
    } content: {
        if env.workspaceStore.note(for: id) != nil {
            NoteEditorView(noteID: id, onDetachToFloating: {}, onClose: {})
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.deckPaperScheme, scheme)
        }
    }
    .frame(width: 340, height: 340)
    .padding(16)
    .withAppEnvironment(env)
    .preferredColorScheme(scheme)
    .task {
        await env.workspaceStore.reloadWorkspace()
        env.workspaceStore.setColor(color, for: id)
    }
}

#Preview("Editable — Paper") {
    editorPreview(NoteID("mock://note/2"), color: .yellow, scheme: .light)
}

#Preview("ReadOnly Protection — Dark") {
    editorPreview(NoteID("mock://note/3"), color: .sky, scheme: .dark)
}
#endif
