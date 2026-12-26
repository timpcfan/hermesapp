import HermesKit
import HermesPush
import SwiftUI

/// The New Messages line, where you stopped reading (`newMessagesDivider`, `docs/inbox.md` §4).
/// A header for VoiceOver.
struct NewMessagesDivider: View {
    let count: Int

    private var label: String {
        count == 1 ? String(localized: "1 new message") : String(localized: "\(UnreadCounter.label(count)) new messages")
    }

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(Theme.separator).frame(height: 1)
            HStack(spacing: 6) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text(label)
                    .font(.footnote.weight(.semibold))
                    .fixedSize()
            }
            .foregroundStyle(Theme.primaryText)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(Theme.surface, in: Capsule())
            Rectangle().fill(Theme.separator).frame(height: 1)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("newMessagesLine")
    }
}

/// The pill over the composer while you read further up (`newMessagesPill` + `Live`, `Bot`):
/// what's below, and a tap to get there. Nothing new: the round arrow.
struct JumpPillView: View {
    let pill: JumpPill
    /// What's running, for the live pill.
    var activity: ActivityLine?
    /// A Bot chat's face leads (`newMessagesPillBot`).
    var face: BotAppearance?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var morph

    var body: some View {
        Button(action: action) {
            switch pill {
            case .latest:
                Image(systemName: "arrow.down")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .matchedGeometryEffect(id: "glyph", in: morph)
            case .live:
                capsule {
                    // What the turn is doing, shimmering: the one moving thing over the chat.
                    ShimmerText(text: liveText, font: .subheadline.weight(.semibold), tone: .ink)
                        .contentTransition(.opacity)
                }
            case .newMessages(let count, _):
                capsule {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 12, weight: .semibold))
                        .matchedGeometryEffect(id: "glyph", in: morph)
                    Text(count == 1 ? String(localized: "1 new message") : String(localized: "\(UnreadCounter.label(count)) new messages"))
                        // The count rolls to its new value; with Reduce Motion it just changes.
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(count)))
                }
            case .mention(let name, _):
                capsule {
                    Image(systemName: "at")
                        .font(.system(size: 12, weight: .semibold))
                    Text("\(name) mentioned you")
                }
            }
        }
        .foregroundStyle(Theme.primaryText)
        .glassButton()
        .buttonBorderShape(pill == .latest ? .circle : .capsule)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.85), value: pill)
        .accessibilityLabel(accessibilityLabel)
    }

    /// The running step ("Running swift test"), else "Hermes is writing…": the reply's own words
    /// are what's below.
    private var liveText: String {
        switch activity {
        case .none, .writing: String(localized: "Hermes is writing…")
        case let line?: line.text
        }
    }

    private func capsule<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            if let face {
                BotFace(appearance: face, size: 22, mood: activity?.isLive == true ? .thinking : .idle)
            }
            content()
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
        .padding(.leading, face == nil ? 14 : 8)
        .padding(.trailing, 16)
        .frame(height: 38)
    }

    private var accessibilityLabel: Text {
        switch pill {
        case .latest: Text("Scroll to latest")
        case .live: Text("\(liveText). Jump to the latest.")
        // What the next tap does: the first new message, or the end once the first tap went there.
        case .newMessages(1, nil): Text("1 new message. Jump to the latest.")
        case .newMessages(1, _): Text("1 new message. Jump to it.")
        case .newMessages(let count, nil): Text("\(count) new messages. Jump to the latest.")
        case .newMessages(let count, _): Text("\(count) new messages. Jump to the first one.")
        case .mention(let name, _): Text("\(name) mentioned you. Jump to it.")
        }
    }
}

/// A Bot in a group chat before its first words (`botThinkingLine`): its face in the thinking
/// mood, without dots, and "Ada is thinking…" shimmering. No bubble: the words are the one thing
/// that moves (`docs/chat.md` §4a).
struct BotThinkingLine: View {
    let appearance: BotAppearance?
    let name: String

