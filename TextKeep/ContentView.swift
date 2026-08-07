import SwiftUI

struct ContentView: View {
    @StateObject private var viewModel = MessagesViewModel()

    // Update checker for version checking (passed from parent)
    var updateChecker: UpdateChecker?
    var onUpdateCheckComplete: (() -> Void)?

    @State private var searchText = ""
    @State private var startDate = Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 1))!
    @State private var endDate = Date()
    @State private var exportFormat: ExportFormat = .markdown
    @State private var showExportSuccess = false
    @State private var exportedPath = ""
    @State private var showHelp = false
    @State private var window: NSWindow?

    private let privacyURL = URL(string: "https://app.proofbound.com/privacy")!
    private let termsURL = URL(string: "https://app.proofbound.com/terms")!

    // Thread is the default view for a contact; Recent is the opt-in snapshot.
    @State private var previewMode: MessagePreviewMode = .today
    // The day the live thread is showing; paged by the arrows, defaults to today.
    @State private var selectedDay: Date = Calendar.current.startOfDay(for: Date())
    @State private var showDayPicker = false

    var filteredConversations: [any Conversation] {
        // Pull from the sorted view so changing the Picker re-orders the list immediately.
        let base = viewModel.sortedConversations
        if searchText.isEmpty {
            return base
        }
        return base.filter { conversation in
            conversation.displayName.localizedCaseInsensitiveContains(searchText) ||
            conversation.participantNames.contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            VStack(spacing: 12) {
                HStack {
                    Spacer()
                    VStack(spacing: 6) {
                        HStack(spacing: 12) {
                            Image("AppLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 32, height: 32)

                            Text("TextKeep")
                                .font(.custom("CrimsonText-SemiBold", size: 28))
                        }

                        Text("Export your Messages to Markdown")
                            .font(.custom("Inter-Regular", size: 13))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .overlay(alignment: .trailing) {
                    Button(action: { showHelp = true }) {
                        Image(systemName: "questionmark.circle")
                            .font(.custom("Inter-Regular", size: 18))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Show help and documentation")
                    .padding(.trailing, 8)
                }

                if !viewModel.hasAccess {
                    accessWarningView
                } else if !viewModel.contactsAuthorized {
                    contactsInfoView
                }
            }
            .onTapGesture(count: 2) {
                resetWindowSize()
            }
            .help("Double-click to reset window size")
            .padding()
            .frame(maxWidth: .infinity)
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            if viewModel.hasAccess {
                // Main content
                HSplitView {
                    // Left: Contact list
                    VStack(alignment: .leading, spacing: 0) {
                        TextField("Search contacts...", text: $searchText)
                            .textFieldStyle(.roundedBorder)
                            .font(.custom("Inter-Regular", size: 13))
                            .padding(.horizontal, 8)
                            .padding(.top, 8)

                        // Sort picker — binds straight to the view model, so changing
                        // it re-evaluates `filteredConversations` immediately.
                        HStack(spacing: 6) {
                            Text("Sort:")
                                .font(.custom("Inter-Regular", size: 11))
                                .foregroundColor(.secondary)
                            Picker("", selection: $viewModel.conversationSort) {
                                ForEach(ConversationSort.allCases) { sort in
                                    Text(sort.displayName).tag(sort)
                                }
                            }
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)

                        List(selection: $viewModel.selectedContactId) {
                            ForEach(filteredConversations, id: \.id) { conversation in
                                ConversationRow(
                                    conversation: conversation,
                                    showDate: viewModel.conversationSort == .recent
                                )
                                .tag(conversation.id)
                            }
                        }
                        .listStyle(.inset)
                    }
                    .frame(minWidth: 220, maxWidth: 280)

                    // Right: Export options
                    VStack(spacing: 16) {
                        if let conversation = viewModel.selectedConversation {
                            selectedConversationView(conversation)
                        } else {
                            Text("Select a contact or group to export messages")
                                .font(.custom("Inter-Regular", size: 14))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(minWidth: 300)
                }

                // Footer with legal links
                Divider()
                HStack {
                    Spacer()
                    Link("Privacy", destination: privacyURL)
                    Text("•").foregroundColor(.secondary)
                    Link("Terms", destination: termsURL)
                    Spacer()
                }
                .font(.custom("Inter-Regular", size: 11))
                .foregroundColor(.secondary)
                .padding(.vertical, 8)
            } else {
                Spacer()
            }
        }
        .background(WindowAccessor(window: $window))
        .frame(minWidth: 500, maxWidth: 1200, minHeight: 400, maxHeight: 900)
        .alert("Export Complete", isPresented: $showExportSuccess) {
            Button("Show in Finder") {
                NSWorkspace.shared.selectFile(exportedPath, inFileViewerRootedAtPath: (exportedPath as NSString).deletingLastPathComponent)
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Messages exported to:\n\(exportedPath)")
        }
        .sheet(isPresented: $showHelp) {
            HelpView(
                updateChecker: updateChecker,
                onUpdateCheckComplete: onUpdateCheckComplete
            )
        }
        .onAppear {
            viewModel.checkAccessAndLoadContacts()
        }
        .onChange(of: viewModel.selectedContactId) { newValue in
            // A newly selected conversation starts at today's thread.
            selectedDay = Calendar.current.startOfDay(for: Date())
            if let conversationId = newValue,
               let conversation = viewModel.conversations.first(where: { $0.id == conversationId }) {
                viewModel.loadPreviewMessages(for: conversation)
            } else {
                viewModel.previewMessages = []
            }
            syncLiveTodaySession()
        }
        .onChange(of: previewMode) { _ in
            syncLiveTodaySession()
        }
        .onChange(of: selectedDay) { _ in
            syncLiveTodaySession()
        }
        .onDisappear {
            viewModel.stopLiveToday()
            viewModel.stopConversationsAutoRefresh()
        }
    }

    /// The live thread runs exactly when a 1:1 conversation is selected and the
    /// preview is in thread (Today) mode; any other combination tears it down.
    private func syncLiveTodaySession() {
        if previewMode == .today,
           let conversation = viewModel.selectedConversation,
           let contact = conversation as? ConsolidatedContact {
            viewModel.startLiveToday(for: contact, day: selectedDay)
        } else {
            viewModel.stopLiveToday()
        }
    }

    private var isOnToday: Bool {
        Calendar.current.isDateInToday(selectedDay)
    }

    /// Calendar for jumping straight to a date; the arrows then page from there.
    /// Bounded at today, matching the disabled forward arrow.
    private var dayPickerPopover: some View {
        VStack(spacing: 10) {
            DatePicker(
                "",
                selection: Binding(
                    get: { selectedDay },
                    set: { selectedDay = Calendar.current.startOfDay(for: $0) }
                ),
                in: ...Date(),
                displayedComponents: .date
            )
            .datePickerStyle(.graphical)
            .labelsHidden()

            HStack {
                Button("Today") {
                    selectedDay = Calendar.current.startOfDay(for: Date())
                    showDayPicker = false
                }
                .disabled(isOnToday)
                Spacer()
                Button("Done") { showDayPicker = false }
                    .keyboardShortcut(.defaultAction)
            }
            .font(.custom("Inter-Medium", size: 12))
        }
        .padding(12)
        .frame(width: 280)
    }

    /// Pages the thread by `delta` days, never into the future.
    private func changeDay(by delta: Int) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let candidate = cal.date(byAdding: .day, value: delta,
                                       to: cal.startOfDay(for: selectedDay)) else { return }
        if candidate > today { return }
        previewMode = .today
        selectedDay = candidate
    }

    /// Button label for the day being viewed:
    /// Today / Yesterday / weekday within the current week / "Mån 28/7" for an
    /// earlier week / "Mån 28/7 2026" once in a previous year.
    private func dayLabel(for day: Date) -> String {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let target = cal.startOfDay(for: day)
        let dayDiff = cal.dateComponents([.day], from: target, to: today).day ?? 0

        if dayDiff == 0 { return "Today" }
        if dayDiff == 1 { return "Yesterday" }
        if cal.isDate(target, equalTo: today, toGranularity: .weekOfYear) {
            return Self.weekdayFormatter.string(from: target).capitalized
        }
        let formatter = cal.isDate(target, equalTo: today, toGranularity: .year)
            ? Self.dayMonthFormatter
            : Self.dayMonthYearFormatter
        return formatter.string(from: target).capitalized
    }

    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = .current; f.dateFormat = "EEEE"; return f
    }()
    private static let dayMonthFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = .current; f.dateFormat = "EEE d/M"; return f
    }()
    private static let dayMonthYearFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = .current; f.dateFormat = "EEE d/M yyyy"; return f
    }()

    var accessWarningView: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.custom("Inter-Regular", size: 40))
                .foregroundColor(.orange)

            Text("Full Disk Access Required")
                .font(.custom("Inter-SemiBold", size: 16))

            Text("This app needs permission to read your Messages database.")
                .font(.custom("Inter-Regular", size: 13))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button("Open System Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)

            Button("Check Again") {
                viewModel.checkAccessAndLoadContacts()
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .background(Color.orange.opacity(0.1))
        .cornerRadius(12)
    }

    var contactsInfoView: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .foregroundColor(.blue)

            Text("Grant Contacts access to see names instead of phone numbers")
                .font(.custom("Inter-Regular", size: 12))
                .foregroundColor(.secondary)

            Button("Open Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(8)
        .background(Color.blue.opacity(0.1))
        .cornerRadius(8)
    }

    @ViewBuilder
    func selectedConversationView(_ conversation: any Conversation) -> some View {
        if conversation.isGroup {
            groupDetailView(conversation as! GroupChat)
        } else {
            individualDetailView(conversation as! ConsolidatedContact)
        }
    }

    func individualDetailView(_ contact: ConsolidatedContact) -> some View {
        VStack(spacing: 20) {
            // Contact info
            VStack(spacing: 8) {
                Image(systemName: "person.circle.fill")
                    .font(.custom("Inter-Regular", size: 60))
                    .foregroundColor(.accentColor)

                Text(contact.displayName)
                    .font(.custom("CrimsonText-SemiBold", size: 22))

                if contact.handles.count == 1 {
                    Text(contact.identifiers.first ?? "")
                        .font(.custom("Inter-Regular", size: 12))
                        .foregroundColor(.secondary)
                } else {
                    VStack(spacing: 2) {
                        Text("\(contact.handles.count) numbers/emails")
                            .font(.custom("Inter-Regular", size: 12))
                            .foregroundColor(.secondary)
                        ForEach(contact.identifiers.prefix(3), id: \.self) { identifier in
                            Text(identifier)
                                .font(.custom("Inter-Regular", size: 11))
                                .foregroundColor(.secondary)
                        }
                        if contact.handles.count > 3 {
                            Text("+ \(contact.handles.count - 3) more")
                                .font(.custom("Inter-Regular", size: 11))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .padding(.top, 20)

            Divider()

            // Messages preview: static recent snapshot, or live today thread
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    // Mode: static Recent snapshot vs. live thread
                    Button("Recent") { previewMode = .recent }
                        .buttonStyle(.bordered)
                        .tint(previewMode == .recent ? .accentColor : nil)
                        .font(.custom("Inter-Medium", size: 12))

                    Spacer()

                    // Day navigator for the live thread — arrows flank the day
                    // button; the right arrow is disabled on today (no future).
                    HStack(spacing: 4) {
                        Button {
                            changeDay(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .buttonStyle(.borderless)
                        .help("Previous day")

                        // Tapping the day opens a calendar, so reaching a date
                        // months back doesn't mean clicking the arrow 200 times.
                        Button {
                            previewMode = .today
                            showDayPicker = true
                        } label: {
                            Text(dayLabel(for: selectedDay))
                                .font(.custom("Inter-Medium", size: 12))
                                .frame(minWidth: 96)
                        }
                        .buttonStyle(.bordered)
                        .tint(previewMode == .today ? .accentColor : nil)
                        .popover(isPresented: $showDayPicker, arrowEdge: .bottom) {
                            dayPickerPopover
                        }

                        Button {
                            changeDay(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isOnToday)
                        .help("Next day")
                    }
                }

                if previewMode == .today {
                    TodayThreadView(
                        messages: viewModel.todayMessages,
                        contactName: contact.displayName,
                        loaded: viewModel.todayLoaded
                    )
                    .frame(maxHeight: 320)
                } else if viewModel.previewMessages.isEmpty {
                    Text("Loading...")
                        .font(.custom("Inter-Regular", size: 12))
                        .foregroundColor(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(viewModel.previewMessages) { message in
                                MessagePreviewRow(message: message, contactName: contact.displayName)
                            }
                        }
                    }
                    .frame(maxHeight: 200)
                }
            }
            .padding(.horizontal)

            Divider()

            // Date range
            VStack(alignment: .leading, spacing: 12) {
                Text("Date Range")
                    .font(.custom("Inter-SemiBold", size: 15))

                HStack {
                    DatePicker("From:", selection: $startDate, displayedComponents: .date)
                        .font(.custom("Inter-Regular", size: 13))
                    DatePicker("To:", selection: $endDate, displayedComponents: .date)
                        .font(.custom("Inter-Regular", size: 13))
                }
            }
            .padding(.horizontal)

            Divider()

            exportPanel

            Spacer()
        }
    }

    func groupDetailView(_ group: GroupChat) -> some View {
        VStack(spacing: 20) {
            // Group info
            VStack(spacing: 8) {
                Image(systemName: "person.3.fill")
                    .font(.custom("Inter-Regular", size: 60))
                    .foregroundColor(.purple)

                Text(group.displayName)
                    .font(.custom("CrimsonText-SemiBold", size: 22))

                VStack(alignment: .leading, spacing: 4) {
                    Text("Participants (\(group.participantCount))")
                        .font(.custom("Inter-SemiBold", size: 13))

                    ForEach(group.participants.prefix(10)) { participant in
                        Text("• \(participant.displayName)")
                            .font(.custom("Inter-Regular", size: 11))
                            .foregroundColor(.secondary)
                    }

                    if group.participantCount > 10 {
                        Text("• ...and \(group.participantCount - 10) more")
                            .font(.custom("Inter-Regular", size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                .padding()
                .background(Color.gray.opacity(0.1))
                .cornerRadius(8)
            }
            .padding(.top, 20)

            Divider()

            // Recent messages preview
            VStack(alignment: .leading, spacing: 8) {
                Text("Recent Messages")
                    .font(.custom("Inter-SemiBold", size: 15))

                if viewModel.previewMessages.isEmpty {
                    Text("Loading...")
                        .font(.custom("Inter-Regular", size: 12))
                        .foregroundColor(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(viewModel.previewMessages) { message in
                                MessagePreviewRow(message: message, contactName: nil)
                            }
                        }
                    }
                    .frame(maxHeight: 200)
                }
            }
            .padding(.horizontal)

            Divider()

            // Date range
            VStack(alignment: .leading, spacing: 12) {
                Text("Date Range")
                    .font(.custom("Inter-SemiBold", size: 15))

                HStack {
                    DatePicker("From:", selection: $startDate, displayedComponents: .date)
                        .font(.custom("Inter-Regular", size: 13))
                    DatePicker("To:", selection: $endDate, displayedComponents: .date)
                        .font(.custom("Inter-Regular", size: 13))
                }
            }
            .padding(.horizontal)

            Divider()

            exportPanel

            Spacer()
        }
    }

    /// Shared format picker + export button + progress UI.
    /// Used by both individualDetailView and groupDetailView.
    @ViewBuilder
    var exportPanel: some View {
        VStack(spacing: 12) {
            // Format picker
            HStack {
                Text("Format:")
                    .font(.custom("Inter-Regular", size: 13))
                Picker("", selection: $exportFormat) {
                    ForEach(ExportFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(viewModel.isExporting)
            }
            .padding(.horizontal)

            Button(action: exportMessages) {
                Label(
                    viewModel.isExporting ? "Exporting…" : "Export to \(exportFormat == .csv ? "CSV" : "Markdown")",
                    systemImage: "square.and.arrow.up"
                )
                .font(.custom("Inter-Medium", size: 14))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(viewModel.isExporting)

            if viewModel.isExporting {
                progressView
            }

            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.custom("Inter-Regular", size: 12))
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
        }
        .padding()
    }

    @ViewBuilder
    var progressView: some View {
        let progress = viewModel.exportProgress
        VStack(spacing: 6) {
            if progress.total > 0 {
                ProgressView(value: progress.fraction)
                Text("\(progress.processed.formatted()) of \(progress.total.formatted()) messages")
                    .font(.custom("Inter-Regular", size: 11))
                    .foregroundColor(.secondary)
            } else {
                ProgressView()
                Text(progress.statusText.isEmpty ? "Preparing…" : progress.statusText)
                    .font(.custom("Inter-Regular", size: 11))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal)
    }

    func exportMessages() {
        guard let conversation = viewModel.selectedConversation else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.text]
        panel.nameFieldStringValue = "\(conversation.displayName) - Messages.\(exportFormat.fileExtension)"

        panel.begin { response in
            if response == .OK, let url = panel.url {
                viewModel.exportMessages(
                    for: conversation,
                    from: startDate,
                    to: endDate,
                    format: exportFormat,
                    to: url
                ) { success in
                    if success {
                        exportedPath = url.path
                        showExportSuccess = true
                    }
                }
            }
        }
    }

    func resetWindowSize() {
        guard let window = window else { return }

        // Default size from TextKeepApp.swift
        let defaultWidth: CGFloat = 600
        let defaultHeight: CGFloat = 700

        // Get current screen (or main screen if not on any screen)
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screenFrame = screen?.visibleFrame else { return }

        // Calculate centered position on current screen
        let newX = screenFrame.origin.x + (screenFrame.width - defaultWidth) / 2
        let newY = screenFrame.origin.y + (screenFrame.height - defaultHeight) / 2

        // Create new frame centered on screen
        let newFrame = NSRect(
            x: newX,
            y: newY,
            width: defaultWidth,
            height: defaultHeight
        )

        // Animate to new size and position
        window.setFrame(newFrame, display: true, animate: true)
    }
}

struct ConversationRow: View {
    let conversation: any Conversation
    var showDate: Bool = false

    /// Compact, context-aware date formatter.
    /// - Today  → "14:32"
    /// - This year → "12 Mar"
    /// - Older → "Mar 2018"
    private func formatRecency(_ date: Date) -> String {
        let cal = Calendar.current
        let now = Date()
        let df = DateFormatter()
        df.locale = Locale.current

        if cal.isDateInToday(date) {
            df.dateFormat = "HH:mm"
        } else if cal.isDateInYesterday(date) {
            return "Yesterday"
        } else if cal.component(.year, from: date) == cal.component(.year, from: now) {
            df.dateFormat = "d MMM"
        } else {
            df.dateFormat = "MMM yyyy"
        }
        return df.string(from: date)
    }

    var body: some View {
        HStack {
            if conversation.isGroup {
                Image(systemName: "person.3.fill")
                    .font(.custom("Inter-Regular", size: 17))
                    .foregroundColor(.purple)
            } else {
                let contact = conversation as! ConsolidatedContact
                Image(systemName: contact.contactIdentifier != nil ? "person.circle.fill" : "phone.circle.fill")
                    .font(.custom("Inter-Regular", size: 17))
                    .foregroundColor(contact.contactIdentifier != nil ? .accentColor : .secondary)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(conversation.displayName)
                        .font(.custom("Inter-Medium", size: 13))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if showDate, let date = conversation.lastMessageDate {
                        Text(formatRecency(date))
                            .font(.custom("Inter-Regular", size: 10))
                            .foregroundColor(.secondary)
                    }
                }

                if conversation.isGroup {
                    Text("\(conversation.participantCount) participants")
                        .font(.custom("Inter-Regular", size: 11))
                        .foregroundColor(.secondary)
                } else {
                    let contact = conversation as! ConsolidatedContact
                    if contact.handles.count > 1 {
                        Text("\(contact.handles.count) numbers")
                            .font(.custom("Inter-Regular", size: 11))
                            .foregroundColor(.secondary)
                    } else {
                        Text(contact.identifiers.first ?? "")
                            .font(.custom("Inter-Regular", size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Which preview the 1:1 detail pane shows: the static recent snapshot or the
/// live today thread.
enum MessagePreviewMode {
    case recent
    case today
}

struct MessagePreviewRow: View {
    let message: Message
    let contactName: String?  // Optional for group messages

    private var timeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }

    private var senderName: String {
        if message.isFromMe {
            return "Me"
        } else if let contactName = contactName {
            // 1-on-1 conversation
            return contactName
        } else {
            // Group conversation - use sender name from message
            return message.senderName ?? "Unknown"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            // Sender indicator
            Image(systemName: message.isFromMe ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .foregroundColor(message.isFromMe ? .blue : .green)
                .font(.custom("Inter-Regular", size: 11))

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(senderName)
                        .font(.custom("Inter-Medium", size: 11))
                    Spacer()
                    Text(timeFormatter.string(from: message.date))
                        .font(.custom("Inter-Regular", size: 10))
                        .foregroundColor(.secondary)
                }

                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.custom("Inter-Regular", size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                if !message.attachments.isEmpty {
                    AttachmentImageThumbnails(
                        imagePaths: message.imagePreviewPaths,
                        width: 96,
                        height: 72
                    )

                    HStack(spacing: 4) {
                        Image(systemName: "paperclip")
                            .font(.custom("Inter-Regular", size: 10))
                        Text("\(message.attachments.count) attachment\(message.attachments.count == 1 ? "" : "s")")
                            .font(.custom("Inter-Regular", size: 10))
                    }
                    .foregroundColor(.secondary)
                }
            }
        }
        .padding(8)
        .background(message.isFromMe ? Color.blue.opacity(0.1) : Color.green.opacity(0.1))
        .cornerRadius(8)
    }
}

// MARK: - Window Accessor Helper
struct WindowAccessor: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            self.window = view.window
            self.configureWindowSizeLimits(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            self.window = nsView.window
            self.configureWindowSizeLimits(nsView.window)
        }
    }

    private func configureWindowSizeLimits(_ window: NSWindow?) {
        guard let window = window else { return }

        // Set explicit minimum and maximum sizes
        window.minSize = NSSize(width: 500, height: 400)
        window.maxSize = NSSize(width: 1200, height: 900)
    }
}

#Preview {
    ContentView()
}
