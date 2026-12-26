import AVFoundation
import HermesKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The composer (`blocks/composer.elyx`, `docs/composer.md`): one floating Liquid Glass panel.
/// Top to bottom, each row only when it has content: the queue, images, the text, then + · Think
/// (the send mode while a turn runs and there's something to send) · Dictate and one tinted
/// button (Talk when empty, Send with content, Stop while a turn runs).
struct ComposerView: View {
    @Bindable var conversation: ConversationModel
    let workspace: BotWorkspace
    var focused: Binding<Bool>
    /// Starts Talk (`docs/voice.md` §4); `nil` where it isn't available.
    var onVoiceMode: (() -> Void)?
    /// Prompt-history completion runs only in the main chat composer (including new chats), never
    /// on helper-steering subpages.
    var allowsPromptHistory = true
    /// Reports when any composer-hosted picker, popover, sheet, alert, or import is active so
    /// composer collapse never unmounts the presenter mid-interaction.
    var onInteractionChange: ((Bool) -> Void)? = nil
    /// Fires on macOS when focus leaves the field because a transient popover or sheet opened.
    var onTransientFocusLoss: (() -> Void)? = nil
    #if DEBUG
    /// `-HERMES_ATTACH` attaches once per launch: removing a launch argument from UserDefaults
    /// doesn't clear it, so a later draft's composer would attach the files again.
    private static var attachedFromLaunch = false
    #endif

    @AppStorage(PreferenceKey.sendWithReturn) private var sendWithReturn = true
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var photoPickerSession = ComposerCollapse.PickerSession()
    @State private var videoSelection: [PhotosPickerItem] = []
    @State private var videoPickerSession = ComposerCollapse.PickerSession()
    @State private var fileImporterSession = ComposerCollapse.PickerSession()
    @State private var cameraSession = ComposerCollapse.PickerSession()
    @State private var modelPickerInteracting = false
    /// Camera access was turned off: the system camera would open black.
    @State private var showsCameraDenied = false
    @State private var dictation = DictationController()
    @State private var showsMicrophoneDenied = false
    /// Voice messages (`docs/voice.md` §2): the recorder, and the finger holding the microphone.
    @State private var recorder = VoiceRecorder()
    @State private var hold = HoldGesture()
    @State private var panelWidth: CGFloat = 360
    /// A press too short to be a message: "Hold to record" shows in the field for a moment.
    @State private var showsHoldHint = false
    @State private var recordingFailure: String?
    @State private var sentVoiceMessages = 0
    @State private var attachError: String?
    @State private var trimQueue: VideoTrimQueue?
    @State private var slashSelection: SlashChoice.ID?
    /// Escape turned the query starting here back into plain text.
    @State private var dismissedQueryStart: Int?
    @State private var showsAllSkills = false
    /// The panel's top, for the room the menu above it has (`ComposerMenuRoom`).
    @State private var composerTop = ComposerTop()
    @State private var pathItems: [PathCompletion] = []
    @State private var field = PillTextController()
    @State private var peek: PillPeek?
    @State private var skillPeek: String?
    /// Draft snapshot dismissed by Escape on macOS; clears as soon as the input text changes.
    @State private var dismissedPromptHistoryDraft: String?
    #if DEBUG
    /// Bumped by the `-HERMES_IME` drive to redraw the composer while a word is composed.
    @State private var imeRedraws = 0
    #endif

    private var roster: BotRoster? {
        conversation.isBotChat ? workspace.roster : nil
    }

    private var isOffline: Bool {
        if let roster { return !roster.isConnected }
        if case .failed = workspace.connection { return true }
        return false
    }

    #if os(iOS)
    /// The chat a share landed in, as `ShareArrival` names it, so the line above the field shows
    /// only in the composer that holds the share.
    private var shareTarget: ShareArrival.Target {
        if let bot = conversation.botName { return .bot(bot) }
        if let key = conversation.stableKey { return .session(key) }
        return .draft
    }
    #endif

    /// The Mac answers but is too loaded to take the Bots yet (`BotRoster.isBusy`): not offline,
    /// as the sidebar says too.
    private var isWaitingOnBusyMac: Bool {
        isOffline && (roster?.isBusy == true || workspace.isBusy)
    }

    private var placeholder: String {
        if showsHoldHint { return String(localized: "Hold to record") }
        // Talk minimised in this chat: what's typed is a turn of the call (`talkMinimised`).
        if let call = TalkCenter.shared.session, call.conversation === conversation, !TalkCenter.shared.isExpanded {
            return String(localized: "Type into the call")
        }
        if isWaitingOnBusyMac { return String(localized: "\(workspace.bot.name) is busy") }
        if let target = conversation.helperSteerTarget { return String(localized: "Note for helper \(target.number)") }
        // Sending answers the question on show (`docs/quick-actions.md` §1).
        switch conversation.composerRoute {
        case .answer: return String(localized: "Answer \(conversation.askerName)")
        // A card of several questions: the step on show (`composerAnswerStep`).
        case .answerStep(let number, let count, _): return String(localized: "Answer question \(number) of \(count)")
        default: break
        }
        if let roster, let name = conversation.botName {
            let title = roster.bot(named: name)?.title ?? name
            return String(localized: "Message \(title)")
        }
        // A chat being opened is a reply from the start, while its messages load.
        let isNew = conversation.isEmpty && conversation.sessionID == nil
        // Name the profile, not the product: the face alone is a guess, and a chat can be started
        // in any profile (`ProfileRows.profileName` falls back to the gateway's own).
        let profile = ProfileRows.profileName(conversation.chatProfile, home: workspace.bot.profileName)
        return isNew
            ? String(localized: "Ask \(profile) anything")
            : String(localized: "Reply to \(profile)")
    }

    private var hint: String? {
        // The gateway's Mac is overloaded: everything works, slowly. Not "Offline".
        let busy = workspace.isBusy ? String(localized: "Mac is busy…") : nil
        // The access gateway wants a sign-in again: the banner above offers it (`chatAccessExpired`).
        if workspace.accessRefusal?.isSignIn == true {
            return String(localized: "Sign-in needed")
        }
        if let roster {
            switch roster.state {
            case .online: return busy
            // A busy Mac is in the placeholder already.
            case .connecting, .idle:
                if roster.isStartingHermes { return String(localized: "Starting Hermes…") }
                return isWaitingOnBusyMac ? String(localized: "Connecting…") : busy ?? String(localized: "Connecting…")
            case .signInRequired: return String(localized: "Sign-in needed")
            // Offline is no reason not to write: what's sent waits for the Mac (`docs/chat.md` §4).
            case .failed: return String(localized: "Offline · messages wait for \(workspace.bot.name)")
            }
        }
        switch workspace.connection {
        case .connecting: return busy ?? String(localized: "Connecting…")
        case .failed: return String(localized: "Offline · messages wait for \(workspace.bot.name)")
        default: return busy
        }
    }

    private var hasActivePresentation: Bool {
        photoPickerSession.isPresented
            || videoPickerSession.isPresented
            || fileImporterSession.isPresented
            || cameraSession.isPresented
            || showsCameraDenied
            || trimQueue?.isActive == true
            || attachError != nil
            || recordingFailure != nil
            || showsMicrophoneDenied
            || peek != nil
            || skillPeek != nil
            || modelPickerInteracting
    }

    private func syncInteraction(_ overrideActive: Bool? = nil) {
        onInteractionChange?(overrideActive ?? hasActivePresentation)
    }

    private var suppressesComposerFocus: Bool {
        #if os(macOS)
        !MacComposerFocusGate.allowsComposerFocusRequest(quoteEditActive: conversation.quoteEdit != nil)
        #else
        false
        #endif
    }

    private func focusComposer() {
        guard !suppressesComposerFocus else { return }
        focused.wrappedValue = true
    }

