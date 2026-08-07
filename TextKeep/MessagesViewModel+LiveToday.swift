import Foundation
import SQLite3

/// Live "today's thread" for a 1:1 conversation.
///
/// Read receipts and delivery status arrive as UPDATEs to existing message
/// rows (same ROWID) — a "new rows only" cursor would never see them. Each
/// sweep therefore re-reads the full bounded window (today's messages in the
/// selected thread, terminal and non-terminal rows alike) and publishes the
/// result; `todayMessages` doubles as the in-memory status snapshot, and the
/// Equatable comparison plus SwiftUI's Identifiable diffing turn each sweep
/// into per-row updates. Sweeps are idempotent, serialized on
/// `todaySweepQueue`, and triggered by the directory watcher, its polling
/// backstop, and wake-from-sleep.
extension MessagesViewModel {

    /// The directory watched for change events — the whole Messages folder,
    /// not chat.db itself, because SQLite rotates/replaces the -wal/-shm
    /// sidecar files (see MessagesDirectoryWatcher).
    var messagesDirectoryPath: String {
        (dbPath as NSString).deletingLastPathComponent
    }

    /// Starts (or restarts) the live thread for `contact` on the given day.
    /// `day` is normalized to its start; pass today for the live inbox, or an
    /// earlier day to browse history. Main thread only.
    func startLiveToday(for contact: ConsolidatedContact, day: Date) {
        stopLiveToday()
        let dayStart = Calendar.current.startOfDay(for: day)
        liveTodayContact = contact
        liveTodayDay = dayStart
        todayLoaded = false
        todayMessages = []

        let sweep: () -> Void = { [weak self] in
            self?.sweepToday(for: contact, day: dayStart)
        }
        let watcher = MessagesDirectoryWatcher(directory: messagesDirectoryPath) { [weak self] in
            self?.todaySweepQueue.async(execute: sweep)
        }
        liveTodayWatcher = watcher
        watcher.start()

        // Initial sweep — don't wait for the first filesystem event.
        todaySweepQueue.async(execute: sweep)
    }

    /// Main thread only.
    func stopLiveToday() {
        liveTodayWatcher?.stop()
        liveTodayWatcher = nil
        liveTodayContact = nil
        liveTodayDay = nil
    }

    /// Starts the always-on conversation-list watcher (idempotent). Reloads
    /// the list whenever the Messages directory changes, so a sync that lands
    /// after launch shows up without a restart. Main thread only.
    func startConversationsAutoRefresh() {
        guard hasAccess, conversationsWatcher == nil else { return }
        let watcher = MessagesDirectoryWatcher(directory: messagesDirectoryPath) { [weak self] in
            self?.loadAllConversations()
        }
        conversationsWatcher = watcher
        watcher.start()
    }

    /// Main thread only.
    func stopConversationsAutoRefresh() {
        conversationsWatcher?.stop()
        conversationsWatcher = nil
    }

    /// Runs on `todaySweepQueue`. Reads `day`'s messages for the 1:1 thread
    /// and publishes them if anything changed.
    private func sweepToday(for contact: ConsolidatedContact, day dayStart: Date) {
        let handleIds = contact.handleIds
        guard !handleIds.isEmpty else { return }

        guard let db = MessageDatabase.openReadOnly(path: dbPath) else { return }
        defer { sqlite3_close(db) }

        // Day bounds computed in Swift and bound as parameters: SQLite's
        // strftime('%s', ..., 'localtime', 'start of day') silently treats
        // the local wall-clock as UTC, which shifts the boundary by the UTC
        // offset. `dayStart` is already normalized by startLiveToday.
        guard let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) else { return }

        let placeholders = handleIds.map { _ in "?" }.joined(separator: ", ")

        // Older databases lack associated_message_emoji (custom tapbacks);
        // select it only when present, appended last so indices 0-12 hold.
        let hasEmojiColumn = self.hasAssociatedMessageEmojiColumn(db)
        let emojiColumn = hasEmojiColumn ? ", m.associated_message_emoji" : ""

