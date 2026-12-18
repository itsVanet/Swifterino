import Foundation
import SQLite3

/// Chat history kept on this Mac.
///
/// Twitch offers no API for chat history, so everything the app sees while it
/// is running is saved here and replayed the next time a channel is opened.
/// Messages are stored as the raw IRC line they arrived as, so history goes
/// back through exactly the same parser (and so renders exactly the same) as
/// live chat; nothing about the message model has to be serialized.
///
/// All database work happens on one private serial queue. Writes are batched
/// into a single transaction, so a busy chat costs one small commit every
/// second or so instead of one per message.
nonisolated final class MessageStore: @unchecked Sendable {
    static let shared = MessageStore()

    private struct Row {
        let id: String
        let channel: String
        let timestamp: Int64   // milliseconds since 1970
        let raw: String
    }

    private let queue = DispatchQueue(label: "swifterino.message-store", qos: .utility)
    private var db: OpaquePointer?
    private var didTryToOpen = false
    private var pending: [Row] = []
    private var scheduledFlush: DispatchWorkItem?

    private static let flushBatchSize = 100
    private static let flushDelay: TimeInterval = 1.5
    /// Hard cap per channel, so a very busy chat can't grow the file forever
    /// even inside the retention window.
    private static let maxRowsPerChannel = 20_000

    private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {}

    // MARK: - Public API

    /// Queues one message for saving. Saving the same message ID twice is a no-op.
    func record(channel: String, id: String, timestamp: Date, raw: String) {
        let row = Row(
            id: id,
            channel: channel.lowercased(),
            timestamp: Int64(timestamp.timeIntervalSince1970 * 1000),
            raw: raw
        )
        queue.async { [self] in
            pending.append(row)
            if pending.count >= Self.flushBatchSize {
                flushLocked()
            } else {
                scheduleFlushLocked()
            }
        }
    }

    /// The newest `limit` saved lines for a channel, oldest first.
    func recentLines(channel: String, limit: Int) async -> [String] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: recentLinesLocked(channel: channel.lowercased(), limit: limit))
            }
        }
    }

    /// Deletes messages older than `days` days and trims every channel to its cap.
    func prune(olderThanDays days: Int) {
        queue.async { [self] in
            guard let db = openLocked() else { return }
            let cutoff = Int64((Date().timeIntervalSince1970 - Double(days) * 86_400) * 1000)
            run(db, "DELETE FROM messages WHERE ts < ?;") { statement in
                sqlite3_bind_int64(statement, 1, cutoff)
            }
            run(db, """
                DELETE FROM messages WHERE rowid IN (
                    SELECT rowid FROM (
                        SELECT rowid, ROW_NUMBER() OVER (
                            PARTITION BY channel ORDER BY ts DESC, rowid DESC
                        ) AS position FROM messages
                    ) WHERE position > ?
                );
                """) { statement in
                sqlite3_bind_int(statement, 1, Int32(Self.maxRowsPerChannel))
            }
        }
    }

    /// Removes every saved message (Settings ▸ Chat ▸ Clear Saved History).
    func clearAll() {
        queue.async { [self] in
            pending.removeAll()
            scheduledFlush?.cancel()
            scheduledFlush = nil
            guard let db = openLocked() else { return }
            sqlite3_exec(db, "DELETE FROM messages;", nil, nil, nil)
            sqlite3_exec(db, "VACUUM;", nil, nil, nil)
        }
    }

    /// Writes anything still queued. Blocks briefly; call when the app quits.
    func flushNow() {
        queue.sync { flushLocked() }
    }

    // MARK: - Queue-confined work (always called on `queue`)

    private func scheduleFlushLocked() {
        guard scheduledFlush == nil else { return }
        let item = DispatchWorkItem { [self] in
            scheduledFlush = nil
            flushLocked()
        }
        scheduledFlush = item
        queue.asyncAfter(deadline: .now() + Self.flushDelay, execute: item)
    }

    private func flushLocked() {
        scheduledFlush?.cancel()
        scheduledFlush = nil
        guard !pending.isEmpty else { return }
        let rows = pending
        pending.removeAll(keepingCapacity: true)
        guard let db = openLocked() else { return }

        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        var statement: OpaquePointer?
        let sql = "INSERT OR IGNORE INTO messages (id, channel, ts, raw) VALUES (?, ?, ?, ?);"
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            for row in rows {
                sqlite3_bind_text(statement, 1, row.id, -1, sqliteTransient)
                sqlite3_bind_text(statement, 2, row.channel, -1, sqliteTransient)
                sqlite3_bind_int64(statement, 3, row.timestamp)
                sqlite3_bind_text(statement, 4, row.raw, -1, sqliteTransient)
                sqlite3_step(statement)
                sqlite3_reset(statement)
            }
        }
        sqlite3_finalize(statement)
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    private func recentLinesLocked(channel: String, limit: Int) -> [String] {
        flushLocked()
        guard let db = openLocked() else { return [] }
        var statement: OpaquePointer?
        let sql = "SELECT raw FROM messages WHERE channel = ? ORDER BY ts DESC, rowid DESC LIMIT ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, channel, -1, sqliteTransient)
        sqlite3_bind_int(statement, 2, Int32(max(0, limit)))
        var lines: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                lines.append(String(cString: text))
            }
        }
        return lines.reversed()
    }

    private func run(_ db: OpaquePointer, _ sql: String, bind: (OpaquePointer?) -> Void) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        sqlite3_step(statement)
    }

    /// Opens (creating if needed) the database. A failure is remembered, so a
    /// broken disk costs one attempt, not one per message.
    private func openLocked() -> OpaquePointer? {
        if let db { return db }
        guard !didTryToOpen else { return nil }
        didTryToOpen = true

        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        let directory = base.appendingPathComponent("Swifterino", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("chat-history.sqlite").path

        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let handle else {
            sqlite3_close(handle)
            return nil
        }
        sqlite3_exec(handle, "PRAGMA journal_mode = WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous = NORMAL;", nil, nil, nil)
        let schema = """
            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY,
                channel TEXT NOT NULL,
                ts INTEGER NOT NULL,
                raw TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_messages_channel_ts ON messages (channel, ts);
            """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        db = handle
        return handle
    }
}
