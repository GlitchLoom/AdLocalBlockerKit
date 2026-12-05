import Foundation
import BlockerCore

/// Position reached by an incremental read of the event log: a byte offset in one specific file.
///
/// The identity is the file's inode (`FileAttributeKey.systemFileNumber`). A trim or
/// `clearEvents()` replaces the file (atomic rewrite or deletion), so the identity changes and
/// the next read starts again from the tail. Opaque for callers: keep the value returned by the
/// last read and pass it back.
public struct EventLogCursor: Sendable, Equatable {
    /// Bytes already read: always just after a newline (or 0).
    public let offset: UInt64
    /// Inode of the file the offset refers to; 0 when the file did not exist.
    public let fileNumber: UInt64

    public init(offset: UInt64, fileNumber: UInt64) {
        self.offset = offset
        self.fileNumber = fileNumber
    }

    /// Cursor for a log file that does not exist.
    static let missingFile = EventLogCursor(offset: 0, fileNumber: 0)
}

/// `events.jsonl`: one JSON-encoded `QueryEvent` per line, appended by the extension in batches,
/// read by the app.
///
/// Size bound: when an append pushes the file above `maxSize`, it is rewritten atomically with
/// only its newest ~`keepSize` bytes, cut at a line boundary. With `keepSize` at half of
/// `maxSize`, a trim happens about once every `maxSize - keepSize` bytes of new events, not on
/// every append.
///
/// Readers never see a partial rewrite (the trim is atomic) and skip a partially written last
/// line (the incremental read stops at the last newline; a full read cannot decode it).
///
/// Stateless apart from its configuration: callers serialize writes (the extension writes only
/// from `DNSTunnelCore`'s I/O queue). Reads may run on any thread or in another process.
struct EventLog: Sendable {
    let url: URL
    /// Size above which an append trims the file.
    let maxSize: Int
    /// Approximate size kept by a trim (newest whole lines only, so slightly less).
    let keepSize: Int

    /// Size of each backward read when looking for the tail of the file.
    static let tailChunkSize = 64 * 1024
    private static let newline: UInt8 = 0x0A

    init(url: URL, maxSize: Int, keepSize: Int) {
        self.url = url
        self.maxSize = maxSize
        self.keepSize = min(keepSize, maxSize)
    }

    // MARK: Writing

    /// Appends one line per event, then trims if the file grew above `maxSize`.
    /// Failures are ignored: logging must never disrupt filtering.
    func append(_ events: [QueryEvent]) {
        guard !events.isEmpty else { return }
        let encoder = JSONEncoder()
        var chunk = Data()
        for event in events {
            guard let line = try? encoder.encode(event) else { continue }
            chunk.append(line)
            chunk.append(Self.newline)
        }
        guard !chunk.isEmpty else { return }
        let size: UInt64
        if let handle = try? FileHandle(forWritingTo: url) {
            // Appending through a handle avoids rewriting the log for every batch.
            defer { try? handle.close() }
            guard (try? handle.seekToEnd()) != nil, (try? handle.write(contentsOf: chunk)) != nil,
                  let end = try? handle.offset() else { return }
            size = end
        } else {
            // No file yet (first batch, or the app cleared the log).
            guard (try? chunk.write(to: url, options: .atomic)) != nil else { return }
            size = UInt64(chunk.count)
        }
        if size > UInt64(maxSize) { trim(size: size) }
    }

    /// Rewrites the file atomically with its newest ~`keepSize` bytes, starting at a line
    /// boundary. Reads only those bytes, never the whole file.
    private func trim(size: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        let start = size > UInt64(keepSize) ? size - UInt64(keepSize) : 0
        // Read one byte before the kept region: if it is a newline the region already starts a
        // line, otherwise everything up to the first newline belongs to a cut line.
        let readFrom = start > 0 ? start - 1 : 0
        let data: Data
        do {
            try handle.seek(toOffset: readFrom)
            data = try handle.readToEnd() ?? Data()
            try handle.close()
        } catch {
            try? handle.close()
            return
        }
        var kept = data[...]
        if start > 0 {
            guard let firstNewline = kept.firstIndex(of: Self.newline) else {
                kept = Data()[...] // a single line longer than keepSize: drop it
                try? Data(kept).write(to: url, options: .atomic)
                return
            }
            kept = kept[kept.index(after: firstNewline)...]
        }
        // Never keep a partially written last line.
        if let lastNewline = kept.lastIndex(of: Self.newline) {
            kept = kept[...lastNewline]
        } else {
            kept = Data()[...]
        }
        try? Data(kept).write(to: url, options: .atomic)
    }

