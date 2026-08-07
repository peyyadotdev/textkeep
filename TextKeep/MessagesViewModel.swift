import Foundation
import SQLite3
import SwiftUI

class MessagesViewModel: ObservableObject {
    @Published var conversations: [any Conversation] = []
    @Published var selectedContactId: String?
    @Published var hasAccess = false
    @Published var isExporting = false
    @Published var errorMessage: String?
    @Published var previewMessages: [Message] = []
    @Published var contactsAuthorized = false
    @Published var exportProgress: ExportProgress = .idle
    @Published var conversationSort: ConversationSort = .recent

    // Live "today" thread state (see MessagesViewModel+LiveToday.swift).
    // todayLoaded distinguishes "sweep not finished" from "no messages today".
    @Published var todayMessages: [Message] = []
    @Published var todayLoaded = false
    var liveTodayWatcher: MessagesDirectoryWatcher?
    var liveTodayContact: ConsolidatedContact?
    var liveTodayDay: Date?   // start-of-day currently shown by the live thread
    let todaySweepQueue = DispatchQueue(label: "com.proofbound.textkeep.today-sweep", qos: .userInitiated)

    // Always-on watcher that keeps the conversation list fresh — e.g. when a
    // post-login iMessage sync populates chat.db after the app is already open
    // (see MessagesViewModel+LiveToday.swift).
    var conversationsWatcher: MessagesDirectoryWatcher?

    var contactsService = ContactsService()
    let dbPath: String

    /// How often the export loop publishes progress to the main thread.
    /// Higher = less UI overhead, lower = smoother progress bar.
    private let progressUpdateInterval = 250

    var selectedConversation: (any Conversation)? {
        guard let id = selectedContactId else { return nil }
        return conversations.first { $0.id == id }
    }

