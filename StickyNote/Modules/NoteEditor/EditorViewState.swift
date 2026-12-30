import Foundation

/// Explicit finite state machine for a single note editor's content lifecycle.
enum EditorViewState: Equatable {
    case loading
    case editable(NoteContent)
    case readOnly(NoteContent, NoteProtectionReason)
    case failed(AppMessage)

    /// Apply only after the complete safety inspection. Native checklists,
    /// quotes and other protected structures can never be unlocked here.
    func applyingListReview(_ review: NoteListReview?) -> Self {
        guard case .readOnly(let content, .unverifiedList) = self,
              review?.matches(content) == true else { return self }
        return .editable(content)
    }

    @MainActor
    static func loaded(_ content: NoteContent, using codec: AppleNotesHTMLCodec) -> Self {
        // Only the loaded revision is eligible for confirmation. New input
        // and ordinary saves do not repeatedly prompt for the same document.
        let status = codec.inspectSafety(of: content, purpose: .review)
        if let reason = status.protectionReason { return .readOnly(content, reason) }
        return .editable(content)
    }
}
