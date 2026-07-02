import XCTest
@testable import TextKeepCore

/// Unit tests for readState(for:) — the §9 rules: inbound/outbound ×
/// iMessage/SMS × read/unread/delivered. The function itself is a pure
/// mapping, so every case is a one-line assertion against a fabricated
/// message.
final class ReadStateTests: XCTestCase {

    private let readAt = Date(timeIntervalSinceReferenceDate: 700_000_000)
    private let deliveredAt = Date(timeIntervalSinceReferenceDate: 699_999_000)

    private func makeMessage(
        isFromMe: Bool,
        service: String?,
        isRead: Bool = false,
        dateRead: Date? = nil,
        isDelivered: Bool = false,
        dateDelivered: Date? = nil
    ) -> Message {
        Message(
            id: 1,
            text: "hello",
            date: Date(timeIntervalSinceReferenceDate: 699_998_000),
            isFromMe: isFromMe,
            attachments: [],
            senderHandleId: 0,
            senderIdentifier: nil,
            senderName: nil,
            service: service,
            isRead: isRead,
            dateRead: dateRead,
            isDelivered: isDelivered,
            dateDelivered: dateDelivered
        )
    }

    // MARK: - Incoming ("have *I* read it") — applies to iMessage and SMS alike

    func testIncomingIMessageReadShowsReadWithTimestamp() {
        let message = makeMessage(isFromMe: false, service: "iMessage", isRead: true, dateRead: readAt)
        XCTAssertEqual(readState(for: message), .read(readAt))
    }

    func testIncomingIMessageUnreadShowsUnread() {
        let message = makeMessage(isFromMe: false, service: "iMessage")
        XCTAssertEqual(readState(for: message), .unread)
    }

    func testIncomingSMSReadShowsReadWithTimestamp() {
        let message = makeMessage(isFromMe: false, service: "SMS", isRead: true, dateRead: readAt)
        XCTAssertEqual(readState(for: message), .read(readAt))
    }

    func testIncomingSMSUnreadShowsUnread() {
        let message = makeMessage(isFromMe: false, service: "SMS")
        XCTAssertEqual(readState(for: message), .unread)
    }

    // MARK: - Outgoing iMessage ("has the *counterpart* read it")

    func testOutgoingIMessageWithReadReceiptShowsReadWithTimestamp() {
        let message = makeMessage(
            isFromMe: true, service: "iMessage",
            isRead: true, dateRead: readAt,
            isDelivered: true, dateDelivered: deliveredAt
        )
        XCTAssertEqual(readState(for: message), .read(readAt))
    }

    func testOutgoingIMessageDeliveredButNotReadShowsDelivered() {
        let message = makeMessage(
            isFromMe: true, service: "iMessage",
            isDelivered: true, dateDelivered: deliveredAt
        )
        XCTAssertEqual(readState(for: message), .delivered(deliveredAt))
    }

    func testOutgoingIMessageWithoutReadReceiptNeverClaimsUnread() {
        // date_read = 0 on outgoing iMessage may just mean the counterpart
        // has read receipts off — "unread" would be a false claim.
        let message = makeMessage(isFromMe: true, service: "iMessage")
        XCTAssertNotEqual(readState(for: message), .unread)
        if case .read = readState(for: message) {
            XCTFail("no read receipt exists, must not claim read")
        }
    }

    // MARK: - Outgoing SMS (receipts don't exist — never claim read/delivered)

    func testOutgoingSMSShowsAtMostSent() {
        let message = makeMessage(isFromMe: true, service: "SMS")
        XCTAssertEqual(readState(for: message), .sent)
    }

    func testOutgoingSMSNeverClaimsReadEvenIfFieldsAreSet() {
        // Defensive: even if the database carries stray values, the UI must
        // not invent SMS read receipts.
        let message = makeMessage(
            isFromMe: true, service: "SMS",
            isRead: true, dateRead: readAt,
            isDelivered: true, dateDelivered: deliveredAt
        )
        let state = readState(for: message)
        if case .read = state {
            XCTFail("SMS has no read receipts, got \(state)")
        }
        if case .delivered = state {
            XCTFail("SMS has no delivery receipts, got \(state)")
        }
    }

    // MARK: - Edge cases (chosen semantics: never invent a timestamp,
    // never claim more than the data supports)

    func testOutgoingIMessageDeliveredFlagWithoutTimestamp() {
        // is_delivered set but date_delivered missing: "delivered" needs a
        // time we don't have — fall back to the truthful "sent".
        let message = makeMessage(isFromMe: true, service: "iMessage", isDelivered: true)
        XCTAssertEqual(readState(for: message), .sent)
    }

    func testIncomingReadFlagWithoutTimestamp() {
        // is_read set but date_read missing: read at an unknown time —
        // show nothing rather than a fabricated timestamp.
        let message = makeMessage(isFromMe: false, service: "iMessage", isRead: true)
        XCTAssertEqual(readState(for: message), .unknown)
    }

    func testOutgoingUnknownServiceStaysConservative() {
        // nil/unknown service (e.g. RCS): treat like SMS — at most "sent".
        let message = makeMessage(isFromMe: true, service: nil)
        XCTAssertEqual(readState(for: message), .sent)
    }
}