    /// Conversations sorted according to `conversationSort`.
    /// Computed on every access — cheap with O(n log n) on ~hundred items.
    var sortedConversations: [any Conversation] {
        let list = conversations
        switch conversationSort {
        case .name:
            return list.sorted { lhs, rhs in
                let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if cmp == .orderedSame { return lhs.id < rhs.id }
                return cmp == .orderedAscending
            }
        case .recent:
            // Newest first. nil dates sort to the bottom (never-active contacts).
            // Stable tiebreak on displayName so equal dates don't jitter.
            return list.sorted { lhs, rhs in
                switch (lhs.lastMessageDate, rhs.lastMessageDate) {
                case let (l?, r?):
                    if l == r {
                        return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
                    }
                    return l > r
                case (.some, .none): return true     // dated comes before never-active
                case (.none, .some): return false
                case (.none, .none):
                    return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
                }
            }
        }
    }

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        dbPath = home.appendingPathComponent("Library/Messages/chat.db").path
    }

    func checkAccessAndLoadContacts() {
        hasAccess = FileManager.default.isReadableFile(atPath: dbPath)
        // Check initial contacts authorization
        contactsAuthorized = contactsService.authorizationStatus == .authorized

        if hasAccess {
            // Keep the list live from now on — the initial post-login sync
            // often lands after this point.
            startConversationsAutoRefresh()
            // Request contacts access and then load
            Task {
                _ = await contactsService.requestAccess()
                await MainActor.run {
                    contactsAuthorized = contactsService.authorizationStatus == .authorized
                    contactsService.loadContacts()
                }
                loadAllConversations()
            }
        }
    }

    func loadAllConversations() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let individuals = self.loadIndividualConversations()
            let groups = self.loadGroupConversations()

            // Sorting is now handled by the `sortedConversations` computed property
            // so the UI can re-order without a database round-trip.
            let allConversations: [any Conversation] = individuals + groups

            DispatchQueue.main.async {
                self.conversations = allConversations
            }
        }
    }

    private func loadIndividualConversations() -> [ConsolidatedContact] {
        var db: OpaquePointer?

        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return []
        }

        defer { sqlite3_close(db) }

        // Only get handles from 1-on-1 chats (single participant).
        // Also pull the max(message.date) per handle so we can sort by recency.
        // LEFT JOIN preserves handles that have no messages (lastMessageDate becomes NULL).
        let query = """
            SELECT h.ROWID, h.id, MAX(m.date) AS last_date
            FROM handle h
            JOIN chat_handle_join chj ON h.ROWID = chj.handle_id
            JOIN chat c ON chj.chat_id = c.ROWID
            LEFT JOIN chat_message_join cmj ON c.ROWID = cmj.chat_id
            LEFT JOIN message m ON cmj.message_id = m.ROWID
            WHERE (
                SELECT COUNT(*) FROM chat_handle_join
                WHERE chat_id = c.ROWID
            ) = 1
            GROUP BY h.ROWID, h.id
            ORDER BY h.id
        """

        var statement: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return []
        }

        defer { sqlite3_finalize(statement) }

        var handles: [MessageHandle] = []

        while sqlite3_step(statement) == SQLITE_ROW {
            guard let identifierPtr = sqlite3_column_text(statement, 1) else { continue }
            let id = Int(sqlite3_column_int(statement, 0))
            let identifier = String(cString: identifierPtr)

            // last_date is nanoseconds since Apple epoch (2001-01-01), or NULL.
            var lastDate: Date? = nil
            if sqlite3_column_type(statement, 2) != SQLITE_NULL {
                let nano = sqlite3_column_double(statement, 2)
                if nano > 0 {
                    lastDate = Date(timeIntervalSinceReferenceDate: nano / 1_000_000_000)
                }
            }

            handles.append(MessageHandle(id: id, identifier: identifier, lastMessageDate: lastDate))
        }

        return consolidateHandles(handles)
    }

    private func loadGroupConversations() -> [GroupChat] {
        var db: OpaquePointer?

        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return []
        }

        defer { sqlite3_close(db) }

        // Get all group chats (multiple participants), including the most recent
        // message timestamp so we can sort by recency.
        let query = """
            SELECT c.ROWID, c.display_name, c.room_name, MAX(m.date) AS last_date
            FROM chat c
            JOIN chat_handle_join chj ON c.ROWID = chj.chat_id
            LEFT JOIN chat_message_join cmj ON c.ROWID = cmj.chat_id
            LEFT JOIN message m ON cmj.message_id = m.ROWID
            GROUP BY c.ROWID
            HAVING COUNT(DISTINCT chj.handle_id) > 1
            ORDER BY c.ROWID DESC
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return []
        }

        defer { sqlite3_finalize(statement) }

        var groups: [GroupChat] = []

        while sqlite3_step(statement) == SQLITE_ROW {
            let chatId = Int(sqlite3_column_int(statement, 0))

            var displayName = ""
            if let namePtr = sqlite3_column_text(statement, 1) {
                displayName = String(cString: namePtr)
            }

            if displayName.isEmpty, let roomNamePtr = sqlite3_column_text(statement, 2) {
                displayName = String(cString: roomNamePtr)
            }

            // Parse last_date (column index 3, may be NULL)
            var lastDate: Date? = nil
            if sqlite3_column_type(statement, 3) != SQLITE_NULL {
                let nano = sqlite3_column_double(statement, 3)
                if nano > 0 {
                    lastDate = Date(timeIntervalSinceReferenceDate: nano / 1_000_000_000)
                }
            }

            let participants = loadParticipants(for: chatId, db: db)

            if displayName.isEmpty {
                // Generate name from participants
                let names = participants.prefix(3)
                    .map { $0.displayName.isEmpty ? $0.identifier : $0.displayName }
                    .filter { !$0.isEmpty }

                if !names.isEmpty {
                    displayName = "Group with " + names.joined(separator: ", ")
                    if participants.count > 3 {
                        displayName += " and \(participants.count - 3) more"
                    }
                } else {
                    // Fallback if all names are empty
                    displayName = "Unnamed Group Chat"
                }
            }

            groups.append(GroupChat(
                id: "group_\(chatId)",
                chatId: chatId,
                displayName: displayName,
                participants: participants,
                lastMessageDate: lastDate
            ))
        }

        return groups
    }

    private func loadParticipants(for chatId: Int, db: OpaquePointer?) -> [GroupParticipant] {
        let query = """
            SELECT h.ROWID, h.id
            FROM handle h
            JOIN chat_handle_join chj ON h.ROWID = chj.handle_id
            WHERE chj.chat_id = ?
            ORDER BY h.id
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return []
        }

        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(chatId))

        var participants: [GroupParticipant] = []

        while sqlite3_step(statement) == SQLITE_ROW {
            guard let identifierPtr = sqlite3_column_text(statement, 1) else { continue }
            let handleId = Int(sqlite3_column_int(statement, 0))
            let identifier = String(cString: identifierPtr)
            let displayName = contactsService.getDisplayName(for: identifier)

            participants.append(GroupParticipant(
                id: handleId,
                handleId: handleId,
                identifier: identifier,
                displayName: displayName
            ))
        }

        return participants
    }

    private func consolidateHandles(_ handles: [MessageHandle]) -> [ConsolidatedContact] {
        // Group handles by contact identifier (from Contacts app) or by normalized phone number
        var groupedByContactId: [String: [MessageHandle]] = [:]
        var groupedByNormalizedPhone: [String: [MessageHandle]] = [:]
        var contactIdToName: [String: String] = [:]

        for handle in handles {
            if let contactId = contactsService.getContactIdentifier(for: handle.identifier) {
                // This handle matches a contact in the Contacts app
                groupedByContactId[contactId, default: []].append(handle)
                if contactIdToName[contactId] == nil {
                    contactIdToName[contactId] = contactsService.getDisplayName(for: handle.identifier)
                }
            } else {
                // No contact found - group by normalized identifier
                let normalized: String
                if handle.identifier.contains("@") {
                    normalized = handle.identifier.lowercased()
                } else {
                    normalized = contactsService.normalizePhoneNumber(handle.identifier)
                }
                groupedByNormalizedPhone[normalized, default: []].append(handle)
            }
        }

        var result: [ConsolidatedContact] = []

        // Create consolidated contacts for matched contacts
        for (contactId, handleList) in groupedByContactId {
            let displayName = contactIdToName[contactId] ?? handleList.first?.identifier ?? "Unknown"
            result.append(ConsolidatedContact(
                id: contactId,
                displayName: displayName,
                handles: handleList,
                contactIdentifier: contactId
            ))
        }

        // Create consolidated contacts for unmatched identifiers
        for (normalizedId, handleList) in groupedByNormalizedPhone {
            let displayName = contactsService.getDisplayName(for: handleList.first?.identifier ?? normalizedId)
            result.append(ConsolidatedContact(
                id: normalizedId,
                displayName: displayName,
                handles: handleList,
                contactIdentifier: nil
            ))
        }

        // Sort by display name
        result.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        return result
    }

    func loadPreviewMessages(for conversation: any Conversation, limit: Int = 5) {
        if conversation.isGroup {
            loadPreviewMessagesForGroup(conversation as! GroupChat, limit: limit)
        } else {
            loadPreviewMessagesForContact(conversation as! ConsolidatedContact, limit: limit)
        }
    }

    private func loadPreviewMessagesForContact(_ contact: ConsolidatedContact, limit: Int = 5) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            var db: OpaquePointer?

            guard sqlite3_open_v2(self.dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                return
            }

            defer { sqlite3_close(db) }

            let handleIds = contact.handleIds
            let placeholders = handleIds.map { _ in "?" }.joined(separator: ", ")

            // Only request the custom-tapback emoji column when this schema has it.
            let hasEmojiColumn = self.hasAssociatedMessageEmojiColumn(db)
            let emojiColumn = hasEmojiColumn ? ", m.associated_message_emoji" : ""
            let query = """
                SELECT DISTINCT m.ROWID, m.text, m.date, m.is_from_me, m.cache_has_attachments, m.attributedBody,
                    m.associated_message_type, m.group_action_type\(emojiColumn)
                FROM message m
                JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
                JOIN chat c ON cmj.chat_id = c.ROWID
                JOIN chat_handle_join chj ON c.ROWID = chj.chat_id
                JOIN handle h ON chj.handle_id = h.ROWID
                WHERE h.ROWID IN (\(placeholders))
                ORDER BY m.date DESC
                LIMIT ?
            """

            var statement: OpaquePointer?

            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
                return
            }

            defer { sqlite3_finalize(statement) }

            for (index, handleId) in handleIds.enumerated() {
                sqlite3_bind_int(statement, Int32(index + 1), Int32(handleId))
            }
            sqlite3_bind_int(statement, Int32(handleIds.count + 1), Int32(limit))

            var messages: [Message] = []

            while sqlite3_step(statement) == SQLITE_ROW {
                let id = Int(sqlite3_column_int(statement, 0))

                // Read metadata fields
                let associatedType = sqlite3_column_type(statement, 6) != SQLITE_NULL ?
                    sqlite3_column_int(statement, 6) : nil
                let groupActionType = sqlite3_column_type(statement, 7) != SQLITE_NULL ?
                    sqlite3_column_int(statement, 7) : nil
                let reactionEmoji = hasEmojiColumn ? self.columnString(statement, 8) : nil

                // Skip removed reactions (3000-3999, e.g. 3006 = removed custom-emoji tapback)
                if let type = associatedType, type >= 3000 && type < 4000 {
                    continue
                }

                var text = ""
                var textFromColumn = ""
                var textFromBlob = ""

                // Extract from text column
                if let textPtr = sqlite3_column_text(statement, 1) {
                    textFromColumn = String(cString: textPtr)
                }

                // Extract from attributedBody blob
                if let blobPointer = sqlite3_column_blob(statement, 5) {
                    let blobSize = sqlite3_column_bytes(statement, 5)
                    if blobSize > 0 {
                        let data = Data(bytes: blobPointer, count: Int(blobSize))
                        textFromBlob = self.extractTextFromAttributedBody(data)
                    }
                }

                // Use whichever source is longer (more complete)
                text = textFromBlob.count > textFromColumn.count ? textFromBlob : textFromColumn

                // Format with metadata (reactions, group actions)
                text = self.formatMessageWithMetadata(
                    text: text,
                    associatedType: associatedType,
                    groupActionType: groupActionType,
                    reactionEmoji: reactionEmoji
                )

                // Sanitize text
                text = text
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

                let dateNano = sqlite3_column_double(statement, 2)
                let date = Date(timeIntervalSinceReferenceDate: dateNano / 1_000_000_000)

                let isFromMe = sqlite3_column_int(statement, 3) == 1
                let hasAttachments = sqlite3_column_int(statement, 4) == 1

                var attachments: [String] = []
                var imagePreviewPaths: [String] = []
                if hasAttachments {
                    attachments = self.getAttachments(for: id, db: db)
                    imagePreviewPaths = self.displayableImagePaths(for: id, db: db)
                }

                // For 1-on-1 chats, sender is implicit (always 0)
                messages.append(Message(
                    id: id,
                    text: text,
                    date: date,
                    isFromMe: isFromMe,
                    attachments: attachments,
                    senderHandleId: 0,
                    senderIdentifier: nil,
                    senderName: nil,
                    deletionStatus: .none,  // preview doesn't query deletion flags
                    imagePreviewPaths: imagePreviewPaths
                ))
            }

            // Reverse to show oldest first (chronological order)
            messages.reverse()

            DispatchQueue.main.async {
                self.previewMessages = messages
            }
        }
    }

    private func loadPreviewMessagesForGroup(_ group: GroupChat, limit: Int = 5) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            var db: OpaquePointer?

            guard sqlite3_open_v2(self.dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                return
            }

            defer { sqlite3_close(db) }

            // Build sender cache for this group
            var senderCache: [Int: (String, String)] = [:]  // handleId -> (identifier, displayName)
            for participant in group.participants {
                senderCache[participant.handleId] = (participant.identifier, participant.displayName)
            }

            // Only request the custom-tapback emoji column when this schema has it.
            let hasEmojiColumn = self.hasAssociatedMessageEmojiColumn(db)
            let emojiColumn = hasEmojiColumn ? ", m.associated_message_emoji" : ""
            let query = """
                SELECT DISTINCT m.ROWID, m.text, m.date, m.is_from_me, m.cache_has_attachments,
                       m.attributedBody, m.handle_id, h.id as sender_identifier,
                       m.associated_message_type, m.group_action_type\(emojiColumn)
                FROM message m
                JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
                JOIN chat c ON cmj.chat_id = c.ROWID
                LEFT JOIN handle h ON m.handle_id = h.ROWID
                WHERE c.ROWID = ?
                ORDER BY m.date DESC
                LIMIT ?
            """

            var statement: OpaquePointer?

            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
                return
            }

            defer { sqlite3_finalize(statement) }

            sqlite3_bind_int(statement, 1, Int32(group.chatId))
            sqlite3_bind_int(statement, 2, Int32(limit))

            var messages: [Message] = []

            while sqlite3_step(statement) == SQLITE_ROW {
                let id = Int(sqlite3_column_int(statement, 0))

                // Read metadata fields
                let associatedType = sqlite3_column_type(statement, 8) != SQLITE_NULL ?
                    sqlite3_column_int(statement, 8) : nil
                let groupActionType = sqlite3_column_type(statement, 9) != SQLITE_NULL ?
                    sqlite3_column_int(statement, 9) : nil
                let reactionEmoji = hasEmojiColumn ? self.columnString(statement, 10) : nil

                // Skip removed reactions (3000-3999, e.g. 3006 = removed custom-emoji tapback)
                if let type = associatedType, type >= 3000 && type < 4000 {
                    continue
                }

                var text = ""
                var textFromColumn = ""
                var textFromBlob = ""

                // Extract from text column
                if let textPtr = sqlite3_column_text(statement, 1) {
                    textFromColumn = String(cString: textPtr)
                }

                // Extract from attributedBody blob
                if let blobPointer = sqlite3_column_blob(statement, 5) {
                    let blobSize = sqlite3_column_bytes(statement, 5)
                    if blobSize > 0 {
                        let data = Data(bytes: blobPointer, count: Int(blobSize))
                        textFromBlob = self.extractTextFromAttributedBody(data)
                    }
                }

                // Use whichever source is longer (more complete)
                text = textFromBlob.count > textFromColumn.count ? textFromBlob : textFromColumn

                // Format with metadata (reactions, group actions)
                text = self.formatMessageWithMetadata(
                    text: text,
                    associatedType: associatedType,
                    groupActionType: groupActionType,
                    reactionEmoji: reactionEmoji
                )

                // Sanitize text
                text = text
                    .replacingOccurrences(of: "\0", with: "")
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .replacingOccurrences(of: "\u{FFFD}", with: "")
                    .replacingOccurrences(of: "\u{200B}", with: "")
                    .replacingOccurrences(of: "\u{200C}", with: "")
                    .replacingOccurrences(of: "\u{FEFF}", with: "")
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

                let dateNano = sqlite3_column_double(statement, 2)
                let date = Date(timeIntervalSinceReferenceDate: dateNano / 1_000_000_000)

                let isFromMe = sqlite3_column_int(statement, 3) == 1
                let hasAttachments = sqlite3_column_int(statement, 4) == 1

                var attachments: [String] = []
                var imagePreviewPaths: [String] = []
                if hasAttachments {
                    attachments = self.getAttachments(for: id, db: db)
                    imagePreviewPaths = self.displayableImagePaths(for: id, db: db)
                }

                // Get sender information
                let senderHandleId = Int(sqlite3_column_int(statement, 6))
                var senderIdentifier: String? = nil
                if let identifierPtr = sqlite3_column_text(statement, 7) {
                    senderIdentifier = String(cString: identifierPtr)
                }

                // Resolve sender name from cache
                var senderName: String? = nil
                if !isFromMe {
                    if let cached = senderCache[senderHandleId] {
                        senderName = cached.1  // displayName
                        if senderIdentifier == nil {
                            senderIdentifier = cached.0  // identifier
                        }
                    } else if let identifier = senderIdentifier {
                        // Fallback: use identifier as name
                        senderName = identifier
                    }
                }

                messages.append(Message(
                    id: id,
                    text: text,
                    date: date,
                    isFromMe: isFromMe,
                    attachments: attachments,
                    senderHandleId: senderHandleId,
                    senderIdentifier: senderIdentifier,
                    senderName: senderName,
                    deletionStatus: .none,  // preview doesn't query deletion flags
                    imagePreviewPaths: imagePreviewPaths
                ))
            }

            // Reverse to show oldest first (chronological order)
            messages.reverse()

            DispatchQueue.main.async {
                self.previewMessages = messages
            }
        }
    }

    func exportMessages(
        for conversation: any Conversation,
        from startDate: Date,
        to endDate: Date,
        format: ExportFormat,
        to url: URL,
        completion: @escaping (Bool) -> Void
    ) {
        isExporting = true
        errorMessage = nil
        exportProgress = ExportProgress(processed: 0, total: 0, statusText: "Preparing…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                try self.runStreamingExport(
                    for: conversation,
                    from: startDate,
                    to: endDate,
                    format: format,
                    to: url
                )
                DispatchQueue.main.async {
                    self.isExporting = false
                    self.exportProgress = .idle
                    completion(true)
                }
            } catch {
                DispatchQueue.main.async {
                    self.errorMessage = "Export failed: \(error.localizedDescription)"
                    self.isExporting = false
                    self.exportProgress = .idle
                    completion(false)
                }
            }
        }
    }

    // MARK: - Streaming Export

    private enum ExportError: LocalizedError {
        case openDatabaseFailed
        case prepareStatementFailed(String)
        case createFileFailed(String)

        var errorDescription: String? {
            switch self {
            case .openDatabaseFailed:
                return "Could not open the Messages database."
            case .prepareStatementFailed(let detail):
                return "SQL prepare failed: \(detail)"
            case .createFileFailed(let path):
                return "Could not create file at \(path)"
            }
        }
    }

    private func runStreamingExport(
        for conversation: any Conversation,
        from startDate: Date,
        to endDate: Date,
        format: ExportFormat,
        to url: URL
    ) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw ExportError.openDatabaseFailed
        }
        defer { sqlite3_close(db) }

        let appleEpoch = Date(timeIntervalSinceReferenceDate: 0)
        let startTimestamp = startDate.timeIntervalSince(appleEpoch) * 1_000_000_000
        let endTimestamp = endDate.timeIntervalSince(appleEpoch) * 1_000_000_000

        // Phase 1: count total messages so the UI can show "N of M".
        let total = countMessages(
            for: conversation,
            db: db,
            startTimestamp: startTimestamp,
            endTimestamp: endTimestamp
        )

        DispatchQueue.main.async {
            self.exportProgress = ExportProgress(
                processed: 0,
                total: total,
                statusText: "Found \(total.formatted()) messages"
            )
        }

        // Create file and open for writing.
        let fm = FileManager.default
        if !fm.createFile(atPath: url.path, contents: nil) {
            throw ExportError.createFileFailed(url.path)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        // Archive attachments into an `attachments/` folder next to the export file.
        let archiver = AttachmentArchiver(
            exportFileURL: url,
            previewResolver: AttachmentPreviewResolver(db: db)
        )

        // Pick writer for the chosen format.
        let writer: ExportWriter
        switch format {
        case .markdown:
            writer = MarkdownExportWriter(
                conversation: conversation,
                startDate: startDate,
                endDate: endDate,
                total: total,
                archiver: archiver
            )
        case .csv:
            writer = CSVExportWriter(conversation: conversation, archiver: archiver)
        }

        try writer.writeHeader(handle: handle)

        // Phase 2: stream messages row-by-row.
        var processed = 0
        try streamMessages(
            for: conversation,
            db: db,
            startTimestamp: startTimestamp,
            endTimestamp: endTimestamp
        ) { message in
            try writer.writeMessage(message, handle: handle)
            processed += 1

            if processed % self.progressUpdateInterval == 0 || processed == total {
                let snapshot = ExportProgress(
                    processed: processed,
                    total: total,
                    statusText: "Exporting…"
                )
                DispatchQueue.main.async {
                    self.exportProgress = snapshot
                }
            }
        }

        try writer.writeFooter(handle: handle, processed: processed)
    }

    // MARK: - SQLite Column Helpers

    /// Returns the TEXT value at `column`, or nil if the value is NULL or empty.
    func columnString(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let ptr = sqlite3_column_text(statement, column) else { return nil }
        let value = String(cString: ptr)
        return value.isEmpty ? nil : value
    }

    /// Detects whether `message.associated_message_emoji` exists in this database.
    ///
    /// Custom-emoji / sticker tapbacks (associated_message_type 2006+) store their
    /// glyph in this column, added to the Messages schema in macOS 13. Older
    /// databases lack it, and SELECTing a missing column makes `sqlite3_prepare_v2`
    /// fail — which would silently return zero messages. We probe the schema once
    /// per query so the column is only requested when it is actually present.
    func hasAssociatedMessageEmojiColumn(_ db: OpaquePointer?) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(message)", -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            // Column 1 of table_info is the column name.
            if let namePtr = sqlite3_column_text(statement, 1),
               String(cString: namePtr) == "associated_message_emoji" {
                return true
            }
        }
        return false
    }

    private func countMessages(
        for conversation: any Conversation,
        db: OpaquePointer?,
        startTimestamp: Double,
        endTimestamp: Double
    ) -> Int {
        if let contact = conversation as? ConsolidatedContact {
            return countMessagesForContact(contact, db: db, start: startTimestamp, end: endTimestamp)
        } else if let group = conversation as? GroupChat {
            return countMessagesForGroup(group, db: db, start: startTimestamp, end: endTimestamp)
        }
        return 0
    }

    private func countMessagesForContact(
        _ contact: ConsolidatedContact,
        db: OpaquePointer?,
        start: Double,
        end: Double
    ) -> Int {
        let handleIds = contact.handleIds
        guard !handleIds.isEmpty else { return 0 }
        let placeholders = handleIds.map { _ in "?" }.joined(separator: ", ")

        let query = """
            SELECT COUNT(DISTINCT m.ROWID)
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            JOIN chat c ON cmj.chat_id = c.ROWID
            JOIN chat_handle_join chj ON c.ROWID = chj.chat_id
            JOIN handle h ON chj.handle_id = h.ROWID
            WHERE h.ROWID IN (\(placeholders))
            AND m.date >= ?
            AND m.date <= ?
            AND (
                SELECT COUNT(*) FROM chat_handle_join
                WHERE chat_id = c.ROWID
            ) = 1
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }

        for (i, hid) in handleIds.enumerated() {
            sqlite3_bind_int(stmt, Int32(i + 1), Int32(hid))
        }
        sqlite3_bind_double(stmt, Int32(handleIds.count + 1), start)
        sqlite3_bind_double(stmt, Int32(handleIds.count + 2), end)

        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return 0
    }

    private func countMessagesForGroup(
        _ group: GroupChat,
        db: OpaquePointer?,
        start: Double,
        end: Double
    ) -> Int {
        let query = """
            SELECT COUNT(DISTINCT m.ROWID)
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            JOIN chat c ON cmj.chat_id = c.ROWID
            WHERE c.ROWID = ?
            AND m.date >= ?
            AND m.date <= ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(group.chatId))
        sqlite3_bind_double(stmt, 2, start)
        sqlite3_bind_double(stmt, 3, end)

        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return 0
    }

    private func streamMessages(
        for conversation: any Conversation,
        db: OpaquePointer?,
        startTimestamp: Double,
        endTimestamp: Double,
        handler: (Message) throws -> Void
    ) throws {
        if let contact = conversation as? ConsolidatedContact {
            try streamContactMessages(
                contact,
                db: db,
                start: startTimestamp,
                end: endTimestamp,
                handler: handler
            )
        } else if let group = conversation as? GroupChat {
            try streamGroupMessages(
                group,
                db: db,
                start: startTimestamp,
                end: endTimestamp,
                handler: handler
            )
        }
    }

    private func streamContactMessages(
        _ contact: ConsolidatedContact,
        db: OpaquePointer?,
        start: Double,
        end: Double,
        handler: (Message) throws -> Void
    ) throws {
        let handleIds = contact.handleIds
        guard !handleIds.isEmpty else { return }
        let placeholders = handleIds.map { _ in "?" }.joined(separator: ", ")

        // Note: restrict to 1-on-1 chats so group messages with this person
        // do not bleed into the individual export.
        // Columns 8/9/10 are new: is_empty, date_retracted, is_audio_message —
        // used to detect deleted/retracted/expired messages so we can flag them
        // in the export instead of silently dropping them.
        // The custom-tapback emoji column is appended last (index 11) and only
        // when this schema has it, so the fixed indices above stay valid.
        let hasEmojiColumn = hasAssociatedMessageEmojiColumn(db)
        let emojiColumn = hasEmojiColumn ? ", m.associated_message_emoji" : ""
        let query = """
            SELECT DISTINCT m.ROWID, m.text, m.date, m.is_from_me, m.cache_has_attachments,
                m.attributedBody, m.associated_message_type, m.group_action_type,
                m.is_empty, m.date_retracted, m.is_audio_message\(emojiColumn)
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            JOIN chat c ON cmj.chat_id = c.ROWID
            JOIN chat_handle_join chj ON c.ROWID = chj.chat_id
            JOIN handle h ON chj.handle_id = h.ROWID
            WHERE h.ROWID IN (\(placeholders))
            AND m.date >= ?
            AND m.date <= ?
            AND (
                SELECT COUNT(*) FROM chat_handle_join
                WHERE chat_id = c.ROWID
            ) = 1
            ORDER BY m.date ASC
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
            throw ExportError.prepareStatementFailed("contact stream")
        }
        defer { sqlite3_finalize(stmt) }

        for (i, hid) in handleIds.enumerated() {
            sqlite3_bind_int(stmt, Int32(i + 1), Int32(hid))
        }
        sqlite3_bind_double(stmt, Int32(handleIds.count + 1), start)
        sqlite3_bind_double(stmt, Int32(handleIds.count + 2), end)

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let msg = buildContactMessage(from: stmt, db: db, reactionEmojiColumn: hasEmojiColumn ? 11 : nil) else { continue }
            try handler(msg)
        }
    }

    private func streamGroupMessages(
        _ group: GroupChat,
        db: OpaquePointer?,
        start: Double,
        end: Double,
        handler: (Message) throws -> Void
    ) throws {
        var senderCache: [Int: (String, String)] = [:]
        for participant in group.participants {
            senderCache[participant.handleId] = (participant.identifier, participant.displayName)
        }

        // Columns 10/11/12 are new: is_empty, date_retracted, is_audio_message —
        // for detecting deletion status in group messages too. The custom-
        // tapback emoji column is appended last (index 13) only when present.
        let hasEmojiColumn = hasAssociatedMessageEmojiColumn(db)
        let emojiColumn = hasEmojiColumn ? ", m.associated_message_emoji" : ""
        let query = """
            SELECT DISTINCT m.ROWID, m.text, m.date, m.is_from_me, m.cache_has_attachments,
                   m.attributedBody, m.handle_id, h.id as sender_identifier,
                   m.associated_message_type, m.group_action_type,
                   m.is_empty, m.date_retracted, m.is_audio_message\(emojiColumn)
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            JOIN chat c ON cmj.chat_id = c.ROWID
            LEFT JOIN handle h ON m.handle_id = h.ROWID
            WHERE c.ROWID = ?
            AND m.date >= ?
            AND m.date <= ?
            ORDER BY m.date ASC
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
            throw ExportError.prepareStatementFailed("group stream")
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(group.chatId))
        sqlite3_bind_double(stmt, 2, start)
        sqlite3_bind_double(stmt, 3, end)

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let msg = buildGroupMessage(from: stmt, db: db, senderCache: senderCache, reactionEmojiColumn: hasEmojiColumn ? 13 : nil) else { continue }
            try handler(msg)
        }
    }

    /// Determine deletion status from the three flag columns.
    /// Precedence: retracted > soft-deleted > audio-expired > none.
    private func deletionStatus(isEmpty: Int32, dateRetracted: Int64, isAudio: Int32) -> DeletionStatus {
        if dateRetracted > 0 { return .retracted }
        if isEmpty == 1 && isAudio == 1 { return .audioExpired }
        if isEmpty == 1 { return .softDeleted }
        return .none
    }

    private func buildContactMessage(from stmt: OpaquePointer?, db: OpaquePointer?, reactionEmojiColumn: Int32?) -> Message? {
        let id = Int(sqlite3_column_int(stmt, 0))
        let associatedType = sqlite3_column_type(stmt, 6) != SQLITE_NULL
            ? sqlite3_column_int(stmt, 6) : nil
        let groupActionType = sqlite3_column_type(stmt, 7) != SQLITE_NULL
            ? sqlite3_column_int(stmt, 7) : nil

        // Skip removed reactions (3000-3999, e.g. 3006 = removed custom-emoji tapback)
        if let t = associatedType, t >= 3000 && t < 4000 { return nil }

        // Columns 8/9/10 — deletion flags
        let isEmpty = sqlite3_column_int(stmt, 8)
        let dateRetracted = sqlite3_column_int64(stmt, 9)
        let isAudio = sqlite3_column_int(stmt, 10)
        let status = deletionStatus(isEmpty: isEmpty, dateRetracted: dateRetracted, isAudio: isAudio)

        let reactionEmoji = reactionEmojiColumn.flatMap { columnString(stmt, $0) }
        let text = extractText(stmt: stmt, textColumn: 1, blobColumn: 5)
        let formatted = formatMessageWithMetadata(text: text, associatedType: associatedType, groupActionType: groupActionType, reactionEmoji: reactionEmoji)
        let clean = sanitize(formatted)

        let dateNano = sqlite3_column_double(stmt, 2)
        let date = Date(timeIntervalSinceReferenceDate: dateNano / 1_000_000_000)
        let isFromMe = sqlite3_column_int(stmt, 3) == 1
        let hasAttachments = sqlite3_column_int(stmt, 4) == 1

        let attachments = hasAttachments ? getAttachments(for: id, db: db) : []

        return Message(
            id: id, text: clean, date: date, isFromMe: isFromMe,
            attachments: attachments,
            senderHandleId: 0, senderIdentifier: nil, senderName: nil,
            deletionStatus: status
        )
    }

    private func buildGroupMessage(
        from stmt: OpaquePointer?,
        db: OpaquePointer?,
        senderCache: [Int: (String, String)],
        reactionEmojiColumn: Int32?
    ) -> Message? {
        let id = Int(sqlite3_column_int(stmt, 0))
        let associatedType = sqlite3_column_type(stmt, 8) != SQLITE_NULL
            ? sqlite3_column_int(stmt, 8) : nil
        let groupActionType = sqlite3_column_type(stmt, 9) != SQLITE_NULL
            ? sqlite3_column_int(stmt, 9) : nil

        // Skip removed reactions (3000-3999, e.g. 3006 = removed custom-emoji tapback)
        if let t = associatedType, t >= 3000 && t < 4000 { return nil }

        // Columns 10/11/12 — deletion flags (group query has different layout)
        let isEmpty = sqlite3_column_int(stmt, 10)
        let dateRetracted = sqlite3_column_int64(stmt, 11)
        let isAudio = sqlite3_column_int(stmt, 12)
        let status = deletionStatus(isEmpty: isEmpty, dateRetracted: dateRetracted, isAudio: isAudio)

        let reactionEmoji = reactionEmojiColumn.flatMap { columnString(stmt, $0) }
        let text = extractText(stmt: stmt, textColumn: 1, blobColumn: 5)
        let formatted = formatMessageWithMetadata(text: text, associatedType: associatedType, groupActionType: groupActionType, reactionEmoji: reactionEmoji)
        let clean = sanitize(formatted)

        let dateNano = sqlite3_column_double(stmt, 2)
        let date = Date(timeIntervalSinceReferenceDate: dateNano / 1_000_000_000)
        let isFromMe = sqlite3_column_int(stmt, 3) == 1
        let hasAttachments = sqlite3_column_int(stmt, 4) == 1
        let attachments = hasAttachments ? getAttachments(for: id, db: db) : []

        let senderHandleId = Int(sqlite3_column_int(stmt, 6))
        var senderIdentifier: String? = nil
        if let p = sqlite3_column_text(stmt, 7) {
            senderIdentifier = String(cString: p)
        }

        var senderName: String? = nil
        if !isFromMe {
            if let cached = senderCache[senderHandleId] {
                senderName = cached.1
                if senderIdentifier == nil { senderIdentifier = cached.0 }
            } else if let id = senderIdentifier {
                senderName = id
            }
        }

        return Message(
            id: id, text: clean, date: date, isFromMe: isFromMe,
            attachments: attachments,
            senderHandleId: senderHandleId,
            senderIdentifier: senderIdentifier,
            senderName: senderName,
            deletionStatus: status
        )
    }

    private func extractText(stmt: OpaquePointer?, textColumn: Int32, blobColumn: Int32) -> String {
        var fromColumn = ""
        if let p = sqlite3_column_text(stmt, textColumn) {
            fromColumn = String(cString: p)
        }
        var fromBlob = ""
        if let blob = sqlite3_column_blob(stmt, blobColumn) {
            let size = sqlite3_column_bytes(stmt, blobColumn)
            if size > 0 {
                let data = Data(bytes: blob, count: Int(size))
                fromBlob = extractTextFromAttributedBody(data)
            }
        }
        return fromBlob.count > fromColumn.count ? fromBlob : fromColumn
    }

    private func sanitize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\u{FFFD}", with: "")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            // Convert exotic line breaks to plain \n so CSV/Markdown stays well-formed.
            .replacingOccurrences(of: "\u{2028}", with: "\n") // Line Separator
            .replacingOccurrences(of: "\u{2029}", with: "\n") // Paragraph Separator
            .replacingOccurrences(of: "\u{0085}", with: "\n") // Next Line
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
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


    // MARK: - Message Metadata Formatting

    func formatMessageWithMetadata(text: String, associatedType: Int32?, groupActionType: Int32?, reactionEmoji: String?) -> String {
        // Handle reaction messages (2000-2006+)
        if let type = associatedType, type >= 2000 && type < 3000 {
            // Custom-emoji / sticker tapbacks (2006 and up) carry the sender's own
            // glyph rather than one of the six built-in reactions, so they need
            // dedicated handling instead of the fixed emoji/verb table.
            if type >= 2006 {
                return customTapbackText(reactionEmoji: reactionEmoji, text: text)
            }

            let (emoji, verb) = reactionEmojiAndVerb(for: type)

            // Extract quoted message if present
            let verbPrefixes = ["Loved ", "Liked ", "Disliked ", "Laughed at ",
                                "Emphasized ", "Questioned "]
            if let matchedPrefix = verbPrefixes.first(where: { text.hasPrefix($0) }) {
                // Remove the verb prefix, keep the quoted message
                let quotedPart = String(text.dropFirst(matchedPrefix.count))
                return "\(emoji) \(verb): \(quotedPart)"
            }

            return "\(emoji) \(verb) this message"
        }

        // Handle group action messages (1 = member change)
        if let type = groupActionType, type == 1 {
            return "ℹ️ [System] \(text)"
        }

        // Regular message - return as-is
        return text
    }

    private func reactionEmojiAndVerb(for type: Int32) -> (String, String) {
        switch type {
        case 2000: return ("❤️", "Loved")
        case 2001: return ("👍", "Liked")
        case 2002: return ("👎", "Disliked")
        case 2003: return ("😂", "Laughed at")
        case 2004: return ("‼️", "Emphasized")
        case 2005: return ("❓", "Questioned")
        default: return ("💬", "Reacted to")  // Safety net; 2006+ is handled before this call
        }
    }

    /// Renders a custom-emoji or sticker tapback (associated_message_type 2006 and up).
    ///
    /// Unlike the six built-in tapbacks, these carry the sender's chosen glyph, which
    /// arrives one of two ways:
    ///   - `reactionEmoji`: the value of the `associated_message_emoji` column, when
    ///     the schema has it (preferred — reliable and locale-independent), or nil.
    ///   - `text`: a localized summary that embeds the glyph, e.g. `Reacted 😀 to "great news"`.
    ///
    /// - Returns: a line consistent with the standard tapbacks, e.g. `😀 Reacted: "great news"`.
    private func customTapbackText(reactionEmoji: String?, text: String) -> String {
        // Prefer the exact glyph from the associated_message_emoji column; if this
        // schema lacks it, recover the emoji from the localized summary; if even that
        // fails, fall back to a generic marker so the line is never empty.
        let emoji = reactionEmoji ?? firstEmoji(in: text) ?? "💬"

        // Localized summaries read like: Reacted 😀 to "great news".
        // Strip the "Reacted … to " wrapper so only the quoted message remains, and
        // render it consistently with the built-in tapbacks (e.g. 😀 Reacted: "…").
        if text.hasPrefix("Reacted "), let separator = text.range(of: " to ") {
            let quoted = String(text[separator.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !quoted.isEmpty {
                return "\(emoji) Reacted: \(quoted)"
            }
        }

        // Non-English or unrecognized summary: keep the emoji. Only append the text
        // when it carries something beyond the glyph we already show.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == emoji {
            return "\(emoji) Reacted to this message"
        }
        return "\(emoji) Reacted: \(trimmed)"
    }

    /// Returns the first emoji grapheme in `text`, or nil if there is none.
    /// Used to recover a custom-tapback glyph from a localized summary when the
    /// `associated_message_emoji` column is unavailable.
    private func firstEmoji(in text: String) -> String? {
        for char in text {
            let scalars = char.unicodeScalars
            // Full-color emoji default to emoji presentation; text-default symbols
            // (❤️, ‼️) become emoji via the U+FE0F variation selector. Match both,
            // but not bare ASCII digits/# which report isEmoji without presentation.
            let isEmoji = scalars.contains { $0.properties.isEmojiPresentation }
                || (scalars.contains { $0.value == 0xFE0F }
                    && scalars.contains { $0.properties.isEmoji })
            if isEmoji { return String(char) }
        }
        return nil
    }

    // MARK: - AttributedBody Text Extraction

    func extractTextFromAttributedBody(_ data: Data) -> String {
        // Three-strategy approach to extract text from Apple's typedstream format

        // Strategy 1: Try NSKeyedUnarchiver (safest, most reliable)
        if let text = extractViaKeyedUnarchiver(data), !text.isEmpty {
            return text
        }

        // Strategy 2: SKIP pattern-based extraction - it's unreliable
        // The length-byte parsing causes truncation issues
        // if let text = extractViaPatternMatching(data), !text.isEmpty {
        //     return text
        // }

        // Strategy 3: Heuristic scanning (fallback for edge cases)
        if let text = extractViaHeuristicScanning(data), !text.isEmpty {
            return text
        }

        return ""
    }

    private func extractViaKeyedUnarchiver(_ data: Data) -> String? {
        do {
            // Modern attributed strings use NSKeyedArchiver
            let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
            unarchiver.requiresSecureCoding = false

            if let attributedString = try unarchiver.decodeTopLevelObject(forKey: NSKeyedArchiveRootObjectKey) as? NSAttributedString {
                let text = attributedString.string
                return text.isEmpty ? nil : text
            }

            // Try alternate key
            if let attributedString = try unarchiver.decodeTopLevelObject(forKey: "NS.string") as? NSAttributedString {
                let text = attributedString.string
                return text.isEmpty ? nil : text
            }
        } catch {
            // NSKeyedUnarchiver failed - try NSUnarchiver for old typedstream format
            if let attributedString = NSUnarchiver.unarchiveObject(with: data) as? NSAttributedString {
                let text = attributedString.string
                return text.isEmpty ? nil : text
            }
        }

        return nil
    }

    private func extractViaPatternMatching(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count > 20 else { return nil }

        // Find all NSString/NSMutableString markers
        let markers = findStringMarkers(in: bytes)

        // Try each marker location
        for markerEnd in markers {
            var i = markerEnd

            // Skip class metadata bytes (typically 5-10 bytes)
            i += min(10, bytes.count - i - 10)

            while i < bytes.count - 5 {
                // Look for length-prefixed strings
                // Single-byte length (0x01-0x7F)
                if bytes[i] > 0 && bytes[i] < 0x80 {
                    let length = Int(bytes[i])
                    if length >= 5 && i + 1 + length <= bytes.count {
                        if let text = extractAndValidateText(bytes, start: i + 1, length: length) {
                            return text
                        }
                    }
                }
                // Multi-byte varint (0x80-0xFF marks continuation)
                else if bytes[i] >= 0x80 && i + 2 < bytes.count {
                    let length = decodeVarint(bytes, startingAt: i)
                    let varintSize = varintByteCount(bytes, startingAt: i)

                    if length >= 5 && length < 10000 && i + varintSize + length <= bytes.count {
                        if let text = extractAndValidateText(bytes, start: i + varintSize, length: length) {
                            return text
                        }
                    }
                }

                i += 1
            }
        }

        return nil
    }

    private func findStringMarkers(in bytes: [UInt8]) -> [Int] {
        let patterns = [
            Array("NSString".utf8),
            Array("NSMutableString".utf8)
        ]

        var markers: [Int] = []
        for pattern in patterns {
            var i = 0
            while i < bytes.count - pattern.count {
                if matchesPattern(bytes, at: i, pattern: pattern) {
                    markers.append(i + pattern.count)
                }
                i += 1
            }
        }

        return markers.sorted()
    }

    private func extractAndValidateText(_ bytes: [UInt8], start: Int, length: Int) -> String? {
        guard start + length <= bytes.count else { return nil }

        let textBytes = Array(bytes[start..<(start + length)])
        guard let text = String(bytes: textBytes, encoding: .utf8) else { return nil }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // More rigorous validation
        guard trimmed.count >= 5 else { return nil }  // Minimum meaningful message
        guard isActualMessageText(trimmed) else { return nil }

        return trimmed
    }

    private func decodeVarint(_ bytes: [UInt8], startingAt index: Int) -> Int {
        var result = 0
        var shift = 0
        var i = index

        while i < bytes.count {
            let byte = bytes[i]
            result |= Int(byte & 0x7F) << shift

            if (byte & 0x80) == 0 {
                break
            }

            shift += 7
            i += 1

            if shift > 28 { return 0 }  // Invalid varint
        }

        return result
    }

    private func varintByteCount(_ bytes: [UInt8], startingAt index: Int) -> Int {
        var count = 0
        var i = index

        while i < bytes.count {
            count += 1
            if (bytes[i] & 0x80) == 0 {
                break
            }
            i += 1
            if count > 5 { return 1 }  // Invalid, treat as single byte
        }

        return count
    }

    private func extractViaHeuristicScanning(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        var bestText = ""

        // Only scan after finding reasonable starting points
        let potentialStarts = findPotentialTextStarts(in: bytes)

        for start in potentialStarts {
            // Try various lengths, prioritizing longer strings
            // Removed 5000 byte limit - scan up to 100KB to avoid truncating long messages
            for length in stride(from: min(bytes.count - start, 100000), through: 20, by: -10) {
                guard start + length <= bytes.count else { continue }

                let slice = Array(bytes[start..<(start + length)])
                if let text = String(bytes: slice, encoding: .utf8) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if isActualMessageText(trimmed) && trimmed.count > bestText.count {
                        bestText = trimmed
                    }
                }
            }
        }

        return bestText.isEmpty ? nil : bestText
    }

    private func findPotentialTextStarts(in bytes: [UInt8]) -> [Int] {
        var starts: [Int] = []

        // Look for patterns that typically precede text:
        // - After NSString markers
        // - Transition from control chars to printable
        // - After null bytes

        for i in 0..<bytes.count {
            if i > 0 {
                let prev = bytes[i - 1]
                let curr = bytes[i]

                // Transition from control chars to printable
                if prev < 32 && curr >= 32 && curr < 127 {
                    starts.append(i)
                }

                // After null bytes
                if prev == 0 && curr != 0 {
                    starts.append(i)
                }
            }
        }

        return starts
    }

    private func matchesPattern(_ bytes: [UInt8], at index: Int, pattern: [UInt8]) -> Bool {
        guard index + pattern.count <= bytes.count else { return false }
        for j in 0..<pattern.count {
            if bytes[index + j] != pattern[j] {
                return false
            }
        }
        return true
    }

    private func isActualMessageText(_ text: String) -> Bool {
        // Reject metadata patterns
        let metadataPatterns = [
            "NSString", "NSMutableString", "NSAttributedString", "NSMutableAttributedString",
            "NSDictionary", "NSMutableDictionary", "NSArray", "NSMutableArray",
            "NSNumber", "NSValue", "NSData", "NSObject", "NSFont", "NSColor",
            "NSParagraphStyle", "NSMutableParagraphStyle", "NSKern", "NSBaselineOffset",
            "streamtyped", "__kIM", "IMMessagePart", "IMFileTransfer",
            "$class", "$classes", "$classname", "NSKeyedArchiver"
        ]

        // Check if text contains ANY part of these patterns
        for pattern in metadataPatterns {
            // Reject if text contains the pattern OR if pattern starts with text (catches truncated metadata)
            if text.contains(pattern) || pattern.hasPrefix(text) {
                return false
            }
        }

        // Also reject if text looks like a class name (starts with NS, IM, or __)
        if text.hasPrefix("NS") || text.hasPrefix("IM") || text.hasPrefix("__") || text.hasPrefix("$") {
            return false
        }

        // Minimum meaningful length (increased from 5 to 10)
        guard text.count >= 10 else { return false }

        // Stricter printable threshold (90% instead of 80%)
        let printableCount = text.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) ||
            CharacterSet.punctuationCharacters.contains(scalar) ||
            CharacterSet.whitespaces.contains(scalar) ||
            scalar.value > 127  // Unicode (emoji, etc.)
        }.count

        let printableRatio = Double(printableCount) / Double(text.count)
        guard printableRatio > 0.9 else { return false }

        // Reject single character repeated
        let uniqueChars = Set(text)
        guard uniqueChars.count >= 3 else { return false }

        return true
    }

    private func isImageFile(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tiff", "bmp"].contains(ext)
    }

    private func isVideoFile(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "avi", "mkv"].contains(ext)
    }

    private func isAudioFile(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["mp3", "m4a", "wav", "aac", "caf", "aiff"].contains(ext)
    }

    /// Image attachments for a message resolved to something that can actually
    /// be rendered: the original file while it is still on disk, otherwise the
    /// thumbnail Messages keeps in its own preview cache (which survives an
    /// iCloud offload). Attachments with neither are omitted — the row's
    /// attachment count still reports them.
    func displayableImagePaths(for messageId: Int, db: OpaquePointer?) -> [String] {
        let query = """
            SELECT a.filename, a.original_guid, a.guid
            FROM attachment a
            JOIN message_attachment_join maj ON a.ROWID = maj.attachment_id
            WHERE maj.message_id = ? AND a.mime_type LIKE 'image/%'
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return []
        }

        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int(statement, 1, Int32(messageId))

        var paths: [String] = []

        while sqlite3_step(statement) == SQLITE_ROW {
            if let filenamePtr = sqlite3_column_text(statement, 0) {
                let filename = String(cString: filenamePtr)
                if let url = attachmentFileURL(for: filename),
                   FileManager.default.isReadableFile(atPath: url.path) {
                    paths.append(url.path)
                    continue
                }
            }

            // Original is gone (offloaded/purged) — fall back to the preview,
            // which is keyed by original_guid rather than guid.
            var guids: [String] = []
            if let originalPtr = sqlite3_column_text(statement, 1) {
                guids.append(String(cString: originalPtr))
            }
            if let guidPtr = sqlite3_column_text(statement, 2) {
                guids.append(String(cString: guidPtr))
            }
            for guid in guids {
                if let preview = AttachmentPreviewCache.shared.previewURL(forOriginalGUID: guid) {
                    paths.append(preview.path)
                    break
                }
            }
        }

        return paths
    }

    func getAttachments(for messageId: Int, db: OpaquePointer?) -> [String] {
        let query = """
            SELECT a.filename
            FROM attachment a
            JOIN message_attachment_join maj ON a.ROWID = maj.attachment_id
            WHERE maj.message_id = ?
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return []
        }

        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int(statement, 1, Int32(messageId))

        var attachments: [String] = []

        while sqlite3_step(statement) == SQLITE_ROW {
            if let filenamePtr = sqlite3_column_text(statement, 0) {
                attachments.append(String(cString: filenamePtr))
            }
        }

        return attachments
    }
}