    /// Deletes the log. The extension recreates it with its next batch.
    func clear() {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Reading

    /// The newest `limit` events, newest first. Reads only the tail of the file.
    /// Undecodable lines (an old crash, a line still being written) are skipped, so the result
    /// may hold fewer than `limit` events.
    func recent(limit: Int) -> [QueryEvent] {
        guard limit > 0, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        return Self.decodeNewestFirst(tail(of: handle, size: size, limit: limit, completeLinesOnly: false).lines)
    }

    /// Events written after `cursor`, newest first.
    ///
    /// - A nil cursor, a different file (trimmed, cleared or recreated) or a file shorter than the
    ///   offset: reads the tail (at most `limit` events) and returns `reset == true`; the caller
    ///   replaces what it holds.
    /// - Otherwise only the bytes from the offset to the last complete line are read; a partially
    ///   written last line is left for the next read. With more than `limit` new lines only the
    ///   newest `limit` are decoded.
    ///
    /// The returned cursor is always the one to pass to the next call.
    func read(after cursor: EventLogCursor?, limit: Int) -> (events: [QueryEvent], cursor: EventLogCursor, reset: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            // No file (never written, or cleared): nothing to show. Reset only if the caller
            // held events from a file that existed.
            return ([], .missingFile, cursor != .missingFile)
        }
        defer { try? handle.close() }
        // Identity and size from the open descriptor, so both describe the file being read even
        // if it is replaced meanwhile.
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return ([], .missingFile, true) }
        let fileNumber = UInt64(info.st_ino)
        let size = UInt64(max(0, info.st_size))

        guard let cursor, cursor.fileNumber == fileNumber, cursor.offset <= size else {
            let tail = tail(of: handle, size: size, limit: limit, completeLinesOnly: true)
            return (Self.decodeNewestFirst(tail.lines), EventLogCursor(offset: tail.end, fileNumber: fileNumber), true)
        }
        guard size > cursor.offset, limit > 0 else { return ([], cursor, false) }
        let data: Data
        do {
            try handle.seek(toOffset: cursor.offset)
            data = try handle.read(upToCount: Int(size - cursor.offset)) ?? Data()
        } catch {
            return ([], cursor, false)
        }
        guard let lastNewline = data.lastIndex(of: Self.newline) else { return ([], cursor, false) }
        let complete = data[data.startIndex...lastNewline]
        let lines = complete.split(separator: Self.newline, omittingEmptySubsequences: true).suffix(limit)
        let next = EventLogCursor(offset: cursor.offset + UInt64(complete.count), fileNumber: fileNumber)
        return (Self.decodeNewestFirst(Array(lines)), next, false)
    }

    /// Reads backwards in chunks until `limit` complete lines are found or the start is reached.
    ///
    /// - Returns: The last `limit` lines (oldest first) and the offset just after the last
    ///   newline. With `completeLinesOnly` false a trailing line without newline is included
    ///   (`recent(limit:)` tries to decode it, as the previous implementation did).
    private func tail(of handle: FileHandle, size: UInt64, limit: Int,
                      completeLinesOnly: Bool) -> (lines: [Data], end: UInt64) {
        guard limit > 0, size > 0 else { return ([], 0) }
        var chunks: [Data] = []
        var start = size
        var newlines = 0
        var trailingPartial = true
        // `limit` complete lines need `limit + 1` newlines unless the start of the file is
        // reached: the segment before the first newline read may be cut.
        while start > 0, newlines <= limit {
            let length = min(UInt64(Self.tailChunkSize), start)
            start -= length
            guard (try? handle.seek(toOffset: start)) != nil,
                  let chunk = try? handle.read(upToCount: Int(length)), !chunk.isEmpty else { break }
            if chunks.isEmpty { trailingPartial = chunk.last != Self.newline }
            newlines += chunk.reduce(0) { $1 == Self.newline ? $0 + 1 : $0 }
            chunks.append(chunk)
        }
        var buffer = Data(capacity: chunks.reduce(0) { $0 + $1.count })
        for chunk in chunks.reversed() { buffer.append(chunk) }

        var region = buffer[...]
        var end = start + UInt64(buffer.count)
        if trailingPartial {
            if let lastNewline = region.lastIndex(of: Self.newline) {
                end = start + UInt64(region.distance(from: region.startIndex, to: lastNewline) + 1)
                if completeLinesOnly { region = region[...lastNewline] }
            } else {
                end = start
                if completeLinesOnly { region = region[region.startIndex..<region.startIndex] }
            }
        }
        var lines = region.split(separator: Self.newline, omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() } // after the final newline
        if start > 0, !lines.isEmpty { lines.removeFirst() }  // possibly cut by the chunk boundary
        return (lines.suffix(limit).map { Data($0) }, end)
    }

    private static func decodeNewestFirst(_ lines: [Data]) -> [QueryEvent] {
        let decoder = JSONDecoder()
        return lines.reversed().compactMap { $0.isEmpty ? nil : try? decoder.decode(QueryEvent.self, from: $0) }
    }
}
