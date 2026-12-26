import Foundation
import HermesPush

/// A Hermes session (`Session` object of the Sessions API).
public struct HermesSession: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    /// Where the conversation started: `api_server`, `cli`, `telegram`, `discord`, … (open set).
    public var source: String?
    public var model: String?
    public var title: String?
    public var startedAt: Date?
    public var endedAt: Date?
    public var endReason: String?
    public var messageCount: Int?
    public var toolCallCount: Int?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var estimatedCostUSD: Double?
    public var parentSessionID: String?
    /// Only on list rows.
    public var lastActive: Date?
    /// First user message, ≤ 60 characters. Only on list rows.
    public var preview: String?
    /// Original id of a compressed lineage; stable across compression rotations.
    public var lineageRootID: String?
    public var pinned: Bool
    public var archived: Bool
    public var isInternalChild: Bool
    /// Hermes' read mark (`last_read_at`), shared by every device; nil when this gateway's rows
    /// don't carry one (`docs/inbox.md` §1).
    public var readMark: ReadMark?
    /// The profile Hermes says the row belongs to: only every profile's list
    /// (`GET /api/profiles/sessions`) tags rows with it (`docs/inbox.md` §9).
    public var profile: String?
    /// The row is the main profile's (`is_default_profile`), on every profile's list.
    public var isDefaultProfile: Bool?
    /// The git repository the chat ran in (`git_repo_root`), when it ran in one.
    public var gitRepoRoot: String?
    /// The profile the row is keyed under when it isn't the gateway's own (`ProfileRowKey`): set by
    /// the app as it takes in every profile's list, nil for the gateway's own chats, whose keys
    /// stay as they always were.
    public var keyProfile: String?

    enum CodingKeys: String, CodingKey {
        case id, source, model, title, preview, pinned, archived, profile
        case isDefaultProfile = "is_default_profile"
        case gitRepoRoot = "git_repo_root"
        case keyProfile = "_key_profile"
        case lastReadAt = "last_read_at"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case endReason = "end_reason"
        case messageCount = "message_count"
        case toolCallCount = "tool_call_count"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case estimatedCostUSD = "estimated_cost_usd"
        case parentSessionID = "parent_session_id"
        case lastActive = "last_active"
        case lineageRootID = "_lineage_root_id"
        case isInternalChild = "is_internal_child"
    }

    public init(
        id: String, source: String? = "api_server", model: String? = nil, title: String? = nil,
        startedAt: Date? = .now, lastActive: Date? = .now, preview: String? = nil, messageCount: Int? = 0
    ) {
        self.id = id
        self.source = source
        self.model = model
        self.title = title
        self.startedAt = startedAt
        self.lastActive = lastActive
        self.preview = preview
        self.messageCount = messageCount
        self.pinned = false
        self.archived = false
        self.isInternalChild = false
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        startedAt = HermesDate.fromEpoch(try? c.decodeIfPresent(Double.self, forKey: .startedAt))
        endedAt = HermesDate.fromEpoch(try? c.decodeIfPresent(Double.self, forKey: .endedAt))
        endReason = try? c.decodeIfPresent(String.self, forKey: .endReason)
        messageCount = try? c.decodeIfPresent(Int.self, forKey: .messageCount)
        toolCallCount = try? c.decodeIfPresent(Int.self, forKey: .toolCallCount)
        inputTokens = try? c.decodeIfPresent(Int.self, forKey: .inputTokens)
        outputTokens = try? c.decodeIfPresent(Int.self, forKey: .outputTokens)
        estimatedCostUSD = try? c.decodeIfPresent(Double.self, forKey: .estimatedCostUSD)
        parentSessionID = try? c.decodeIfPresent(String.self, forKey: .parentSessionID)
        lastActive = HermesDate.fromEpoch(try? c.decodeIfPresent(Double.self, forKey: .lastActive))
        preview = try? c.decodeIfPresent(String.self, forKey: .preview)
        lineageRootID = try? c.decodeIfPresent(String.self, forKey: .lineageRootID)
        pinned = (try? c.decodeIfPresent(Bool.self, forKey: .pinned)) ?? false
        archived = (try? c.decodeIfPresent(Bool.self, forKey: .archived)) ?? false
        isInternalChild = (try? c.decodeIfPresent(Bool.self, forKey: .isInternalChild)) ?? false
        profile = (try? c.decodeIfPresent(String.self, forKey: .profile)).flatMap { $0?.isEmpty == false ? $0 : nil }
        isDefaultProfile = try? c.decodeIfPresent(Bool.self, forKey: .isDefaultProfile)
        gitRepoRoot = (try? c.decodeIfPresent(String.self, forKey: .gitRepoRoot)).flatMap { $0?.isEmpty == false ? $0 : nil }
        keyProfile = try? c.decodeIfPresent(String.self, forKey: .keyProfile)
        // Present and null means never tracked (read); absent means not served at all.
        if c.contains(.lastReadAt) {
            readMark = ReadMark(lastReadAt: try? c.decodeIfPresent(Double.self, forKey: .lastReadAt))
        }
    }

    /// The row as the gateway sends it, so the chat list kept on the device (`SessionsCache`) reads
    /// back through the same decoding as a fresh one.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(source, forKey: .source)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(startedAt?.timeIntervalSince1970, forKey: .startedAt)
        try c.encodeIfPresent(endedAt?.timeIntervalSince1970, forKey: .endedAt)
        try c.encodeIfPresent(endReason, forKey: .endReason)
        try c.encodeIfPresent(messageCount, forKey: .messageCount)
        try c.encodeIfPresent(toolCallCount, forKey: .toolCallCount)
        try c.encodeIfPresent(inputTokens, forKey: .inputTokens)
        try c.encodeIfPresent(outputTokens, forKey: .outputTokens)
        try c.encodeIfPresent(estimatedCostUSD, forKey: .estimatedCostUSD)
        try c.encodeIfPresent(parentSessionID, forKey: .parentSessionID)
        try c.encodeIfPresent(lastActive?.timeIntervalSince1970, forKey: .lastActive)
        try c.encodeIfPresent(preview, forKey: .preview)
        try c.encodeIfPresent(lineageRootID, forKey: .lineageRootID)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(archived, forKey: .archived)
        try c.encode(isInternalChild, forKey: .isInternalChild)
        try c.encodeIfPresent(profile, forKey: .profile)
        try c.encodeIfPresent(isDefaultProfile, forKey: .isDefaultProfile)
        try c.encodeIfPresent(gitRepoRoot, forKey: .gitRepoRoot)
        try c.encodeIfPresent(keyProfile, forKey: .keyProfile)
        switch readMark {
        case nil: break
        case .untracked: try c.encodeNil(forKey: .lastReadAt)
        case .markedUnread: try c.encode(0.0, forKey: .lastReadAt)
        case .readUntil(let date): try c.encode(date.timeIntervalSince1970, forKey: .lastReadAt)
        }
    }

    /// Unread by Hermes' mark: there's been activity since it was read, or it was marked unread.
    public var isUnreadOnGateway: Bool {
        readMark?.isUnread(lastActive: lastActive) ?? false
    }

    /// A chat opened from somewhere else (the Board, a task's run, a link) before the list has it.
    /// It has no times of its own, so opening it never puts it at the top as "now": its row takes
    /// its last message's time once that's read, and Hermes' when the list has it (`RowTime`).
    public static func opened(id: String) -> HermesSession {
        HermesSession(id: id, startedAt: nil, lastActive: nil)
    }

    /// The name to show: title, else the first message, else a placeholder.
    public var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        if let preview = listPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty { return preview }
        return "New chat"
    }

    /// Hermes' preview (the first message) without its photo lines (``StoredImages/preview(_:)``),
    /// unless it's a compaction summary: a compacted chat starts with one (`CompactionSummary`).
    public var listPreview: String? {
        guard let preview, !CompactionSummary.matches(preview) else { return nil }
        let words = StoredImages.preview(preview)
        return words.isEmpty ? nil : words
    }

    public var hasRealTitle: Bool {
        !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// Most recent activity, for ordering and date grouping.
    public var activityDate: Date {
        lastActive ?? startedAt ?? .distantPast
    }

    /// Hermes' identity across compression rotations (the live id changes, the root does not).
    public var lineageID: String { lineageRootID ?? id }

    /// The row's key in the app: its lineage id, under its profile when it isn't the gateway's own
    /// (`ProfileRowKey`). The chat list, the open chat, unread marks, the transcript cache and
    /// notices all key chats by it, so two profiles' chats with one id never share a row.
    public var stableID: String { ProfileRowKey.key(profile: keyProfile, lineageID: lineageID) }

    /// The repository's folder name for the row's project mark (`git_repo_root`'s last part).
    public var projectName: String? {
        guard let root = gitRepoRoot?.trimmingCharacters(in: .whitespaces), !root.isEmpty else { return nil }
        let name = root.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        return name.isEmpty ? nil : name
    }

    /// A chat known only by its row key (a restored selection, a notice): the session it names,
    /// under its profile.
    public static func placeholder(forKey key: String) -> HermesSession {
        let parsed = ProfileRowKey.parse(key)
        var session = HermesSession(id: parsed.lineageID)
        session.keyProfile = parsed.profile
        session.profile = parsed.profile
        return session
    }

    /// The session was started from this app or another API client.
    public var isFromAPI: Bool { source == nil || source == "api_server" }
}

