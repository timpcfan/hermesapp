import Foundation
import Testing
@testable import HermesKit

@Suite("Transcript window helpers")
struct TranscriptWindowTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func day(_ offset: Int, _ hour: Int, _ minute: Int = 0, from now: Date) -> Date {
        let start = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
        return start.addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
    }

    private func user(_ id: String, at date: Date) -> TranscriptItem {
        .user(UserEntry(id: id, text: "hi", timestamp: date))
    }

    private func turn(_ id: String) -> TranscriptItem {
        .assistant(AssistantTurn(id: id))
    }

    @Test func separatorMarksStayInsideTheWindow() {
        let now = Date()
        let rows = [
            user("a", at: day(-2, 9, from: now)),
            user("b", at: day(-1, 10, from: now)),
            user("c", at: day(0, 11, from: now)),
        ]
        let full = TranscriptSeparators.marks(in: rows, datesOpening: false, calendar: calendar)
        let window = TranscriptSeparators.marks(in: rows, from: 1, to: 2, datesOpening: false, calendar: calendar)
        #expect(window == ["b": full["b"]!])
        #expect(window["a"] == nil)
        #expect(window["c"] == nil)
    }

    @Test func separatorMarksKeepTheRowAboveTheWindowAsContext() {
        let now = Date()
        let rows = [
            user("a", at: day(-1, 23, from: now)),
            user("b", at: day(0, 9, from: now)),
            user("c", at: day(0, 9, 30, from: now)),
        ]
        let window = TranscriptSeparators.marks(in: rows, from: 2, to: 3, datesOpening: false, calendar: calendar)
        #expect(window.isEmpty)
        let next = TranscriptSeparators.marks(in: rows, from: 1, to: 2, datesOpening: false, calendar: calendar)
        #expect(next == ["b": .day(day(0, 9, from: now))])
    }

    @Test func voiceRepliesInAWindowMatchTheWholeChat() {
        var voiceOne = UserEntry(id: "1", text: "words")
        voiceOne.voicePath = VoiceMessageFile.name()
        var textTwo = UserEntry(id: "2", text: "words")
        textTwo.voicePath = nil
        var voiceThree = UserEntry(id: "3", text: "words")
        voiceThree.voicePath = VoiceMessageFile.name()
        let items: [TranscriptItem] = [
            .user(voiceOne), turn("a"), .user(textTwo), turn("b"), .user(voiceThree), turn("c"),
        ]
        for setting in [VoiceReplies.Setting.whenISpeak, .always, .never] {
            let full = VoiceReplies.turns(in: items, setting: setting)
            for range in [0..<1, 0..<2, 1..<5, 3..<6, 5..<6] {
                let window = VoiceReplies.turns(in: items, from: range.lowerBound, to: range.upperBound, setting: setting)
                let ids = Set(items[range].compactMap { item -> String? in
                    if case .assistant(let turn) = item { return turn.id }
                    return nil
                })
                #expect(window == full.intersection(ids))
            }
        }
    }

    @Test func deliveryAnswersInAWindowMatchTheWholeChat() {
        var routine = UserEntry(id: "routine", text: "Report")
        routine.delivery = .routine("Disk report")
        var bot = UserEntry(id: "bot", text: "All green.")
        bot.sender = AgentSender(name: "Engineer", handle: "engineer")
        let items: [TranscriptItem] = [
            turn("a0"), .user(routine), turn("a1"), .user(bot), turn("a2"), turn("a3"),
        ]
        let full = Delivery.answering(in: items)
        for range in [0..<1, 0..<2, 1..<3, 2..<5, 4..<6, 5..<6] {
            let window = Delivery.answering(in: items, from: range.lowerBound, to: range.upperBound)
            let ids = Set(items[range].compactMap { item -> String? in
                if case .assistant(let turn) = item { return turn.id }
                return nil
            })
            #expect(window == full.filter { ids.contains($0.key) })
        }
    }
}
