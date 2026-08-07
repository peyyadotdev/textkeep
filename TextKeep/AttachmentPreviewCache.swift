import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers

/// Read-only index of Messages' own attachment preview cache.
///
/// When "Messages in iCloud" offloads an attachment, the original file under
/// `~/Library/Messages/Attachments/` is purged but Messages keeps a decodable
/// thumbnail under `~/Library/Messages/Caches/Previews/Attachments/`. That is
/// what its own Photos browser renders for offloaded images, and on a typical
/// database it covers an order of magnitude more images than the originals do.
///
/// Layout: `<root>/<xx>/<yy>/<ORIGINAL_GUID>/<name>-preview.ktx`, keyed by
/// `attachment.original_guid` — *not* `attachment.guid`, and the two hash
/// components are not derivable from the attachment's own path, so the tree is
/// indexed by scanning it once.
///
/// Despite the `.ktx` extension the files are Apple's ATX container
/// (`com.apple.atx`, magic `AAPL`), which ImageIO decodes natively — so
/// `NSImage(contentsOf:)` works without any custom decoding.
///
/// Thread-safe: the live-thread sweep queue and the main thread both read it.
final class AttachmentPreviewCache {

    static let shared = AttachmentPreviewCache()

    private let root: URL
    private let lock = NSLock()
    /// Uppercased bare UUID -> directory holding that attachment's preview files.
    private var directories: [String: URL] = [:]
    private var builtAt: Date?

    /// Messages keeps generating previews while the app runs, so a stale index
    /// is refreshed on the next lookup after this interval.
    private let refreshInterval: TimeInterval = 120

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/Caches/Previews/Attachments")
    }

    /// Returns a readable preview image for the attachment with this
    /// `original_guid`, or nil when Messages has no cached preview for it.
    func previewURL(forOriginalGUID guid: String) -> URL? {
        guard let key = Self.normalizedGUID(guid) else { return nil }

        lock.lock()
        if builtAt == nil || Date().timeIntervalSince(builtAt!) > refreshInterval {
            rebuildLocked()
        }
        let directory = directories[key]
        lock.unlock()

        guard let directory else { return nil }
        return Self.previewFile(in: directory)
    }

    /// Extracts and uppercases the bare UUID, which is how the cache names its
    /// directories (`original_guid` itself is sometimes prefixed).
    static func normalizedGUID(_ raw: String) -> String? {
        let pattern = "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
        guard let range = raw.range(of: pattern, options: .regularExpression) else { return nil }
        return String(raw[range]).uppercased()
    }

    /// Picks the image inside a preview directory. Some directories also hold a
    /// sidecar `-preview.plist`, which is metadata rather than an image.
    private static func previewFile(in directory: URL) -> URL? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }
        return entries.first { $0.pathExtension.lowercased() == "ktx" }
            ?? entries.first { $0.pathExtension.lowercased() != "plist" }
    }

    /// Writes a cached preview out as JPEG, stamped with when the message was
    /// sent rather than when the export ran.
    ///
    /// The cache stores Apple ATX (`.ktx`) files. They decode fine in this app,
    /// but an export has to be readable elsewhere — Markdown viewers and most
    /// image tools do not know the format — so the pixels are re-encoded.
    /// Goes through ImageIO rather than NSImage to copy the pixel buffer
    /// as-is, without any point/pixel rescaling.
    ///
    /// The thumbnail carries no metadata of its own, so `sentAt` is written as
    /// EXIF DateTimeOriginal/DateTimeDigitized plus TIFF DateTime — the fields
    /// photo libraries sort and group by.
    @discardableResult
    static func writeJPEG(
        from source: URL,
        to destination: URL,
        sentAt: Date? = nil,
        quality: CGFloat = 0.9
    ) -> Bool {
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil),
              let imageDestination = CGImageDestinationCreateWithURL(
                  destination as CFURL, "public.jpeg" as CFString, 1, nil
              )
        else { return false }

        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]

        if let sentAt {
            let stamp = exifDateFormatter.string(from: sentAt)
            properties[kCGImagePropertyExifDictionary] = [
                kCGImagePropertyExifDateTimeOriginal: stamp,
                kCGImagePropertyExifDateTimeDigitized: stamp
            ]
            properties[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFDateTime: stamp
            ]
        }

        CGImageDestinationAddImage(imageDestination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(imageDestination)
    }

    /// Re-encodes an image to JPEG, carrying its metadata across unchanged.
    ///
    /// Used for HEIC/HEIF originals: they are the sender's real photo, but most
    /// Markdown viewers and non-Apple tools cannot display the format, so an
    /// export full of them is unreadable. Every source property — camera EXIF,
    /// capture date, GPS, orientation — is copied onto the JPEG, so only the
    /// container changes.
    @discardableResult
    static func transcodeToJPEG(from source: URL, to destination: URL, quality: CGFloat = 0.92) -> Bool {
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil),
              let imageDestination = CGImageDestinationCreateWithURL(
                  destination as CFURL, "public.jpeg" as CFString, 1, nil
              )
        else { return false }

        var properties = (CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil)
            as? [CFString: Any]) ?? [:]
        properties[kCGImageDestinationLossyCompressionQuality] = quality

        CGImageDestinationAddImage(imageDestination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(imageDestination)
    }

    /// Formats a Markdown viewer cannot render, so exports transcode them.
    static func needsTranscodingToJPEG(_ fileExtension: String) -> Bool {
        ["heic", "heif"].contains(fileExtension.lowercased())
    }

    /// EXIF timestamps are local wall-clock in a fixed layout, with no zone.
    private static let exifDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    /// Makes an exported file show the message's date in Finder, instead of
    /// the moment the export happened.
    static func stampFileDates(at url: URL, sentAt: Date) {
        try? FileManager.default.setAttributes(
            [.creationDate: sentAt, .modificationDate: sentAt],
            ofItemAtPath: url.path
        )
    }

    /// What a `.pluginPayloadAttachment` file actually holds.
    enum PayloadContent {
        /// App icon or spacer used to draw the bubble — not worth exporting.
        case chrome
        /// Real artwork; carries the filename extension it should have had.
        case image(fileExtension: String)
        /// Not an image; exported unchanged rather than guessed at.
        case other
    }

    /// Files sent by iMessage app extensions (rich links, Music, App Store…)
    /// are all stored as `.pluginPayloadAttachment` with a NULL mime type and a
    /// dynamic UTI, so the database cannot tell them apart. Most are the app's
    /// own chrome — 72×72 icons, 1×1 spacers — while a few are genuine link
    /// artwork. Only the content itself distinguishes them.
    static func inspectPayload(at url: URL) -> PayloadContent {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let uti = CGImageSourceGetType(source) as String?,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return .other }

        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0

        // Icons are small in both directions; wide, short banners are content.
        if width < 200 && height < 200 { return .chrome }

        let fileExtension = UTType(uti)?.preferredFilenameExtension ?? "jpg"
        return .image(fileExtension: fileExtension)
    }

    /// Caller must hold `lock`. Scans the two-level hash tree; only directory
    /// names are read here, the image file itself is resolved on lookup.
    private func rebuildLocked() {
        builtAt = Date()
        var found: [String: URL] = [:]
        let fm = FileManager.default

        guard let level1 = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else {
            directories = [:]
            return
        }

        for first in level1 {
            guard let level2 = try? fm.contentsOfDirectory(
                at: first, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for second in level2 {
                guard let guidDirs = try? fm.contentsOfDirectory(
                    at: second, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
                ) else { continue }
                for dir in guidDirs {
                    if let key = Self.normalizedGUID(dir.lastPathComponent) {
                        found[key] = dir
                    }
                }
            }
        }

        directories = found
    }
}