struct SessionEnvelope: Decodable {
    var session: HermesSession
}

public struct SessionPage: Decodable, Sendable {
    public var sessions: [HermesSession]
    public var hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case data
        case hasMore = "has_more"
    }

    public init(sessions: [HermesSession], hasMore: Bool) {
        self.sessions = sessions
        self.hasMore = hasMore
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessions = try c.decode([LossyElement<HermesSession>].self, forKey: .data).compactMap(\.value)
        hasMore = (try? c.decodeIfPresent(Bool.self, forKey: .hasMore)) ?? false
    }
}

/// A stored session's fence for a fenced edit (`GET /api/sessions/{id}/mutation-snapshot`):
/// whether it exists, and the revision and runtime generation an edit must name.
public struct MutationSnapshot: Equatable, Sendable {
    public var exists: Bool
    public var revision: Int?
    public var generation: Int?

    public init(exists: Bool, revision: Int?, generation: Int?) {
        self.exists = exists
        self.revision = revision
        self.generation = generation
    }
}

/// The dashboard's `GET /api/sessions` (`hermes serve`): `{sessions, total, limit, offset}`.
struct DashboardSessionPage: Decodable {
    var sessions: [HermesSession]
    /// How many rows the filter matches in all (`total`), back-filled pins not counted.
    var total: Int?
    var limit: Int?
    var offset: Int?

    init(from decoder: any Decoder) throws {
        enum Keys: String, CodingKey { case sessions, total, limit, offset }
        let c = try decoder.container(keyedBy: Keys.self)
        sessions = try c.decode([LossyElement<HermesSession>].self, forKey: .sessions).compactMap(\.value)
        total = try? c.decodeIfPresent(Int.self, forKey: .total)
        limit = try? c.decodeIfPresent(Int.self, forKey: .limit)
        offset = try? c.decodeIfPresent(Int.self, forKey: .offset)
    }
}

// MARK: - Messages

/// One row of `GET /api/sessions/{id}/messages`.
public struct SessionMessage: Codable, Sendable, Hashable {
    public var id: Int?
    public var role: String
    public var content: MessageContent
    public var toolCalls: [ToolCall]
    public var toolCallID: String?
    public var toolName: String?
    public var timestamp: Date?
    public var finishReason: String?
    public var reasoning: String?
    /// `nil` for a normal bubble; `hidden` must not render; others are timeline notices.
    public var displayKind: String?
    /// What to show instead of `content` (a steer's own words without Hermes' marker).
    public var displayContent: String?
    /// The row Hermes writes for a message as it takes it into its queue (`display_metadata`
    /// `_queued_prompt`, hermes-agent `_persist_queued_user_row`): the message waits there, or Stop
    /// emptied the queue before it ran. Hermes swaps it for a row of the turn's own when the message
    /// runs, so a marked row is never a turn (`docs/chat.md` §4c).
    public var isWaitingInQueue = false
    /// The text part of a turn with photos as Hermes stamped it before adding the turn's context
    /// (`display_metadata` `typed_ask`, hermes-agent `agent/turn_context.py` `_stamp_typed_ask_once`):
    /// the words and Hermes's photo lines, without the notes it appended for the model after the
    /// photos. Older rows don't carry it (``StoredImages``).
    public var typedAsk: String?

    enum CodingKeys: String, CodingKey {
        case id, role, content, timestamp, reasoning
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
        case toolName = "tool_name"
        case finishReason = "finish_reason"
        case reasoningContent = "reasoning_content"
        case displayKind = "display_kind"
        case displayContent = "display_content"
        case displayMetadata = "display_metadata"
    }

