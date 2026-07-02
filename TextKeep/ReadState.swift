import Foundation

/// The user-facing read status of a message.
///
/// Deliberately more than a boolean: "we can't know" (SMS, or an iMessage
/// counterpart with read receipts off) is a different claim than "unread",
/// and the UI must never conflate them.
enum ReadState: Equatable {
    /// Incoming message that has not been read on this Mac yet.
    case unread
    /// Read at the given time. For incoming messages: read by me. For
    /// outgoing iMessage: read by the counterpart (requires their read
    /// receipts to be on).
    case read(Date)
    /// Outgoing iMessage delivered at the given time, no read receipt (yet —
    /// or the counterpart has receipts off; we cannot tell which).
    case delivered(Date)
    /// Outgoing message sent, but no delivery/read information exists.
    /// SMS never has receipts, so this is the strongest claim for SMS.
    case sent
    /// No claim can be made either way.
    case unknown
}

/// Maps a message's raw status fields to what the UI may claim about it.
///
/// Rules:
///  - Incoming (`isFromMe == false`): `isRead`/`dateRead` decide read vs
///    unread — this is about whether *I* have read it, so it applies to both
///    iMessage and SMS.
///  - Outgoing iMessage: `dateRead` set → read; otherwise `dateDelivered`
///    set → delivered. A missing `dateRead` does NOT mean unread — the
///    counterpart may simply have read receipts off.
///  - Outgoing SMS: never claim read or delivered — receipts don't exist.
///    At most `.sent`.
///  - When in doubt: `.unknown` beats a false claim.
func readState(for message: Message) -> ReadState {
    if message.isFromMe {
        // Only iMessage carries receipts. SMS — and unknown/other services
        // (nil, "RCS") — can at most truthfully claim "sent".
        guard message.service == "iMessage" else { return .sent }
        if let dateRead = message.dateRead { return .read(dateRead) }
        if let dateDelivered = message.dateDelivered { return .delivered(dateDelivered) }
        return .sent
    } else {
        guard message.isRead else { return .unread }
        // Read, but without a timestamp we refuse to invent one.
        guard let dateRead = message.dateRead else { return .unknown }
        return .read(dateRead)
    }
}
