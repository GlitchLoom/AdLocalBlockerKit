import Foundation

/// Weekly time window during which a rule or a list is active.
///
/// - `weekdays`: days numbered as in `Calendar` (1 = Sunday ... 7 = Saturday). Empty = every day.
/// - `startMinute`/`endMinute`: minutes since midnight, 0..<1440. The window is half-open:
///   active from `startMinute` included to `endMinute` excluded.
///   If `start > end` the window crosses midnight (e.g. 22:00–08:00) and the reference day is
///   the day it starts: "Monday 22–08" stays active until Tuesday at 08:00, and is *not* active
///   on Monday morning (that part belongs to a window starting on Sunday).
///   If `start == end` the window covers the whole day.
///
/// Values are not validated: callers are expected to keep minutes in 0..<1440.
public struct Schedule: Codable, Hashable, Sendable {
    public var weekdays: Set<Int>
    public var startMinute: Int
    public var endMinute: Int

    public init(weekdays: Set<Int> = [], startMinute: Int, endMinute: Int) {
        self.weekdays = weekdays
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    /// Whether the window is active at `date`, as seen in `calendar`'s time zone.
    ///
    /// Only hours and minutes are considered (seconds are ignored). Returns `false` if the
    /// calendar cannot provide the weekday or time components.
    public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = parts.weekday, let hour = parts.hour, let minute = parts.minute else { return false }
        let now = hour * 60 + minute

        if startMinute == endMinute { return appliesTo(weekday) }
        if startMinute < endMinute {
            return appliesTo(weekday) && now >= startMinute && now < endMinute
        }
        // Crosses midnight: either the evening part of a window starting today, or the
        // morning part of a window that started yesterday (Sunday wraps back to Saturday).
        let previousDay = weekday == 1 ? 7 : weekday - 1
        return (appliesTo(weekday) && now >= startMinute) || (appliesTo(previousDay) && now < endMinute)
    }

    private func appliesTo(_ weekday: Int) -> Bool {
        weekdays.isEmpty || weekdays.contains(weekday)
    }
}