    public init(
        id: Int? = nil, role: String, content: MessageContent, toolCalls: [ToolCall] = [], toolCallID: String? = nil,
        toolName: String? = nil, timestamp: Date? = nil, reasoning: String? = nil, displayKind: String? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.timestamp = timestamp
        self.reasoning = reasoning
        self.displayKind = displayKind
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(Int.self, forKey: .id)
        role = try c.decode(String.self, forKey: .role)
        content = (try? c.decodeIfPresent(MessageContent.self, forKey: .content)) ?? .none
        toolCalls = (try? c.decodeIfPresent([LossyElement<ToolCall>].self, forKey: .toolCalls))?.compactMap(\.value) ?? []
        toolCallID = try? c.decodeIfPresent(String.self, forKey: .toolCallID)
        toolName = try? c.decodeIfPresent(String.self, forKey: .toolName)
        timestamp = HermesDate.fromEpoch(try? c.decodeIfPresent(Double.self, forKey: .timestamp))
        finishReason = try? c.decodeIfPresent(String.self, forKey: .finishReason)
        let thinking = (try? c.decodeIfPresent(String.self, forKey: .reasoning))
            ?? (try? c.decodeIfPresent(String.self, forKey: .reasoningContent))
        reasoning = thinking?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? thinking : nil
        displayKind = try? c.decodeIfPresent(String.self, forKey: .displayKind)
        displayContent = try? c.decodeIfPresent(String.self, forKey: .displayContent)
        // An object, or the column's JSON text as the stored rows carry it.
        var metadata = try? c.decodeIfPresent(JSONValue.self, forKey: .displayMetadata)
        if let text = metadata?.stringValue { metadata = JSONValue.parse(text) }
        isWaitingInQueue = metadata?[Self.queuedMarker]?.boolValue == true
        typedAsk = metadata?[Self.typedAskKey]?.stringValue
    }

    /// Whether both are the same message. A compaction stores the messages it keeps again, under
    /// new ids and with their own time, so the ids alone don't say. Told the way Hermes tells it
    /// (hermes-agent `_display_dedupe_key`): a step's calls count by their ids, because Hermes may
    /// shorten their arguments. Without a time only the id counts.
    public func isSameMessage(as other: SessionMessage) -> Bool {
        if let id, id == other.id { return true }
        guard let timestamp, timestamp == other.timestamp, role == other.role,
              toolCallID == other.toolCallID, toolName == other.toolName else { return false }
        if role == "assistant", !toolCalls.isEmpty, toolCalls.allSatisfy({ $0.id?.isEmpty == false }) {
            return toolCalls.map(\.id) == other.toolCalls.map(\.id)
        }
        return content == other.content && toolCalls == other.toolCalls
    }

    static let queuedMarker = "_queued_prompt"
    static let typedAskKey = "typed_ask"

    /// The same shape as the server's rows, so a cached transcript decodes like a fetched one.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(content, forKey: .content)
        if !toolCalls.isEmpty { try c.encode(toolCalls, forKey: .toolCalls) }
        try c.encodeIfPresent(toolCallID, forKey: .toolCallID)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(timestamp?.timeIntervalSince1970, forKey: .timestamp)
        try c.encodeIfPresent(finishReason, forKey: .finishReason)
        try c.encodeIfPresent(reasoning, forKey: .reasoning)
        try c.encodeIfPresent(displayKind, forKey: .displayKind)
        try c.encodeIfPresent(displayContent, forKey: .displayContent)
        var metadata: [String: JSONValue] = [:]
        if isWaitingInQueue { metadata[Self.queuedMarker] = .bool(true) }
        if let typedAsk { metadata[Self.typedAskKey] = .string(typedAsk) }
        if !metadata.isEmpty { try c.encode(JSONValue.object(metadata), forKey: .displayMetadata) }
    }
}

/// Message content: a string, multimodal parts, or nothing.
public enum MessageContent: Codable, Sendable, Hashable {
    case text(String)
    case parts([ContentPart])
    case none

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .none
        } else if let text = try? container.decode(String.self) {
            self = .text(text)
        } else {
            self = .parts(try container.decode([LossyElement<ContentPart>].self).compactMap(\.value))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .parts(let parts): try container.encode(parts)
        case .none: try container.encodeNil()
        }
    }

    /// All text, with parts joined by newlines.
    public var text: String {
        switch self {
        case .text(let text): text
        case .parts(let parts): parts.compactMap(\.text).joined(separator: "\n")
        case .none: ""
        }
    }

    public var imageURLs: [String] {
        guard case .parts(let parts) = self else { return [] }
        return parts.compactMap(\.imageURL)
    }
}

public struct ContentPart: Codable, Sendable, Hashable {
    public var type: String
    public var text: String?
    public var imageURL: String?

    enum CodingKeys: String, CodingKey {
        case type, text
        case imageURL = "image_url"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? "text"
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        // `image_url` is either a bare string or `{"url": …, "detail": …}`.
        if let url = try? c.decodeIfPresent(String.self, forKey: .imageURL) {
            imageURL = url
        } else if let object = try? c.decodeIfPresent(JSONValue.self, forKey: .imageURL) {
            imageURL = object["url"]?.stringValue
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(imageURL, forKey: .imageURL)
    }
}

public struct ToolCall: Codable, Sendable, Hashable {
    public var id: String?
    public var name: String
    /// JSON-encoded arguments; may be invalid JSON.
    public var arguments: String

    enum CodingKeys: String, CodingKey { case id, function }
    enum FunctionKeys: String, CodingKey { case name, arguments }

    public init(id: String?, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        let function = try c.nestedContainer(keyedBy: FunctionKeys.self, forKey: .function)
        name = try function.decode(String.self, forKey: .name)
        if let text = try? function.decodeIfPresent(String.self, forKey: .arguments) {
            arguments = text
        } else if let object = try? function.decodeIfPresent(JSONValue.self, forKey: .arguments) {
            arguments = object.displayText
        } else {
            arguments = ""
        }
    }

    public var parsedArguments: JSONValue? { JSONValue.parse(arguments) }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        var function = c.nestedContainer(keyedBy: FunctionKeys.self, forKey: .function)
        try function.encode(name, forKey: .name)
        try function.encode(arguments, forKey: .arguments)
    }
}

extension KeyedDecodingContainer {
    /// Skip individual bad rows, but only an empty array can confirm an empty history page.
    func transcriptRows(forKey key: Key) throws -> [SessionMessage] {
        let rows = try decode([LossyElement<SessionMessage>].self, forKey: key)
        let messages = rows.compactMap(\.value)
        guard rows.isEmpty || !messages.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "No readable messages in a nonempty page")
        }
        return messages
    }
}

struct MessagesEnvelope: Decodable {
    var sessionID: String?
    var data: [SessionMessage]

    enum CodingKeys: String, CodingKey {
        case data
        case sessionID = "session_id"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try? c.decodeIfPresent(String.self, forKey: .sessionID)
        data = try c.transcriptRows(forKey: .data)
    }
}

public struct SessionTranscript: Sendable {
    /// The live (post-compression) session id the server resolved.
    public var sessionID: String
    public var messages: [SessionMessage]
    /// The newest page only: earlier messages exist and can be fetched (`offset`).
    public var hasEarlier = false
    /// Whether this newest page connected back to the rows already held (or reached the start of
    /// history). `false` only when an ultra-long static gap exceeded `catchUp`'s round budget;
    /// callers may display the newest rows but must not settle outbox against the unread gap.
    public var reachedHeld = true