// MARK: - Attachment Archiving

func isImageFile(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension.lowercased()
    return ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tiff", "bmp"].contains(ext)
}

func isVideoFile(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension.lowercased()
    return ["mp4", "mov", "m4v", "avi", "mkv"].contains(ext)
}

func isAudioFile(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension.lowercased()
    return ["mp3", "m4a", "wav", "aac", "caf", "aiff"].contains(ext)
}

/// Resolves the filename stored in Messages' attachment table to a local file
/// URL. Most records use `~/Library/...`, while some macOS versions store a
/// percent-encoded `file://` URL instead.
func attachmentFileURL(for originalPath: String) -> URL? {
    let expandedPath = (originalPath as NSString).expandingTildeInPath
    guard !expandedPath.isEmpty else { return nil }

    if let url = URL(string: expandedPath), url.isFileURL {
        return url.standardizedFileURL
    }

    return URL(fileURLWithPath: expandedPath).standardizedFileURL
}

/// Result of trying to archive one attachment.
enum ArchivedAttachment {
    case copied(relativePath: String, filename: String)  // file copied into archive
    case missing(filename: String)                       // source not on disk (still in iCloud, etc.)
    case skipped                                         // app chrome, deliberately left out
}

/// Copies attachments into an `attachments/` folder next to the export file.
/// Designed for streaming use: call `archive(_:)` once per attachment as
/// messages are processed, so memory stays flat for huge conversations.
final class AttachmentArchiver {
    private let folder: URL
    private let fileManager = FileManager.default
    private var counter = 0
    private var folderCreated = false
    /// Dedup: the same original file referenced by multiple messages is copied once.
    private var seen: [String: ArchivedAttachment] = [:]
    /// Supplies Messages' cached thumbnail when the original has been offloaded.
    private let previewResolver: AttachmentPreviewResolver?

