import Foundation

/// Determines whether a note can be safely written back to Apple Notes via HTML `body`.
nonisolated enum NoteProtectionStatus: Hashable, Sendable, Codable {
    case editable
    case readOnly(NoteProtectionReason)

    var isEditable: Bool {
        if case .editable = self {
            return true
        }
        return false
    }

    /// Protected text and links still keep their exact original HTML in local history.
    /// Locked content, attachments and unsupported objects stay out of history.
    var canArchiveBody: Bool {
        switch self {
        case .editable, .readOnly(.unverifiedList), .readOnly(.textColor), .readOnly(.highlight), .readOnly(.unsupportedFormatting),
             .readOnly(.blockQuote), .readOnly(.localQuote), .readOnly(.unsupportedStructure), .readOnly(.nestedList), .readOnly(.explicitNumbering), .readOnly(.customListNumbering), .readOnly(.superscriptOrSubscript),
             .readOnly(.horizontalRule), .readOnly(.unsupportedLinks):
            return true
        case .readOnly(.passwordProtected), .readOnly(.hasAttachments), .readOnly(.complexHTML):
            return false
        }
    }

    var protectionReason: NoteProtectionReason? {
        if case .readOnly(let reason) = self {
            return reason
        }
        return nil
    }
}
