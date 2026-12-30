import SwiftUI

struct NoteConflictBannerView: View {
    enum Choice: Equatable { case local(NoteProtectionReason?), remote }

    private struct RemoteRevision: Equatable {
        let date: Date
        let missing: Bool
    }

    @Environment(WorkspaceStore.self) private var store
    @Environment(DeckStateMachine.self) private var deck: DeckStateMachine?
    let draft: ConflictedNoteDraft
    let tokens: ThemeSurfaceTokens
    let isBusy: Bool
    let onUnlock: (() -> Void)?
    let onResolve: (Choice, NoteContent) async throws -> Void
    let onRecreateAsNewNote: () -> Void
    let onDiscardDeletedNote: () -> Void
    let onCopyLocalText: () -> Bool
    let onOpenInNotes: (() -> Void)?
    let onLocateCharacter: () -> Void

    @State private var reviewed: NoteContent?
    @State private var headingDifference: AppleNotesHTMLCodec.HeadingDifference?
    @State private var choice: Choice?
    @State private var confirmingDiscard = false
    @State private var didCopyLocal: Bool?
    @State private var reviewError: AppMessage?
    @State private var reviewToken = 0
    @State private var needsReview = false
    @State private var showingReview = false

    private var ink: Color { tokens.primaryText.swiftUIColor }

    private var heading: String {
        if draft.isDeletedRemotely {
            return draft.noteID.isLocalDraft
                ? localized("草稿尚未关联备忘录")
                : localized("找不到原件，已保留草稿")
        }
        if reviewError != nil { return localized("已保留本地草稿") }
        if needsReview && reviewed != nil { return localized("已重新读取，请再次核对") }
        if draft.isWriteUnconfirmed { return localized("请核对保存结果") }
        return localized("备忘录已有其他更改")
    }