/// Maps an attachment's on-disk path to its cached preview.
///
/// The preview cache is keyed by `attachment.original_guid`, which is not
/// recoverable from the file path (the path carries `guid`, and the two differ
/// for about half of all attachments). So the mapping is read from chat.db once
/// per export and answered from memory afterwards.
final class AttachmentPreviewResolver {

    private var guidByPath: [String: String] = [:]

    /// `db` must be an open read-only chat.db connection; it is only read from.
    init(db: OpaquePointer?) {
        let query = "SELECT filename, original_guid, guid FROM attachment WHERE filename IS NOT NULL"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }

        while sqlite3_step(statement) == SQLITE_ROW {
            guard let filenamePtr = sqlite3_column_text(statement, 0) else { continue }
            let filename = String(cString: filenamePtr)

            var guid: String?
            if let originalPtr = sqlite3_column_text(statement, 1) {
                guid = String(cString: originalPtr)
            } else if let guidPtr = sqlite3_column_text(statement, 2) {
                guid = String(cString: guidPtr)
            }
            guard let guid else { continue }

            // Keyed both raw and tilde-expanded, since callers hand over
            // whichever form they happen to hold.
            guidByPath[filename] = guid
            guidByPath[(filename as NSString).expandingTildeInPath] = guid
        }
    }

    /// The cached preview for this attachment, or nil when Messages kept none.
    func previewURL(forOriginalPath path: String) -> URL? {
        let guid = guidByPath[path] ?? guidByPath[(path as NSString).expandingTildeInPath]
        guard let guid else { return nil }
        return AttachmentPreviewCache.shared.previewURL(forOriginalGUID: guid)
    }
}
