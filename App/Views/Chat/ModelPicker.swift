import HermesKit
import SwiftUI

/// The chat's top bar (`docs/chat.md` §4): where the person is, in the chat's name and the profile
/// it runs in. The model and reasoning are the composer's chip; nothing here is a control.
struct ChatHeaderTitle: View {
    @Bindable var conversation: ConversationModel
    let workspace: BotWorkspace

    private var session: HermesSession? {
        guard let key = conversation.stableKey else { return nil }
        return workspace.session(forKey: key)
    }

    /// The chat's row's name, else its first message, else a draft's "New chat".
    private var title: String {
        ChatHeader.title(of: session, fallback: String(localized: "New chat"))
    }

    /// The profile the chat runs in, named as its row in the chat list is; a draft names the one
    /// it will be created in.
    private var profile: String {
        ChatHeader.profile(of: conversation.modelProfile, home: workspace.bot.profileName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline.weight(.bold))
                .foregroundStyle(Theme.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(profile)
                .font(.caption2)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
        }
        .multilineTextAlignment(.leading)
        // Every platform reads the chat's name from the leading edge, where the chat itself starts.
        #if os(iOS)
        // The bar sizes its title by the title's ideal width and centres it: asking for more than
        // the bar has makes it give the title all the room between the buttons, so a short name
        // starts at the leading edge too, not only one long enough to fill the bar.
        .frame(idealWidth: Self.greedyWidth, maxWidth: .infinity, alignment: .leading)
        #else
        // The Mac's toolbar gives a leading item its ideal width: a long name stops short of the
        // trailing buttons and is cut at its tail rather than pushed into the » overflow.
        .frame(maxWidth: Self.macMaxWidth, alignment: .leading)
        // Room between the sidebar's edge (or its button) and the name, as the iPhone's back
        // button has.
        .padding(.leading, Self.macLeadingInset)
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(title), \(profile)"))
        .accessibilityIdentifier("chatHeaderTitle")
    }

    #if os(iOS)
    /// Wider than any bar, so the bar clamps the title to the room it has (`body`).
    private static let greedyWidth: CGFloat = 2_000
    #else
    /// The widest the Mac's title gets, about the transcript's half.
    private static let macMaxWidth: CGFloat = 380
    /// The Mac's title's room from the sidebar's edge, on top of the toolbar's own few points.
    private static let macLeadingInset: CGFloat = 12
    #endif
}

/// The composer's model-and-reasoning chip (`docs/composer.md` §1, `docs/sessions-and-models.md`
/// §4): the model the next turn sends with, its reasoning as whole signal bars, and the picker
/// behind them. While a turn runs the send-mode chip takes the words' place, so the chip keeps
/// only its signal.
struct ComposerModelChip: View {
    @Bindable var conversation: ConversationModel
    let workspace: BotWorkspace
    /// A turn runs and the send-mode chip shows beside it (`ComposerChipModel.layout`).
    let isCondensed: Bool

    @State private var isPresented = false
    @Environment(\.composerChipSizing) private var composerSizing
    #if os(iOS)
    @Environment(PhoneModelPicker.self) private var phonePicker: PhoneModelPicker?
    #endif

    private var model: ComposerChipModel.Model { conversation.chipModel }
    private var layout: ComposerChipModel.Layout { ComposerChipModel.layout(showsModeChip: isCondensed) }
    private var support: ModelReasoningSupport { conversation.chipReasoningSupport }
    private var effort: ReasoningEffort? {
        #if os(iOS)
        if phonePicker != nil { return conversation.phonePickerModel.effort(conversation.reasoningEffort) }
        #endif
        return conversation.reasoningEffort
    }
    private var chipTitle: String {
        #if os(macOS)
        if support.isSupported { return model.name + " · " + phoneEffortTitle(effort) }
        #endif
        return model.name
    }

    private var signal: ReasoningSignal {
        ReasoningSignal(effort: effort, supported: support.isSupported)
    }

    var body: some View {
        Button {
            #if os(iOS)
            if let phonePicker {
                phonePicker.quick = true
                return
            }
            #endif
            isPresented = true
        } label: {
            ChipLabel(
                title: layout == .full ? chipTitle : nil,
                // A model that doesn't reason shows no bars beside its name; with the name gone
                // while a turn runs, the bars stay, unlit, so the chip is never an empty capsule.
                icon: support.isSupported || layout == .iconOnly ? AnyView(reasoningIcon) : nil,
                isActive: effort != nil && support.isSupported
            )
        }
        .buttonStyle(.plain)
        // After the process chip, the first to give up room so the microphone and Send stay put.
        .layoutPriority(-0.5)
        .help(pickerText("Model and reasoning"))
        .accessibilityLabel(Text(pickerText("Model: \(model.name)")))
        .accessibilityValue(Text(reasoningValue))
        .accessibilityHint(Text(pickerText("Choose the model and how hard Hermes thinks")))
        // A stable handle for automation (AXUIElement/cua-driver) to find the chip by id even
        // when a snapshot is truncated or a transition is settling (docs/composer.md §1).
        .accessibilityIdentifier("composer.modelChip")
        .accessibilityShowsLargeContentViewer {
            Label(model.name, systemImage: "cellularbars")
        }
        #if os(macOS)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ModelPickerView(conversation: conversation, workspace: workspace) { isPresented = false }
        }
        #else
        .anchorPreference(key: ModelChipBounds.self, value: .bounds) { $0 }
        .sheet(isPresented: $isPresented) {
            ModelPickerView(conversation: conversation, workspace: workspace) { isPresented = false }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        #endif
        // Its own profile's list (`docs/inbox.md` §9), read again when a new chat changes profile.
        .task(id: conversation.modelProfile ?? "") {
            await workspace.loadModelOptions(for: conversation.modelProfile)
        }
    }

    /// The bars at the chip's size: whole bars lit in `.color` mode, the platform's Auto mark for
    /// Auto, and unlit, dimmed bars for a model that doesn't reason (drawn only while a turn runs
    /// and the chip has no name to show).
    @ViewBuilder private var reasoningIcon: some View {
        switch signal {
        case .auto:
            Image(systemName: "a.circle")
                .font(.system(size: composerSizing?.chipGlyph(13) ?? 13, weight: .medium))
                .foregroundStyle(Theme.primaryText)
        case .bars:
            Image(systemName: "cellularbars", variableValue: signal.variableValue)
                .symbolVariableValueMode(.color)
                .font(.system(size: composerSizing?.chipGlyph(13) ?? 13, weight: .medium))
                .foregroundStyle(Theme.primaryText)
        case .unavailable:
            Image(systemName: "cellularbars", variableValue: 0)
                .symbolVariableValueMode(.color)
                .font(.system(size: composerSizing?.chipGlyph(13) ?? 13, weight: .medium))
                .foregroundStyle(Theme.tertiaryText)
        }
    }

    private var reasoningValue: String {
        #if os(iOS)
        if phonePicker != nil { return phoneEffortTitle(effort, available: support.isSupported) }
        #endif
        guard support.isSupported else { return String(localized: "Not available") }
        return effort.map(ReasoningNames.title(for:)) ?? String(localized: "Auto")
    }
}