    public init(sessionID: String, messages: [SessionMessage], hasEarlier: Bool = false, reachedHeld: Bool = true) {
        self.sessionID = sessionID
        self.messages = messages
        self.hasEarlier = hasEarlier
        self.reachedHeld = reachedHeld
    }

    /// How many rows the first page of a chat asks for: enough for a screen or two of the latest
    /// turns, a fraction of the 500 the API server sends by default (tool output makes rows big).
    public static let firstPage = 150

    /// How many rows a chat that already shows its transcript asks for to catch up: what arrived
    /// since, put after the rows held (`appending(toEarlier:)`). A page that doesn't reach back to
    /// them is followed by bigger ones until it does. A busy Mac answers a short page much sooner.
    public static let catchUpPage = 24

    /// This page put after earlier rows already held: rows both have are kept once (pages
    /// counted from the newest overlap when new rows arrive in between). They join where the
    /// page's first row sits in the rows held, never by comparing ids: a compaction stores the
    /// messages it keeps again, so theirs are higher than the ids of rows shown after them, and
    /// the rows held may still have the old ones (``SessionMessage/isSameMessage(as:)``).
    /// Once the join boundary is found, rows strictly before it are never shortened again by
    /// content matching (preserving independent messages with identical text and timestamp).
    /// A page whose first row isn't held doesn't meet them, and stands alone.
    public func appending(toEarlier earlier: [SessionMessage]) -> [SessionMessage] {
        guard let start = start(in: earlier) else { return messages }
        let incomingIDs = Set(messages.compactMap(\.id))
        return earlier[..<start].filter { row in
            guard let id = row.id else { return true }
            return !incomingIDs.contains(id)
        } + messages
    }

    /// Where this page's first row sits in `rows` (older snapshot). Exact id wins; cross-id
    /// compaction matching requires strictly higher new ids, full contiguous alignment, and at
    /// least one exact-id anchor inside the overlap (never deduping independent rows on arbitrary
    /// N consecutive content matches).
    private func start(in rows: [SessionMessage]) -> Int? {
        Self.joinIndex(of: messages, in: rows)
    }

    private static func joinIndex(of page: [SessionMessage], in held: [SessionMessage]) -> Int? {
        guard let first = page.first else { return nil }
        if let id = first.id, let index = held.firstIndex(where: { $0.id == id }) { return index }
        var best: (aligned: Int, index: Int)?
        for i in held.indices where held[i].isSameMessage(as: first) {
            if let newID = first.id, let oldID = held[i].id, newID <= oldID { continue }
            let span = min(held.count - i, page.count)
            var aligned = 0
            var hasExactIDAnchor = false
            while aligned < span, held[i + aligned].isSameMessage(as: page[aligned]) {
                if let pID = page[aligned].id, held[i + aligned].id == pID {
                    hasExactIDAnchor = true
                }
                aligned += 1
            }
            guard aligned == span else { continue }
            if first.id != nil, !hasExactIDAnchor { continue }
            if best == nil || aligned > best!.aligned || (aligned == best!.aligned && i > best!.index) {
                best = (aligned, i)
            }
        }
        return best?.index
    }

    /// Where `later.first` sits in `earlier` when `earlier` was fetched at or after `later`.
    /// Exact id wins; cross-id compaction matching requires `earlier[i].id > later[0].id` (a
    /// newer compaction copy of an old held row), full contiguous alignment, and at least one
    /// exact-id anchor inside the overlap so arbitrary consecutive duplicate rows across a page
    /// boundary are never mis-merged.
    private static func earlierAnchor(of later: [SessionMessage], in earlier: [SessionMessage]) -> Int? {
        guard let first = later.first else { return nil }
        if let id = first.id, let index = earlier.firstIndex(where: { $0.id == id }) { return index }
        var best: (aligned: Int, index: Int)?
        for i in earlier.indices where earlier[i].isSameMessage(as: first) {
            if let earlierID = earlier[i].id, let laterID = first.id, earlierID <= laterID { continue }
            let span = min(earlier.count - i, later.count)
            var aligned = 0
            var hasExactIDAnchor = false
            while aligned < span, earlier[i + aligned].isSameMessage(as: later[aligned]) {
                if let eID = earlier[i + aligned].id, later[aligned].id == eID {
                    hasExactIDAnchor = true
                }
                aligned += 1
            }
            guard aligned == span else { continue }
            if first.id != nil, !hasExactIDAnchor { continue }
            if best == nil || aligned > best!.aligned || (aligned == best!.aligned && i > best!.index) {
                best = (aligned, i)
            }
        }
        return best?.index
    }

    /// Where a message sits in `rows`: by its id, else by the copy a compaction made of it.
    private static func index(of message: SessionMessage, in rows: [SessionMessage]) -> Int? {
        if let id = message.id, let index = rows.firstIndex(where: { $0.id == id }) { return index }
        return rows.firstIndex { $0.isSameMessage(as: message) }
    }

    /// Whether this page can take its place among the rows held: it starts at one of them, or
    /// reaches further back than all of them (or to the start of the chat) and replaces them.
    /// Sharing a later row isn't enough: the rows between that one and the page's first aren't held.
    public func reaches(_ held: [SessionMessage]) -> Bool {
        guard hasEarlier, let first = messages.first?.id, let oldest = held.compactMap(\.id).min() else { return true }
        return first < oldest || start(in: held) != nil || Self.earlierAnchor(of: held, in: messages) != nil
    }

    /// The transcript once this page, the newest, has come in under the rows held. `heldHasEarlier`
    /// says whether the chat has more above those.
    public func caughtUp(with held: [SessionMessage], hasEarlier heldHasEarlier: Bool) -> SessionTranscript {
        guard hasEarlier, start(in: held) != nil else { return self }
        return SessionTranscript(sessionID: sessionID, messages: appending(toEarlier: held), hasEarlier: heldHasEarlier)
    }

    /// `catchUp` could not read a continuous newest page within its drift budget (concurrent writes
    /// kept shifting offset pages forward). Callers must keep existing rows without treating this as
    /// a fresh load or a hard failure.
    public struct CatchUpIncomplete: Error, Equatable, Sendable {
        public init() {}
    }

    /// The outcome of paging upward above the earliest row currently held (`above`).
    public enum EarlierStatus: Equatable, Sendable {
        /// Rows above the held prefix were loaded (or the chat truly reached its start).
        case loaded
        /// Pagination made no progress, detected forward drift, hit its round budget, or was
        /// cancelled while earlier rows may still exist: keep `hasEarlier = true` for retry.
        case incomplete
        /// The chat was read to its start without finding the first row held.
        case anchorMissing
    }

