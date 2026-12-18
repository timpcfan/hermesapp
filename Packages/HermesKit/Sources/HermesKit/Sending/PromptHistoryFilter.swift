import Foundation

/// Pure filtering and sanitization for prompt-history completion candidates.
///
/// The shared backend history file is plaintext, so both reads/writes and current-chat candidates
/// exclude suspected secrets, system wrappers, quoted envelopes, attachments, tools, and oversized
/// entries. Prompt contents are never logged.
public enum PromptHistoryFilter {
    /// Maximum history entries retained in memory per scope.
    public static let maxEntries = 1000
    /// Maximum characters accepted for a single history entry.
    public static let maxEntryCharacters = 2000

    private static let wrapperMarkers: [String] = [
        "<memory-context>",
        "</memory-context>",
        "--- Attached Context ---",
        "--- Context Warnings ---",
        "[PRIOR CONTEXT",
        "[INTERNAL NOTIFICATION",
        "[System:",
        "[System note:",
        "[IMPORTANT:",
        "[ASYNC DELEGATION",
        "[Cronjob ",
        "[Cron delivery:",
        "[Webhook delivery:",
        "[Background process ",
        "[screenshot]",
        "<tool_call>",
        "</tool_call>",
        "<tool_response>",
        "</tool_response>",
        "MEDIA:",
    ]