    private(set) var copiedCount = 0
    private(set) var missingCount = 0
    /// Of `copiedCount`, how many are previews rather than originals.
    private(set) var previewCount = 0

    init(exportFileURL: URL, previewResolver: AttachmentPreviewResolver? = nil) {
        self.folder = exportFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("attachments")
        self.previewResolver = previewResolver
    }

    /// `sentAt` is the message's own timestamp; exported files are stamped with
    /// it so they don't all look like they were created on export day. When the
    /// same attachment appears in several messages it keeps the first one's
    /// date, matching the dedup behaviour.
    func archive(_ originalPath: String, sentAt: Date? = nil) -> ArchivedAttachment {
        if let cached = seen[originalPath] { return cached }

        guard let source = attachmentFileURL(for: originalPath) else {
            let result = ArchivedAttachment.missing(filename: "Unknown attachment")
            seen[originalPath] = result
            missingCount += 1
            return result
        }
        let filename = source.lastPathComponent

        // Restore the original export contract: as soon as an export contains
        // an attachment reference, create its sibling `attachments/` folder.
        // This lets a user see that the export has media even when iCloud has
        // not made a particular original available locally yet.
        if !folderCreated {
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                folderCreated = true
            } catch {
                let result = ArchivedAttachment.missing(filename: filename)
                seen[originalPath] = result
                missingCount += 1
                return result
            }
        }