    /// The result of paging upward above the rows held (`above`).
    public struct EarlierPage: Equatable, Sendable {
        public var sessionID: String
        public var messages: [SessionMessage]
        public var hasEarlier: Bool
        public var status: EarlierStatus

        public init(sessionID: String, messages: [SessionMessage], hasEarlier: Bool, status: EarlierStatus) {
            self.sessionID = sessionID
            self.messages = messages
            self.hasEarlier = hasEarlier
            self.status = status
        }

        /// Prepends these already-anchored earlier rows before `rows`, deduplicating only by exact
        /// id. Unlike ``SessionTranscript/merge(earlier:before:)``, this never re-runs cross-id
        /// compaction anchoring: `above(_:fetch:)` has already trimmed `messages` at `rows.first`,
        /// so a row right before `rows.first` with a higher compacted id and identical text/time
        /// is a distinct message that must stay.
        public func prepending(before rows: [SessionMessage]) -> [SessionMessage] {
            guard !rows.isEmpty else { return messages }
            let heldIDs = Set(rows.compactMap(\.id))
            return messages.filter { row in
                guard let id = row.id else { return true }
                return !heldIDs.contains(id)
            } + rows
        }
    }

    private enum StitchOutcome {
        case prepended([SessionMessage], hasEarlier: Bool, overlapped: Bool)
        case drifted
        case reachedStart
    }

    /// Validates that an earlier `offset` page actually sits before `page` (no forward drift from
    /// concurrent writes or mid-fetch compaction) before stitching it ahead of `page`.
    private static func stitchEarlier(
        _ more: SessionTranscript,
        before page: SessionTranscript,
        isFromNewest: Bool
    ) -> StitchOutcome {
        if more.messages.isEmpty {
            return more.hasEarlier ? .drifted : .reachedStart
        }
        if page.messages.isEmpty {
            return .prepended(more.messages, hasEarlier: more.hasEarlier, overlapped: false)
        }
        let pageMaxID = newestID(page.messages)
        let moreBoundID = isFromNewest ? newestID(more.messages) : more.messages.last?.id
        if let end = earlierAnchor(of: page.messages, in: more.messages) {
            // Two pages of the same read must agree on exact ID at the join boundary: a cross-ID
            // anchor here means compaction re-IDed rows between fetching `page` and fetching `more`.
            if let anchorID = more.messages[end].id, let pageFirstID = page.messages.first?.id, anchorID != pageFirstID {
                return .drifted
            }
            let anchorBoundID = more.hasEarlier ? moreBoundID : more.messages.last?.id
            if let anchorBoundID, let pageMaxID, anchorBoundID > pageMaxID {
                return .drifted
            }
            if end == 0 {
                return more.hasEarlier ? .drifted : .reachedStart
            }
            let pageIDs = Set(page.messages.compactMap(\.id))
            let prefix = more.messages[..<end].filter { row in
                guard let id = row.id else { return true }
                return !pageIDs.contains(id)
            }
            if prefix.isEmpty {
                return more.hasEarlier ? .drifted : .reachedStart
            }
            return .prepended(prefix + page.messages, hasEarlier: more.hasEarlier, overlapped: true)
        }
        if more.hasEarlier, let moreBoundID, let pageMaxID, moreBoundID > pageMaxID {
            return .drifted
        }
        let pageIDs = Set(page.messages.compactMap(\.id))
        if more.messages.contains(where: { row in row.id.map { pageIDs.contains($0) } == true }) {
            return .drifted
        }
        return .prepended(more.messages + page.messages, hasEarlier: more.hasEarlier, overlapped: false)
    }

    /// Reads the newest page and pages back until it reaches the rows returned by `holding`. If
    /// concurrent writes (or a compaction) push an `offset` page forward past `page`, or partial
    /// overlaps exhaust `maxRounds` without reaching `holding()`, the mixed snapshot is discarded
    /// and reading restarts from `offset = 0` up to `maxRestarts` times. Returns `nil` when drift
    /// prevents continuity within budget; for a genuine ultra-long static gap (disjoint full pages
    /// hitting `maxRounds`), returns the newest pages with `reachedHeld = false` as a finite fallback.
    public static func catchUp(
        holding: () -> [SessionMessage],
        maxRounds: Int = 10,
        maxRestarts: Int = 3,
        isolation: isolated (any Actor)? = #isolation,
        fetch: (_ limit: Int, _ offset: Int) async throws -> SessionTranscript
    ) async rethrows -> SessionTranscript? {
        var restarts = 0
        while restarts <= maxRestarts {
            if Task.isCancelled { return nil }
            let initialHeld = holding()
            let size = (restarts == 0 && !initialHeld.isEmpty) ? catchUpPage : (initialHeld.isEmpty ? firstPage : 200)
            var page = try await fetch(size, 0)
            if Task.isCancelled { return nil }
            var rounds = 0
            var drifted = false
            var hadPartialOverlap = false
            while !page.reaches(holding()), rounds < maxRounds {
                if Task.isCancelled { return nil }
                let fetchOffset = page.messages.count
                var more = try await fetch(200, fetchOffset)
                if Task.isCancelled { return nil }
                if earlierAnchor(of: page.messages, in: more.messages) == nil,
                   let suspiciousOverlap = Self.crossIDBoundarySuffixLength(of: more.messages, matchingPrefixOf: page.messages) {
                    if Task.isCancelled || rounds + 1 >= maxRounds {
                        drifted = true
                        break
                    }
                    let overlap = min(page.messages.count, max(4, suspiciousOverlap + 1))
                    let confirmed = try await fetch(200, max(0, fetchOffset - overlap))
                    if Task.isCancelled { return nil }
                    rounds += 1
                    guard let anchor = earlierAnchor(of: page.messages, in: confirmed.messages),
                          confirmed.messages[anchor].id == page.messages.first?.id else {
                        drifted = true
                        break
                    }
                    more = confirmed
                }
                switch stitchEarlier(more, before: page, isFromNewest: true) {
                case .prepended(let merged, let hasEarlier, let overlapped):
                    if overlapped { hadPartialOverlap = true }
                    page = SessionTranscript(sessionID: page.sessionID, messages: merged, hasEarlier: hasEarlier)
                    rounds += 1
                case .drifted:
                    drifted = true
                case .reachedStart:
                    page.hasEarlier = false
                }
                if drifted || !page.hasEarlier { break }
            }
            let reached = !page.hasEarlier || page.reaches(holding())
            if drifted || (!reached && hadPartialOverlap) {
                restarts += 1
                continue
            }
            if !reached {
                page.reachedHeld = false
            }
            return page
        }
        return nil
    }