extension ConversationModel {
    /// The model the composer's chip names, in the order the top bar used (`docs/composer.md` §1):
    /// this device's pick, the chat row's report, the profile's default, the gateway's name.
    var chipModel: ComposerChipModel.Model {
        ComposerChipModel.model(
            picked: model,
            reported: stableKey.flatMap { workspace?.session(forKey: $0)?.model },
            profileDefault: modelOptions?.model,
            defaultProvider: modelOptions?.provider,
            gatewayName: workspace?.bot.name ?? gatewayName
        )
    }

    /// What the gateway says about reasoning for the chip's model.
    var chipReasoningSupport: ModelReasoningSupport {
        modelOptions?.reasoningSupport(for: chipModel.id, provider: chipModel.provider) ?? .unknown
    }
}

/// A session row may name only the model. Don't guess a provider for a shortcut when
/// two providers list that id.
private struct PhonePickerModel {
    let options: ModelOptions?
    let selection: ModelSelection?
    let route: String?
    let levels: [ReasoningEffort]
    private let declared: [String]?

    init(_ chip: ComposerChipModel.Model, options: ModelOptions?) {
        self.options = options
        let id = chip.id ?? ""
        selection = Self.resolve(id, provider: chip.provider, in: options?.usableProviders ?? [])
        route = selection.map(Self.route) ?? chip.id
        let support = options?.reasoningSupport(for: selection?.model ?? chip.id, provider: selection?.provider) ?? .unknown
        declared = selection.flatMap { options?.declaredEfforts(for: $0) }
        levels = support.isSupported ? ReasoningEffort.offered(declared: declared).filter {
            support.canDisable || $0 != .off
        } : []
    }

    private static func resolve(_ id: String, provider: String?, in providers: [ModelProvider]) -> ModelSelection? {
        guard !id.isEmpty else { return nil }
        if let provider, !provider.isEmpty {
            let slug = providers.first { $0.matches(provider: provider) }?.slug ?? provider
            return ModelSelection(provider: slug, model: id)
        }
        let owners = providers.filter { $0.models.contains(id) }
        if !owners.isEmpty {
            return owners.count == 1 ? ModelSelection(provider: owners[0].slug, model: id) : nil
        }
        // Some session rows carry only the final path segment of a provider's model id.
        guard !id.contains("/") else { return nil }
        var match: ModelSelection?
        for owner in providers {
            for model in owner.models where model.hasSuffix("/" + id) {
                guard match == nil else { return nil }
                match = ModelSelection(provider: owner.slug, model: model)
            }
        }
        return match
    }

    static func route(_ selection: ModelSelection) -> String {
        let prefix = selection.provider + "/"
        return selection.model.hasPrefix(prefix) ? selection.model : prefix + selection.model
    }

    func effort(_ requested: ReasoningEffort?) -> ReasoningEffort? {
        guard let requested, let minimum = levels.first else { return nil }
        return requested == .off ? minimum : requested.clamped(to: declared)
    }
}

private struct PhoneFavorite: Codable, Hashable {
    var model: ModelSelection
    var effort: ReasoningEffort?

    func levels(in options: ModelOptions?) -> [ReasoningEffort] {
        PhonePickerModel(.init(id: model.model, provider: model.provider, name: model.shortName), options: options).levels
    }

    func available(in options: ModelOptions?) -> Bool {
        guard options?.offers(model) == true else { return false }
        return effort.map { levels(in: options).contains($0) } ?? true
    }

    static func key(bot: UUID, profile: String) -> String {
        "modelFavorites.v1.\(bot.uuidString).\(profile)"
    }

    static func load(_ key: String, defaults: UserDefaults = .standard) -> [Self] {
        guard let data = defaults.data(forKey: key),
              let items = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        var seen = Set<Self>()
        return items.filter { seen.insert($0).inserted }
    }

    static func save(_ items: [Self], key: String, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: key)
    }
}

private struct PickerDefaults: DynamicProperty {
    @State private var loaded: (key: String, effort: ReasoningEffort?)?

    @MainActor func settings(for chat: ConversationModel) -> RunSettings? {
        guard let loaded, loaded.key == chat.resetKey, let options = chat.modelOptions else { return nil }
        return RunSettings.restoring(options, configured: loaded.effort, current: chat.reasoningEffort)
    }

    @MainActor func load(_ chat: ConversationModel, workspace: BotWorkspace) async {
        let key = chat.resetKey
        guard let id = chat.modelOptions?.model else { return }
        let level = try? await workspace.roster?.backendClient.defaultEffort(profile: chat.modelProfile, model: id)
        if !Task.isCancelled && key == chat.resetKey { loaded = (key, level) }
    }
}

private extension ConversationModel {
    var resetKey: String { favoritesKey + ":" + (modelOptions?.model ?? "") }
    var phonePickerModel: PhonePickerModel { PhonePickerModel(chipModel, options: modelOptions) }

    var favoritesKey: String {
        guard let workspace else { return "unbound.\(id)" }
        return PhoneFavorite.key(bot: workspace.bot.id, profile: modelProfile ?? workspace.bot.profileName ?? "default")
    }

    var useProfileDefaults: String { "Restore Defaults" }
}

#if os(iOS)
/// Both presentations share the last manual level and the same selection path. The chat
/// still owns the pick, including confirmation and rollback at send time.
@Observable private final class PhoneModelPicker {
    var quick = false
    var all = false
    var openingList = false
    var lastLevel: ReasoningEffort = .medium
    var openingFavorites = false
    var managing = false

    var isInteracting: Bool {
        quick || all || managing || openingList || openingFavorites
    }

    func manage() {
        openingFavorites = true
        quick = false
    }

    func showAll() {
        openingList = true
        quick = false
    }

    func select(_ selection: ModelSelection?, in chat: ConversationModel, workspace: BotWorkspace,
                favorite: PhoneFavorite? = nil) {
        guard chat.modelConfirmation == nil else { return }
        if let selection, chat.modelOptions?.offers(selection) != true { return }
        if let favorite, !favorite.available(in: chat.modelOptions) { return }
        chat.pickModel(selection)
        if let favorite {
            chat.pickEffort(favorite.effort)
            if let effort = favorite.effort { lastLevel = effort }
        } else {
            chat.pickEffort(chat.phonePickerModel.effort(chat.reasoningEffort))
        }
        workspace.rememberModelChoice(selection, effort: chat.reasoningEffort, profile: chat.modelProfile)
        quick = false
        all = false
    }
}

nonisolated private struct ModelChipBounds: SwiftUI.PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// Attach to the center of the chip’s upper edge, including multiline drafts.
struct PhoneModelPickerAnchor: ViewModifier {
    let conversation: ConversationModel
    let workspace: BotWorkspace
    let focused: Binding<Bool>
    var onInteractionChange: ((Bool) -> Void)? = nil

    @Environment(\.composerCeiling) private var ceiling
    @State private var picker = PhoneModelPicker()
    @State private var refocus = false
    @State private var isAnchorMounted = true
    @State private var detent = PresentationDetent.large

    private var isInteracting: Bool {
        picker.isInteracting || refocus
    }