        // The COUNT(*) = 1 subquery restricts to true 1:1 chat rows — without
        // it, messages from group chats containing this contact leak in and
        // get misattributed (the same pattern the conversation list uses).
        let query = """
            SELECT DISTINCT m.ROWID, m.text, m.date, m.is_from_me, m.cache_has_attachments,
                m.attributedBody, m.associated_message_type, m.group_action_type,
                m.service, m.is_read, m.date_read, m.is_delivered, m.date_delivered\(emojiColumn)
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            JOIN chat c ON cmj.chat_id = c.ROWID
            JOIN chat_handle_join chj ON c.ROWID = chj.chat_id
            JOIN handle h ON chj.handle_id = h.ROWID
            WHERE h.ROWID IN (\(placeholders))
              AND (SELECT COUNT(*) FROM chat_handle_join x WHERE x.chat_id = c.ROWID) = 1
              AND m.date >= ? AND m.date < ?
            ORDER BY m.date ASC
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }

        for (index, handleId) in handleIds.enumerated() {
            sqlite3_bind_int(statement, Int32(index + 1), Int32(handleId))
        }
        sqlite3_bind_double(statement, Int32(handleIds.count + 1), MessageDatabase.appleTimestamp(from: dayStart))
        sqlite3_bind_double(statement, Int32(handleIds.count + 2), MessageDatabase.appleTimestamp(from: dayEnd))

        var messages: [Message] = []

        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            defer { stepResult = sqlite3_step(statement) }

            let id = Int(sqlite3_column_int(statement, 0))

            let associatedType = sqlite3_column_type(statement, 6) != SQLITE_NULL ?
                sqlite3_column_int(statement, 6) : nil
            let groupActionType = sqlite3_column_type(statement, 7) != SQLITE_NULL ?
                sqlite3_column_int(statement, 7) : nil

            // Skip removed reactions (3000-3999, e.g. 3006 = removed custom-emoji tapback)
            if let type = associatedType, type >= 3000 && type < 4000 {
                continue
            }

            var textFromColumn = ""
            if let textPtr = sqlite3_column_text(statement, 1) {
                textFromColumn = String(cString: textPtr)
            }

            var textFromBlob = ""
            if let blobPointer = sqlite3_column_blob(statement, 5) {
                let blobSize = sqlite3_column_bytes(statement, 5)
                if blobSize > 0 {
                    let data = Data(bytes: blobPointer, count: Int(blobSize))
                    textFromBlob = self.extractTextFromAttributedBody(data)
                }
            }

            // Use whichever source is longer (more complete)
            var text = textFromBlob.count > textFromColumn.count ? textFromBlob : textFromColumn

            let reactionEmoji = hasEmojiColumn ? self.columnString(statement, 13) : nil
            text = self.formatMessageWithMetadata(
                text: text,
                associatedType: associatedType,
                groupActionType: groupActionType,
                reactionEmoji: reactionEmoji
            )
            text = Self.sanitizeMessageText(text)

            guard let date = MessageDatabase.date(fromAppleTimestamp: sqlite3_column_double(statement, 2)) else {
                continue
            }
            let isFromMe = sqlite3_column_int(statement, 3) == 1

            var attachments: [String] = []
            var imagePreviewPaths: [String] = []
            if sqlite3_column_int(statement, 4) == 1 {
                attachments = self.getAttachments(for: id, db: db)
                imagePreviewPaths = self.displayableImagePaths(for: id, db: db)
            }

            var service: String?
            if let servicePtr = sqlite3_column_text(statement, 8) {
                service = String(cString: servicePtr)
            }

            messages.append(Message(
                id: id,
                text: text,
                date: date,
                isFromMe: isFromMe,
                attachments: attachments,
                senderHandleId: 0,
                senderIdentifier: nil,
                senderName: nil,
                service: service,
                isRead: sqlite3_column_int(statement, 9) == 1,
                dateRead: MessageDatabase.date(fromAppleTimestamp: sqlite3_column_double(statement, 10)),
                isDelivered: sqlite3_column_int(statement, 11) == 1,
                dateDelivered: MessageDatabase.date(fromAppleTimestamp: sqlite3_column_double(statement, 12)),
                imagePreviewPaths: imagePreviewPaths
            ))
        }

        // A step result other than DONE means the read was cut short
        // (e.g. SQLITE_BUSY) — drop this sweep rather than publishing a
        // truncated thread; the polling backstop retries within seconds.
        guard stepResult == SQLITE_DONE else { return }

        let result = messages
        DispatchQueue.main.async {
            // A sweep for a deselected contact or a day the user has since
            // paged away from must not clobber the UI.
            guard self.liveTodayContact?.id == contact.id,
                  self.liveTodayDay == dayStart else { return }
            if !self.todayLoaded {
                self.todayLoaded = true
            }
            if self.todayMessages != result {
                self.todayMessages = result
            }
        }
    }

    /// Same cleanup the preview/export loops apply inline; shared here so the
    /// live path has one named implementation.
    static func sanitizeMessageText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\u{FFFC}", with: "") // Object Replacement Character
            .replacingOccurrences(of: "\u{FFFD}", with: "") // Replacement Character
            .replacingOccurrences(of: "\u{200B}", with: "") // Zero-width space
            .replacingOccurrences(of: "\u{200C}", with: "") // Zero-width non-joiner
            // Note: keeping U+200D (zero-width joiner) as it's used in emoji sequences
            .replacingOccurrences(of: "\u{FEFF}", with: "") // BOM
            // Remove attachment identifiers (at_X_UUID format)
            .replacingOccurrences(
                of: "at_\\d+_[A-F0-9]{8}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{12}",
                with: "",
                options: .regularExpression
            )
            .filter { char in
                guard let ascii = char.asciiValue else { return true }
                return ascii >= 32 || char == "\n" || char == "\t"
            }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