        guard fileManager.fileExists(atPath: source.path) else {
            // Original offloaded to iCloud. Messages usually still holds a
            // thumbnail for it — export that rather than nothing, clearly
            // named so it is never mistaken for the full-size original.
            if let preview = previewResolver?.previewURL(forOriginalPath: originalPath) {
                counter += 1
                // No spaces or parentheses: Markdown ends a link URL at the
                // first ")", so a parenthesised name silently breaks the embed.
                let stem = (filename as NSString).deletingPathExtension
                let uniqueName = "\(counter)_\(stem)-preview.jpg"
                let dest = folder.appendingPathComponent(uniqueName)
                try? fileManager.removeItem(at: dest)

                if AttachmentPreviewCache.writeJPEG(from: preview, to: dest, sentAt: sentAt) {
                    if let sentAt {
                        AttachmentPreviewCache.stampFileDates(at: dest, sentAt: sentAt)
                    }
                    // Report the exported name, extension last — the writers
                    // decide image vs video vs generic from this string, and a
                    // trailing "(preview)" would hide the .jpg from them.
                    let result = ArchivedAttachment.copied(
                        relativePath: "attachments/\(uniqueName)",
                        filename: "\(stem)-preview.jpg"
                    )
                    seen[originalPath] = result
                    copiedCount += 1
                    previewCount += 1
                    return result
                }
            }

            let result = ArchivedAttachment.missing(filename: filename)
            seen[originalPath] = result
            missingCount += 1
            return result
        }