    var body: some View {
        HStack(spacing: 8) {
            if let appearance {
                BotFace(appearance: appearance, size: 18, mood: .thinking)
            }
            ShimmerText(text: String(localized: "\(name) is thinking…"))
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// The passages a reply quotes, in the composer (`docs/inbox.md` §4). One quote is the
/// `replyBar`: whose it is, the passage and ✕. Two or three are `replyQuotes`: a head that counts
/// them, then one row each with its own ✕ (`replyQuote`), and the note when Reply found the bar
/// full (`replyQuotesLimit`). Short on room, the list stops at 120 pt and scrolls
/// (`replyQuotesCapped`); with the keyboard up in iPhone landscape only the head shows, and a tap
/// on it hides the keyboard (`replyQuotesCollapsed`).
struct ReplyBar: View {
    let draft: QuotedReply.Draft
    var capped = false
    var collapsed = false
    var onExpand: () -> Void = {}
    var onEdit: (QuotedReply.Passage) -> Void = { _ in }
    let onRemove: (QuotedReply.Passage.ID) -> Void

    /// The tallest the list gets when it is capped.
    static let cap: CGFloat = 120

    @State private var listHeight: CGFloat = 0

    var body: some View {
        if draft.count == 1, let passage = draft.passages.first, !draft.showsLimit {
            single(passage)
        } else {
            several
        }
    }

    private func single(_ passage: QuotedReply.Passage) -> some View {
        HStack(spacing: 10) {
            Capsule()
                .fill(Theme.ink)
                .frame(width: 3, height: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(passage.author)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(LastLine.flatten(passage.quote))
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                if !passage.comment.isEmpty {
                    Text(LastLine.flatten(passage.comment))
                        .font(.footnote)
                        .foregroundStyle(Theme.primaryText)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            editButton(passage)
            closeButton(label: Text("Stop replying")) { onRemove(passage.id) }
        }
        .padding(.leading, 6)
        .accessibilityElement(children: .contain)
    }

    private var several: some View {
        VStack(alignment: .leading, spacing: 2) {
            head
            if !collapsed {
                list
                if draft.showsLimit { limit }
            }
        }
        .padding(.top, 6)
        .padding(.bottom, collapsed ? 6 : (overflows ? 10 : 2))
        .accessibilityElement(children: .contain)
    }

    private var head: some View {
        HStack(spacing: 6) {
            Text("Replying with \(draft.count) quotes")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
            if collapsed {
                Image(systemName: "chevron.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
        .onTapGesture { if collapsed { onExpand() } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(collapsed ? [.isHeader, .isButton] : .isHeader)
        .accessibilityHint(collapsed ? Text("Hides the keyboard to show the quotes") : Text(""))
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(draft.passages) { passage in
                row(passage)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
    }

    /// Whether the capped list is taller than its cap, so it scrolls and its cut row fades.
    private var overflows: Bool { capped && listHeight > Self.cap }

    @ViewBuilder
    private var list: some View {
        if capped {
            ScrollView {
                rows
            }
            .frame(height: min(max(listHeight, 1), Self.cap))
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(overflows ? .visible : .hidden)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    if overflows {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 24)
                    }
                }
            }
        } else {
            rows
        }
    }

    private func row(_ passage: QuotedReply.Passage) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Capsule()
                .fill(Theme.ink)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(passage.author)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                Text(LastLine.flatten(passage.quote))
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(2)
                if !passage.comment.isEmpty {
                    Text(LastLine.flatten(passage.comment))
                        .font(.footnote)
                        .foregroundStyle(Theme.primaryText)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(quoteLabel(passage))
            editButton(passage)
            closeButton(label: removeLabel(passage)) {
                onRemove(passage.id)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
        .padding(.leading, 12)
        .padding(.trailing, 6)
    }

    /// With several quotes each says where it sits, so two of the same words can be told apart.
    private func quoteLabel(_ passage: QuotedReply.Passage) -> Text {
        let words = LastLine.flatten(passage.quote) + (passage.comment.isEmpty ? "" : ", " + LastLine.flatten(passage.comment))
        guard let position = draft.position(of: passage.id) else {
            return Text("Quote from \(passage.author): \(words)")
        }
        return Text("Quote \(position) of \(draft.count), from \(passage.author): \(words)")
    }

    private func removeLabel(_ passage: QuotedReply.Passage) -> Text {
        let words = LastLine.flatten(passage.quote)
        guard let position = draft.position(of: passage.id) else {
            return Text("Remove the quote from \(passage.author): \(words)")
        }
        return Text("Remove quote \(position) of \(draft.count), from \(passage.author): \(words)")
    }

    private var limit: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 13))
                .foregroundStyle(Theme.secondaryText)
            Text(QuotedReply.Draft.limitNote)
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 12)
        // One element with the note's words, so VoiceOver doesn't read the glyph as "Info".
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(QuotedReply.Draft.limitNote))
    }

    private func editButton(_ passage: QuotedReply.Passage) -> some View {
        Button { onEdit(passage) } label: {
            Image(systemName: "pencil")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Edit comment for \(passage.author)'s quote"))
    }

    private func closeButton(label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct PassageCommentEditor: View {
    let edit: ConversationModel.QuoteEdit
    let onSave: (String) -> Void
    let onCancel: () -> Void
    @State private var comment: String
    @FocusState private var focused: Bool

    init(edit: ConversationModel.QuoteEdit, onSave: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.edit = edit
        self.onSave = onSave
        self.onCancel = onCancel
        _comment = State(initialValue: edit.passage.comment)
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var marker: Color {
        colorScheme == .dark
            ? Color(red: 0.73, green: 0.67, blue: 1)
            : Color(red: 0.45, green: 0.38, blue: 0.74)
    }

    private var saveTitle: LocalizedStringKey {
        comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Quote only" : "Save"
    }

    private var excerpt: some View {
        Text(edit.passage.quote)
            .font(Theme.Typography.compactMessage)
            .foregroundStyle(Theme.secondaryText)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    private var field: some View {
        #if os(macOS)
        CommentField(editID: edit.id, text: $comment, onSave: { onSave(comment) })
            .frame(height: 88)
            .padding(.horizontal, -9)
        #else
        TextEditor(text: $comment)
            .font(Theme.Typography.message)
            .scrollContentBackground(.hidden)
            .focused($focused)
            .frame(minHeight: 60, idealHeight: 96, maxHeight: 220)
            .accessibilityLabel("Comment")
            .padding(.horizontal, -5)
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .vertical) {
                excerpt
                ScrollView { excerpt }
                    .frame(height: 96)
            }
            .frame(maxHeight: 96, alignment: .top)
            .padding(.leading, 10)
            .overlay(alignment: .leading) { Capsule().fill(marker).frame(width: 2) }

            field
            Divider()
            HStack {
                Button(action: onCancel) {
                    Text("Cancel")
                        #if os(iOS)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.secondaryText)
                .keyboardShortcut(.cancelAction)
                Spacer(minLength: 8)
                Button { onSave(comment) } label: {
                    HStack(spacing: 8) {
                        Text(saveTitle).fontWeight(.semibold)
                        #if os(macOS)
                        Text(verbatim: "⌘↩").opacity(0.75).accessibilityHidden(true)
                        #endif
                    }
                    .padding(.horizontal, 4)
                }
                .inkFilledButton()
                .controlSize(.large)
                #if os(macOS)
                .keyboardShortcut(.defaultAction)
                #else
                .keyboardShortcut(.return, modifiers: .command)
                #endif
                .help("Save (⌘↩)")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 20)
        .padding(.bottom, 14)
        .frame(minWidth: 280, idealWidth: 400)
        #if os(iOS)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(320), .large])
        .presentationDragIndicator(.visible)
        .task {
            // The popover's window takes the keys a moment after it shows; asking for the
            // editor's before that is undone when it does.
            try? await Task.sleep(for: .milliseconds(80))
            focused = true
        }
        #endif
    }
}

#if os(macOS)
/// The comment's field on the Mac: an NSTextView that asks for the keys as the popover appears, so
/// Quote can be followed by typing, and saves with ⌘Return. SwiftUI's TextEditor leaves the first to
/// the popover's window and turns the second into a newline (`docs/inbox.md` §4).
struct CommentField: NSViewRepresentable {
    let editID: String
    @Binding var text: String
    let onSave: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let view = CommentTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 120))
        view.delegate = context.coordinator
        view.font = .systemFont(ofSize: 15)
        view.drawsBackground = false
        view.textColor = .labelColor
        view.insertionPointColor = .controlAccentColor
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.minSize = NSSize(width: 0, height: 32)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 4, height: 6)
        view.string = text
        view.onSave = onSave
        view.syncEdit(id: editID)
        view.setAccessibilityLabel("Comment")
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? CommentTextView else { return }
        view.onSave = onSave
        if !view.hasMarkedText(), view.string != text { view.string = text }
        view.syncEdit(id: editID)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? CommentTextView)?.teardown()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CommentField

        init(_ parent: CommentField) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, !view.hasMarkedText() else { return }
            parent.text = view.string
        }
    }
}

/// The text view behind `CommentField`: Save is ⌘Return, and it takes the keys once its window is on
/// screen.
final class CommentTextView: NSTextView {
    var onSave: (() -> Void)?
    private(set) var editID: String?
    private var keyObserver: (any NSObjectProtocol)?
    private var claimGate = QuoteCommentFocus.CommentClaimGate()

    func teardown() {
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        claimGate.noteDetached()
    }

    func syncEdit(id: String) {
        editID = id
        guard claimGate.shouldClaimForEditUpdate(id), window != nil else { return }
        claimKeys(activateFromParent: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        teardown()
        guard let window else { return }
        // A popover's window takes the keys after it shows, and the same window can serve a
        // second Quote: asking for them each time it becomes key keeps typing in this field.
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.claimKeys(activateFromParent: false) }
        }
        claimKeys(activateFromParent: true)
    }

    private func claimKeys(activateFromParent: Bool) {
        let generation = claimGate.beginClaim(editID: editID)
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let resolution = self.claimGate.resolveClaim(
                generation: generation,
                activateFromParent: activateFromParent,
                isAttachedToWindow: true,
                windowIsVisible: window.isVisible,
                windowCanBecomeKey: window.canBecomeKey,
                windowIsKey: window.isKeyWindow,
                parentWindowIsKey: window.parent?.isKeyWindow == true,
                isAlreadyFirstResponder: window.firstResponder === self,
                hasMarkedText: self.hasMarkedText(),
                editID: self.editID
            )
            switch resolution.action {
            case .activateWindowAndFocus:
                window.makeKey()
                if window.isKeyWindow, window.firstResponder !== self {
                    window.makeFirstResponder(self)
                }
            case .focusOnly:
                if window.firstResponder !== self {
                    window.makeFirstResponder(self)
                }
            case .none:
                break
            }
            guard resolution.shouldPositionCaret,
                  window.isKeyWindow,
                  window.firstResponder === self,
                  !self.hasMarkedText() else { return }
            let end = (self.string as NSString).length
            self.setSelectedRange(NSRange(location: end, length: 0))
            self.updateInsertionPointStateAndRestartTimer(true)
            self.claimGate.markCaretPositioned(editID: self.editID)
        }
    }