    private func composerContent(sections: [SlashMenu.Section]) -> some View {
        VStack(spacing: 8) {
            if !sections.isEmpty {
                SlashMenu(
                    sections: sections,
                    selection: slashSelection ?? sections.first?.choices.first?.id,
                    showsKeyHints: showsKeyHints,
                    hiddenSkillCount: hiddenSkillCount,
                    composerTop: composerTop,
                    onChoose: choose,
                    onShowAllSkills: { showsAllSkills = true }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .bottom)).animation(Theme.snappy))
            } else {
                #if os(iOS)
                if let suggestion = promptHistorySuggestion(sections: sections) {
                    PromptHistorySuggestionBar(suggestion: suggestion) {
                        acceptPromptHistorySuggestion(sections: sections)
                    }
                    .transition(.opacity.animation(reduceMotion ? nil : Theme.snappy))
                }
                #endif
            }
            panel
                #if os(iOS)
                .modifier(PhoneModelPickerAnchor(
                    conversation: conversation,
                    workspace: workspace,
                    focused: focused,
                    onInteractionChange: { active in
                        modelPickerInteracting = active
                        syncInteraction(active || hasActivePresentation)
                    }
                ))
                #endif
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { composerTop.update($0) }
        }
        #if os(macOS)
        .modifier(QuoteCommentEditor(conversation: conversation, atSelection: false))
        #endif
        .background { libraryPickers }
        .fileImporter(isPresented: $fileImporterSession.isPresented, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard let originID = fileImporterSession.consume(itemCount: urls.count, activeConversationID: conversation.id) else { return }
                startFileImport(urls, forSession: originID)
            case .failure(let error):
                // The picker couldn't hand the file over: said, never dropped (`docs/composer.md` §2).
                guard fileImporterSession.consumeFailure(activeConversationID: conversation.id) else { return }
                if (error as? CocoaError)?.code != .userCancelled {
                    attachError = String(localized: "What you picked couldn't be opened. Try picking it again.")
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $cameraSession.isPresented) {
            CameraPicker { image in
                guard let originID = cameraSession.consume(itemCount: 1, activeConversationID: conversation.id) else { return }
                startCameraImport(image, forSession: originID)
            }
            .ignoresSafeArea()
        }
        #endif
        .onChange(of: hasActivePresentation, initial: true) { _, active in
            onInteractionChange?(active)
        }
        .onDisappear {
            onInteractionChange?(false)
        }
    }

    var body: some View {
        // Matched once per update: it walks every skill and command.
        let sections = slashSections
        composerContent(sections: sections)
        // The words land at the caret as they're heard, the newest lighter (`docs/voice.md` §5).
        .onChange(of: dictation.transcript) {
            guard dictation.isActive else { return }
            field.updateDictation(settled: dictation.finalized, volatile: dictation.volatile)
        }
        .onChange(of: dictation.state) { _, state in
            if state == .denied { showsMicrophoneDenied = true }
        }
        // The Bot's face listens while the person dictates (`docs/bot-faces.md` §5.1).
        .onChange(of: dictation.isActive) { _, active in conversation.isDictating = active }
        .onChange(of: recorder.isActive) { _, active in conversation.isRecordingVoice = active }
        .alert("Can't Attach", isPresented: Binding(get: { attachError != nil }, set: { if !$0 { attachError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachError ?? "")
        }
        .sheet(
            isPresented: Binding(
                get: { trimQueue?.isActive == true },
                set: { presented in
                    if !presented { cancelAllPendingTrims() }
                }
            ),
            onDismiss: { cancelAllPendingTrims() }
        ) {
            if let queue = trimQueue, let item = queue.current {
                VideoTrimSheet(
                    item: item,
                    positionLabel: queue.positionLabel,
                    onAttach: { file in
                        completeCurrentTrim(file: file, forSession: queue.sessionID)
                    },
                    onSkip: {
                        skipCurrentTrim()
                    }
                )
                .id(item.id)
            }
        }
        .alert("Can't Send the Voice Message", isPresented: Binding(get: { recordingFailure != nil }, set: { if !$0 { recordingFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(recordingFailure ?? "")
        }
        .sensoryFeedback(.success, trigger: sentVoiceMessages)
        .onChange(of: recorder.phase) { _, phase in
            // Locked, in Review or gone: the finger no longer drives the recording.
            if phase != .preparing, phase != .holding { hold.reset() }
        }
        .onChange(of: recorder.failure) { _, failure in
            if let failure { recordingFailure = failure }
        }
        // `docs/setup.md` §4.15: the way to the setting on every platform.
        .alert("Microphone is off for Hermes", isPresented: $showsMicrophoneDenied) {
            Button("Open Settings") { DeviceSetup.openSettings(.microphone) }
            Button("OK", role: .cancel) {}
        } message: {
            Text("\(DeviceSetup.settingsPath(for: .microphone)) Until then you can't dictate or send voice messages; you can keep typing.")
        }
        #if os(iOS)
        .alert("Camera is off for Hermes", isPresented: $showsCameraDenied) {
            Button("Open Settings") { DeviceSetup.openSettings(.camera) }
            Button("OK", role: .cancel) {}
        } message: {
            Text("\(DeviceSetup.settingsPath(for: .camera)) You can still pick photos from your library.")
        }
        #endif
        // The composer changes height in one step and what comes into it fades in (an eased
        // height would slide the field under a row still fading in); the chat above eases to
        // its new end.
        // Until the catalog is in: asked again when the chat's connection comes up, and when the
        // menu opens (a first ask before the socket was there would otherwise be the only one).
        .task(id: CatalogTrigger(usesGateway: conversation.usesGateway, connected: (roster ?? workspace.roster)?.isConnected == true)) {
            conversation.loadSlashCatalog()
        }
        // On-demand prompt-history load (60s coalesced, never per-keystroke). Switching profile or
        // disconnecting immediately activates/clears the active scope so late responses are dropped.
        .task(id: PromptHistoryLoadTrigger(allows: allowsPromptHistory, focused: focused.wrappedValue, scope: conversation.promptHistoryScope)) {
            guard allowsPromptHistory else { return }
            guard let scope = conversation.promptHistoryScope,
                  let historyRoster = conversation.gatewayRosterForPromptHistory else {
                workspace.promptHistory.activate(scope: nil)
                return
            }
            workspace.promptHistory.activate(scope: scope)
            if focused.wrappedValue {
                workspace.promptHistory.loadIfNeeded(scope: scope, roster: historyRoster)
            }
        }
        .onChange(of: sections.isEmpty) { _, closed in
            if !closed { conversation.loadSlashCatalog() }
        }
        // The voice-message transcriber, ready before the first hold if its model is here.
        .task { await VoiceRecorder.prewarm() }
        #if DEBUG
        // `-HERMES_TYPE <text>` types into the composer as a person would, `-HERMES_TYPE_AFTER
        // <seconds>` after it appears (8): the "/" and "@" menus with the keyboard up, no taps.
        // Once per launch (`LaunchFlags`): a composer rebuilt (another chat, rotating to the split
        // layout) doesn't type it again. It's taken after the wait, by a composer still showing.
        .task {
            guard UserDefaults.standard.string(forKey: "HERMES_TYPE")?.isEmpty == false else { return }
            let delay = UserDefaults.standard.string(forKey: "HERMES_TYPE_AFTER").flatMap(Double.init) ?? 8
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let text = LaunchFlags.take("HERMES_TYPE") else { return }
            // Focused as a tap focuses it: the field's own focus alone was undone by the next
            // update, which put the keyboard straight back down.
            focused.wrappedValue = true
            try? await Task.sleep(for: .milliseconds(300))
            field.typeForTesting(text)
        }
        // `-HERMES_IME <script>` composes words as an input method does, `-HERMES_IME_AFTER
        // <seconds>` after the composer appears (8), redrawing it after every letter, and writes
        // the field after each step to `-HERMES_IME_LOG <path>` (docs/development.md). Once per
        // launch, as `-HERMES_TYPE`.
        .task {
            guard UserDefaults.standard.string(forKey: "HERMES_IME")?.isEmpty == false else { return }
            let delay = UserDefaults.standard.string(forKey: "HERMES_IME_AFTER").flatMap(Double.init) ?? 8
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let script = LaunchFlags.take("HERMES_IME") else { return }
            focused.wrappedValue = true
            try? await Task.sleep(for: .milliseconds(300))
            let log = await field.composeForTesting(script) {
                imeRedraws += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
            log.forEach { print($0) }
            if let path = UserDefaults.standard.string(forKey: "HERMES_IME_LOG") {
                try? (log.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            }
        }
        // `-HERMES_ATTACH <path>|<path>` attaches those files to the new chat once it's connected,
        // through the picker's own path, never the clipboard (docs/development.md).
        .task(id: conversation.id) {
            guard !Self.attachedFromLaunch, conversation === workspace.draft,
                  let paths = UserDefaults.standard.string(forKey: "HERMES_ATTACH"), !paths.isEmpty else { return }
            // Connected first, as a person would be: until then a chat can only take text files.
            for _ in 0..<40 where workspace.roster?.isConnected == false {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled, !Self.attachedFromLaunch else { return }
            Self.attachedFromLaunch = true
            await attachFiles(paths.split(separator: "|").map { URL(filePath: String($0)) })
        }
        #endif
        .task(id: pathToken) {
            guard let token = pathToken else {
                pathItems = []
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            pathItems = await conversation.completePath(token)
        }
        .onChange(of: conversation.editing?.id) { _, id in
            if id != nil { focusComposer() }
        }
        .onChange(of: conversation.editingQueued?.original.id) { _, id in
            if id != nil { focusComposer() }
        }
        .onChange(of: conversation.replyingTo.passages.last?.id) { _, id in
            if id != nil { focusComposer() }
        }
        #if os(macOS)
        // Quote Selection puts the cursor here every time, the same words quoted again too —
        // unless its comment editor is up: that popover takes the keys (`QuoteCommentEditor`).
        .modifier(QuoteEditorFocus(conversation: conversation, focused: focused))
        #endif
        .onChange(of: conversation.draft) { _, newDraft in
            peek = nil
            if dismissedPromptHistoryDraft != newDraft {
                dismissedPromptHistoryDraft = nil
            }
        }
        .onChange(of: conversation.promptHistoryScope) {
            dismissedPromptHistoryDraft = nil
        }
        #if os(iOS)
        .onChange(of: conversation.draft.isEmpty && conversation.attachments.isEmpty && conversation.files.isEmpty) { _, isEmpty in
            // The share in the composer went (sent, or cleared by hand): its line goes and the
            // next share waiting in the inbox can land (`docs/share.md` §4).
            if isEmpty, app.share.holdsShare { app.share.composerCleared() }
        }
        #endif
        .onChange(of: conversation.id) {
            // Another chat in the same composer: the last one's menus, previews and dictation go.
            if dictation.isActive { dictation.cancel() }
            if recorder.isActive { recorder.cancel() }
            conversation.isDictating = false
            conversation.isRecordingVoice = false
            slashSelection = nil
            dismissedQueryStart = nil
            showsAllSkills = false
            pathItems = []
            peek = nil
            skillPeek = nil
            dismissedPromptHistoryDraft = nil
            attachError = nil
            photoPickerSession.reset()
            videoPickerSession.reset()
            fileImporterSession.reset()
            cameraSession.reset()
            showsCameraDenied = false
            modelPickerInteracting = false
            photoSelection = []
            videoSelection = []
            cancelAllPendingTrims()
            onInteractionChange?(false)
        }
        .onChange(of: field.query) { _, query in
            slashSelection = nil
            if query?.range.location != dismissedQueryStart { dismissedQueryStart = nil }
            if query?.trigger != "/" { showsAllSkills = false }
        }
        .onChange(of: sections.isEmpty, initial: true) { _, isEmpty in
            field.showsCapsule = !isEmpty && activeQuery != nil
        }
        .onChange(of: activeQuery) { _, query in
            field.showsCapsule = !sections.isEmpty && query != nil
        }
    }

    /// The pills' Bots, skills and files.
    private var referenceContext: ReferenceContext {
        ReferenceContext(workspace: workspace, catalog: conversation.slashCatalog)
    }


    private var panel: some View {
        #if DEBUG
        let _ = imeRedraws
        #endif
        return VStack(alignment: .leading, spacing: 0) {
            if !conversation.queue.isEmpty || !conversation.gatewayQueued.isEmpty {
                QueueTray(conversation: conversation)
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .transition(Self.rowAppears)
            }
            if let editing = conversation.editingQueued {
                ComposerStrip(
                    symbol: "pencil",
                    text: String(localized: "Editing queued message \(conversation.gatewayQueued.count + editing.index + 1) · Send puts it back"),
                    closeLabel: "Stop editing",
                    onClose: { conversation.cancelEditingQueued() }
                )
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .transition(Self.rowAppears)
            }
            if let target = conversation.helperSteerTarget {
                // Steering one helper (`helperSteer`): Send goes to it, not to Hermes.
                ComposerStrip(
                    symbol: "arrow.turn.up.right",
                    text: String(localized: "To helper \(target.number) · it reads this after its current step"),
                    closeLabel: "Stop steering",
                    onClose: { conversation.helperSteerTarget = nil }
                )
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .transition(Self.rowAppears)
            }
            if !conversation.replyingTo.isEmpty {
                // Reply with quotes (`replyBar`, `replyQuotes`, `docs/inbox.md` §4).
                ReplyBar(
                    draft: conversation.replyingTo,
                    capped: true,
                    collapsed: quotesCollapsed,
                    onExpand: { focused.wrappedValue = false },
                    onEdit: { conversation.quoteEdit = .init(passage: $0, isNew: false) },
                    onRemove: { conversation.removeQuote($0) }
                )
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .transition(Self.rowAppears)
            }
            if conversation.editing != nil {
                ComposerStrip(symbol: "pencil", text: String(localized: "Editing · goes in a new chat; this one stays"), closeLabel: "Stop editing") {
                    conversation.cancelEditing()
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .transition(Self.rowAppears)
            }
            if conversation.hasUndoneMessage {
                // After Undo (`composerEditing`): the undone turn's message, back to edit.
                ComposerStrip(symbol: "arrow.uturn.backward", text: String(localized: "Undone · your message is back to edit"), closeLabel: "Discard the message") {
                    conversation.dismissUndoneMessage()
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .transition(Self.rowAppears)
            }
            if let strip = conversation.composerNotAnswerStrip {
                // Send won't answer the question on show: where the words go, read before the field.
                ComposerStrip(symbol: strip.symbol, text: strip.text)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(strip.spoken)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .transition(Self.rowAppears)
            }
            #if os(iOS)
            if let landed = app.share.landed, landed.target == shareTarget {
                // What the composer holds from a share, and why it isn't going where the share
                // sheet was told (`docs/share.md` §6). No ✕: it goes once the message is sent or
                // the composer is emptied. While the share is still in the inbox there is no line
                // here: the banner under the top bar says it is waiting.
                ComposerStrip(symbol: "square.and.arrow.down", text: landed.notice.isEmpty ? landed.summary : "\(landed.summary)\n\(landed.notice)")
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .transition(Self.rowAppears)
            }
            #endif
            if !conversation.attachments.isEmpty {
                AttachmentStrip(attachments: $conversation.attachments)
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .transition(Self.rowAppears)
            }
            if !conversation.skills.isEmpty {
                // The tray (`composerSkills`): skills apply to the whole message, up to five.
                FlowLayout(spacing: 6) {
                    ForEach(conversation.skills, id: \.self) { skill in
                        skillChip(skill)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .transition(Self.rowAppears)
            }
            if !conversation.files.isEmpty {
                FileChips(files: $conversation.files)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .transition(Self.rowAppears)
            }
            if recorder.phase == .locked {
                RecorderLockedPanel(recorder: recorder, onDelete: deleteRecording, onPause: pauseRecording, onSend: sendRecording)
                    .padding(EdgeInsets(top: 12, leading: 10, bottom: 10, trailing: 10))
                    .transition(.opacity.animation(reduceMotion ? nil : Theme.snappy))
            } else if recorder.phase == .review {
                RecorderReviewPanel(recorder: recorder, onDelete: deleteRecording, onResume: resumeRecording, onSend: sendRecording)
                    .padding(EdgeInsets(top: 12, leading: 10, bottom: 10, trailing: 10))
                    .transition(.opacity.animation(reduceMotion ? nil : Theme.snappy))
            } else {
                if isHoldingToRecord {
                    // Holding (`recorder`): the words as they're heard, where the text was.
                    RecorderWords(settled: recorder.settled, volatile: recorder.volatile, placeholder: String(localized: "Listening…"))
                        .lineLimit(2)
                        .padding(EdgeInsets(top: 14, leading: 26, bottom: 6, trailing: 26))
                        .transition(.opacity)
                } else {
                    PillTextView(
                        text: $conversation.draft,
                        references: $conversation.draftReferences,
                        command: $conversation.draftCommand,
                        isFocused: focused,
                        placeholder: placeholder,
                        controller: field,
                        context: referenceContext,
                        maxHeight: 260,
                        menuOpen: !slashSections.isEmpty,
                        sendWithReturn: sendWithReturn,
                        ghostSuggestion: macGhostSuggestion,
                        onKey: handleKey,
                        onPeek: { peek = $0 },
                        onPasteImages: pasteImages,
                        onPasteFiles: { urls in await attachFiles(urls) },
                        onTransientFocusLoss: onTransientFocusLoss,
                        suppressesFocus: suppressesComposerFocus
                    )
                    .padding(.horizontal, 18)
                    .padding(.top, 15)
                    .padding(.bottom, conversation.draftCommand == nil ? 8 : 4)
                    .popover(item: $peek, attachmentAnchor: .rect(.rect(peek?.rect ?? .zero))) { peek in
                        ReferencePreviewCard(item: peek.item, onRemove: {
                            if case .reference(let reference) = peek.item { field.remove(reference) }
                        }, onDismiss: { self.peek = nil })
                        .environment(\.references, referenceContext)
                        .presentationCompactAdaptation(.popover)
                    }

                    if let command = conversation.draftCommand {
                        // One line under the field while a command waits for its argument.
                        Text(CommandMode.hint(SlashCommands.info(command)))
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryText)
                            .padding(.horizontal, 18)
                            .padding(.bottom, 8)
                            .transition(.opacity)
                    }
                }
                if showsChipRow {
                    // From AX1 in a compact width (`chipRow` in `composerTypeAX1`): the chips on
                    // their own row, scrolling sideways, so they never truncate (docs/composer.md §1).
                    ScrollView(.horizontal) {
                        HStack(spacing: ComposerSizing.chipRowSpacing) {
                            chips(inRow: true)
                        }
                        .padding(.horizontal, 10)
                    }
                    .scrollIndicators(.hidden)
                    // The capsules' strokes and shadows may reach above and below the row, but a
                    // chip scrolled sideways stops at the panel's edges: the glass doesn't clip.
                    .scrollClipDisabled()
                    .mask { Rectangle().padding(.vertical, -12) }
                    .padding(.bottom, 6)
                    .transition(.opacity.animation(reduceMotion ? nil : Theme.snappy))
                }
                // The controls stay put while the finger holds the microphone: it keeps its press.
                Group {
                    if dictation.isActive {
                        DictationRow(dictation: dictation, onCancel: cancelDictation, onDone: finishDictation, onLanguage: restartDictation)
                            .transition(.opacity.animation(reduceMotion ? nil : Theme.snappy))
                    } else if let failure = dictation.failure {
                        DictationFailureRow(message: failure, onRetry: startDictation, onDismiss: dictation.dismissFailure)
                            .transition(.opacity.animation(reduceMotion ? nil : Theme.snappy))
                    } else {
                        controls
                            .transition(.opacity.animation(reduceMotion ? nil : Theme.snappy))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .environment(\.composerSizing, sizing)
        .glassEffect(.regular, in: .rect(cornerRadius: sizing.cornerRadius))
        .contentShape(RoundedRectangle(cornerRadius: sizing.cornerRadius, style: .continuous))
        .onTapGesture { if !recorder.isActive { focusComposer() } }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { panelWidth = $0 }
    }

    /// Short on room for the reply bar's quotes (`replyQuotesCapped`): an iPhone with the keyboard
    /// up or the largest text sizes. The list stops at 120 pt and scrolls, so the field stays on
    /// screen. The iPad's and the Mac's composers have room for all three.
    private var quotesCapped: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact && (focused.wrappedValue || dynamicTypeSize.isAccessibilitySize)
        #else
        false
        #endif
    }

    /// iPhone landscape with the keyboard up (`replyQuotesCollapsed`): only the bar's head shows.
    private var quotesCollapsed: Bool {
        #if os(iOS)
        verticalSizeClass == .compact && focused.wrappedValue
        #else
        false
        #endif
    }

    /// The buttons, chips and corners at this text size; the Mac keeps Large's.
    private var sizing: ComposerSizing {
        #if os(iOS)
        ComposerSizing(dynamicTypeSize)
        #else
        .large
        #endif
    }

    /// From AX1 a compact width puts the chips on their own row, when one shows and the controls
    /// row is there to go with it (not while dictating or holding to record).
    private var showsChipRow: Bool {
        #if os(iOS)
        guard sizing.usesChipRow(isCompactWidth: horizontalSizeClass == .compact) else { return false }
        #else
        guard sizing.usesChipRow(isCompactWidth: false) else { return false }
        #endif
        guard !isHoldingToRecord, !dictation.isActive, dictation.failure == nil else { return false }
        return !collapsesChipSlot || conversation.showsTaskChip
    }

    /// The finger is on the microphone and a voice message is recording.
    private var isHoldingToRecord: Bool {
        hold.isHolding && (recorder.phase == .preparing || recorder.phase == .holding)
    }

    /// A Bot Chat has no Think, and neither has the answer composer (`composerAnswer`): Send
    /// answers the question, so there's no turn to think about.
    private var collapsesChipSlot: Bool { (conversation.isBotChat || answersQuestion) && !showsModeChip }

    /// Send answers the question on show, not a new message.
    private var answersQuestion: Bool {
        conversation.composerRoute.answers
    }

    /// While a turn runs and there's something to send, the send mode appears beside the model
    /// chip, which keeps only its glyph: the model and reasoning apply to the next turn anyway. Not
    /// while Send answers a question: there's no mode to pick.
    /// A turn that can't take a note shows Send Next alone: what's typed waits in Up Next.
    private var showsModeChip: Bool {
        (conversation.canSendFollowUp || conversation.canQueue || conversation.editingQueued != nil) && !dictation.isActive
            && !answersQuestion && conversation.composerRoute != .command
    }

    /// A row coming into the composer or the bar (the queue, a strip, attachments, a card): it
    /// fades in as its room opens.
    static let rowAppears = AnyTransition.opacity.animation(.easeOut(duration: 0.22))


    /// The model-and-reasoning chip, the send mode, the process chip and the project chip: in the
    /// controls row, or from AX1 in a compact width on their own row (`inRow`), where none
    /// truncates and the project chip stays beside the send mode (`composerTypeAX5Busy`).
    @ViewBuilder private func chips(inRow: Bool) -> some View {
        let spacing = inRow ? ComposerSizing.chipRowSpacing : ComposerSizing.controlSpacing
        HStack(spacing: spacing) {
            // While a turn runs the model chip keeps only its signal and the send mode appears
            // beside it (`docs/follow-ups.md` §2).
            if !conversation.isBotChat, !answersQuestion {
                ComposerModelChip(conversation: conversation, workspace: workspace, isCondensed: showsModeChip)
            }
            if showsModeChip {
                FollowUpModeChip(conversation: conversation, focused: focused)
                    .transition(.opacity.animation(.smooth(duration: 0.2)))
                    // The first time the person types while Hermes works (`SteerTip.typedWhileWorking`).
                    .hermesTip(SteerTip(), arrowEdge: .bottom)
            }
        }
        // A Bot Chat and the answer composer have no model chip: the slot takes no room until the
        // send mode shows in it, so what follows (the process chip) sits next to +.
        .frame(width: collapsesChipSlot ? 0 : nil, alignment: .leading)
        .padding(.trailing, collapsesChipSlot ? -spacing : 0)
        .animation(.smooth(duration: 0.2), value: collapsesChipSlot)
        .animation(.smooth(duration: 0.2), value: showsModeChip)
        .composerChip()
        // This chat's tasks shrink first so the trailing buttons keep their space.
        ProcessChipView(conversation: conversation)
            .id(conversation.id)
            .composerChip()
            .accessibilityShowsLargeContentViewer()
            .layoutPriority(-1)
            .fixedSize(horizontal: inRow, vertical: false)
    }

    private var controls: some View {
        HStack(spacing: ComposerSizing.controlSpacing) {
            if isHoldingToRecord {
                RecorderHoldBar(recorder: recorder, hold: hold)
                    .transition(.opacity)
            } else {
                attachMenu
                if !showsChipRow {
                    chips(inRow: false)
                }
                Spacer(minLength: 4)
                if let status = hint {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(Theme.tertiaryText)
                        .lineLimit(1)
                        .chipTypeSize()
                }
            }
            // Tap to dictate (on the device: it works offline, `docs/voice.md` §5); hold to
            // record a voice message (§2).
            MicButton(
                recorder: recorder,
                hold: hold,
                cancelDistance: panelWidth / 2,
                onDictate: startDictation,
                onRecord: startRecording,
                onSend: sendRecording,
                onCancel: deleteRecording,
                onLock: { recorder.lock() }
            )
            TrailingButton(conversation: conversation, isOffline: isOffline, onVoiceMode: onVoiceMode)
                .opacity(isHoldingToRecord ? 0 : 1)
                .allowsHitTesting(!isHoldingToRecord)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.3), value: conversation.showsTaskChip)
    }

    // MARK: Slash menu

    private var showsKeyHints: Bool {
        #if os(macOS)
        true
        #else
        UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    /// The token being typed after `/` or `@`, unless Escape turned it back into text.
    private var activeQuery: ComposerQuery? {
        guard !dictation.isActive, let query = field.query, query.range.location != dismissedQueryStart else { return nil }
        return query
    }

    private var slashQuery: SlashQuery? {
        guard !dictation.isActive else { return nil }
        if let command = conversation.draftCommand {
            // `/model`'s values while it waits for its argument (`slashMenuArgs`).
            let info = SlashCommands.info(command)
            return info.takesOptions ? .values(command: info.name, query: conversation.draft.trimmingCharacters(in: .whitespaces)) : nil
        }
        guard let query = activeQuery, query.trigger == "/" else { return nil }
        return .names(query.text)
    }

    /// Commands only start an otherwise empty message: none with skills, pills or other text.
    private var offersCommands: Bool {
        guard let query = field.query else { return false }
        return conversation.skills.isEmpty && conversation.draftReferences.isEmpty && conversation.attachments.isEmpty && conversation.files.isEmpty
            && conversation.draft.utf16.count == query.range.length
    }

    private var hiddenSkillCount: Int {
        guard case .names("")? = slashQuery, !showsAllSkills, let catalog = conversation.slashCatalog else { return 0 }
        return max(0, catalog.skills.count - 3)
    }

    /// The `@word` being typed, for gateway path completion (`complete.path`).
    private var pathToken: String? {
        guard conversation.usesGateway, let query = activeQuery, query.trigger == "@" else { return nil }
        return "@" + query.text
    }

    /// Bots matching the `@word` (`composerMention`).
    private var mentionedBots: [BotProfile] {
        guard let roster = workspace.roster, let query = activeQuery, query.trigger == "@" else { return [] }
        return MentionSuggestions.matches(query.text.lowercased(), roster: roster, excluding: conversation.botName)
    }

    private var slashSections: [SlashMenu.Section] {
        if slashQuery == nil, let query = activeQuery, query.trigger == "@" {
            var sections: [SlashMenu.Section] = []
            if let roster = workspace.roster {
                let bots = mentionedBots
                if !bots.isEmpty {
                    sections.append(.init(title: String(localized: "Bots"), choices: bots.map { .bot($0, roster.appearance(for: $0)) }))
                }
            }
            let handles = Set(mentionedBots.flatMap { ReferenceContext.handles(of: $0) })
            // Profiles come back from `complete.path` too; the Bots section already has them.
            let paths = pathItems.filter { !($0.text.hasPrefix("@") && !$0.text.contains(":") && handles.contains(String($0.text.dropFirst()).lowercased())) }
            if !paths.isEmpty {
                sections.append(.init(title: String(localized: "Files on \(workspace.bot.name)"), choices: paths.map { .path($0) }))
            }
            return sections
        }
        guard let query = slashQuery, let catalog = conversation.slashCatalog else { return [] }
        switch query {
        case .values(let command, let text):
            let values = catalog.values(for: command, workspace: workspace, conversation: conversation, query: text)
            guard !values.isEmpty else { return [] }
            let title = command == "model" ? String(localized: "/model · choose a model") : String(localized: "/\(command) · choose a level")
            return [SlashMenu.Section(title: title, choices: values.map { .value(command: command, $0) })]
        case .names(let text):
            var found = catalog.matches(text, includeSkills: conversation.usesGateway && conversation.skills.count < MessageParts.maxSkills)
            if !offersCommands { found.commands = [] }
            if text.isEmpty {
                var sections: [SlashMenu.Section] = []
                if !found.skills.isEmpty {
                    let shown = showsAllSkills ? found.skills : Array(found.skills.prefix(3))
                    sections.append(.init(title: String(localized: "Skills · \(found.skills.count)"), choices: shown.map { .entry($0) }))
                }
                for group in SlashCommandInfo.Group.allCases {
                    let commands = found.commands.filter { $0.group == group }
                    if !commands.isEmpty {
                        sections.append(.init(title: String(localized: String.LocalizationValue(group.title)), choices: commands.map { .entry($0) }))
                    }
                }
                return sections
            }
            let all = (found.skills + found.commands).prefix(12).map { SlashChoice.entry($0) }
            return all.isEmpty ? [] : [.init(title: String(localized: "Matches for “/\(text)”"), choices: Array(all))]
        }
    }

    private var slashChoices: [SlashChoice] {
        slashSections.flatMap(\.choices)
    }

    private var selectedSlashChoice: SlashChoice? {
        let choices = slashChoices
        guard !choices.isEmpty else { return nil }
        return choices.first { $0.id == slashSelection } ?? choices.first
    }

    private func moveSlashSelection(_ step: Int) -> KeyPress.Result {
        let choices = slashChoices
        guard !choices.isEmpty else { return .ignored }
        let current = choices.firstIndex { $0.id == slashSelection } ?? 0
        let next = min(max(0, current + step), choices.count - 1)
        slashSelection = choices[next].id
        return .handled
    }

    /// Tab: a command waits for its argument; a command without one is completed, not run;
    /// anything else is chosen.
    private func completeSlashSelection() -> KeyPress.Result {
        guard let choice = selectedSlashChoice else { return .ignored }
        switch choice {
        case .entry(let entry) where entry.kind == .command:
            let info = entry.info ?? SlashCommands.info(entry.name)
            if CommandMode.takesArgument(info) {
                choose(choice)
            } else {
                field.replaceQuery(with: "/\(entry.name)")
            }
        default:
            choose(choice)
        }
        return .handled
    }

    private func choose(_ choice: SlashChoice) {
        switch choice {
        case .entry(let entry) where entry.kind == .skill:
            // The skill goes to the tray; its "/name" leaves the field.
            if !conversation.skills.contains(entry.name), conversation.skills.count < MessageParts.maxSkills {
                conversation.skills.append(entry.name)
            }
            field.replaceQuery(with: "")
            focusComposer()
        case .entry(let entry) where entry.unavailable != nil:
            // It says why on its row; nothing to run.
            return
        case .entry(let entry):
            let info = entry.info ?? SlashCommands.info(entry.name)
            if CommandMode.takesArgument(info) {
                // Command mode (`composerCommand`): the pill starts the field.
                if conversation.beginCommand(info.name) {
                    focusComposer()
                }
            } else {
                conversation.runCommand(entry.name, argument: nil)
            }
        case .value(let command, let value):
            conversation.runCommand(command, argument: value.value)
        case .path(let item):
            if !item.isFolder, let reference = MessageReference(plainText: item.text) {
                field.insert(reference)
            } else {
                // A folder stays open for the next part of the path; `@diff` and the like are text.
                field.replaceQuery(with: item.text + (item.isFolder || item.text.hasSuffix(":") ? "" : " "))
            }
            focusComposer()
        case .bot(let bot, _):
            field.insert(MessageReference(kind: .bot, value: bot.mentionTag))
            focusComposer()
        }
        slashSelection = nil
    }

    /// A skill in the tray: long-press (hover on the Mac) previews it with Remove and Show Skill.
    private func skillChip(_ skill: String) -> some View {
        SkillChip(name: skill) { conversation.skills.removeAll { $0 == skill } }
            .onLongPressGesture(minimumDuration: 0.35) { skillPeek = skill }
            #if os(macOS)
            .onHover { inside in if inside { skillPeek = skill } }
            #endif
            .popover(isPresented: Binding(get: { skillPeek == skill }, set: { if !$0 { skillPeek = nil } })) {
                ReferencePreviewCard(item: .skill(skill), onRemove: { conversation.skills.removeAll { $0 == skill } }, onDismiss: { skillPeek = nil })
                    .environment(\.references, referenceContext)
                    .presentationCompactAdaptation(.popover)
            }
    }

    private func pasteImages(_ images: [PlatformImage]) {
        guard conversation.supportsImages else {
            attachError = String(localized: "This chat can't send pictures without a connected Hermes server.")
            return
        }
        Task {
            for image in images {
                // Encoded off the main thread: a full-size photo took a noticeable moment.
                #if os(iOS)
                guard let data = await Task.detached(priority: .userInitiated, operation: { image.pngData() }).value else { continue }
                #else
                guard let data = image.tiffRepresentation else { continue }
                #endif
                if let attachment = await ImageAttachment.make(from: data) {
                    conversation.attachments.append(attachment)
                }
            }
        }
    }

    // MARK: Files

    private var libraryPickers: some View {
        // Separate stable presenter views keep each filter fixed so PhotosUI never reuses a
        // stale configuration across photo and video picks.
        ZStack {
            Color.clear
                .allowsHitTesting(false)
                .photosPicker(
                    isPresented: $photoPickerSession.isPresented,
                    selection: $photoSelection,
                    maxSelectionCount: 4,
                    matching: .images,
                    preferredItemEncoding: .current
                )
            Color.clear
                .allowsHitTesting(false)
                .photosPicker(
                    isPresented: $videoPickerSession.isPresented,
                    selection: $videoSelection,
                    maxSelectionCount: 4,
                    matching: .videos,
                    preferredItemEncoding: .current
                )
        }
        .onChange(of: photoSelection) { _, items in
            guard !items.isEmpty else { return }
            photoSelection = []
            guard let originID = photoPickerSession.consume(itemCount: items.count, activeConversationID: conversation.id) else { return }
            startPhotoImport(items, forSession: originID)
        }
        .onChange(of: videoSelection) { _, items in
            guard !items.isEmpty else { return }
            videoSelection = []
            guard let originID = videoPickerSession.consume(itemCount: items.count, activeConversationID: conversation.id) else { return }
            startVideoImport(items, forSession: originID)
        }
    }

    private func openPhotoPicker() {
        photoSelection = []
        photoPickerSession.open(for: conversation.id)
        syncInteraction(true)
    }

    private func openVideoPicker() {
        videoSelection = []
        videoPickerSession.open(for: conversation.id)
        syncInteraction(true)
    }

    private func openFileImporter() {
        fileImporterSession.open(for: conversation.id)
        syncInteraction(true)
    }

    #if os(iOS)
    private func openCamera() {
        let access = AVCaptureDevice.authorizationStatus(for: .video)
        if access == .denied || access == .restricted {
            showsCameraDenied = true
        } else {
            cameraSession.open(for: conversation.id)
        }
        syncInteraction(true)
    }

    private func startCameraImport(_ image: UIImage, forSession sessionID: UUID) {
        let targetConversation = conversation
        guard targetConversation.id == sessionID else { return }
        targetConversation.pendingAttachmentImports += 1
        syncInteraction(true)
        Task {
            await attachCameraImage(image, to: targetConversation, sessionID: sessionID)
        }
    }

    private func attachCameraImage(_ image: UIImage, to targetConversation: ConversationModel, sessionID targetSessionID: UUID) async {
        defer { targetConversation.pendingAttachmentImports -= 1 }
        guard targetConversation.supportsImages else {
            if conversation.id == targetSessionID {
                attachError = String(localized: "This chat can't send pictures without a connected Hermes server.")
            }
            return
        }
        // Encoded off the main thread, so the camera's dismissal doesn't hitch.
        let data = await Task.detached(priority: .userInitiated) { image.jpegData(compressionQuality: 0.9) }.value
        guard conversation.id == targetSessionID else { return }
        if let data, let attachment = await ImageAttachment.make(from: data) {
            guard conversation.id == targetSessionID else { return }
            targetConversation.attachments.append(attachment)
        } else {
            attachError = String(localized: "The photo couldn't be opened. Try taking it again.")
        }
    }
    #endif

    private func startPhotoImport(_ items: [PhotosPickerItem], forSession sessionID: UUID) {
        let targetConversation = conversation
        guard targetConversation.id == sessionID else { return }
        targetConversation.pendingAttachmentImports += 1
        syncInteraction(true)
        Task {
            await attachPhotos(items, to: targetConversation, sessionID: sessionID)
        }
    }

    private func startVideoImport(_ items: [PhotosPickerItem], forSession sessionID: UUID) {
        let targetConversation = conversation
        guard targetConversation.id == sessionID else { return }
        targetConversation.pendingAttachmentImports += 1
        syncInteraction(true)
        Task {
            await attachVideos(items, to: targetConversation, sessionID: sessionID)
        }
    }

    private func startFileImport(_ urls: [URL], forSession sessionID: UUID) {
        let targetConversation = conversation
        guard targetConversation.id == sessionID else { return }
        targetConversation.pendingAttachmentImports += 1
        syncInteraction(true)
        Task {
            await attachFiles(urls, to: targetConversation, sessionID: sessionID)
        }
    }

    private func attachPhotos(_ items: [PhotosPickerItem], to targetConversation: ConversationModel, sessionID targetSessionID: UUID) async {
        defer { targetConversation.pendingAttachmentImports -= 1 }
        guard targetConversation.supportsImages else {
            if conversation.id == targetSessionID {
                attachError = String(localized: "This chat can't send pictures without a connected Hermes server.")
            }
            return
        }
        var problems: [String] = []
        for item in items {
            if conversation.id != targetSessionID { return }
            let data: Data?
            if let picked = try? await item.loadTransferable(type: PickedImage.self) {
                data = picked.data
            } else {
                data = try? await item.loadTransferable(type: Data.self)
            }
            if let data, let attachment = await ImageAttachment.make(from: data) {
                guard conversation.id == targetSessionID else { return }
                targetConversation.attachments.append(attachment)
            } else {
                problems.append(String(localized: "The photo couldn't be opened. Try picking it again."))
            }
        }
        guard conversation.id == targetSessionID else { return }
        if !problems.isEmpty { attachError = problems.joined(separator: "\n") }
    }

    private func attachVideos(_ items: [PhotosPickerItem], to targetConversation: ConversationModel, sessionID targetSessionID: UUID) async {
        defer { targetConversation.pendingAttachmentImports -= 1 }
        guard targetConversation.usesGateway else {
            if conversation.id == targetSessionID {
                attachError = FileAttachment.LoadError.videoNeedsGateway.localizedDescription
            }
            return
        }
        var stagedVideos: [VideoTrimQueue.Item] = []
        var problems: [String] = []
        for item in items {
            if conversation.id != targetSessionID {
                cleanupTemporaryItems(stagedVideos)
                return
            }
            let types = item.supportedContentTypes
            do {
                guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                    throw FileAttachment.LoadError.unreadable(String(localized: "Video"))
                }
                let staged = try movie.result.get()
                var tempURL = staged.tempURL
                var displayName = staged.name
                // Photos sometimes supplies a temporary name without a video suffix.
                if FileUpload.videoExtension(for: displayName) == nil,
                   let ext = types.first(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) })?.preferredFilenameExtension,
                   !ext.isEmpty {
                    displayName = "video-\(UUID().uuidString).\(ext)"
                    let renamed = tempURL.deletingPathExtension().appendingPathExtension(ext)
                    if renamed != tempURL, (try? FileManager.default.moveItem(at: tempURL, to: renamed)) != nil {
                        tempURL = renamed
                    }
                }
                stagedVideos.append(VideoTrimQueue.Item(
                    sourceURL: tempURL,
                    displayName: displayName,
                    fileSize: staged.fileSize,
                    isTemporarySource: true
                ))
            } catch let error as FileAttachment.LoadError {
                problems.append(error.localizedDescription)
            } catch {
                problems.append(String(localized: "The video couldn't be opened. Download it and try again."))
            }
        }
        guard conversation.id == targetSessionID else {
            cleanupTemporaryItems(stagedVideos)
            return
        }
        enqueueVideosForTrim(stagedVideos, sessionID: targetSessionID)
        if !problems.isEmpty { attachError = problems.joined(separator: "\n") }
    }

    private func addFile(_ file: FileAttachment, fromPhotos: Bool = false) throws {
        try file.validate(usesGateway: conversation.usesGateway, fromPhotos: fromPhotos)
        conversation.files.append(file)
    }

    /// Images become image attachments; videos open the local trimmer; anything else goes as a file.
    /// The API server can only take files it can read as text.
    private func attachFiles(_ urls: [URL]) async {
        let targetConversation = conversation
        let targetSessionID = targetConversation.id
        targetConversation.pendingAttachmentImports += 1
        await attachFiles(urls, to: targetConversation, sessionID: targetSessionID)
    }

    private func attachFiles(_ urls: [URL], to targetConversation: ConversationModel, sessionID targetSessionID: UUID) async {
        defer { targetConversation.pendingAttachmentImports -= 1 }
        var stagedVideos: [VideoTrimQueue.Item] = []
        var problems: [String] = []
        for url in urls {
            if conversation.id != targetSessionID {
                cleanupTemporaryItems(stagedVideos)
                return
            }
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true, targetConversation.supportsImages {
                let data = await Task.detached(priority: .userInitiated) { try? FileAttachment.read(url).data }.value
                if let data, let attachment = await ImageAttachment.make(from: data) {
                    guard conversation.id == targetSessionID else {
                        cleanupTemporaryItems(stagedVideos)
                        return
                    }
                    targetConversation.attachments.append(attachment)
                    continue
                }
            }
            if FileAttachment.isVideoURL(url) {
                guard targetConversation.usesGateway else {
                    problems.append(FileAttachment.LoadError.videoNeedsGateway.localizedDescription)
                    continue
                }
                do {
                    let staged = try await Task.detached(priority: .userInitiated) {
                        try FileAttachment.copyVideoToTemporaryFile(url)
                    }.value
                    stagedVideos.append(VideoTrimQueue.Item(
                        sourceURL: staged.tempURL,
                        displayName: staged.name,
                        fileSize: staged.fileSize,
                        isTemporarySource: true
                    ))
                } catch {
                    problems.append(error.localizedDescription)
                }
                continue
            }
            do {
                let file = try await Task.detached { try FileAttachment.load(url) }.value
                guard conversation.id == targetSessionID else {
                    cleanupTemporaryItems(stagedVideos)
                    return
                }
                try file.validate(usesGateway: targetConversation.usesGateway, fromPhotos: false)
                targetConversation.files.append(file)
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        guard conversation.id == targetSessionID else {
            cleanupTemporaryItems(stagedVideos)
            return
        }
        enqueueVideosForTrim(stagedVideos, sessionID: targetSessionID)
        if !problems.isEmpty { attachError = problems.joined(separator: "\n") }
    }

    private func enqueueVideosForTrim(_ items: [VideoTrimQueue.Item], sessionID: UUID) {
        guard !items.isEmpty else { return }
        guard conversation.id == sessionID else {
            cleanupTemporaryItems(items)
            return
        }
        if var existing = trimQueue, existing.accepts(conversationID: sessionID), existing.isActive {
            existing.enqueue(items)
            trimQueue = existing
        } else {
            cancelAllPendingTrims()
            trimQueue = VideoTrimQueue(sessionID: sessionID, items: items)
        }
    }

    private func completeCurrentTrim(file: FileAttachment, forSession sessionID: UUID) {
        guard conversation.id == sessionID,
              trimQueue?.accepts(conversationID: sessionID) == true else {
            cancelAllPendingTrims()
            return
        }
        do {
            try addFile(file, fromPhotos: true)
        } catch {
            attachError = error.localizedDescription
        }
        if let finished = trimQueue?.advance(), finished.isTemporarySource {
            FileAttachment.removeTemporaryFile(finished.sourceURL)
        }
        if trimQueue?.isActive != true {
            trimQueue = nil
        }
    }

    private func skipCurrentTrim() {
        if let skipped = trimQueue?.advance(), skipped.isTemporarySource {
            FileAttachment.removeTemporaryFile(skipped.sourceURL)
        }
        if trimQueue?.isActive != true {
            trimQueue = nil
        }
    }

    private func cancelAllPendingTrims() {
        if let remaining = trimQueue?.cancelAll() {
            cleanupTemporaryItems(remaining)
        }
        trimQueue = nil
    }

    private func cleanupTemporaryItems(_ items: [VideoTrimQueue.Item]) {
        for item in items where item.isTemporarySource {
            FileAttachment.removeTemporaryFile(item.sourceURL)
        }
    }

    // MARK: Dictation

    private func startDictation() {
        // Typing carries on while the words come in.
        field.beginDictation()
        dictation.contextualStrings = SpeechVocabulary.words(workspace: workspace, conversation: conversation)
        dictation.locale = TalkPreferences.language
        Task { await dictation.start() }
    }

    private func finishDictation() {
        Task {
            let words = await dictation.finish()
            field.endDictation(words)
            focusComposer()
        }
    }

    /// Another language: what was heard stays, and listening starts again in the new one.
    private func restartDictation() {
        Task {
            let words = await dictation.finish()
            field.endDictation(words)
            startDictation()
        }
    }

    private func cancelDictation() {
        dictation.cancel()
        field.cancelDictation()
    }

    // MARK: Voice messages

    private func startRecording() {
        if dictation.isActive { finishDictation() }
        focused.wrappedValue = false
        recorder.contextualStrings = SpeechVocabulary.words(workspace: workspace, conversation: conversation)
        Task {
            if await !recorder.start() { showsMicrophoneDenied = true }
        }
    }

    private func pauseRecording() {
        Task { await recorder.pause() }
    }

    private func resumeRecording() {
        Task { await recorder.resume() }
    }

    private func deleteRecording() {
        recorder.cancel()
    }

    /// Let go, or Send: the transcript goes as the message, the recording with it. When the
    /// device heard no words, it shows as audio at once and the gateway transcribes it on the way
    /// (`ConversationModel.gatewayWords`, `docs/voice.md` §2).
    private func sendRecording() {
        Task {
            guard let recording = await recorder.finish() else {
                // A finished recording that couldn't be joined says why instead.
                guard recorder.failure == nil else { return }
                // Too short to be a message.
                showsHoldHint = true
                try? await Task.sleep(for: .seconds(2))
                showsHoldHint = false
                return
            }
            let transcript = recording.transcript
            if transcript.isEmpty, !conversation.usesGateway {
                try? FileManager.default.removeItem(at: recording.file)
                recordingFailure = String(localized: "No words were heard in it, and this chat can only send words. Try again, or type.")
                return
            }
            do {
                let kept = try VoiceMessageStore.keep(recording.file, as: VoiceMessageFile.name(), gateway: workspace.id)
                conversation.sendVoiceMessage(transcript: transcript, recording: kept)
                sentVoiceMessages += 1
            } catch {
                recordingFailure = error.localizedDescription
            }
        }
    }

    /// Keys the field passes up: Return chooses from an open menu or sends (hardware keyboards
    /// only; the on-screen return inserts a newline), arrows and Tab work the menu, Escape
    /// closes it or leaves command mode.
    private func handleKey(_ key: ComposerKey) -> Bool {
        switch key {
        case .send:
            if let choice = selectedSlashChoice {
                choose(choice)
                return true
            }
            guard sendWithReturn else { return false }
            if conversation.canSteerHelper || conversation.canSend || conversation.canAnswer || conversation.canSendFollowUp || conversation.canQueue || conversation.editingQueued != nil {
                conversation.send()
            }
            return true
        case .commandSend:
            // A comment editor that is open owns ⌘Return; the composer stays put until it closes.
            guard conversation.quoteEdit == nil else { return true }
            if let choice = selectedSlashChoice {
                choose(choice)
            } else if conversation.canSteerHelper || conversation.canSend || conversation.canAnswer || conversation.canSendFollowUp || conversation.canQueue || conversation.editingQueued != nil {
                conversation.send()
            }
            return true
        case .newline:
            return false
        case .sendNext:
            // ⌥Return: Send Next while a turn runs; otherwise a new line.
            guard conversation.canSendFollowUp, conversation.availableFollowUpModes.contains(.sendNext) else { return false }
            conversation.sendFollowUp(.sendNext)
            return true
        case .modeMenu:
            // iPad ⌥Return: the send-mode menu while a turn runs; otherwise a new line.
            guard conversation.canSendFollowUp, conversation.availableFollowUpModes.count > 1 else { return false }
            conversation.showsFollowUpMenu = true
            return true
        case .redirect:
            // ⌘Return: Redirect while a turn runs (where the gateway can); otherwise Send.
            guard conversation.quoteEdit == nil else { return true }
            if conversation.canSendFollowUp, sendWithReturn, conversation.availableFollowUpModes.contains(.redirect) {
                conversation.sendFollowUp(.redirect)
            } else if conversation.canSteerHelper || conversation.canSend || conversation.canAnswer || conversation.canSendFollowUp || conversation.canQueue || conversation.editingQueued != nil {
                conversation.send()
            }
            return true
        case .up:
            return moveSlashSelection(-1) == .handled
        case .down:
            return moveSlashSelection(1) == .handled
        case .tab:
            return completeSlashSelection() == .handled
        case .acceptPromptHistory:
            return acceptPromptHistorySuggestion(sections: slashSections)
        case .escape:
            let hasPromptSuggestion = promptHistorySuggestion(sections: slashSections) != nil
            switch ComposerEscape.action(
                hasQuery: !slashSections.isEmpty && field.query != nil,
                hasCommand: conversation.draftCommand != nil,
                hasPromptSuggestion: hasPromptSuggestion
            ) {
            case .dismissQuery:
                if let query = field.query {
                    dismissedQueryStart = query.range.location
                    field.showsCapsule = false
                }
                return true
            case .leaveCommand:
                conversation.draftCommand = nil
                return true
            case .dismissPromptSuggestion:
                dismissedPromptHistoryDraft = conversation.draft
                return true
            case .none:
                return false
            }
        }
    }

    // MARK: Prompt history completion

    private var macGhostSuggestion: PromptHistorySuggestion? {
        #if os(macOS)
        promptHistorySuggestion(sections: slashSections)
        #else
        nil
        #endif
    }

    private func promptHistoryGate(sections: [SlashMenu.Section]) -> PromptHistoryGateState {
        let cursor = field.cursor
        return PromptHistoryGateState(
            isMainChatComposer: allowsPromptHistory,
            isFocused: focused.wrappedValue && cursor.isFirstResponder,
            isEnabled: true,
            caretUTF16: cursor.caretUTF16,
            selectionLengthUTF16: cursor.selectionLengthUTF16,
            documentLengthUTF16: cursor.documentLengthUTF16,
            hasMarkedText: cursor.hasMarkedText,
            isMenuOpen: !sections.isEmpty,
            hasActiveQuery: activeQuery != nil || field.query != nil,
            hasDraftCommand: conversation.draftCommand != nil,
            hasReferences: !conversation.draftReferences.isEmpty,
            hasAttachments: !conversation.attachments.isEmpty || !conversation.files.isEmpty || !conversation.skills.isEmpty,
            isEditingQueued: conversation.editingQueued != nil,
            isEditingMessage: conversation.editing != nil,
            isReplyingWithQuotes: !conversation.replyingTo.isEmpty,
            hasHelperSteerTarget: conversation.helperSteerTarget != nil,
            isAnsweringRequest: answersQuestion,
            isDictatingOrRecording: dictation.isActive || recorder.isActive || isHoldingToRecord,
            isQuoteCommentOpen: conversation.quoteEdit != nil,
            isDismissedForCurrentInput: dismissedPromptHistoryDraft == conversation.draft
        )
    }

    private func promptHistorySuggestion(sections: [SlashMenu.Section]) -> PromptHistorySuggestion? {
        guard allowsPromptHistory else { return nil }
        let gate = promptHistoryGate(sections: sections)
        guard gate.allowsCompletion else { return nil }
        let remote = workspace.promptHistory.entries(for: conversation.promptHistoryScope)
        return PromptHistoryMatcher.match(
            text: conversation.draft,
            gate: gate,
            localEntries: conversation.localPromptHistory,
            remoteEntries: remote
        )
    }

    @discardableResult
    private func acceptPromptHistorySuggestion(sections: [SlashMenu.Section]) -> Bool {
        guard let suggestion = promptHistorySuggestion(sections: sections) else { return false }
        return field.acceptPromptHistory(expectedPrefix: suggestion.prefix, suffix: suggestion.suffix)
    }

    private var attachMenu: some View {
        Menu {
            Section {
                Button("Photos", systemImage: "photo.on.rectangle") { openPhotoPicker() }
                    .disabled(!conversation.supportsImages)
                Button("Videos", systemImage: "video") { openVideoPicker() }
                    .disabled(!conversation.usesGateway)
                #if os(iOS)
                if DeviceCamera.isAvailable {
                    Button("Camera", systemImage: "camera") { openCamera() }
                        .disabled(!conversation.supportsImages)
                }
                #endif
            } header: {
                // Why they're greyed out (`docs/setup.md` §3).
                if !conversation.supportsImages {
                    Text("This model can't read pictures")
                } else if !conversation.usesGateway {
                    Text("Connect to a Hermes server to send videos")
                }
            }
            Button("Files", systemImage: "folder") { openFileImporter() }
            if !conversation.isBotChat, conversation.usesGateway {
                Button("File on Gateway…", systemImage: "externaldrive.connected.to.line.below") {
                    let draft = conversation.draft
                    conversation.draft = draft.isEmpty || draft.hasSuffix(" ") ? draft + "@" : draft + " @"
                    focusComposer()
                }
            }
            if conversation.usesGateway, conversation.slashCatalog?.skills.isEmpty == false {
                Divider()
                // The slash menu opens on a `/` at the start of the field, so both write one only
                // into an empty draft: words already written are never replaced. A `/` typed
                // there by hand opens the same menu.
                Button("Skills…", systemImage: "book.closed") {
                    showsAllSkills = true
                    if conversation.draft.isEmpty { conversation.draft = "/" }
                    focusComposer()
                }
                Button("Commands…", systemImage: "slash.circle") {
                    if conversation.draft.isEmpty { conversation.draft = "/" }
                    focusComposer()
                }
                Divider()
            }
            Button("Paste", systemImage: "doc.on.clipboard") {
                guard let data = Pasteboard.imageData() else { return }
                Task {
                    if let attachment = await ImageAttachment.make(from: data) {
                        conversation.attachments.append(attachment)
                    }
                }
            }
            .disabled(!Pasteboard.hasImage || !conversation.supportsImages)
        } label: {
            Image(systemName: "plus")
                .composerGlyph(16)
                .foregroundStyle(Theme.primaryText)
                .composerButtonFrame()
                .overlay { Circle().strokeBorder(Theme.hairline) }
                .composerHitArea()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .composerHitAreaOutset()
        .help("Attach")
        .accessibilityLabel("Attach")
        .accessibilityIdentifier("composer.attach")
    }
}

extension ComposerSizing {
    /// The sizes for a text size: Large is step 0, each size above it one more (AX5 is 8).
    init(_ size: DynamicTypeSize) {
        let sizes = DynamicTypeSize.allCases
        let index = sizes.firstIndex(of: size) ?? 0
        self.init(step: index - (sizes.firstIndex(of: .large) ?? 0))
    }
}

extension EnvironmentValues {
    /// The composer's sizes at the current text size, set on its panel (docs/composer.md §1).
    @Entry var composerSizing = ComposerSizing.large
    /// Set only on the composer's chips, which then grow with its sizes up to AX1; chips anywhere
    /// else keep their own.
    @Entry var composerChipSizing: ComposerSizing?
}

extension View {
    /// The composer's chips stop growing at the first accessibility text size, so +, Dictate and
    /// the trailing button keep their room at every size; a long press shows a chip large
    /// (docs/composer.md §1).
    fileprivate func chipTypeSize() -> some View {
        dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// One of the composer's chips: its text stops at AX1 and its glyphs, tile and height follow
    /// the composer's sizes.
    fileprivate func composerChip() -> some View {
        modifier(ComposerChip())
    }

    /// A composer button's glyph at `size`, its size at Large, growing with its circle
    /// (docs/composer.md §1).
    func composerGlyph(_ size: CGFloat, weight: Font.Weight = .medium) -> some View {
        modifier(ComposerGlyph(size: size, weight: weight))
    }

    /// A composer button's circle: 36 pt at Large to 52 pt at AX5 (docs/composer.md §1).
    func composerButtonFrame() -> some View {
        modifier(ComposerButtonFrame())
    }

    /// The last thing in a composer button's label: the tap area reaches 44 pt around a smaller
    /// circle. The button itself then takes `composerHitAreaOutset()`, so the row keeps the
    /// circle's size. A content shape alone can't reach past a view's frame.
    func composerHitArea(around diameter: CGFloat? = nil) -> some View {
        modifier(ComposerHitArea(diameter: diameter, outset: false))
    }

    /// On a button whose label ends in `composerHitArea()`: gives the row back the circle's size.
    func composerHitAreaOutset(around diameter: CGFloat? = nil) -> some View {
        modifier(ComposerHitArea(diameter: diameter, outset: true))
    }
}

private struct ComposerChip: ViewModifier {
    @Environment(\.composerSizing) private var sizing

    func body(content: Content) -> some View {
        content
            .chipTypeSize()
            .environment(\.composerChipSizing, sizing)
    }
}

struct ComposerGlyph: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    @Environment(\.composerSizing) private var sizing

    func body(content: Content) -> some View {
        content.font(.system(size: sizing.glyph(size), weight: weight))
    }
}

struct ComposerButtonFrame: ViewModifier {
    @Environment(\.composerSizing) private var sizing

    func body(content: Content) -> some View {
        content
            .frame(width: sizing.buttonDiameter, height: sizing.buttonDiameter)
    }
}

private struct ComposerHitArea: ViewModifier {
    /// The circle's diameter, when it isn't a composer button's.
    let diameter: CGFloat?
    let outset: Bool
    @Environment(\.composerSizing) private var sizing

    func body(content: Content) -> some View {
        let margin = sizing.hitMargin(around: diameter ?? sizing.buttonDiameter)
        if outset {
            content.padding(-margin)
        } else {
            content.padding(margin).contentShape(Circle())
        }
    }
}

/// One of the chips that share a place: shown, or faded out and out of reach.
private struct ChipSlot: ViewModifier {
    let isShown: Bool

    func body(content: Content) -> some View {
        content
            .animation(.smooth(duration: 0.2)) {
                $0.opacity(isShown ? 1 : 0).scaleEffect(isShown ? 1 : 0.94, anchor: .leading)
            }
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
    }
}

// MARK: - Trailing button

/// The one tinted control: Talk when there's nothing to send, Send with content (or a
/// follow-up while a turn runs), Stop while a turn runs and the field is empty.
private struct TrailingButton: View {
    let conversation: ConversationModel
    let isOffline: Bool
    var onVoiceMode: (() -> Void)?

    private enum Mode { case voice, send, stop }

    private var mode: Mode {
        // A note for a helper; with nothing typed, the button is what it'd be without one.
        if conversation.canSteerHelper { return .send }
        if conversation.isWorking {
            let hasContent = conversation.hasDraftText || conversation.replyingTo.hasComments || !conversation.attachments.isEmpty || !conversation.files.isEmpty
            return hasContent || conversation.draftCommand != nil || conversation.editingQueued != nil ? .send : .stop
        }
        // A file alone is something to send too.
        if conversation.hasDraftText || conversation.replyingTo.hasComments || !conversation.attachments.isEmpty || !conversation.files.isEmpty || !conversation.skills.isEmpty
            || conversation.draftCommand != nil || onVoiceMode == nil { return .send }
        // Stopped with messages waiting: Send sends the first.
        if conversation.canSendQueued || conversation.editingQueued != nil { return .send }
        return .voice
    }

    private var symbol: String {
        switch mode {
        case .stop: "stop.fill"
        case .send: "arrow.up"
        case .voice: "waveform"
        }
    }

    private var symbolSize: CGFloat {
        switch mode {
        case .stop: 12
        case .send: 16
        case .voice: 15
        }
    }

    private var isEnabled: Bool {
        switch mode {
        case .stop: return !conversation.isStopping
        case .send:
            if conversation.canSteerHelper { return true }
            // A command waits for its argument before Send turns on (`composerCommand`).
            if conversation.draftCommand != nil { return conversation.canSendCommand }
            if conversation.editingQueued != nil { return true }
            // Never dead: a turn that can't take it queues it (`ComposerSend`, docs/chat.md §4b).
            return conversation.canAnswer || conversation.canSendFollowUp || conversation.canQueue || conversation.canSend || conversation.canSendQueued
        // Talk needs the gateway there; a message waits for it.
        case .voice: return !isOffline
        }
    }

    /// What Send does while a turn runs or a question waits: "Send answer", "Send, Steer", or
    /// "Send, Send Next" behind a turn that can't take it.
    private var sendLabel: LocalizedStringKey {
        // A question on show takes what's typed as its answer (`docs/quick-actions.md` §1).
        if conversation.composerRoute.answers { return "Send answer" }
        return "Send, \(conversation.followUpMode.title)"
    }

    var body: some View {
        Button {
            switch mode {
            case .stop: conversation.stop()
            case .send: conversation.send()
            case .voice: onVoiceMode?()
            }
        } label: {
            // Only the glyph and its tone animate: the button itself never eases from where it
            // was, which inside a composer that just grew would float it out of place.
            Image(systemName: symbol)
                .composerGlyph(symbolSize, weight: .bold)
                .contentTransition(.symbolEffect(.replace))
                .animation(Theme.snappy, value: mode)
                .foregroundStyle(Theme.inkForeground)
                .composerButtonFrame()
                .background(Circle().fill(Theme.ink))
                .animation(Theme.snappy) { $0.opacity(isEnabled ? 1 : 0.35) }
                .composerHitArea()
        }
        .buttonStyle(PressableStyle())
        .composerHitAreaOutset()
        .disabled(!isEnabled)
        // While a turn runs ⌘Return redirects; the field handles it. Not while a passage's comment
        // editor is open: ⌘Return there saves the comment, never sends the composer.
        .keyboardShortcut(mode == .send && !conversation.isWorking && conversation.quoteEdit == nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .accessibilityLabel(mode == .stop ? "Stop" : mode == .send ? (conversation.canSteerHelper ? "Send to helper" : conversation.composerRoute.answers || conversation.isWorking || conversation.canQueue ? sendLabel : "Send") : "Talk")
        .accessibilityIdentifier("composer.trailing")
        .help(mode == .stop ? "Stop (⌘.)" : mode == .send ? "Send (⌘↩)" : "Talk (⌥⌘V)")
    }
}

// MARK: - Dictation row

/// While dictating, the controls row becomes Cancel, a live level meter, the elapsed time and Done.
private struct DictationRow: View {
    let dictation: DictationController
    let onCancel: () -> Void
    let onDone: () -> Void
    /// Another language was picked: dictation starts again in it.
    var onLanguage: () -> Void = {}

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .composerGlyph(13, weight: .semibold)
                    .foregroundStyle(Theme.primaryText)
                    .composerButtonFrame()
                    .background(Theme.surfaceRaised, in: Circle())
                    .composerHitArea()
            }
            .buttonStyle(PressableStyle())
            .composerHitAreaOutset()
            .accessibilityLabel("Cancel dictation")
            if let progress = dictation.downloadProgress {
                // The speech model downloads once per language (`docs/voice.md` §5).
                VStack(alignment: .leading, spacing: 4) {
                    let language = dictation.locale ?? .current
                    Text("Downloading \(Locale.current.localizedString(forIdentifier: language.identifier) ?? "") for dictation · \(Int(progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                    ProgressView(value: progress)
                        .tint(Theme.primaryText)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
            } else if dictation.state == .preparing {
                Spinner()
                    .frame(maxWidth: .infinity)
            } else {
                LevelMeter(levels: dictation.levels)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .accessibilityLabel("Listening")
            }
            DictationLanguageMenu(onChange: onLanguage)
            if let started = dictation.startedAt {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    Text(Duration.seconds(context.date.timeIntervalSince(started)).formatted(.time(pattern: .minuteSecond)))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            Button(action: onDone) {
                Image(systemName: "checkmark")
                    .composerGlyph(15, weight: .bold)
                    .foregroundStyle(Theme.inkForeground)
                    .composerButtonFrame()
                    .background(Theme.ink, in: Circle())
                    .composerHitArea()
            }
            .buttonStyle(PressableStyle())
            .composerHitAreaOutset()
            .disabled(dictation.state != .listening)
            .accessibilityLabel("Done")
        }
    }
}

/// Dictation couldn't start or stopped with an error: what happened, Try Again and close.
private struct DictationFailureRow: View {
    let message: String
    let onRetry: () -> Void
    let onDismiss: () -> Void

    @Environment(\.composerSizing) private var sizing

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .composerGlyph(13, weight: .semibold)
                .foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
            Text(message)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Try Again", action: onRetry)
                .font(.footnote.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Theme.primaryText)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .composerGlyph(12, weight: .semibold)
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: sizing.buttonDiameter - 4, height: sizing.buttonDiameter - 4)
                    .composerHitArea(around: sizing.buttonDiameter - 4)
            }
            .buttonStyle(PressableStyle())
            .composerHitAreaOutset(around: sizing.buttonDiameter - 4)
            .accessibilityLabel("Close")
        }
        .frame(minHeight: sizing.buttonDiameter)
    }
}

/// Bars that follow the microphone level, newest on the right.
private struct LevelMeter: View {
    let levels: [Float]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                Capsule()
                    .fill(index >= levels.count - 7 ? Theme.tertiaryText : Theme.primaryText)
                    .frame(width: 3, height: max(4, CGFloat(level) * 24))
            }
        }
        .animation(.linear(duration: 0.05), value: levels)
    }
}

// MARK: - Files

/// Requests the still image representation so Live Photos import as images without touching
/// their paired movie asset.
private nonisolated struct PickedImage: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in
            PickedImage(data: data)
        }
    }
}

/// Photos owns the URL only during import. Copy it to a temporary staging file inside the
/// transfer without reading large originals into memory so videos over 20 MB can be trimmed.
private nonisolated struct PickedMovie: Transferable {
    let result: Result<(tempURL: URL, name: String, fileSize: Int64), FileAttachment.LoadError>

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            do {
                return PickedMovie(result: .success(try FileAttachment.copyVideoToTemporaryFile(received.file)))
            } catch let error as FileAttachment.LoadError {
                return PickedMovie(result: .failure(error))
            }
        }
    }
}

/// File and PDF chips (`composerFiles`): the name with a remove button.
private struct FileChips: View {
    @Binding var files: [FileAttachment]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(files) { file in
                HStack(spacing: 5) {
                    Image(systemName: file.symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.primaryText)
                    Text(file.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button {
                        files.removeAll { $0.id == file.id }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(file.name)")
                }
                .padding(.leading, 9)
                .padding(.trailing, 6)
                .frame(height: 26)
                .frame(maxWidth: 220)
                .background(Theme.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline))
            }
        }
    }
}

// MARK: - Attachments

struct AttachmentStrip: View {
    @Binding var attachments: [ImageAttachment]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(attachments.enumerated()), id: \.element.id) { index, attachment in
                    Image(platformImage: attachment.preview)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .accessibilityLabel("Attached image \(index + 1) of \(attachments.count)")
                        .overlay(alignment: .topTrailing) {
                            Button {
                                withAnimation(Theme.spring) {
                                    attachments.removeAll { $0.id == attachment.id }
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 20, height: 20)
                                    .background(.black.opacity(0.7), in: Circle())
                                    .padding(4)
                                    // A 40pt target in the corner; the badge stays small.
                                    .frame(width: 40, height: 40, alignment: .topTrailing)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove image \(index + 1)")
                        }
                        .transition(.scale.combined(with: .opacity))
                }
            }
        }
    }
}