        // iMessage app extensions store everything as `.pluginPayloadAttachment`
        // with no mime type, so only the bytes say what it is. Leave the app's
        // own icons out, and give real artwork the extension it should have had
        // — otherwise the export fills up with files nothing can open.
        var exportName = filename
        if source.pathExtension == "pluginPayloadAttachment" {
            switch AttachmentPreviewCache.inspectPayload(at: source) {
            case .chrome:
                seen[originalPath] = .skipped
                return .skipped
            case .image(let fileExtension):
                exportName = "\((filename as NSString).deletingPathExtension).\(fileExtension)"
            case .other:
                break
            }
        }

        // HEIC is the sender's real photo but renders nowhere outside Apple's
        // apps, so it is re-encoded as JPEG with all its metadata intact.
        let transcodeToJPEG = AttachmentPreviewCache.needsTranscodingToJPEG(
            (exportName as NSString).pathExtension
        )
        if transcodeToJPEG {
            exportName = "\((exportName as NSString).deletingPathExtension).jpg"
        }

        counter += 1
        let uniqueName = "\(counter)_\(exportName)"
        let dest = folder.appendingPathComponent(uniqueName)

        do {
            if fileManager.fileExists(atPath: dest.path) {
                try fileManager.removeItem(at: dest)
            }
            if transcodeToJPEG {
                guard AttachmentPreviewCache.transcodeToJPEG(from: source, to: dest) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            } else {
                try fileManager.copyItem(at: source, to: dest)
            }
            // Only the copy's file dates — the original's own EXIF is left
            // exactly as the sender wrote it.
            if let sentAt {
                AttachmentPreviewCache.stampFileDates(at: dest, sentAt: sentAt)
            }
            // Report the corrected name, so the writers' image/video checks
            // see the real type rather than the meaningless payload extension.
            let result = ArchivedAttachment.copied(
                relativePath: "attachments/\(uniqueName)",
                filename: exportName
            )
            seen[originalPath] = result
            copiedCount += 1
            return result
        } catch {
            let result = ArchivedAttachment.missing(filename: filename)
            seen[originalPath] = result
            missingCount += 1
            return result
        }
    }
}