    /// ⌘Return is a key equivalent, matched before any `keyDown` reaches a view: the popover's
    /// window tries this first, so it must answer or the composer's Send button takes the keys
    /// from the main window and sends what was only meant to be saved.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if saves(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if saves(event) { return }
        super.keyDown(with: event)
    }

    /// Return or the keypad's Enter, with ⌘ and nothing else: Save.
    private func saves(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let result = QuoteCommentFocus.handlesSaveShortcut(
            isCommandOnly: flags == .command,
            isReturnOrEnter: event.keyCode == 36 || event.keyCode == 76,
            hasMarkedText: hasMarkedText()
        )
        if result.shouldSave { onSave?() }
        return result.handled
    }
}
#endif

/// The quote at the top of a reply (`quotedBubble`): who said it and one line of it. Tapping it
/// goes back to the passage when this device knows where it was.
struct QuotedBlock: View {
    let quote: String
    @State private var expanded = false
    var author: String?
    var onTap: (() -> Void)?
    /// A veil of the canvas on a bubble; the surface on a card that is the canvas itself
    /// (`asideCardQuoted`).
    var fill: Color

    /// A sent quote: whose it was and the row it links back to, as this device remembers them
    /// for the chat. One it doesn't remember shows only the words.
    init(quote: String, chat: String?, message: String? = nil, position: Int? = nil, rowID: String? = nil, fill: Color = Theme.canvas.opacity(0.7), jump: @escaping (String) -> Void) {
        let source = QuoteMemory.source(of: quote, chat: chat, message: message, position: position, rowID: rowID)
        self.init(quote: quote, author: source?.author, fill: fill, onTap: source.flatMap { source in
            source.rowID.isEmpty ? nil : { jump(source.rowID) }
        })
    }

