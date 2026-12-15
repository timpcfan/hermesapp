import HermesKit
import SwiftUI

/// View Agent → Skills (`AGENT-DESIGN.md` §2.3 & §3 #8): per-profile skills list grouped into
/// Enabled / Disabled with search, per-row enable/disable toggle (`BackendClient.setSkillEnabled`),
/// and "Use in Chat". Falls back to existing `SkillsView` on legacy connections without a backend.
struct AgentSkillsView: View {
    @Bindable var model: AgentOverviewModel
    let onUseInChat: () -> Void

    @State private var query = ""
    @State private var showsFullLibrary = false

    private var filteredSkills: [Skill] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return model.skills }
        return model.skills.filter { skill in
            skill.name.localizedStandardContains(trimmed)
                || (skill.description?.localizedStandardContains(trimmed) ?? false)
                || (skill.category?.localizedStandardContains(trimmed) ?? false)
        }
    }

    private var enabledSkills: [Skill] {
        filteredSkills
            .filter { $0.enabled != false }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var disabledSkills: [Skill] {
        filteredSkills
            .filter { $0.enabled == false }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Group {
            if model.roster == nil {
                SkillsView(workspace: model.workspace)
            } else {
                skillsForm
            }
        }
    }

    private var skillsForm: some View {
        Form {
            if !model.hasLoadedSkills && model.isOnline {
                Section { SkeletonRows() }
            } else if let error = model.skillsError, model.skills.isEmpty {
                Section {
                    StateMessage(
                        symbol: "exclamationmark.triangle",
                        title: String(localized: "Couldn't load skills"),
                        message: error,
                        actionTitle: String(localized: "Try Again")
                    ) {
                        Task { await model.loadSkills() }
                    }
                }
            } else if model.skills.isEmpty {
                Section {
                    StateMessage(
                        symbol: "sparkles",
                        title: String(localized: "No skills yet"),
                        message: String(localized: "Skills for \(model.title) appear here once installed on \(model.serverName).")
                    )
                }
            } else if filteredSkills.isEmpty {
                Section {
                    ContentUnavailableView.search(text: query)
                }
            } else {
                if !enabledSkills.isEmpty {
                    Section {
                        ForEach(enabledSkills) { skill in
                            skillRow(skill)
                        }
                    } header: {
                        countedHeader(String(localized: "Enabled"), enabledSkills.count)
                    }
                }

                if !disabledSkills.isEmpty {
                    Section {
                        ForEach(disabledSkills) { skill in
                            skillRow(skill)
                        }
                    } header: {
                        countedHeader(String(localized: "Disabled"), disabledSkills.count)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Skills")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $query, prompt: String(localized: "Search skills"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Library", systemImage: "books.vertical") {
                    showsFullLibrary = true
                }
                .help("Open full Skills library")
            }
        }
        .navigationDestination(isPresented: $showsFullLibrary) {
            SkillsView(workspace: model.workspace)
        }
        .task(id: model.isOnline) {
            if model.isOnline && !model.hasLoadedSkills {
                await model.loadSkills()
            }
        }
        .refreshable {
            await model.loadSkills()
        }
        .alert(
            String(localized: "Couldn't update skill"),
            isPresented: Binding(
                get: { model.skillActionError != nil },
                set: { if !$0 { model.skillActionError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.skillActionError ?? "")
        }
    }

    private func skillRow(_ skill: Skill) -> some View {
        let isEnabled = skill.enabled != false
        let isLocked = skill.locked == true
        let isBusy = model.togglingSkills.contains(skill.name)

        return HStack(spacing: 12) {
            GlyphTile(symbol: SkillGlyph.symbol(for: skill), size: 30)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(skill.name)
                        .font(.body)
                        .foregroundStyle(Theme.primaryText)
                        .lineLimit(1)
                    if let category = skill.category, !category.isEmpty {
                        TagLabel(title: category, isSmall: true)
                    }
                }
                if let description = skill.description, !description.isEmpty {
                    Text(description)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            if isBusy {
                Spinner(size: .small)
            } else {
                Toggle("", isOn: Binding(
                    get: { isEnabled },
                    set: { newValue in
                        Task { await model.setSkillEnabled(skill, enabled: newValue) }
                    }
                ))
                .labelsHidden()
                .disabled(isLocked || !model.isOnline)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Use in Chat", systemImage: "bubble.left") {
                useSkill(skill)
            }
            if !isLocked {
                Button(isEnabled ? "Disable" : "Enable", systemImage: isEnabled ? "pause.circle" : "checkmark.circle") {
                    Task { await model.setSkillEnabled(skill, enabled: !isEnabled) }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func useSkill(_ skill: Skill) {
        model.workspace.use(skill, in: model.targetProfile)
        onUseInChat()
    }
}