    func body(content: Content) -> some View {
        if Device.isPhone {
            @Bindable var picker = picker
            content
                .environment(picker)
                .onAppear { isAnchorMounted = true }
                .onDisappear {
                    isAnchorMounted = false
                    refocus = false
                    onInteractionChange?(false)
                }
                .backgroundPreferenceValue(ModelChipBounds.self) { bounds in
                    GeometryReader { panel in
                        if let bounds {
                            let width = max(1, panel.size.width)
                            let x = min(1, max(0, panel[bounds].midX / width))
                            let top = panel[bounds].minY
                            let room = ComposerMenuRoom.height(
                                ceiling: ceiling, panelTop: panel.frame(in: .global).minY + top, spacing: 14
                            )
                            Color.clear
                                .allowsHitTesting(false)
                                .popover(isPresented: $picker.quick,
                                         attachmentAnchor: .point(UnitPoint(x: x, y: top / max(1, panel.size.height))), arrowEdge: .bottom) {
                                    PhoneQuickPicker(conversation: conversation, workspace: workspace, picker: picker)
                                        .environment(\.locale, Locale(identifier: "en"))
                                        .frame(width: min(346, width))
                                        .frame(maxHeight: max(100, room))
                                        .presentationCompactAdaptation(.popover)
                                        .onDisappear(perform: quickClosed)
                                }
                        }
                    }
                }
                .sheet(isPresented: $picker.managing, onDismiss: restoreFocus) {
                    PhoneFavoritesManager(conversation: conversation, picker: picker)
                        .environment(\.locale, Locale(identifier: "en"))
                }
                .sheet(isPresented: $picker.all, onDismiss: restoreFocus) {
                    ModelPickerView(conversation: conversation, workspace: workspace) { picker.all = false }
                        .environment(picker)
                        .environment(\.locale, Locale(identifier: "en"))
                        .presentationDetents([.medium, .large], selection: $detent)
                        .presentationDragIndicator(.visible)
                }
                .onChange(of: picker.quick) { _, open in
                    guard open else { return }
                    refocus = focused.wrappedValue
                    onInteractionChange?(true)
                    if refocus { focused.wrappedValue = false }
                }
                .onChange(of: isInteracting, initial: true) { _, active in
                    onInteractionChange?(active)
                }
                .onChange(of: conversation.id) { reset() }
                .onChange(of: conversation.modelProfile) { reset() }
                .onChange(of: conversation.modelConfirmation) { _, confirmation in
                    if confirmation != nil {
                        refocus = false
                        picker.managing = false
                        picker.openingFavorites = false
                        picker.openingList = false
                        picker.quick = false
                        picker.all = false
                    }
                }
        } else {
            content
        }
    }

    private func reset() {
        refocus = false
        picker = PhoneModelPicker()
        onInteractionChange?(false)
    }

    private func quickClosed() {
        guard isAnchorMounted else {
            refocus = false
            return
        }
        // Wait for the popover to leave before presenting a sheet from the same panel.
        if picker.openingFavorites {
            picker.openingFavorites = false
            picker.managing = true
        } else if picker.openingList {
            picker.openingList = false
            detent = .large
            picker.all = true
        } else {
            restoreFocus()
        }
    }

    private func restoreFocus() {
        guard isAnchorMounted, refocus else {
            refocus = false
            return
        }
        refocus = false
        focused.wrappedValue = true
    }
}

private struct PhoneQuickPicker: View {
    let conversation: ConversationModel
    let workspace: BotWorkspace
    let picker: PhoneModelPicker
    private var defaults = PickerDefaults()
    private var resetSettings: RunSettings? { defaults.settings(for: conversation) }
    private var defaultLevel: ReasoningEffort? { resetSettings?.effort }
    @State private var contentHeight: CGFloat = 306