    init(quote: String, author: String? = nil, fill: Color = Theme.canvas.opacity(0.7), onTap: (() -> Void)? = nil) {
        self.quote = quote
        self.author = author
        self.fill = fill
        self.onTap = onTap
    }

    var body: some View {
        HStack(spacing: 8) {
            Capsule()
                .fill(Theme.ink)
                .frame(width: 3)
                .frame(minHeight: 18)
            VStack(alignment: .leading, spacing: 0) {
                if let author {
                    Text(author)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.primaryText)
                }
                Text(expanded ? quote : LastLine.flatten(quote))
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(expanded ? nil : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { onTap?() }
            .accessibilityAddTraits(onTap == nil ? [] : .isButton)
            Button { expanded.toggle() } label: {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Collapse quote" : "Show full quote")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .background(fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Reply to chosen words (`docs/inbox.md` §4): the message, to select from, and Reply.
struct ChooseQuoteSheet: View {
    let author: String
    let text: String
    let onReply: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editable: String
    @State private var selection: TextSelection?

    init(author: String, text: String, onReply: @escaping (String) -> Void) {
        self.author = author
        self.text = text
        self.onReply = onReply
        _editable = State(initialValue: text)
    }

    private var chosen: String {
        guard let selection, case .selection(let range) = selection.indices, !range.isEmpty,
              range.lowerBound >= editable.startIndex, range.upperBound <= editable.endIndex else { return "" }
        return String(editable[range])
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: $editable, selection: $selection)
                .font(Theme.Typography.message)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12)
                // Selecting only: the words stay as they were.
                .onChange(of: editable) { _, now in if now != text { editable = text } }
                .navigationTitle("Quote from \(author)")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Quote") {
                            onReply(chosen.isEmpty ? text : chosen)
                            dismiss()
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    Text(chosen.isEmpty ? "Select the words to quote, or reply to all of it." : "Replying to the words you selected.")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .padding(12)
                }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #endif
    }
}

#if os(iOS)
/// Select Text: a reply's words, to select any part of and copy. Read-only, so no keyboard comes
/// up and the menu has only what fits (Copy, Look Up, Share).
struct SelectTextSheet: View {
    let author: String
    /// The words as they read: inline Markdown (`**`, backticks, links) gone, lines and lists kept.
    private let words: String

    @Environment(\.dismiss) private var dismiss
    @State private var chosen = ""

    init(author: String, text: String) {
        self.author = author
        words = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            .map { String($0.characters) } ?? text
    }

    var body: some View {
        NavigationStack {
            ReadOnlyText(text: words, chosen: $chosen)
                .navigationTitle("Select Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(chosen.isEmpty ? "Copy All" : "Copy") {
                            Pasteboard.copy(chosen.isEmpty ? words : chosen)
                            dismiss()
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    Text("From \(author). Select any part of it to copy.")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .padding(12)
                }
        }
    }
}

/// Selectable, not editable, text: what's selected comes back in `chosen`.
private struct ReadOnlyText: UIViewRepresentable {
    let text: String
    @Binding var chosen: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        view.text = text
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(chosen: $chosen) }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let chosen: Binding<String>

        init(chosen: Binding<String>) { self.chosen = chosen }

        func textViewDidChangeSelection(_ view: UITextView) {
            let range = view.selectedRange
            chosen.wrappedValue = range.length > 0 ? (view.text as NSString).substring(with: range) : ""
        }
    }
}
#endif