    private static let sensitivePatterns: [NSRegularExpression] = {
        let patterns: [String] = [
            // PEM / SSH / PGP private key blocks.
            #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
            #"-----BEGIN PGP PRIVATE KEY BLOCK-----"#,
            // Known API keys & service tokens.
            #"\bsk-(?:proj-|ant-[A-Za-z0-9_-]*|)[A-Za-z0-9_-]{16,}\b"#,
            #"\b(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{16,}\b"#,
            #"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"#,
            #"\bglpat-[A-Za-z0-9_-]{16,}\b"#,
            #"\b(?:AKIA|ASIA|AIDA|AROA)[0-9A-Z]{16}\b"#,
            #"\bAIza[0-9A-Za-z_-]{35}\b"#,
            #"\bya29\.[0-9A-Za-z_-]{20,}\b"#,
            #"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"#,
            #"\b(?:hf|gsk|npm)_[A-Za-z0-9]{20,}\b"#,
            #"\b(?:pplx-|pypi-)[A-Za-z0-9_-]{20,}\b"#,
            // JWTs and Authorization credentials.
            #"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#,
            #"(?i)\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{16,}"#,
            // Embedded credentials in URLs and pairing links.
            #"\b[a-zA-Z][a-zA-Z0-9+.-]*://[^/\s:@]+:[^/\s@]+@"#,
            #"(?i)\bhermesapp(?:-dev)?://"#,
            #"(?i)\b(?:AccountKey|SharedAccessSignature)\s*=\s*[^\s;]{8,}"#,
            // Explicit key=value / key: value secret assignments.
            #"(?i)\b(?:api[_-]?key|api[_-]?secret|access[_-]?token|refresh[_-]?token|auth[_-]?token|session[_-]?token|client[_-]?secret|private[_-]?key|secret[_-]?key|password|passwd|pwd|token|secret|authorization|cookie|x-api-key|credential|bot[_-]?token|webhook[_-]?secret|signing[_-]?key|[a-z0-9_]+_(?:api_key|token|secret|password|passwd|private_key))\s*[:=]\s*["']?[^\s"'`,;]{8,}["']?"#,
            // Chinese secret assignments (e.g. 密码：..., 密钥=...).
            #"(?:密码|口令|密钥|私钥|令牌)\s*[:：=是为]\s*[^\s，。,;；"'`]{6,}"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: []) }
    }()

    private static let inlineAttachmentReferencePattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:^|\s)@(?:file|image):\S+"#,
        options: [.caseInsensitive]
    )

    /// Returns true if `text` appears to contain a secret, credential, token, or private key.
    public static func containsSensitiveValue(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..., in: text)
        for regex in sensitivePatterns {
            if regex.firstMatch(in: text, range: range) != nil {
                return true
            }
        }
        return false
    }

    /// Returns true when `text` is a safe plain-text user prompt eligible for prompt history
    /// matching and persistence.
    public static func isSafePlainUserPrompt(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= maxEntryCharacters else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if text.contains("\u{0000}") || text.contains("\u{FFFC}") { return false }
        // Slash commands are handled by the command menu, not prompt history.
        if trimmed.hasPrefix("/") { return false }
        if containsSensitiveValue(text) { return false }
        // Reject quoted replies (both versioned envelopes and legacy block-quote replies).
        if QuotedReply.isVersioned(text) || QuotedReply.parse(text) != nil { return false }
        // Reject system scaffolding, deliveries, skill payloads, compactions, and bot-to-bot frames.
        if Delivery.parse(text, displayKind: nil) != nil { return false }
        if SkillInvocation.parse(text) != nil { return false }
        if HermesScaffold.isHidden(text)
            || HermesScaffold.isAutoContinue(text)
            || HermesScaffold.isRunEvent(text)
            || HermesScaffold.isProcessHeartbeat(text)
            || HermesScaffold.processDiagnostic(text) != nil {
            return false
        }
        if CompactionSummary.parse(text) != nil { return false }
        if BotProfile.controlFrame(text) != nil { return false }
        if BotMentions.parseAgentMessage(text) != nil { return false }
        if text.contains(BotMentions.noteOpener) { return false }
        for marker in wrapperMarkers where text.contains(marker) {
            return false
        }
        // Reject attachment and voice markers.
        if !AttachedFiles.extract(from: text).names.isEmpty { return false }
        if VoiceMessageFile.path(in: text) != nil { return false }
        if let pattern = inlineAttachmentReferencePattern,
           pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
            return false
        }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.contains(where: { StoredImages.isMarker(String($0)) }) { return false }
        return true
    }

    /// Sanitizes and deduplicates an ordered (most-recent-first) list of history entries, enforcing
    /// the 1000-entry and 2000-character limits plus secret/wrapper filtering.
    public static func sanitizeEntries(_ entries: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(min(entries.count, maxEntries))
        var seen: Set<String> = []
        for entry in entries {
            guard isSafePlainUserPrompt(entry) else { continue }
            guard seen.insert(entry).inserted else { continue }
            result.append(entry)
            if result.count >= maxEntries { break }
        }
        return result
    }

    /// Extracts safe, confirmed plain-text user prompts from raw stored chat messages, ordered
    /// most-recent first. Assistant rows, tool rows, system/hidden/steer/queued rows, multimodal
    /// attachments, quotes, wrappers, and sensitive values are all excluded.
    public static func localCandidates(from messages: [SessionMessage]) -> [String] {
        var raw: [String] = []
        raw.reserveCapacity(min(messages.count, maxEntries))
        for message in messages.reversed() {
            guard message.role == "user",
                  message.displayKind == nil,
                  !message.isWaitingInQueue,
                  message.toolCalls.isEmpty,
                  message.toolCallID == nil,
                  message.toolName == nil,
                  case .text(let text) = message.content else { continue }
            raw.append(text)
        }
        return sanitizeEntries(raw)
    }

    /// Extracts safe plain-text user prompts from folded transcript items, ordered most-recent
    /// first. Local unconfirmed entries (`local-`), steers, hidden entries, deliveries, bot-to-bot
    /// messages, attachments, skills, references, quotes, and sensitive values are excluded.
    public static func localCandidates(from items: [TranscriptItem]) -> [String] {
        var raw: [String] = []
        raw.reserveCapacity(min(items.count, maxEntries))
        for item in items.reversed() {
            guard case .user(let entry) = item else { continue }
            guard entry.isFromPerson,
                  !entry.isHidden,
                  !entry.isSteer,
                  !entry.id.hasPrefix("local-"),
                  entry.imagePlaceholderCount == 0,
                  entry.inlineImageURLs.isEmpty,
                  entry.fileNames.isEmpty,
                  entry.skillNames.isEmpty,
                  entry.voicePath == nil else { continue }
            if let parts = entry.parts,
               !parts.references.isEmpty || !parts.skills.isEmpty || parts.command != nil {
                continue
            }
            raw.append(entry.text)
        }
        return sanitizeEntries(raw)
    }
}
