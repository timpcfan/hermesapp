import Foundation

/// What a line between rows says (`dateSeparator`, `docs/chat.md` §1).
public enum TranscriptSeparator: Equatable, Sendable {
    /// A day boundary, or the chat's first dated row: only the day ("Today", "Yesterday"…).
    case day(Date)
    /// More than an hour later on the same day: only the time ("14:28").
    case gap(Date)
}

public enum TranscriptSeparators {
    /// The lines above rows: before the first message of each day and after a gap of more than
    /// an hour (`docs/chat.md` §1).
    /// - Parameter datesOpening: the first message of today gets a line too (a chat opened with
    ///   its history). A chat started here gets none until a gap, so none appears above it later.
    /// - Parameter first: only rows from here on (the ones shown) get lines, so a streamed token
    ///   doesn't walk the whole history. The nearest dated row above the window still counts.
    /// - Parameter end: exclusive end of the window; rows at or after it get no lines.
    public static func marks(in rows: [TranscriptItem], from first: Int = 0, to end: Int? = nil,
                             datesOpening: Bool, calendar: Calendar = .current) -> [String: TranscriptSeparator] {
        var result: [String: TranscriptSeparator] = [:]
        let start = min(max(0, first), rows.count)
        let upper = min(max(start, end ?? rows.count), rows.count)
        // The nearest dated row above the window decides the first shown row's line.
        var previous: Date? = rows[..<start].reversed().lazy.compactMap(Self.date(of:)).first
        for row in rows[start..<upper] {
            guard let date = Self.date(of: row) else { continue }
            if let previous {
                if !calendar.isDate(date, inSameDayAs: previous) {
                    result[row.id] = .day(date)
                } else if date.timeIntervalSince(previous) > 3600 {
                    result[row.id] = .gap(date)
                }
            } else if !calendar.isDateInToday(date) || datesOpening {
                result[row.id] = .day(date)
            }
            previous = date
        }
        return result
    }

    /// When a row happened: the person's message, the reply's start, a command's run. A notice
    /// carries no date, so it neither gets a line nor moves the one before it.
    private static func date(of row: TranscriptItem) -> Date? {
        switch row {
        case .user(let entry): entry.timestamp
        case .assistant(let turn): turn.startedAt
        case .command(let command): command.timestamp
        case .notice: nil
        }
    }
}
