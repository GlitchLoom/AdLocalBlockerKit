import Foundation
import BlockerStorage

/// Pure state of `BlockerClient.recentEvents` between refreshes: the events shown and the cursor
/// of the event log, so each refresh reads only the lines added since the previous one.
///
/// Internal; kept free of I/O and of the main actor so the merge rules can be tested alone.
struct RecentEventsFeed: Equatable {
    /// Newest first, at most the `limit` of the last `apply`.
    private(set) var events: [QueryEvent] = []
    private(set) var cursor: EventLogCursor?
    /// Limit the current `events` were read with; a different limit needs a full read.
    private(set) var limit: Int?

    /// Cursor to read with: `nil` (full tail read) the first time or when the limit changed.
    func cursor(forLimit limit: Int) -> EventLogCursor? {
        self.limit == limit ? cursor : nil
    }

    /// Merges the result of `SharedContainer.readEvents(after:limit:)`.
    ///
    /// - `reset`: the log was replaced (trim, clear) or read from scratch, so `newEvents` replace
    ///   everything held.
    /// - otherwise `newEvents` are newer than everything held and are prepended; the result is
    ///   capped at `limit`, dropping the oldest.
    ///
    /// - Returns: Whether `events` changed (so the caller publishes only when needed).
    @discardableResult
    mutating func apply(_ newEvents: [QueryEvent], cursor: EventLogCursor, reset: Bool, limit: Int) -> Bool {
        self.cursor = cursor
        self.limit = limit
        let limit = max(0, limit)
        if reset {
            let replacement = Array(newEvents.prefix(limit))
            guard replacement != events else { return false }
            events = replacement
            return true
        }
        guard !newEvents.isEmpty else {
            if events.count > limit { events.removeLast(events.count - limit); return true }
            return false
        }
        if newEvents.count >= limit {
            events = Array(newEvents.prefix(limit))
        } else {
            events = newEvents + events.prefix(limit - newEvents.count)
        }
        return true
    }
}