/// Loads dropped or pasted images from item providers.
nonisolated enum AttachmentLoader {
    static func load(_ providers: [NSItemProvider], add: @escaping @MainActor @Sendable (ImageAttachment) -> Void) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        if let attachment = await ImageAttachment.make(from: data) { add(attachment) }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
                          let data = try? Data(contentsOf: url) else { return }
                    Task { @MainActor in
                        if let attachment = await ImageAttachment.make(from: data) { add(attachment) }
                    }
                }
            }
        }
    }
}

#if os(iOS)
/// The system camera, for snapping a photo to send.
struct CameraPicker: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker

        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onCapture(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
#endif

/// When the "/" menu's catalog is asked for again: the chat starting to use the gateway protocol,
/// or its connection coming up.
private struct CatalogTrigger: Hashable {
    var usesGateway: Bool
    var connected: Bool
}

private struct PromptHistoryLoadTrigger: Hashable {
    var allows: Bool
    var focused: Bool
    var scope: PromptHistoryScope?
}

#if os(iOS)
private struct PromptHistorySuggestionBar: View {
    let suggestion: PromptHistorySuggestion
    let onAccept: () -> Void

    var body: some View {
        Button(action: onAccept) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
                HStack(spacing: 0) {
                    Text(suggestion.prefix)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .layoutPriority(0)
                    Text(suggestion.suffix)
                        .foregroundStyle(Theme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }
                .font(.subheadline)
                Spacer(minLength: 4)
                Image(systemName: "arrow.turn.down.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 36, alignment: .leading)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .capsule)
        .accessibilityLabel("Complete prompt: \(suggestion.fullLine)")
        .accessibilityHint("Inserts the suggested ending without sending.")
        .accessibilityIdentifier("composer.promptHistorySuggestion")
    }
}
#endif

#if os(macOS)
/// Only one presenter owns an edit. Its anchor is in the transcript overlay's local coordinates.
/// Draft edits and quotes without a visible source still open at the composer.
struct QuoteCommentEditor: ViewModifier {
    let conversation: ConversationModel
    let atSelection: Bool

    func body(content: Content) -> some View {
        let edit = conversation.quoteEdit
        let anchor = edit?.selectionAnchor
        let item = Binding<ConversationModel.QuoteEdit?>(get: {
            (anchor != nil) == atSelection ? edit : nil
        }, set: { value in
            guard let edit, conversation.quoteEdit?.id == edit.id,
                  (anchor != nil) == atSelection else { return }
            conversation.quoteEdit = value
        })
        return content.popover(item: item, attachmentAnchor: atSelection ? .rect(.rect(anchor ?? .zero)) : .rect(.bounds)) { edit in
            PassageCommentEditor(
                edit: edit,
                onSave: { conversation.saveQuote(edit, comment: $0) },
                onCancel: { conversation.quoteEdit = nil }
            )
            .id(edit.id)
        }
    }
}

/// Where the cursor goes when Quote quotes words (`docs/inbox.md` §4): the field, every time, the
/// same words quoted again too — unless its comment editor is up, which takes the keys instead.
private struct QuoteEditorFocus: ViewModifier {
    let conversation: ConversationModel
    let focused: Binding<Bool>

    func body(content: Content) -> some View {
        content
            .onChange(of: conversation.selectedWords.replies) {
                if MacComposerFocusGate.allowsComposerFocusRequest(quoteEditActive: conversation.quoteEdit != nil) {
                    focused.wrappedValue = true
                }
            }
            .onChange(of: conversation.quoteEdit?.id, initial: true) { old, id in
                switch QuoteCommentFocus.change(from: old, to: id) {
                case .releaseComposer:
                    focused.wrappedValue = false
                case .restoreComposer:
                    focused.wrappedValue = true
                case .unchanged:
                    break
                }
            }
    }
}
#endif