    /// The rows right above the first one held (scrolling up), and whether the chat has more above
    /// those. `fetch` reads a page that ends `offset` rows before the chat's newest row. Rows that
    /// arrived unseen push that page down: one that hasn't got past the first row held yet is
    /// followed by the pages before it until it does, bounded by `maxRounds`. Non-progress,
    /// forward drift, budget exhaustion, cancellation, or a missing anchor never falsely mark the
    /// start of history (`hasEarlier` stays `true`).
    public static func above(
        _ held: [SessionMessage],
        maxRounds: Int = 10,
        isolation: isolated (any Actor)? = #isolation,
        fetch: (_ offset: Int) async throws -> SessionTranscript
    ) async rethrows -> EarlierPage {
        if Task.isCancelled {
            return EarlierPage(sessionID: "", messages: [], hasEarlier: true, status: .incomplete)
        }
        var page = try await fetch(held.count)
        if Task.isCancelled {
            return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
        }
        var rows = page.rows(above: held)
        var rounds = 1
        // When `held` spans a non-monotonic compaction range (e.g. starts at a summary whose id is
        // lower than kept tail rows before it, OR starts with re-IDed head rows above older rows),
        // a disjoint `offset = held.count` page whose tail id sits inside `[oldest(held), newest(held)]`
        // may be either directly above `held` (kept tail before summary) or pushed down below `held`
        // (unseen rows on a 551/552-row chat). One overlap read at `held.count - 1` resolves this
        // with exact identity instead of guessing from max ID.
        if rows == nil,
           page.hasEarlier,
           !held.isEmpty,
           rounds < maxRounds,
           Self.earlierAnchor(of: held, in: page.messages) == nil,
           let tailID = page.messages.last?.id,
           let oldest = held.compactMap(\.id).min(),
           let newest = Self.newestID(held),
           tailID >= oldest, tailID <= newest {
            let heldIDs = Set(held.compactMap(\.id))
            let hasHeldID = page.messages.contains { row in row.id.map { heldIDs.contains($0) } == true }
            if !hasHeldID {
                let confirmed = try await fetch(max(0, held.count - 1))
                if Task.isCancelled {
                    return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
                }
                rounds += 1
                if Self.earlierAnchor(of: held, in: confirmed.messages) != nil,
                   let confirmedRows = confirmed.rows(above: held) {
                    return EarlierPage(sessionID: confirmed.sessionID, messages: confirmedRows, hasEarlier: confirmed.hasEarlier, status: .loaded)
                }
            }
        }
        while page.hasEarlier, rows?.isEmpty != false {
            if Task.isCancelled || rounds >= maxRounds {
                return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
            }
            let fetchOffset = held.count + page.messages.count
            var more = try await fetch(fetchOffset)
            if Task.isCancelled {
                return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
            }
            rounds += 1
            if Self.earlierAnchor(of: page.messages, in: more.messages) == nil,
               let suspiciousOverlap = Self.crossIDBoundarySuffixLength(of: more.messages, matchingPrefixOf: page.messages) {
                if Task.isCancelled || rounds >= maxRounds {
                    return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
                }
                let overlap = min(page.messages.count, max(4, suspiciousOverlap + 1))
                let confirmed = try await fetch(max(0, fetchOffset - overlap))
                if Task.isCancelled {
                    return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
                }
                rounds += 1
                guard let anchor = Self.earlierAnchor(of: page.messages, in: confirmed.messages),
                      confirmed.messages[anchor].id == page.messages.first?.id else {
                    return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
                }
                more = confirmed
            }
            switch stitchEarlier(more, before: page, isFromNewest: false) {
            case .prepended(let merged, let hasEarlier, _):
                page.messages = merged
                page.hasEarlier = hasEarlier
                rows = page.rows(above: held)
            case .drifted:
                return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
            case .reachedStart:
                page.hasEarlier = false
            }
        }
        guard let rows else {
            return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .anchorMissing)
        }
        // Cross-ID start-of-chat boundary disambiguation: when a start-of-chat page has no exact-ID
        // anchor in `held` yet any suffix of `page.messages` matches the prefix of `held` by
        // content with strictly higher IDs (1, 2, or more consecutive rows), fetch an overlap
        // window reaching past the compacted head to prove exact identity on the server instead of
        // deduplicating on content alone.
        if !page.hasEarlier,
           !held.isEmpty,
           Self.earlierAnchor(of: held, in: page.messages) == nil,
           let suspiciousOverlap = Self.crossIDBoundarySuffixLength(of: page.messages, matchingPrefixOf: held) {
            if Task.isCancelled || rounds >= maxRounds {
                return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
            }
            let overlap = min(held.count, max(4, suspiciousOverlap + 1))
            let confirmed = try await fetch(max(0, held.count - overlap))
            if Task.isCancelled {
                return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
            }
            guard Self.earlierAnchor(of: held, in: confirmed.messages) != nil,
                  let confirmedRows = confirmed.rows(above: held) else {
                return EarlierPage(sessionID: page.sessionID, messages: [], hasEarlier: true, status: .incomplete)
            }
            return EarlierPage(sessionID: confirmed.sessionID, messages: confirmedRows, hasEarlier: confirmed.hasEarlier, status: .loaded)
        }
        return EarlierPage(sessionID: page.sessionID, messages: rows, hasEarlier: page.hasEarlier, status: .loaded)
    }

    /// Longest suffix length `k` where the last `k` rows of `earlier` match the first `k` rows of
    /// `later` by content/time with strictly higher IDs (ambiguous compaction copy vs independent
    /// duplicate rows across a page boundary).
    private static func crossIDBoundarySuffixLength(
        of earlier: [SessionMessage],
        matchingPrefixOf later: [SessionMessage]
    ) -> Int? {
        let maxK = min(earlier.count, later.count)
        guard maxK > 0 else { return nil }
        for k in stride(from: maxK, through: 1, by: -1) {
            var matched = true
            for j in 0..<k {
                let e = earlier[earlier.count - k + j]
                let l = later[j]
                guard let eID = e.id, let lID = l.id, eID > lID, e.isSameMessage(as: l) else {
                    matched = false
                    break
                }
            }
            if matched { return k }
        }
        return nil
    }

    /// This page's rows above the first one held; `nil` when all of the page is below it: it
    /// doesn't have that row, but has others that are held, or isn't strictly older than `held`.
    private func rows(above held: [SessionMessage]) -> [SessionMessage]? {
        guard !held.isEmpty else { return messages }
        if let index = Self.earlierAnchor(of: held, in: messages) { return Array(messages[..<index]) }
        let heldIDs = Set(held.compactMap(\.id))
        let oldest = held.compactMap(\.id).min() ?? .max
        let hasHeldID = messages.contains { row in row.id.map { heldIDs.contains($0) } == true }
        let tailNotStrictlyOlder = hasEarlier && (messages.last?.id ?? 0) >= oldest
        return (hasHeldID || tailNotStrictlyOlder) ? nil : messages
    }

    /// The highest id in `rows`, which everything stored later goes above. After a compaction it
    /// isn't the last row's: that is the summary, stored before the messages kept.
    public static func newestID(_ rows: [SessionMessage]) -> Int? {
        rows.compactMap(\.id).max()
    }

    /// Whether this page ends before the newest row now held, so applying it after a rebuild
    /// would roll back rows that arrived since it was fetched (a turn ended, a newer page came).
    /// A page ending at the same row, or with newer rows, still merges with the rows held.
    public func isBehind(_ heldNewest: SessionMessage?) -> Bool {
        guard let heldNewest else { return false }
        guard let incoming = messages.last else { return true }
        if incoming == heldNewest { return false }
        if let incomingID = incoming.id, let heldID = heldNewest.id {
            if incomingID == heldID { return false }
            // Compaction copies always receive a higher id than the row they replaced; a lower id
            // with matching role/time/text is an earlier independent message, never the same row.
            return incomingID < heldID
        }
        return !incoming.isSameMessage(as: heldNewest)
    }

    /// Whether this page ends before the rows now held, so applying it after a rebuild would roll
    /// back rows that arrived since it was fetched (a turn ended, a newer page came). Exact id
    /// display position in `held` takes precedence over cross-id compaction matching so a late
    /// page ending at an earlier independent row with identical text/time cannot roll back newer
    /// rows.
    public func isBehind(held: [SessionMessage]) -> Bool {
        guard let heldNewest = held.last else { return false }
        guard let incoming = messages.last else { return true }
        if incoming == heldNewest { return false }
        if let id = incoming.id, let index = held.firstIndex(where: { $0.id == id }) {
            return index < held.count - 1
        }
        if incoming.isSameMessage(as: heldNewest) {
            if let incomingID = incoming.id, let heldID = heldNewest.id {
                if incomingID > heldID { return false }
            } else {
                return false
            }
        }
        if incoming.id == nil, let index = held.firstIndex(where: { $0.isSameMessage(as: incoming) }), index < held.count - 1 {
            return true
        }
        guard let incomingNewest = Self.newestID(messages), let heldMax = Self.newestID(held) else {
            return true
        }
        return incomingNewest < heldMax
    }

    /// Whether a fetched transcript page must be dropped because newer rows landed while it was
    /// in flight (either during the network fetch or while folding off the main thread). Dropping
    /// a stale page prevents an older snapshot ending at a tool result from rolling back a
    /// completed reply into a mid-turn "Thinking…".
    public func isStale(rowsChangedSinceFetch: Bool, heldNewest: SessionMessage?, heldSessionID: String?) -> Bool {
        guard rowsChangedSinceFetch else { return false }
        if let heldSessionID, heldSessionID != sessionID { return false }
        return isBehind(heldNewest)
    }

    /// Compaction-aware form of ``isStale(rowsChangedSinceFetch:heldNewest:heldSessionID:)`` that
    /// checks display position and highest id across `held`.
    public func isStale(rowsChangedSinceFetch: Bool, held: [SessionMessage], heldSessionID: String?) -> Bool {
        guard rowsChangedSinceFetch else { return false }
        if let heldSessionID, heldSessionID != sessionID { return false }
        return isBehind(held: held)
    }

    /// Whether the reply a notification announced (sent at `sentAt`) is in these rows: the newest
    /// is Hermes's, stored no earlier than 15 s before the notice went out (Hermes stamps a row as
    /// it stores it, and notifies as the turn ends). Without a send time: any reply newer than the
    /// newest row held when the notification was opened.
    public static func showsAnnouncedReply(_ rows: [SessionMessage], sentAt: Date?, heldNewest: Int?) -> Bool {
        guard let newest = rows.last, newest.role == "assistant" else { return false }
        if let sentAt, let stamp = newest.timestamp { return stamp >= sentAt.addingTimeInterval(-15) }
        return heldNewest != nil && newest.id != heldNewest
    }

    /// An earlier page put before the rows held now: up to where their first row sits in it, and
    /// without exact-id duplicates (never dropping distinct messages with identical text/time).
    public static func merge(earlier: [SessionMessage], before rows: [SessionMessage]) -> [SessionMessage] {
        guard !rows.isEmpty else { return earlier }
        let end = earlierAnchor(of: rows, in: earlier) ?? earlier.endIndex
        let heldIDs = Set(rows.compactMap(\.id))
        return earlier[..<end].filter { row in
            guard let id = row.id else { return true }
            return !heldIDs.contains(id)
        } + rows
    }
}

