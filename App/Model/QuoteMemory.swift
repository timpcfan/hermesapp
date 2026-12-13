import Foundation
import HermesKit

/// Local quote sources are scoped to a complete message and passage position. Old quote-only
/// indexes are ignored because identical words can have come from different rows.
enum QuoteMemory {
    typealias Source = QuotedReply.SourceIndex.Source
    private static func key(_ chat: String) -> String { "quotes.v3.\(chat)" }

    static func remember(message: String, passages: [QuotedReply.Passage], chat: String) {
        var index = load(chat)
        index.remember(message: message, passages: passages)
        if let data = try? JSONEncoder().encode(index) { UserDefaults.standard.set(data, forKey: key(chat)) }
    }

    static func bind(message: String, passages: [QuotedReply.Passage], rowID: Int?, chat: String?) {
        guard let chat, let rowID else { return }
        bind(message: message, passages: passages, localRowID: "m\(rowID)", chat: chat)
    }

    static func bind(message: String, passages: [QuotedReply.Passage], localRowID: String, chat: String?, replacing: Bool = false) {
        guard let chat else { return }
        var index = load(chat)
        index.bind(message: message, passages: passages, rowID: localRowID, replacing: replacing)
        if let data = try? JSONEncoder().encode(index) { UserDefaults.standard.set(data, forKey: key(chat)) }
    }

    static func source(of quote: String, chat: String?, message: String?, position: Int?, rowID: String?) -> Source? {
        guard let chat, let message, let position, let rowID else { return nil }
        return load(chat).source(quote: quote, message: message, position: position, rowID: rowID)
    }

    private static func load(_ chat: String) -> QuotedReply.SourceIndex {
        UserDefaults.standard.data(forKey: key(chat)).flatMap { try? JSONDecoder().decode(QuotedReply.SourceIndex.self, from: $0) } ?? .init()
    }
}