// MARK: - Streaming Export Writers

/// Streaming writer protocol used by the export pipeline.
/// Implementations write to a FileHandle one message at a time so memory
/// usage stays flat regardless of conversation size.
protocol ExportWriter {
    func writeHeader(handle: FileHandle) throws
    func writeMessage(_ message: Message, handle: FileHandle) throws
    func writeFooter(handle: FileHandle, processed: Int) throws
}

extension FileHandle {
    fileprivate func writeString(_ string: String) throws {
        if let data = string.data(using: .utf8) {
            try self.write(contentsOf: data)
        }
    }
}

/// CSV writer. Produces a row per message with full original attachment paths
/// (semicolon-separated). Columns are stable and explicit for analysis tools.
final class CSVExportWriter: ExportWriter {
    private let conversation: any Conversation
    private let isGroup: Bool
    private let archiver: AttachmentArchiver

    /// ISO 8601 with fractional seconds for unambiguous sorting across years.
    private let isoFormatter: ISO8601DateFormatter
    private let dateOnlyFormatter: DateFormatter
    private let timeOnlyFormatter: DateFormatter

    init(conversation: any Conversation, archiver: AttachmentArchiver) {
        self.conversation = conversation
        self.isGroup = conversation.isGroup
        self.archiver = archiver

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = iso

        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.dateFormat = "yyyy-MM-dd"
        self.dateOnlyFormatter = d

        let t = DateFormatter()
        t.locale = Locale(identifier: "en_US_POSIX")
        t.dateFormat = "HH:mm:ss"
        self.timeOnlyFormatter = t
    }