    var body: some View {
        Button {
            showingReview.toggle()
        } label: {
            NoteStatusLabel(tokens: tokens, paused: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("同步已暂停，核对版本")
        .help("同步已暂停，点按核对本地草稿与 Apple 备忘录")
        .popover(isPresented: $showingReview, arrowEdge: .bottom) {
            review
                .padding(14)
                // Loading, retry and confirmation must not resize the popover under the pointer.
                .frame(width: 356, height: draft.isDeletedRemotely ? 272 : 426, alignment: .top)
                .background(tokens.surfaceFill.swiftUIColor)
                .task(id: reviewToken) {
                    guard !draft.isDeletedRemotely else { return }
                    do {
                        let version = try await store.reviewRemoteVersion(for: draft.noteID)
                        guard !Task.isCancelled else { return }
                        reviewError = nil
                        reviewed = version
                    } catch {
                        if !Task.isCancelled { reviewError = .describing(error) }
                    }
                }
        }
        .onChange(of: showingReview) { _, open in
            deck?.setPresented(.conflict, open, for: draft.noteID)
            if !open {
                reviewed = nil
                headingDifference = nil
                choice = nil
                confirmingDiscard = false
                didCopyLocal = nil
                reviewError = nil
                needsReview = false
            }
        }
        .onDisappear { deck?.setPresented(.conflict, false, for: draft.noteID) }
        .onChange(of: draft.localHTMLBody) { _, _ in
            didCopyLocal = nil
            choice = nil
            confirmingDiscard = false
        }
        .onChange(of: RemoteRevision(date: draft.remoteModifiedAt, missing: draft.isDeletedRemotely)) {
            confirmingDiscard = false
            refresh()
        }
    }

    private func version(_ label: String, html: String, plainText: String,
                         protection: NoteProtectionReason?, style: NoteBlockStyle?) -> some View {
        let text = AppleNotesHTMLCodec.conflictPreview(in: html, plainText: plainText, protection: protection)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).foregroundStyle(tokens.secondaryText.swiftUIColor)
                if let style, let difference = headingDifference {
                    let name = switch style {
                    case .title: localized("标题")
                    case .heading: localized("副标题")
                    case .body: localized("正文")
                    case .quote: localized("引用")
                    }
                    Spacer()
                    Text(verbatim: localized("第 \(difference.paragraph) 段 · \(name)"))
                }
            }
            .font(AppTypography.detail.weight(.semibold))
            ScrollView {
                Text(verbatim: text.isEmpty ? localized("无正文") : text)
                    .font(AppTypography.control)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 86)
            .padding(9)
            .background(ink.opacity(0.05), in: .rect(cornerRadius: 9))
            if let protection {
                NoteProtectionMessage(reason: protection, tokens: tokens)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var warning: some View {
        if case .backend(let error) = reviewError, let issue = error.readbackWarning {
            Text(localizedWarning(issue.message))
        } else if let reviewError {
            Text(verbatim: reviewError.text)
        } else if draft.isDeletedRemotely {
            Text(localizedWarning("修改只保存在**本地草稿**中。另存为新便签后才能继续同步。"))
        } else if draft.isWriteUnconfirmed {
            Text(localizedWarning((draft.readbackWarning ?? .unverified).message))
        } else {
            Text(localizedWarning("为避免**覆盖备忘录中的更改**，新输入的内容只保存在本地草稿中。"))
        }
    }

    private var review: some View {
        let unsupported = draft.unsupportedCharacterName
        let remoteRisk = reviewed.flatMap { store.replacementSafety(of: $0).protectionReason }
        let localRisk = ContentSafetyInspector().inspectHTML(draft.localHTMLBody, purpose: .review).protectionReason
        return VStack(alignment: .leading, spacing: 11) {
            NoteStatusHeader(title: heading, tokens: tokens, isPresented: $showingReview,
                             onOpenInNotes: draft.isDeletedRemotely ? nil : onOpenInNotes) {
                let copyLabel = didCopyLocal == true ? localized("已复制") : localized("复制本地草稿")
                NoteStatusTool(title: copyLabel, symbol: didCopyLocal == true ? "checkmark" : "doc.on.doc",
                               tokens: tokens) {
                    didCopyLocal = onCopyLocalText()
                }
                if !draft.isDeletedRemotely {
                    NoteStatusTool(title: localized("重新读取备忘录"), symbol: "arrow.clockwise",
                                   tokens: tokens, action: refresh)
                        .disabled(reviewed == nil && reviewError == nil)
                }
            }
            .disabled(isBusy)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let onUnlock {
                        NoteStatusAction(title: localized("取消手动只读"), tokens: tokens, symbol: "lock.open") {
                            showingReview = false
                            onUnlock()
                        }
                        .disabled(isBusy)
                    }
                    warning
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(tokens.formatWarning.swiftUIColor)
                    if didCopyLocal == false {
                        Text(localizedWarning("**未能复制草稿**。请重试。")).foregroundStyle(tokens.formatWarning.swiftUIColor)
                    }
                    if let unsupported {
                        HStack(spacing: 8) {
                            Text(localizedWarning("Apple 备忘录会改写**\(unsupported)**。请先定位并替换该字符。"))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            action(localized("定位字符")) {
                                showingReview = false
                                onLocateCharacter()
                            }
                        }
                    }
                    version(localized("本地草稿"), html: draft.localHTMLBody, plainText: draft.localPlainText,
                            protection: localRisk, style: headingDifference?.local)
                    if !draft.isDeletedRemotely, let reviewed {
                        version(localized("Apple 备忘录"), html: reviewed.htmlBody, plainText: reviewed.plainText,
                                protection: remoteRisk, style: headingDifference?.remote)
                            .task(id: draft.localHTMLBody) {
                                headingDifference = nil
                                guard localRisk == nil, remoteRisk == nil else { return }
                                let local = draft.localHTMLBody, remote = reviewed.htmlBody
                                let difference = await Task.detached {
                                    AppleNotesHTMLCodec.firstHeadingDifference(local: local, remote: remote)
                                }.value
                                if !Task.isCancelled { headingDifference = difference }
                            }
                    } else if !draft.isDeletedRemotely && reviewError == nil {
                        Text("正在读取备忘录…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            resolutionActions(localRisk: localRisk, protection: remoteRisk, canSave: unsupported == nil)
        }
        .font(AppTypography.detail)
        .foregroundStyle(ink)
    }

    @ViewBuilder
    private func resolutionActions(localRisk: NoteProtectionReason?, protection: NoteProtectionReason?,
                                   canSave: Bool) -> some View {
        if draft.isDeletedRemotely {
            if confirmingDiscard {
                Text(localizedWarning("草稿将**从卡组移除**，仍可在本机历史中查看。"))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    action(localized("取消")) { confirmingDiscard = false }
                    action(localized("确认丢弃"), perform: onDiscardDeletedNote)
                }
            } else {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if canSave {
                        action(localized("另存为新便签"), perform: onRecreateAsNewNote)
                    }
                    action(localized("丢弃草稿")) { confirmingDiscard = true }
                }
            }
        } else if let reviewed {
            if let choice {
                Text(choice == .remote
                     ? localizedWarning("将用备忘录中的版本**替换本地草稿**。草稿会保留在本机历史中。")
                     : localizedWarning("将用本地草稿**替换 Apple 备忘录中的原件**。旧版会保留在本机历史中。"))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    action(localized("取消")) { self.choice = nil }
                    action(choice == .remote ? localized("确认载入") : localized("确认替换"), primary: true) {
                        Task {
                            do {
                                try await onResolve(choice, reviewed)
                            } catch NoteBackendError.conflictDetected {
                                refresh()
                                needsReview = true
                            } catch {
                                self.choice = nil
                                self.reviewed = nil
                                reviewError = .describing(error)
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    action(localized("用备忘录")) { choice = .remote }
                    if onUnlock == nil, canSave, protection?.canConfirmEditing != false,
                       localRisk?.canConfirmEditing != false {
                        action(localized("用本地草稿")) { choice = .local(protection) }
                    }
                }
            }
        }
    }

    private func refresh() {
        headingDifference = nil
        needsReview = false
        reviewed = nil
        choice = nil
        reviewError = nil
        reviewToken += 1
    }

    private func action(_ title: String, primary: Bool = false, perform: @escaping () -> Void) -> some View {
        NoteStatusAction(title: title, tokens: tokens, primary: primary, perform: perform)
            .disabled(isBusy)
    }
}
