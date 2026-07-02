import SwiftUI

/// Live view of today's messages in a 1:1 conversation, chronological, with
/// full (untruncated) text and a per-message read-status badge that updates
/// as sweeps come in.
struct TodayThreadView: View {
    let messages: [Message]
    let contactName: String
    let loaded: Bool

    var body: some View {
        if !loaded {
            Text("Loading...")
                .font(.custom("Inter-Regular", size: 12))
                .foregroundColor(.secondary)
        } else if messages.isEmpty {
            Text("No messages today")
                .font(.custom("Inter-Regular", size: 12))
                .foregroundColor(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(messages) { message in
                            TodayMessageRow(message: message, contactName: contactName)
                                .id(message.id)
                        }
                    }
                }
                .onAppear {
                    if let lastId = messages.last?.id {
                        // Deferred one runloop turn: the rows are inserted in
                        // the same render pass, and scrollTo before their
                        // layout commits silently no-ops.
                        DispatchQueue.main.async {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: messages.count) { _ in
                    if let lastId = messages.last?.id {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
        }
    }
}

struct TodayMessageRow: View {
    let message: Message
    let contactName: String

    private var timeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: message.isFromMe ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .foregroundColor(message.isFromMe ? .blue : .green)
                .font(.custom("Inter-Regular", size: 11))

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(message.isFromMe ? "Me" : contactName)
                        .font(.custom("Inter-Medium", size: 11))
                    Spacer()
                    Text(timeFormatter.string(from: message.date))
                        .font(.custom("Inter-Regular", size: 10))
                        .foregroundColor(.secondary)
                }

                if !message.text.isEmpty {
                    // Full text — no line limit in the today thread.
                    Text(message.text)
                        .font(.custom("Inter-Regular", size: 11))
                        .textSelection(.enabled)
                } else if message.attachments.isEmpty {
                    // Fail soft: an undecodable attributedBody should read as
                    // such, not as an empty bubble.
                    Text("[Unable to decode message]")
                        .font(.custom("Inter-Regular", size: 11))
                        .italic()
                        .foregroundColor(.secondary)
                }

                if !message.attachments.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "paperclip")
                            .font(.custom("Inter-Regular", size: 10))
                        Text("\(message.attachments.count) attachment\(message.attachments.count == 1 ? "" : "s")")
                            .font(.custom("Inter-Regular", size: 10))
                    }
                    .foregroundColor(.secondary)
                }

                ReadStatusBadge(state: readState(for: message))
            }
        }
        .padding(8)
        .background(message.isFromMe ? Color.blue.opacity(0.1) : Color.green.opacity(0.1))
        .cornerRadius(8)
    }
}

/// Renders a ReadState. Tri-state by design: "unknown" (SMS, or receipts off)
/// renders as nothing at all — never as a false "unread" or "read" claim.
struct ReadStatusBadge: View {
    let state: ReadState

    private var timeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }

    var body: some View {
        switch state {
        case .read(let date):
            badge("Read \(timeFormatter.string(from: date))",
                  systemImage: "checkmark.circle.fill", color: .blue)
        case .delivered(let date):
            badge("Delivered \(timeFormatter.string(from: date))",
                  systemImage: "checkmark.circle", color: .secondary)
        case .sent:
            badge("Sent", systemImage: "arrow.up.circle", color: .secondary)
        case .unread:
            badge("Unread", systemImage: "circle.fill", color: .orange)
        case .unknown:
            EmptyView()
        }
    }

    private func badge(_ text: String, systemImage: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.custom("Inter-Regular", size: 9))
            Text(text)
                .font(.custom("Inter-Regular", size: 9))
        }
        .foregroundColor(color)
        .padding(.top, 1)
    }
}