    private var defaultDetail: String {
        guard let id = conversation.modelOptions?.model else { return "" }
        guard let defaultLevel else { return id }
        return id + " · " + phoneEffortTitle(defaultLevel)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                currentModel
                shortcuts
                Divider()
                PhoneReasoningControls(conversation: conversation, picker: picker)
                Divider().padding(.top, 4)
                Button {
                    guard let resetSettings, let route = resetSettings.model else { return }
                    picker.select(route, in: conversation, workspace: workspace,
                                  favorite: PhoneFavorite(model: route, effort: resetSettings.effort))
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.counterclockwise")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(conversation.useProfileDefaults)
                            Text(defaultDetail)
                                .font(.caption).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .disabled(resetSettings == nil)
                .accessibilityIdentifier("modelPicker.reset")
            }
            .buttonStyle(.plain)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 4)
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealHeight: contentHeight, maxHeight: contentHeight)
        .task(id: conversation.resetKey) { await defaults.load(conversation, workspace: workspace) }
    }

    private var currentModel: some View {
        Button(action: picker.showAll) {
            HStack(spacing: 10) {
                Image(systemName: "sparkle")
                    .font(.title2)
                    .foregroundStyle(Theme.warning)
                    .frame(minWidth: 38, minHeight: 38)
                    .background(Theme.warningTint, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(conversation.chipModel.name).font(.title3.bold())
                    if let route = conversation.phonePickerModel.route {
                        Text(route).font(.footnote).foregroundStyle(Theme.secondaryText)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityHint(pickerText("All models"))
        .accessibilityIdentifier("modelPicker.current")
    }

    private var shortcuts: some View {
        let items = PhoneFavorite.load(conversation.favoritesKey)
        return VStack(spacing: 0) {
            HStack {
                Text("Quick Pick").font(.subheadline.weight(.semibold))
                Spacer()
                Button(action: picker.manage) {
                    Image(systemName: "ellipsis").font(.headline)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Manage Favorites")
                .accessibilityIdentifier("modelPicker.favorites")
            }
            if items.isEmpty {
                Button(action: picker.manage) {
                    Label("Add Favorites", systemImage: "plus")
                        .font(.subheadline).frame(maxWidth: .infinity, minHeight: 44)
                        .background(Theme.controlFill, in: Capsule())
                }
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(items, id: \.self) { item in
                        card(item)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func card(_ item: PhoneFavorite) -> some View {
        let available = item.available(in: conversation.modelOptions)
        let selected = available && item.model == conversation.phonePickerModel.selection
            && item.effort == conversation.reasoningEffort
        let subtitle = available ? item.subtitle(conversation.modelOptions) : "Unavailable"
        return Button {
            picker.select(item.model, in: conversation, workspace: workspace, favorite: item)
        } label: {
            HStack(spacing: 6) {
                Text(ModelNames.display(item.model.model))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                Text("·").foregroundStyle(.secondary)
                Text(subtitle).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                    .lineLimit(1).layoutPriority(1)
            }
            .padding(.horizontal, 13).padding(.vertical, 9)
            .background(selected ? Color.accentColor.opacity(0.15) : Theme.controlFill, in: Capsule())
            .overlay { if selected { Capsule().strokeBorder(Color.accentColor) } }
            .frame(minHeight: 44).contentShape(Capsule())
        }
        .disabled(!available)
        .accessibilityLabel(PhonePickerModel.route(item.model) + ", " + subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PhoneFavoritesManager: View {
    let conversation: ConversationModel
    let picker: PhoneModelPicker
    let key: String
    @State private var items: [PhoneFavorite]
    @State private var editing: PhoneFavorite?
    @State private var original: PhoneFavorite?
    @State private var reordering = false

    init(conversation: ConversationModel, picker: PhoneModelPicker) {
        self.conversation = conversation
        self.picker = picker
        key = conversation.favoritesKey
        _items = State(initialValue: PhoneFavorite.load(conversation.favoritesKey))
    }

    private var options: ModelOptions? { conversation.modelOptions }
    private var routes: [ModelSelection] {
        (options?.usableProviders ?? []).flatMap { provider in
            provider.models.compactMap { id in
                provider.isUnavailable(id) ? nil : ModelSelection(provider: provider.slug, model: id)
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items, id: \.self) { item in
                        Button {
                            original = item
                            editing = item
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(PhonePickerModel.route(item.model)).foregroundStyle(.primary)
                                Text(item.available(in: options) ? item.subtitle(options) : "Unavailable")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .onMove { items.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { items.remove(atOffsets: $0) }
                } footer: {
                    Text("Favorites are saved on this device for this profile.")
                }
                Button {
                    let current = conversation.phonePickerModel.selection
                    guard let model = current.flatMap({ routes.contains($0) ? $0 : nil }) ?? routes.first else { return }
                    var item = PhoneFavorite(model: model, effort: conversation.reasoningEffort)
                    if model != current || !item.available(in: options) { item.effort = nil }
                    original = nil
                    editing = item
                } label: {
                    Label("Add Favorite", systemImage: "plus")
                }
                .disabled(routes.isEmpty)
                .accessibilityIdentifier("favorites.add")
                .disabled(reordering)
                if items.count > 1 || reordering {
                    Button {
                        withAnimation { reordering.toggle() }
                    } label: {
                        Label(reordering ? "Finish Reordering" : "Reorder Favorites", systemImage: "arrow.up.arrow.down")
                    }
                    .accessibilityIdentifier("favorites.reorder")
                }
            }
            .environment(\.editMode, .constant(reordering ? .active : .inactive))
            .navigationTitle("Favorites")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { picker.managing = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        guard key == conversation.favoritesKey else { return }
                        PhoneFavorite.save(items, key: key)
                        picker.managing = false
                    }.accessibilityIdentifier("favorites.done")
                }
            }
            .navigationDestination(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
                if let item = editing { editor(item) }
            }
        }
    }

    private func editor(_ item: PhoneFavorite) -> some View {
        let levels = item.levels(in: options)
        let duplicate = item != original && items.contains(item)
        return Form {
            Picker("Model", selection: Binding(get: { item.model }, set: { route in
                var next = PhoneFavorite(model: route, effort: item.effort)
                if !next.available(in: options) { next.effort = nil }
                editing = next
            })) {
                if !routes.contains(item.model) { Text("Unavailable").tag(item.model) }
                ForEach(routes, id: \.self) { route in
                    Text(PhonePickerModel.route(route)).tag(route)
                }
            }.pickerStyle(.navigationLink)
            if !levels.isEmpty {
                Picker("Reasoning effort", selection: Binding(get: { item.effort }, set: {
                    editing = PhoneFavorite(model: item.model, effort: $0)
                })) {
                    Text("Auto").tag(nil as ReasoningEffort?)
                    ForEach(levels) { Text(phoneEffortTitle($0)).tag(Optional($0)) }
                    if let effort = item.effort, !levels.contains(effort) {
                        Text("Unavailable").tag(Optional(effort)).disabled(true)
                    }
                }.pickerStyle(.inline)
            } else if options?.offers(item.model) == true {
                Text("Reasoning is unavailable for this model.").foregroundStyle(.secondary)
                if item.effort != nil { Button("Clear Effort") { editing?.effort = nil } }
            }
            if duplicate { Text("Already in Favorites").foregroundStyle(.secondary) }
            if let original {
                Button("Remove Favorite", role: .destructive) {
                    items.removeAll { $0 == original }
                    editing = nil
                }
            }
        }
        .navigationTitle(original == nil ? "Add Favorite" : "Edit Favorite")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if let original, let index = items.firstIndex(of: original) { items[index] = item }
                    else { items.append(item) }
                    editing = nil
                }
                .disabled(duplicate || !item.available(in: options))
                .accessibilityIdentifier("favorites.save")
            }
        }
    }
}

/// The same native controls in the popover and at the foot of the searchable sheet.
private struct PhoneReasoningControls: View {
    let conversation: ConversationModel
    let picker: PhoneModelPicker
    @Environment(\.dynamicTypeSize) private var typeSize

    private var model: PhonePickerModel { conversation.phonePickerModel }

    private var auto: Binding<Bool> {
        Binding(get: { conversation.reasoningEffort == nil }, set: { enabled in
            guard !model.levels.isEmpty else { return }
            if let level = model.effort(conversation.reasoningEffort) { picker.lastLevel = level }
            conversation.pickEffort(enabled ? nil : model.effort(picker.lastLevel))
        })
    }

    private var index: Binding<Double> {
        Binding(get: {
            let level = model.effort(conversation.reasoningEffort ?? picker.lastLevel)
            return Double(level.flatMap { model.levels.firstIndex(of: $0) } ?? 0)
        }, set: { value in
            let levels = model.levels
            guard conversation.reasoningEffort != nil, !levels.isEmpty else { return }
            let step = min(max(Int(value.rounded()), 0), levels.count - 1)
            picker.lastLevel = levels[step]
            conversation.pickEffort(levels[step])
        })
    }

    var body: some View {
        let levels = model.levels
        let available = !levels.isEmpty
        let title = pickerText("Reasoning effort")
        let value = phoneEffortTitle(model.effort(conversation.reasoningEffort), available: available)
        let stops = available ? levels.count : ReasoningEffort.allCases.count
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        VStack(spacing: 1) {
            layout {
                HStack(spacing: 8) {
                    Text(title).font(.body.weight(.medium))
                    Text(value).font(.subheadline).foregroundStyle(Theme.secondaryText)
                }
                .accessibilityHidden(true)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Toggle(isOn: auto) {
                    Text(pickerText("Auto")).font(.subheadline).foregroundStyle(Theme.secondaryText)
                }
                .toggleStyle(.switch)
                .fixedSize()
                .disabled(!available)
                .accessibilityIdentifier("modelPicker.auto")
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            Slider(value: index, in: 0...Double(max(1, stops - 1)), step: 1) {
                Text(title)
            }
            .frame(minHeight: 44)
            .disabled(!available || auto.wrappedValue || stops == 1)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(value))
            .accessibilityIdentifier("modelPicker.effort")
            ReasoningTicks(count: stops)
            HStack {
                if let first = levels.first, let last = levels.last {
                    Text(first == .off ? phoneEffortTitle(first) : pickerText("Minimum: \(phoneEffortTitle(first))"))
                    Spacer()
                    if first != last { Text(phoneEffortTitle(last)) }
                } else {
                    Text(pickerText("This model doesn't reason."))
                    Spacer()
                }
            }
            .font(.caption)
            .foregroundStyle(Theme.secondaryText)
            .padding(.top, 3)
        }
        .tint(Theme.warning)
    }
}

#endif

private extension PhoneFavorite {
    func subtitle(_ options: ModelOptions?) -> String {
        levels(in: options).isEmpty ? "No reasoning" : phoneEffortTitle(effort)
    }
}

private func phoneEffortTitle(_ effort: ReasoningEffort?, available: Bool = true) -> String {
    guard available else { return ("Not supported") }
    switch effort {
    case nil: return ("Auto")
    case .off: return "Off"
    case .minimal: return ("Minimal")
    case .low: return ("Low")
    case .medium: return ("Medium")
    case .high: return ("High")
    case .xhigh: return ("Extra High")
    case .max: return ("Max")
    }
}

private func pickerText(_ value: String.LocalizationValue) -> String {
    if Device.isPhone {
        let english = Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))
        return String(localized: value, table: "Stats", bundle: english ?? .main, locale: Locale(identifier: "en"))
    }
    return String(localized: value)
}

struct ModelPickerView: View {
    @Bindable var conversation: ConversationModel
    let workspace: BotWorkspace
    let onDone: () -> Void

    #if os(iOS)
    @Environment(PhoneModelPicker.self) private var phonePicker: PhoneModelPicker?
    #endif
    @State private var query = ""
    @State private var expandedProviders: Set<String> = []
    private var defaults = PickerDefaults()
    private var resetSettings: RunSettings? { defaults.settings(for: conversation) }
    private var defaultLevel: ReasoningEffort? { resetSettings?.effort }

    /// This chat's profile's list (`docs/inbox.md` §9), not the gateway's own.
    private var options: ModelOptions? { conversation.modelOptions }
    private var defaultModelName: String? { workspace.defaultModelName(for: conversation.modelProfile) }
    private func refresh() async { await workspace.loadModelOptions(for: conversation.modelProfile, refresh: true) }
    /// "Gateway default", or "Profile default" in another profile, whose own default it is.
    private var defaultTitle: String {
        #if os(iOS)
        if phonePicker != nil { return conversation.useProfileDefaults }
        #endif
        return conversation.runsInAnotherProfile ? String(localized: "Profile default") : String(localized: "Gateway default")
    }

    private var providers: [ModelProvider] {
        options?.usableProviders ?? []
    }

    /// Providers Hermes reports without credentials (`authenticated: false`): shown, not hidden,
    /// with the way to give them a key (`docs/setup.md` §4.3).
    private var needingKeys: [ModelProvider] {
        options?.providers.filter { $0.authenticated == false } ?? []
    }

    @State private var addingKeyFor: ModelProvider?

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            listBody
            #endif
        }
        .task(id: conversation.resetKey) { await defaults.load(conversation, workspace: workspace) }
        .sheet(item: $addingKeyFor) { provider in
            ProviderKeySheet(problem: ProviderProblem(kind: .key(envVar: nil), provider: provider.slug, providerLabel: provider.name),
                             gatewayName: workspace.bot.name) { key in
                try await workspace.saveProviderKey(key, slug: provider.slug)
            }
        }
    }

    /// A provider without a key: its name, and Add Key… when Bot Mode can take one.
    private func needsKeyRow(_ provider: ModelProvider) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.name).foregroundStyle(Theme.primaryText)
                Text(provider.warning ?? String(localized: "No key on \(workspace.bot.name)"))
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
            }
            Spacer()
            if workspace.roster?.isConnected == true {
                Button("Add Key…") { addingKeyFor = provider }
                    .cardButton()
                    .controlSize(.small)
            }
        }
    }

    #if os(macOS)
    private enum MacPage { case quick, search, favorites, edit }
    private enum MacFocus: Hashable { case quick, search }
    @FocusState private var focus: MacFocus?
    @State private var page = MacPage.quick
    @State private var items: [PhoneFavorite] = []
    @State private var key = ""
    @State private var editing: PhoneFavorite?
    @State private var original: PhoneFavorite?
    @State private var lastManual: ReasoningEffort = .medium
    @State private var cursor: ModelSelection?
    @State private var quickHeight: CGFloat = 330
    private var current: PhonePickerModel { conversation.phonePickerModel }
    private var routes: [ModelSelection] {
        providers.flatMap { provider in
            provider.models.compactMap { id in
                provider.isUnavailable(id) ? nil : ModelSelection(provider: provider.slug, model: id)
            }
        }
    }
    private func openSearch(_ text: String = "") {
        query = text
        page = .search
        cursor = nil
    }
    private func back() {
        switch page {
        case .quick: onDone()
        case .edit: page = .favorites
        case .favorites, .search:
            items = PhoneFavorite.load(key)
            page = .quick
        }
    }
    private var macBody: some View {
        Group {
            switch page {
            case .quick: macQuick
            case .search: macModelList
            case .favorites: macManager
            case .edit: if let editing { macEditor(editing) }
            }
        }
        .frame(width: 410)
        .environment(\.locale, Locale(identifier: "en"))
        .onExitCommand(perform: back)
        .onChange(of: conversation.favoritesKey, initial: true) { _, next in
            key = next
            items = PhoneFavorite.load(next)
            page = .quick
        }
        .task(id: conversation.modelProfile) { await workspace.loadModelOptions(for: conversation.modelProfile) }
    }
    private var macQuick: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Button { openSearch() } label: {
                    HStack(spacing: 11) {
                        Image(systemName: "sparkle").font(.title).foregroundStyle(.orange)
                            .frame(width: 38, height: 38).background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(conversation.chipModel.name).font(.system(size: 16, weight: .semibold))
                            if let route = current.route { Text(route).foregroundStyle(.secondary).font(.callout) }
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("/").padding(.horizontal, 6).background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 4))
                        Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.accessibilityIdentifier("modelPicker.current")
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Quick Pick").fontWeight(.semibold)
                        Spacer()
                        Button { page = .favorites } label: { Image(systemName: "ellipsis").frame(width: 30, height: 22).contentShape(Rectangle()) }
                            .help("Manage Favorites").accessibilityIdentifier("modelPicker.favorites")
                    }
                    if items.isEmpty {
                        Button { page = .favorites } label: {
                            Label("Add Favorites", systemImage: "plus").frame(maxWidth: .infinity).padding(8).background(Theme.controlFill, in: Capsule())
                        }
                    } else {
                        FlowLayout(spacing: 7) {
                            ForEach(items, id: \.self) { item in macCapsule(item) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !current.levels.isEmpty {
                    Divider()
                    macLevels
                }
                Divider()
                Button {
                    guard let resetSettings, let route = resetSettings.model else { return }
                    apply(route, reset: resetSettings)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.counterclockwise").font(.title3)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Restore Defaults")
                            if let id = options?.model ?? defaultModelName {
                                Text(ModelNames.display(id) + (defaultLevel.map { " · " + phoneEffortTitle($0) } ?? ""))
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.disabled(resetSettings == nil)
                    .accessibilityIdentifier("modelPicker.reset")
            }
            .buttonStyle(.plain).padding(17)
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { quickHeight = $0 }
        }
        .frame(height: min(quickHeight, 480))
        .focusable().focusEffectDisabled().focused($focus, equals: .quick)
        .onAppear { focus = .quick }
        .onKeyPress(phases: .down) { key in
            guard key.modifiers.intersection([.command, .option, .control]).isEmpty,
                  let first = key.characters.unicodeScalars.first,
                  CharacterSet.alphanumerics.contains(first) || key.characters == "/" else { return .ignored }
            openSearch(key.characters == "/" ? "" : key.characters)
            return .handled
        }
    }
    private func apply(_ route: ModelSelection, favorite: PhoneFavorite? = nil, reset: RunSettings? = nil) {
        guard conversation.modelConfirmation == nil else { return }
        guard options?.offers(route) == true else { return }
        conversation.pickModel(route)
        if let favorite { conversation.pickEffort(favorite.effort) }
        else if let reset {
            conversation.pickEffort(reset.effort)
            if let level = reset.effort { lastManual = level }
        } else { conversation.pickEffort(current.effort(conversation.reasoningEffort)) }
        workspace.rememberModelChoice(route, effort: conversation.reasoningEffort, profile: conversation.modelProfile)
        if favorite != nil { onDone() } else { page = .quick }
    }
    private func macCapsule(_ item: PhoneFavorite) -> some View {
        let available = item.available(in: options)
        let selected = available && current.selection == item.model && conversation.reasoningEffort == item.effort
        return Button { apply(item.model, favorite: item) } label: {
            HStack(spacing: 5) {
                Text(ModelNames.display(item.model.model)).fontWeight(.medium).truncationMode(.middle)
                Text("· " + (available ? item.subtitle(options) : "Unavailable"))
                    .foregroundStyle(selected ? Color.accentColor : Theme.secondaryText).layoutPriority(1)
            }.font(.system(size: 12)).lineLimit(1).padding(.horizontal, 11).padding(.vertical, 7)
                .background(selected ? Color.accentColor.opacity(0.13) : Theme.controlFill, in: Capsule())
                .overlay { if selected { Capsule().strokeBorder(Color.accentColor) } }
                .contentShape(Capsule())
        }.disabled(!available).help(PhonePickerModel.route(item.model))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private var macLevels: some View {
        let effort = current.effort(conversation.reasoningEffort)
        return VStack(spacing: 9) {
            HStack {
                Text("Reasoning effort").fontWeight(.semibold)
                Text(phoneEffortTitle(effort)).foregroundStyle(.secondary)
                Spacer()
                Toggle("Auto", isOn: Binding(get: { effort == nil }, set: { enabled in
                    if let effort { lastManual = effort }
                    conversation.pickEffort(enabled ? nil : current.effort(lastManual))
                })).toggleStyle(.switch).controlSize(.small).accessibilityIdentifier("modelPicker.auto")
            }
            HStack(spacing: 2) {
                ForEach(current.levels) { level in
                    Button {
                        lastManual = level
                        conversation.pickEffort(level)
                    } label: {
                        Text(phoneEffortTitle(level)).font(.system(size: 12, weight: level == effort ? .semibold : .regular))
                            .lineLimit(1).fixedSize().padding(.horizontal, 3).frame(maxWidth: .infinity, minHeight: 26)
                            .background(level == effort ? Theme.rowSelected : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .foregroundStyle(level == effort ? Color.accentColor : Theme.primaryText).contentShape(Rectangle())
                    }.accessibilityAddTraits(level == effort ? .isSelected : [])
                }
            }.padding(3).background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 9))
        }
    }

    private func startEditing(_ item: PhoneFavorite?) {
        original = item
        if let item { editing = item }
        else if let model = current.selection ?? routes.first {
            editing = PhoneFavorite(model: model, effort: current.effort(conversation.reasoningEffort))
        } else { return }
        page = .edit
    }
    private var macManager: some View {
        VStack(spacing: 12) {
            HStack {
                Button("Cancel", action: back)
                Spacer()
                Text("Favorites").fontWeight(.semibold)
                Spacer()
                Button("Done") {
                    guard conversation.favoritesKey == key else { return }
                    PhoneFavorite.save(items, key: key)
                    page = .quick
                }.keyboardShortcut(.defaultAction).accessibilityIdentifier("favorites.done")
            }
            ScrollView {
                VStack(spacing: 9) {
                    ForEach(Array(items.enumerated()), id: \.element) { index, item in
                        HStack {
                            Button { startEditing(item) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(ModelNames.display(item.model.model)).lineLimit(1).truncationMode(.middle)
                                    Text(item.available(in: options) ? item.subtitle(options) : "Unavailable").font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(PhonePickerModel.route(item.model))
                            Button("Move Up", systemImage: "arrow.up") { items.swapAt(index, index - 1) }.disabled(index == 0)
                            Button("Move Down", systemImage: "arrow.down") { items.swapAt(index, index + 1) }.disabled(index + 1 == items.count)
                            Button("Remove Favorite", systemImage: "minus.circle") { items.removeAll { $0 == item } }
                        }.labelStyle(.iconOnly)
                    }
                }
            }.frame(height: CGFloat(min(6, max(1, items.count))) * 46)
            Divider()
            Button("Add Favorite", systemImage: "plus") { startEditing(nil) }
                .disabled(routes.isEmpty).accessibilityIdentifier("favorites.add")
        }.padding(16)
    }
    private func macEditor(_ item: PhoneFavorite) -> some View {
        let duplicate = item != original && items.contains(item)
        let levels = item.levels(in: options)
        return VStack(alignment: .leading, spacing: 16) {
            Text(original == nil ? "Add Favorite" : "Edit Favorite").font(.headline)
            Picker("Model", selection: Binding(get: { item.model }, set: { route in
                var next = PhoneFavorite(model: route, effort: item.effort)
                if !next.available(in: options) { next.effort = nil }
                editing = next
            })) {
                if !routes.contains(item.model) { Text("Unavailable").tag(item.model) }
                ForEach(routes, id: \.self) { route in Text(PhonePickerModel.route(route)).tag(route) }
            }
            if !levels.isEmpty {
                Picker("Reasoning effort", selection: Binding(get: { item.effort }, set: {
                    editing = PhoneFavorite(model: item.model, effort: $0)
                })) {
                    Text("Auto").tag(nil as ReasoningEffort?)
                    ForEach(levels) { Text(phoneEffortTitle($0)).tag(Optional($0)) }
                    if let effort = item.effort, !levels.contains(effort) { Text("Unavailable").tag(Optional(effort)).disabled(true) }
                }
            } else if item.effort != nil { Button("Clear Effort") { editing?.effort = nil } }
            HStack {
                if duplicate { Text("Already in Favorites").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", action: back)
                Button("Save") {
                    if let original, let index = items.firstIndex(of: original) { items[index] = item }
                    else { items.append(item) }
                    page = .favorites
                }.disabled(duplicate || !item.available(in: options))
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("favorites.save")
            }
        }.padding(18)
    }
    private var matches: [ModelSelection] {
        providers.flatMap { provider in
            visibleModels(for: provider).compactMap { id in
                provider.isUnavailable(id) ? nil : ModelSelection(provider: provider.slug, model: id)
            }
        }
    }
    private func moveCursor(_ delta: Int) {
        let list = matches
        guard !list.isEmpty else { return }
        let index = cursor.flatMap { list.firstIndex(of: $0) } ?? 0
        cursor = list[(index + delta + list.count) % list.count]
    }
    /// Search, then the models with their provider and price.
    private var macModelList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button("Back", systemImage: "chevron.left", action: back).labelStyle(.iconOnly).buttonStyle(.plain)
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.tertiaryText)
                TextField("Search models", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .search)
                    .onAppear { focus = .search; cursor = matches.first }
                    .onChange(of: matches) { _, list in cursor = list.first }
                    .onSubmit { if let pick = cursor ?? matches.first { apply(pick) } }
                    .onKeyPress(.downArrow) { moveCursor(1); return .handled }
                    .onKeyPress(.upArrow) { moveCursor(-1); return .handled }
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(8)
            ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 2) {
                    if !query.isEmpty && matches.isEmpty { Text("No available matches").foregroundStyle(.secondary).padding() }
                    ForEach(providers) { provider in
                        let models = visibleModels(for: provider)
                        if !models.isEmpty {
                            Divider().padding(.vertical, 4)
                            ForEach(models, id: \.self) { model in
                                macRow(
                                    title: ModelNames.display(model),
                                    model: model,
                                    subtitle: [provider.name, provider.isCurrent && model == options?.model ? String(localized: "Default") : nil, provider.pricing?[model].flatMap(shortPrice)].compactMap { $0 }.joined(separator: " · "),
                                    isSelected: current.selection == ModelSelection(provider: provider.slug, model: model),
                                    isDisabled: provider.isUnavailable(model)
                                ) {
                                    apply(ModelSelection(provider: provider.slug, model: model))
                                }
                                .id(ModelSelection(provider: provider.slug, model: model))
                                .background(cursor == ModelSelection(provider: provider.slug, model: model) ? Theme.controlFill : .clear, in: RoundedRectangle(cornerRadius: 6))
                            }
                            if query.isEmpty && provider.models.count > models.count {
                                Button("Show all \(provider.models.count)") { expandedProviders.insert(provider.slug) }
                                    .buttonStyle(.plain)
                                    .font(.caption)
                                    .foregroundStyle(Theme.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                            }
                        }
                    }
                    if !needingKeys.isEmpty {
                        Divider().padding(.vertical, 4)
                        ForEach(needingKeys) { provider in
                            needsKeyRow(provider)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                        }
                    }
                    if options == nil, let error = workspace.modelOptionsError(for: conversation.modelProfile) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(error).font(.caption).foregroundStyle(Theme.secondaryText)
                            Button("Try Again") { Task { await refresh() } }
                                .controlSize(.small)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    } else if options == nil {
                        SkeletonRows(count: 3).padding(10)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
            .onChange(of: cursor) { _, target in if let target { proxy.scrollTo(target) } }
            }
            Divider()
            HStack {
                Text(providers.isEmpty ? String(localized: "No other models on this gateway") : String(localized: "\(providers.reduce(0) { $0 + $1.models.count }) models"))
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                Spacer()
                Button {
                    Task { await refresh() }
                } label: {
                    if workspace.isRefreshingModels {
                        Spinner(size: .mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.secondaryText)
                .help("Refresh models from all providers")
                .disabled(workspace.isRefreshingModels)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
        }
        .frame(height: 380)
    }

    /// One row of the popover's model column. `model` is the id the gateway sends with
    /// (`anthropic/claude-sonnet-4.6`), under the name it's read as, so the Mac shows what the
    /// iPhone has always shown and the person can tell two models apart whose names read alike.
    private func macRow(
        title: String, model: String? = nil, subtitle: String?,
        isSelected: Bool, isDisabled: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .opacity(isSelected ? 1 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.callout)
                        .foregroundStyle(isDisabled ? Theme.tertiaryText : Theme.primaryText)
                    if let model, !model.isEmpty, model != title {
                        Text(model)
                            .font(.caption)
                            .foregroundStyle(isDisabled ? Theme.tertiaryText : Theme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(Theme.tertiaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(isSelected ? Theme.rowSelected : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func shortPrice(_ pricing: ModelProvider.Pricing) -> String? {
        if pricing.free == true { return String(localized: "Free") }
        guard let input = pricing.input, let output = pricing.output else { return nil }
        return "\(input) / \(output)"
    }
    #endif

    private var listBody: some View {
        NavigationStack {
            List {
                if !Device.isPhone || query.isEmpty {
                    Section {
                        row(
                            title: defaultTitle,
                            subtitle: defaultModelName,
                            isSelected: resetSettings != nil && conversation.model == resetSettings?.model && conversation.reasoningEffort == defaultLevel,
                            isDisabled: resetSettings == nil
                        ) {
                            guard let resetSettings, let route = resetSettings.model else { return }
                            #if os(iOS)
                            if let phonePicker {
                                phonePicker.select(route, in: conversation, workspace: workspace,
                                                   favorite: PhoneFavorite(model: route, effort: resetSettings.effort))
                                return
                            }
                            #endif
                            conversation.pickEffort(resetSettings.effort)
                            select(route)
                        }
                    }
                }
                ForEach(providers) { provider in
                    let models = visibleModels(for: provider)
                    if !models.isEmpty {
                        Section {
                            ForEach(models, id: \.self) { model in
                                row(
                                    title: ModelNames.display(model),
                                    subtitle: subtitle(for: model, provider: provider),
                                    isSelected: conversation.model == ModelSelection(provider: provider.slug, model: model),
                                    isDisabled: provider.isUnavailable(model)
                                ) {
                                    select(ModelSelection(provider: provider.slug, model: model))
                                }
                            }
                            if query.isEmpty && provider.models.count > models.count {
                                Button("Show all \(provider.models.count)") {
                                    expandedProviders.insert(provider.slug)
                                }
                                .font(.footnote.weight(.medium))
                            }
                        } header: {
                            HStack {
                                Text(provider.name)
                                if provider.isCurrent {
                                    Text(pickerText("Default"))
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Theme.surfaceRaised, in: Capsule())
                                }
                            }
                        } footer: {
                            if let warning = provider.warning {
                                Text(warning)
                            }
                        }
                    }
                }
                if !needingKeys.isEmpty {
                    Section {
                        ForEach(needingKeys) { provider in
                            needsKeyRow(provider)
                        }
                    } header: {
                        Text("Needs a key")
                    } footer: {
                        Text("Hermes on \(workspace.bot.name) has no key for these. Or add one there with `hermes model`.")
                    }
                }
                if options == nil, let error = workspace.modelOptionsError(for: conversation.modelProfile) {
                    Section {
                        Text(error).foregroundStyle(Theme.secondaryText)
                        Button(pickerText("Try Again")) { Task { await refresh() } }
                    }
                } else if options == nil {
                    Section { SkeletonRows(count: 3) }
                } else if providers.isEmpty {
                    Section {
                        Text("Hermes didn't report any other models. Configure providers with `hermes model` on the gateway.")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
            }
            #if os(macOS)
            .listStyle(.inset)
            #else
            .listStyle(.insetGrouped)
            #endif
            // The reasoning controls stay under the list while it scrolls (`docs/composer.md` §1).
            .safeAreaInset(edge: .bottom, spacing: 0) {
                #if os(iOS)
                if let phonePicker {
                    PhoneReasoningControls(conversation: conversation, picker: phonePicker)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.bar)
                } else {
                    ReasoningSheetBar(conversation: conversation)
                }
                #else
                ReasoningSheetBar(conversation: conversation)
                #endif
            }
            #if os(iOS)
            // Under the title, not at the bottom: the reasoning controls own the bottom edge.
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: phonePicker == nil ? Text("Search models") : Text(pickerText("Search by name or model ID")))
            .navigationTitle(phonePicker == nil ? Text("Model") : Text(pickerText("All models")))
            #else
            .searchable(text: $query, prompt: "Search models")
            .navigationTitle("Model")
            #endif
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(pickerText("Done"), action: onDone)
                }
                ToolbarItem(placement: Self.refreshPlacement) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        if workspace.isRefreshingModels {
                            Spinner()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .help("Refresh models from all providers")
                    .accessibilityLabel(pickerText("Refresh models"))
                    .disabled(workspace.isRefreshingModels)
                }
            }
        }
    }

    private static var refreshPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .automatic
        #endif
    }

    private func visibleModels(for provider: ModelProvider) -> [String] {
        #if os(macOS)
        return provider.models.filter { id in
            query.isEmpty || provider.name.localizedCaseInsensitiveContains(query)
                || ModelNames.display(id).localizedCaseInsensitiveContains(query)
                || PhonePickerModel.route(.init(provider: provider.slug, model: id)).localizedCaseInsensitiveContains(query)
        }
        #else
        #if os(iOS)
        if phonePicker != nil {
            guard !query.isEmpty else { return provider.models }
            return provider.models.filter { model in
                provider.name.localizedCaseInsensitiveContains(query)
                    || ModelNames.display(model).localizedCaseInsensitiveContains(query)
                    || PhonePickerModel.route(.init(provider: provider.slug, model: model)).localizedCaseInsensitiveContains(query)
            }
        }
        #endif
        if !query.isEmpty {
            return provider.models.filter {
                $0.localizedCaseInsensitiveContains(query) || provider.name.localizedCaseInsensitiveContains(query)
            }
        }
        if expandedProviders.contains(provider.slug) {
            return provider.models
        }
        let featured = (provider.featuredModels ?? []).filter(provider.models.contains)
        var shortlist = featured.isEmpty ? Array(provider.models.prefix(6)) : featured
        if let selected = conversation.model, selected.provider == provider.slug, !shortlist.contains(selected.model) {
            shortlist.insert(selected.model, at: 0)
        }
        return shortlist
        #endif
    }

    private func subtitle(for model: String, provider: ModelProvider) -> String? {
        let price = provider.pricing?[model].flatMap(priceLabel)
        #if os(iOS)
        if phonePicker != nil {
            let route = PhonePickerModel.route(.init(provider: provider.slug, model: model))
            return price.map { "\(route) · \($0)" } ?? route
        }
        #endif
        return model.contains("/") ? model : price
    }

    private func priceLabel(_ pricing: ModelProvider.Pricing) -> String? {
        if pricing.free == true { return pickerText("Free") }
        guard let input = pricing.input, let output = pricing.output else { return nil }
        return pickerText("\(input) in · \(output) out per 1M")
    }

    private func select(_ selection: ModelSelection?) {
        #if os(iOS)
        if let phonePicker {
            phonePicker.select(selection, in: conversation, workspace: workspace)
            return
        }
        #endif
        conversation.pickModel(selection)
        workspace.rememberModelChoice(selection, effort: conversation.reasoningEffort, profile: conversation.modelProfile)
        onDone()
    }

    private func row(title: String, subtitle: String?, isSelected: Bool, isDisabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(isDisabled ? Theme.tertiaryText : Theme.primaryText)
                    if let subtitle, subtitle != title {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.tertiaryText)
                            .lineLimit(Device.isPhone ? nil : 1)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.primaryText)
                }
            }
            .frame(maxWidth: .infinity, minHeight: Device.isPhone ? 44 : nil, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ReasoningTicks: View {
    let count: Int
    /// The slider's thumb is a capsule 35 pt wide (measured on iOS 26), so its centre travels
    /// the track inset by half that at each end; the marks sit under those centres.
    private static let thumbWidth: CGFloat = 35

    /// Line up the stops with the thumb's centre at each end of the track.
    var body: some View {
        GeometryReader { proxy in
            let inset = Self.thumbWidth / 2
            let span = max(proxy.size.width - inset * 2, 1)
            ForEach(0..<count, id: \.self) { step in
                Capsule()
                    .fill(Theme.tertiaryText)
                    .frame(width: 2, height: 5)
                    .position(
                        x: inset + span * CGFloat(step) / CGFloat(max(1, count - 1)),
                        y: 2.5
                    )
            }
        }
        .frame(height: 5)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The iPad's reasoning controls, pinned under the model list (`docs/composer.md` §1): Auto,
/// and the seven-tick ladder for the next turn. Picking a level leaves the sheet open.
private struct ReasoningSheetBar: View {
    @Bindable var conversation: ConversationModel

    /// The last level picked here, so turning Auto off returns to it rather than a default.
    @State private var lastLevel: ReasoningEffort = .medium

    private static let levels = ReasoningEffort.allCases
    private var support: ModelReasoningSupport { conversation.chipReasoningSupport }
    private var isAuto: Bool { conversation.reasoningEffort == nil }
    private var currentLevel: ReasoningEffort { conversation.reasoningEffort ?? lastLevel }

    private var auto: Binding<Bool> {
        Binding(
            get: { conversation.reasoningEffort == nil },
            set: { on in conversation.pickEffort(on ? nil : lastLevel) }
        )
    }

    /// The slider's seven steps, Off…Max, as the ladder's order.
    private var index: Binding<Double> {
        Binding(
            get: { Double(Self.levels.firstIndex(of: conversation.reasoningEffort ?? lastLevel) ?? 3) },
            set: { value in
                var position = min(max(Int(value.rounded()), 0), Self.levels.count - 1)
                // A model that can't turn reasoning off stops at Minimal.
                if position == 0, !support.canDisable { position = 1 }
                let level = Self.levels[position]
                lastLevel = level
                conversation.pickEffort(level)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Reasoning")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                if !isAuto, support.isSupported {
                    Text(ReasoningNames.title(for: currentLevel))
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
                Spacer()
                Text("Auto")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                Toggle("Auto", isOn: auto)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Theme.ink)
                    // `labelsHidden` takes the switch's own name with the words drawn beside it.
                    .accessibilityLabel(Text("Auto"))
                    .disabled(!support.isSupported)
            }
            // Seven stops, Off…Max; Off is where a model that can't turn reasoning off stops
            // (`index` clamps it). The marks under the track are drawn here: this SDK's stepped
            // slider leaves them out (its `ticks:` labels don't show on iOS either).
            Slider(value: index, in: 0...Double(Self.levels.count - 1), step: 1) {
                Text("Reasoning")
            }
            .tint(Theme.ink)
            .disabled(isAuto || !support.isSupported)
            .accessibilityLabel(Text("Reasoning effort"))
            .accessibilityValue(Text(reasoningValue))
            ReasoningTicks(count: Self.levels.count)
            HStack {
                Text("Off")
                Spacer()
                Text("Max")
            }
            .font(.caption2)
            .foregroundStyle(Theme.tertiaryText)
            .padding(.top, -4)
            if let note = reasoningNote(support) {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
        .onAppear {
            if let level = conversation.reasoningEffort { lastLevel = level }
        }
        .onChange(of: conversation.reasoningEffort) { _, level in
            if let level { lastLevel = level }
        }
    }

    private var reasoningValue: String {
        guard support.isSupported else { return String(localized: "Not available") }
        return isAuto ? String(localized: "Auto") : ReasoningNames.title(for: currentLevel)
    }
}

/// Why the reasoning controls can't be used, when they can't.
private func reasoningNote(_ support: ModelReasoningSupport) -> String? {
    if !support.isSupported { return String(localized: "This model doesn't reason.") }
    if !support.canDisable { return String(localized: "This model can't turn reasoning off.") }
    return nil
}