/// Swipe a message left to reply to it (`docs/inbox.md` §4): it follows the finger a little, an
/// arrow shows, and past the mark it lets go into the reply bar with a tick of haptics.
///
/// iPhone and iPad only. There the drag is UIKit's, begun only by a drag to the left: a SwiftUI
/// drag on each reply took the chat's vertical drags too, and the chat stopped scrolling. On the
/// Mac a drag selects words and a sideways scroll scrolls the chat, so neither ever swipes a
/// message: Quote comes from the message's menu, Quote Words…, the selection's Quote or ⇧⌘R.
struct SwipeToReply: ViewModifier {
    let isEnabled: Bool
    let action: () -> Void

    #if os(iOS)
    @State private var offset: CGFloat = 0
    @State private var replies = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let mark: CGFloat = 64
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if isEnabled {
            content
                .offset(x: offset)
                .overlay(alignment: .trailing) {
                    if offset < -12 {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(-offset >= Self.mark ? Theme.primaryText : Theme.tertiaryText)
                            .offset(x: 30 + offset * 0.3)
                            .accessibilityHidden(true)
                    }
                }
                .gesture(SidewaysSwipePan(direction: .left, countsFromTouchDown: true, changed: follow, ended: { translation, _ in release(translation) }, cancelled: { release(0) }))
                .sensoryFeedback(.selection, trigger: replies)
        } else {
            content
        }
        #else
        content
        #endif
    }

    #if os(iOS)
    private func follow(_ translation: CGFloat) {
        offset = max(-Self.mark * 1.3, min(0, translation))
    }

    /// Past the mark it replies; either way the message springs back.
    private func release(_ translation: CGFloat) {
        if -translation >= Self.mark {
            replies += 1
            action()
        }
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.8)) { offset = 0 }
    }
    #endif
}