// MARK: - Runs

public struct RuntimeInfo: Decodable, Sendable, Hashable {
    public var provider: String?
    public var model: String?
    public var routeSource: String?

    enum CodingKeys: String, CodingKey {
        case provider, model
        case routeSource = "route_source"
    }
}

/// A turn's (or session's) usage. The API server sends `input_tokens`…; the gateway
/// protocol's `Usage` sends `input`, `output`, `total` plus cost and context use.
public struct TokenUsage: Decodable, Sendable, Hashable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var totalTokens: Int?
    public var reasoningTokens: Int?
    public var cacheReadTokens: Int?
    public var costUSD: Double?
    public var contextUsed: Int?
    public var contextMax: Int?
    /// 0–100.
    public var contextPercent: Double?
    public var model: String?
    /// The last API calls' pure generation speed, tokens per second (`avg_tps`): what the CLI's
    /// status bar shows. Older gateways and stored turns don't carry it.
    public var avgTPS: Double?
    /// The last API calls' average latency, seconds (`avg_latency_s`).
    public var avgLatency: Double?
    /// 0–100 (`cache_hit_pct`).
    public var cacheHitPercent: Double?
    /// The turn's API calls (`calls`).
    public var apiCalls: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, totalTokens: Int? = nil,
                avgTPS: Double? = nil, avgLatency: Double? = nil,
                cacheHitPercent: Double? = nil, apiCalls: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.avgTPS = avgTPS
        self.avgLatency = avgLatency
        self.cacheHitPercent = cacheHitPercent
        self.apiCalls = apiCalls
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func int(_ keys: String...) -> Int? {
            for key in keys {
                if let value = try? c.decodeIfPresent(Int.self, forKey: Key(key)) { return value }
                if let value = try? c.decodeIfPresent(Double.self, forKey: Key(key)) { return Int(checking: value) }
            }
            return nil
        }
        func double(_ key: String) -> Double? { try? c.decodeIfPresent(Double.self, forKey: Key(key)) }
        inputTokens = int("input_tokens", "input")
        outputTokens = int("output_tokens", "output")
        totalTokens = int("total_tokens", "total")
        reasoningTokens = int("reasoning_tokens", "reasoning")
        cacheReadTokens = int("cache_read_tokens", "cache_read")
        costUSD = double("cost_usd")
        contextUsed = int("context_used")
        contextMax = int("context_max")
        contextPercent = double("context_percent")
        model = try? c.decodeIfPresent(String.self, forKey: Key("model"))
        avgTPS = double("avg_tps")
        avgLatency = double("avg_latency_s")
        cacheHitPercent = double("cache_hit_pct")
        apiCalls = int("calls")
    }
}

