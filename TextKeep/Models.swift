import Foundation

struct Contact: Identifiable, Hashable {
    let id: Int
    let identifier: String  // Phone number or email
    let displayName: String

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: Contact, rhs: Contact) -> Bool {
        lhs.id == rhs.id
    }
}

/// Protocol that unifies individual contacts and group chats
protocol Conversation: Identifiable, Hashable {
    var id: String { get }
    var displayName: String { get }
    var isGroup: Bool { get }
    var participantCount: Int { get }
    var participantNames: [String] { get }
    /// Timestamp of the most recent message in this conversation, if any.
    /// Used for "sort by recent" in the contact list. nil = never had a message.
    var lastMessageDate: Date? { get }
}

/// How the conversation list is sorted in the UI.
enum ConversationSort: String, CaseIterable, Identifiable {
    case recent
    case name

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .recent: return "Recent"
        case .name:   return "Name"
        }
    }
}

/// Represents a single handle (phone number or email) from the Messages database
struct MessageHandle: Identifiable, Hashable {
    let id: Int           // handle ROWID from Messages DB
    let identifier: String // Raw phone/email from database
    /// Most recent message date observed against this handle (Apple-epoch -> Date).
    /// nil if the handle has no messages.
    let lastMessageDate: Date?
}

/// Represents a consolidated contact that may have multiple handles
struct ConsolidatedContact: Identifiable, Hashable {
    let id: String                    // CNContact.identifier or normalized phone
    let displayName: String           // Name from Contacts or formatted phone
    let handles: [MessageHandle]      // All associated handles
    let contactIdentifier: String?    // CNContact.identifier if matched

    /// Returns all handle IDs for database queries
    var handleIds: [Int] { handles.map { $0.id } }

    /// Returns all raw identifiers (phone numbers/emails)
    var identifiers: [String] { handles.map { $0.identifier } }

    /// Most recent message across ALL handles (mobile + email merged).
    /// Computed by picking the max date from each handle's lastMessageDate.
    var lastMessageDate: Date? {
        handles.compactMap { $0.lastMessageDate }.max()
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: ConsolidatedContact, rhs: ConsolidatedContact) -> Bool {
        lhs.id == rhs.id
    }
}

/// Extend ConsolidatedContact to conform to Conversation protocol
extension ConsolidatedContact: Conversation {
    var isGroup: Bool { false }
    var participantCount: Int { 1 }
    var participantNames: [String] {
        // Include both display name and identifiers for search
        return [displayName] + identifiers
    }
}

/// Represents a group chat conversation
struct GroupChat: Conversation {
    let id: String                    // "group_{chatId}"
    let chatId: Int                   // chat.ROWID for queries
    let displayName: String
    let participants: [GroupParticipant]
    let lastMessageDate: Date?        // Most recent message in this group, nil if empty

    var isGroup: Bool { true }
    var participantCount: Int { participants.count }
    var participantNames: [String] {
        participants.map { $0.displayName }
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: GroupChat, rhs: GroupChat) -> Bool {
        lhs.id == rhs.id
    }
}

/// Represents a participant in a group chat
struct GroupParticipant: Identifiable {
    let id: Int                       // Same as handleId
    let handleId: Int                 // handle.ROWID
    let identifier: String            // Phone/email
    let displayName: String           // From ContactsService
}

/// Indicates whether a message has been deleted/retracted in some way.
/// Even when deleted, the row remains in chat.db so we can show "where" it was.
enum DeletionStatus: String {
    case none           = ""               // intact message
    case softDeleted    = "soft_deleted"   // is_empty=1 (user removed it)
    case retracted      = "retracted"      // date_retracted>0 (iOS 16+ Undo Send)
    case audioExpired   = "audio_expired"  // audio msg auto-deleted after playback

    /// Human-friendly label used in markdown output.
    var markdownLabel: String {
        switch self {
        case .none:         return ""
        case .softDeleted:  return "Deleted message"
        case .retracted:    return "Unsent message"
        case .audioExpired: return "Audio message expired"
        }
    }

    var isDeleted: Bool { self != .none }
}

struct Message: Identifiable, Equatable {
    let id: Int                       // message.ROWID
    let text: String
    let date: Date
    let isFromMe: Bool
    let attachments: [String]
    let senderHandleId: Int           // message.handle_id
    let senderIdentifier: String?     // handle.id (phone/email)
    let senderName: String?           // Resolved via ContactsService
    // Defaulted (var) so call sites that don't know about it keep compiling.
    var deletionStatus: DeletionStatus = .none

    // Read-status fields (populated by the live "today" path; default to
    // "no information" so existing call sites are unaffected). These change
    // via UPDATEs to the same ROWID, so `id` stays stable across transitions
    // and Equatable is what lets SwiftUI re-render just the affected row.
    var service: String? = nil        // message.service: "iMessage" / "SMS"
    var isRead: Bool = false          // message.is_read
    var dateRead: Date? = nil         // message.date_read (nil = never/unknown)
    var isDelivered: Bool = false     // message.is_delivered
    var dateDelivered: Date? = nil    // message.date_delivered

    /// Image attachments already resolved to a readable file — the original if
    /// it is still on disk, otherwise Messages' own cached preview (which
    /// survives an iCloud offload). Populated by the live thread; export paths
    /// keep using `attachments`.
    var imagePreviewPaths: [String] = []
}

/// Output format for exported conversations.
enum ExportFormat: String, CaseIterable, Identifiable {
    case markdown
    case csv

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .markdown: return "Markdown (.md)"
        case .csv: return "CSV (.csv)"
        }
    }

    var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .csv: return "csv"
        }
    }
}

/// Progress snapshot published during a streaming export.
struct ExportProgress: Equatable {
    var processed: Int        // messages written so far
    var total: Int            // total messages matched by date range (0 if unknown)
    var statusText: String    // human-readable status, e.g. "Writing messages…"

    static let idle = ExportProgress(processed: 0, total: 0, statusText: "")

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, Double(processed) / Double(total))
    }
}
