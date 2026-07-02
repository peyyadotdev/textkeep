import Foundation
import SQLite3

/// Read-only access helpers for the Messages database.
enum MessageDatabase {

    /// Opens chat.db strictly read-only.
    ///
    /// The plain (non-URI, non-immutable) open means SQLite also reads WAL
    /// frames, so rows Messages.app has written but not yet checkpointed are
    /// visible. The busy timeout keeps reads from failing while Messages.app
    /// is writing.
    static func openReadOnly(path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 2000)
        return db
    }

    /// Converts a raw Apple-epoch timestamp from chat.db to a Date.
    ///
    /// Modern macOS stores nanoseconds since 2001-01-01 (values ~1e17), but
    /// very old databases stored seconds (values ~1e8) — disambiguate by
    /// magnitude. Returns nil for 0, which chat.db uses for "never happened"
    /// (e.g. date_read of an unread message).
    static func date(fromAppleTimestamp raw: Double) -> Date? {
        guard raw > 0 else { return nil }
        let seconds = raw > 1e12 ? raw / 1_000_000_000 : raw
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    /// Converts a Date to the nanosecond Apple-epoch representation used when
    /// binding query parameters against message.date.
    static func appleTimestamp(from date: Date) -> Double {
        date.timeIntervalSinceReferenceDate * 1_000_000_000
    }
}