/// `GET /v1/runs/{run_id}`.
public struct RunStatus: Decodable, Sendable, Hashable {
    public var runID: String
    public var status: String

    /// Hermes took the run but runs it after the turn in front of it (its FIFO); `POST /v1/runs`
    /// answers `started` for it all the same, and no event comes until it runs.
    public var isQueued: Bool { status == "queued" }
    public var sessionID: String?
    public var output: String?
    public var error: String?
    public var usage: TokenUsage?
    public var runtime: RuntimeInfo?
    public var approval: ApprovalRequest?
    /// The run's execution generation: an answer to one of its prompts names it.
    public var executionGeneration: Int?
    /// The approvals and questions the run waits on.
    public var pendingControls: [RunPrompt] = []

    enum CodingKeys: String, CodingKey {
        case status, output, error, usage, runtime, approval
        case runID = "run_id"
        case sessionID = "session_id"
        case executionGeneration = "execution_generation"
        case pendingControls = "pending_controls"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runID = try c.decode(String.self, forKey: .runID)
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "unknown"
        sessionID = try? c.decodeIfPresent(String.self, forKey: .sessionID)
        output = try? c.decodeIfPresent(String.self, forKey: .output)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        usage = try? c.decodeIfPresent(TokenUsage.self, forKey: .usage)
        runtime = try? c.decodeIfPresent(RuntimeInfo.self, forKey: .runtime)
        executionGeneration = try? c.decodeIfPresent(Int.self, forKey: .executionGeneration)
        pendingControls = (try? c.decodeIfPresent([RunPrompt].self, forKey: .pendingControls)) ?? []
        // Hermes's run store lists the approval among the prompts it waits on; older gateways name it.
        approval = (try? c.decodeIfPresent(ApprovalRequest.self, forKey: .approval))
            ?? pendingControls.lazy.compactMap(\.approval).first
    }

    public var isTerminal: Bool {
        ["completed", "failed", "cancelled", "interrupted"].contains(status)
    }
}

struct RunCreated: Decodable {
    var runID: String
    enum CodingKeys: String, CodingKey { case runID = "run_id" }
}

/// A tool call waiting on a human decision.
public struct ApprovalRequest: Decodable, Sendable, Hashable, Identifiable {
    public var requestID: String?
    public var command: String?
    public var description: String?
    public var choices: [ApprovalChoice]
    /// On the backend gateway an approval is a server→client request; this is its JSON-RPC id.
    public var gatewayRequestID: String?
    /// The tool asking ("terminal").
    public var toolName: String?
    /// What an allow covers ("rm_rf").
    public var patternKeys: [String] = []
    /// Hermes's safety check flagged it: only a one-time override is on offer.
    public var smartDenied = false
    /// The card's title when the asker names one ("Save to memory?").
    public var title: String?
    /// The run's execution generation it was asked in (`/v1/runs`): the answer names it.
    public var executionGeneration: Int?
    /// How long Hermes waits for the answer, when it says (a `/v1/runs` turn's `timeout_s`).
    public var timeout: TimeInterval?
    /// When Hermes asked, by the gateway's clock: a run's event carries it (`timestamp`), so a
    /// deadline counts from the asking, not from when the event reached this device.
    public var askedAt: Date?

    public var id: String { requestID ?? gatewayRequestID ?? (command ?? "") + (description ?? "") }

    enum CodingKeys: String, CodingKey {
        case command, description, choices
        case requestID = "request_id"
        case promptID = "prompt_id"
        case executionGeneration = "execution_generation"
        case allowSession = "allow_session"
        case allowPermanent = "allow_permanent"
        case smartDenied = "smart_denied"
        case timeout = "timeout_s"
        case askedAt = "timestamp"
        case toolName = "tool_name"
        case patternKey = "pattern_key"
        case patternKeys = "pattern_keys"
        case title
    }

    public init(requestID: String?, command: String?, description: String?, choices: [ApprovalChoice]) {
        self.requestID = requestID
        self.command = command
        self.description = description
        self.choices = choices
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A run's event says `request_id`; its status lists the same prompt as `prompt_id`.
        requestID = (try? c.decodeIfPresent(String.self, forKey: .requestID)) ?? (try? c.decodeIfPresent(String.self, forKey: .promptID))
        executionGeneration = try? c.decodeIfPresent(Int.self, forKey: .executionGeneration)
        timeout = (try? c.decodeIfPresent(Double.self, forKey: .timeout)).flatMap { $0 > 0 ? $0 : nil }
        askedAt = HermesDate.fromEpoch(try? c.decodeIfPresent(Double.self, forKey: .askedAt))
        // Shown as they'd run: nothing invisible or reordering hides in them (`VisibleText`).
        command = VisibleText.of(try? c.decodeIfPresent(String.self, forKey: .command))
        description = VisibleText.of(try? c.decodeIfPresent(String.self, forKey: .description))
        toolName = try? c.decodeIfPresent(String.self, forKey: .toolName)
        title = VisibleText.of(try? c.decodeIfPresent(String.self, forKey: .title))
        let flagged = (try? c.decodeIfPresent(Bool.self, forKey: .smartDenied)) == true
        smartDenied = flagged
        if let keys = try? c.decodeIfPresent([String].self, forKey: .patternKeys) {
            patternKeys = keys
        } else if let key = try? c.decodeIfPresent(String.self, forKey: .patternKey) {
            patternKeys = [key]
        }
        let allowSession = try? c.decodeIfPresent(Bool.self, forKey: .allowSession)
        let allowPermanent = try? c.decodeIfPresent(Bool.self, forKey: .allowPermanent)
        if let raw = try? c.decodeIfPresent([String].self, forKey: .choices) {
            // Tiles follow both the offered choices and the allow_* flags.
            // In the tiles' order, whichever order Hermes listed them in.
            choices = ApprovalChoice.allCases.filter { raw.contains($0.rawValue) }.filter { choice in
                switch choice {
                case .session: allowSession != false && !flagged
                case .always: allowPermanent != false && !flagged
                default: true
                }
            }
        } else if flagged {
            choices = [.once, .deny]
        } else {
            var derived: [ApprovalChoice] = [.once]
            if allowSession != false { derived.append(.session) }
            if allowPermanent != false { derived.append(.always) }
            derived.append(.deny)
            choices = derived
        }
        if !choices.contains(.deny) { choices.append(.deny) }
    }

    /// What to show as the headline: the command, else the description.
    public var summary: String {
        let command = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return command.isEmpty ? (description ?? "A tool needs your approval") : command
    }
}

public enum ApprovalChoice: String, Sendable, Hashable, CaseIterable {
    case once, session, always, deny
}