    func writeHeader(handle: FileHandle) throws {
        let header = [
            "timestamp_iso",
            "date",
            "time",
            "sender",
            "sender_identifier",
            "is_from_me",
            "conversation",
            "conversation_type",
            "message_id",
            "text",
            "attachment_count",
            "attachment_paths",
            "attachments_missing",
            "deletion_status"   // "", "soft_deleted", "retracted", or "audio_expired"
        ].joined(separator: ",") + "\n"
        try handle.writeString(header)
    }

    func writeMessage(_ message: Message, handle: FileHandle) throws {
        let timestamp = isoFormatter.string(from: message.date)
        let date = dateOnlyFormatter.string(from: message.date)
        let time = timeOnlyFormatter.string(from: message.date)

        let sender: String
        if message.isFromMe {
            sender = "Me"
        } else if isGroup {
            sender = message.senderName ?? message.senderIdentifier ?? "Unknown"
        } else {
            sender = conversation.displayName
        }

        let senderIdentifier = message.isFromMe ? "" : (message.senderIdentifier ?? "")
        let isFromMe = message.isFromMe ? "1" : "0"
        let conversationType = isGroup ? "group" : "individual"

        // Copy attachments into the archive folder and record relative paths.
        var archivedPaths: [String] = []
        var missingNames: [String] = []
        for attachment in message.attachments {
            switch archiver.archive(attachment, sentAt: message.date) {
            case .copied(let relativePath, _):
                archivedPaths.append(relativePath)
            case .missing(let filename):
                missingNames.append(filename)
            case .skipped:
                break
            }
        }

        let row = [
            csvEscape(timestamp),
            csvEscape(date),
            csvEscape(time),
            csvEscape(sender),
            csvEscape(senderIdentifier),
            csvEscape(isFromMe),
            csvEscape(conversation.displayName),
            csvEscape(conversationType),
            csvEscape(String(message.id)),
            csvEscape(message.text),
            csvEscape(String(message.attachments.count)),
            csvEscape(archivedPaths.joined(separator: ";")),
            csvEscape(missingNames.joined(separator: ";")),
            csvEscape(message.deletionStatus.rawValue)
        ].joined(separator: ",") + "\n"

        try handle.writeString(row)
    }

    func writeFooter(handle: FileHandle, processed: Int) throws {
        // CSV has no footer.
    }

    /// RFC 4180 escaping: quote if the value contains quote, comma, or newline;
    /// double up any embedded quotes.
    private func csvEscape(_ value: String) -> String {
        if value.contains("\"") || value.contains(",") || value.contains("\n") || value.contains("\r") {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }
}

/// Markdown writer — preserves the previous output format but emits it via
/// streaming writes so memory stays flat.
final class MarkdownExportWriter: ExportWriter {
    private let conversation: any Conversation
    private let startDate: Date
    private let endDate: Date
    private let total: Int
    private let archiver: AttachmentArchiver

    private let dayFormatter: DateFormatter
    private let timeFormatter: DateFormatter
    private let exportedFormatter: DateFormatter

    private var currentDay = ""

    init(conversation: any Conversation, startDate: Date, endDate: Date, total: Int, archiver: AttachmentArchiver) {
        self.conversation = conversation
        self.startDate = startDate
        self.endDate = endDate
        self.total = total
        self.archiver = archiver

        let d = DateFormatter()
        d.dateStyle = .long
        d.timeStyle = .none
        self.dayFormatter = d

        let t = DateFormatter()
        t.dateStyle = .none
        t.timeStyle = .short
        self.timeFormatter = t

        let e = DateFormatter()
        e.dateStyle = .medium
        e.timeStyle = .short
        self.exportedFormatter = e
    }

    func writeHeader(handle: FileHandle) throws {
        let title: String
        let metaLines: [String]

        if let group = conversation as? GroupChat {
            title = "# Group Chat: \(group.displayName)"
            let participants = group.participants
                .map { "\($0.displayName) (\($0.identifier))" }
                .joined(separator: ", ")
            metaLines = [
                "**Participants:** \(participants)",
                "**Date Range:** \(dayFormatter.string(from: startDate)) - \(dayFormatter.string(from: endDate))",
                "**Total Messages:** \(total)",
                "**Exported:** \(exportedFormatter.string(from: Date()))"
            ]
        } else if let contact = conversation as? ConsolidatedContact {
            title = "# Messages with \(contact.displayName)"
            metaLines = [
                "**Contact:** \(contact.identifiers.joined(separator: ", "))",
                "**Date Range:** \(dayFormatter.string(from: startDate)) - \(dayFormatter.string(from: endDate))",
                "**Total Messages:** \(total)",
                "**Exported:** \(exportedFormatter.string(from: Date()))"
            ]
        } else {
            title = "# Messages"
            metaLines = []
        }

        var header = title + "\n\n"
        header += metaLines.joined(separator: "\n")
        header += "\n\n---\n\n"
        try handle.writeString(header)
    }

    func writeMessage(_ message: Message, handle: FileHandle) throws {
        let dayString = dayFormatter.string(from: message.date)
        if dayString != currentDay {
            currentDay = dayString
            try handle.writeString("\n## \(dayString)\n\n")
        }

        let time = timeFormatter.string(from: message.date)
        let sender: String
        if message.isFromMe {
            sender = "**Me**"
        } else if conversation.isGroup {
            sender = "**\(message.senderName ?? "Unknown")**"
        } else {
            sender = "**\(conversation.displayName)**"
        }

        var block = "\(time) - \(sender)\n"

        // Deleted/retracted messages: show a placeholder so the user can
        // see WHERE in the conversation something was removed, even though
        // the actual text is gone forever.
        if message.deletionStatus.isDeleted {
            block += "> *[\(message.deletionStatus.markdownLabel)]*\n\n"
            // A deleted/retracted text body must not hide an attachment that
            // still exists locally. The previous exporter always archived such
            // files, so preserve that behaviour in the streaming exporter.
            appendAttachments(message.attachments, sentAt: message.date, to: &block)
            block += "\n"
            try handle.writeString(block)
            return
        }

        if !message.text.isEmpty {
            let indented = message.text
                .components(separatedBy: "\n")
                .map { "> \($0)" }
                .joined(separator: "\n")
            block += "\(indented)\n"
        }

        appendAttachments(message.attachments, sentAt: message.date, to: &block)

        block += "\n"
        try handle.writeString(block)
    }

    /// Markdown terminates a link URL at the first unescaped ")", so
    /// parentheses must be percent-encoded even though they are legal in paths.
    private static let markdownPathAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "()")
        return allowed
    }()

    private func appendAttachments(_ attachments: [String], sentAt: Date, to block: inout String) {
        for attachment in attachments {
            switch archiver.archive(attachment, sentAt: sentAt) {
            case .copied(let relativePath, let filename):
                let encoded = relativePath
                    .addingPercentEncoding(withAllowedCharacters: Self.markdownPathAllowed) ?? relativePath
                if isImageFile(filename) {
                    block += "\n![Image: \(filename)](\(encoded))\n"
                } else if isVideoFile(filename) {
                    block += "> [Video: \(filename)](\(encoded))\n"
                } else if isAudioFile(filename) {
                    block += "> [Audio: \(filename)](\(encoded))\n"
                } else {
                    block += "> [Attachment: \(filename)](\(encoded))\n"
                }
            case .missing(let filename):
                block += "> *[Attachment not found: \(filename)]*\n"
            case .skipped:
                break
            }
        }
    }

    func writeFooter(handle: FileHandle, processed: Int) throws {
        var footer = ""
        if processed == 0 {
            footer += "\n*No messages found in the specified date range.*\n"
        }
        footer += "\n\n***\n\nGenerated with [Proofbound™](https://proofbound.com)\n"
        try handle.writeString(footer)
    }
}
