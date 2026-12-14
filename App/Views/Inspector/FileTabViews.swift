import HermesKit
import HermesMarkdown
import SwiftUI

// MARK: - Files

/// The Files tab: the chat's folder as a tree (`fileTreeRow`) with git letters. A file opens in
/// its own File tab.
struct FilesTabView: View {
    let inspector: InspectorModel
    let tree: FileTreeModel
    var selectedPath: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                if let error = tree.errors[tree.root] {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(Theme.danger)
                        .padding(10)
                }
                ForEach(tree.rows, id: \.entry.path) { row in
                    FileTreeRow(entry: row.entry, depth: row.depth, isExpanded: tree.expanded.contains(row.entry.path),
                                letter: row.entry.isDirectory ? nil : tree.letter(for: row.entry.path),
                                isSelected: row.entry.path == selectedPath) {
                        if row.entry.isDirectory {
                            withAnimation(Theme.snappy) { tree.toggle(row.entry) }
                        } else {
                            inspector.openFile(row.entry.path)
                        }
                    }
                }
                if tree.loading.contains(tree.root), tree.rows.isEmpty {
                    SkeletonRows(count: 4, twoLines: false)
                        .padding(12)
                }
            }
            .padding(6)
        }
        .refreshable { await tree.refresh() }
        .task { await tree.loadIfNeeded() }
    }
}

/// `fileTreeRow`: disclosure, folder or file glyph, name, git letter.
private struct FileTreeRow: View {
    let entry: WorkspaceEntry
    let depth: Int
    let isExpanded: Bool
    let letter: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.tertiaryText)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .opacity(entry.isDirectory ? 1 : 0)
                    .frame(width: 8)
                Image(systemName: entry.isDirectory ? "folder" : "doc")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 13)
                Text(entry.name)
                    .font(.footnote.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let letter {
                    Text(letter)
                        .font(.caption2.weight(.semibold).monospaced())
                        .foregroundStyle(GitLetter.color(letter))
                }
            }
            .padding(.leading, 4 + CGFloat(depth) * 10)
            .padding(.trailing, 6)
            .frame(minHeight: 26)
            .background(isSelected ? Theme.rowSelected : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(entry.name)
        .accessibilityLabel(Text(accessibility))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var accessibility: String {
        var parts = [entry.name, entry.isDirectory ? String(localized: "folder") : String(localized: "file")]
        if let letter { parts.append(GitLetter.name(letter)) }
        if entry.isDirectory { parts.append(isExpanded ? String(localized: "expanded") : String(localized: "collapsed")) }
        return parts.joined(separator: ", ")
    }
}

/// Git status letters and their colours (`changeRow`, `fileTreeRow`).
enum GitLetter {
    static func color(_ letter: String) -> Color {
        switch letter {
        case "A": Theme.success
        case "D", "U": Theme.danger
        default: Theme.warning
        }
    }

    static func name(_ letter: String) -> String {
        switch letter {
        case "A": String(localized: "added")
        case "D": String(localized: "deleted")
        case "U": String(localized: "conflict")
        case "R": String(localized: "renamed")
        default: String(localized: "modified")
        }
    }
}

// MARK: - File

/// A File tab (`macInspectorFiles`): the path, Edited and Save, then the code with line numbers;
/// a picture or video shows as media. Wide panels keep the project tree beside it.
struct FileTabView: View {
    let inspector: InspectorModel
    let editor: FileEditorModel

    @State private var width: CGFloat = 0

    private var treeRoot: String? {
        guard let root = inspector.workingFolder, editor.path.hasPrefix(root) else { return nil }
        return root
    }

    private var showsTree: Bool {
        treeRoot != nil && InspectorCodeLayout.showsFileTree(panelWidth: Double(width), manualOverride: editor.showsFileTreeOverride)
    }

    var body: some View {
        HStack(spacing: 0) {
            if showsTree, let root = treeRoot {
                FilesTabView(inspector: inspector, tree: inspector.tree(root: root), selectedPath: editor.path)
                    .frame(width: CGFloat(InspectorCodeLayout.fileTreeWidth(forPanelWidth: Double(width))))
                    .task { await inspector.tree(root: root).reveal(editor.path) }
                Divider().overlay(Theme.hairline)
            }
            // A picture or video opens as media, never read as text (docs/inspector.md §2.8).
            if let type = MediaFileType(path: editor.path) {
                FileMediaView(inspector: inspector, path: editor.path, type: type)
                    .id(editor.path)
            } else {
                FileEditorView(
                    inspector: inspector,
                    editor: editor,
                    canToggleTree: treeRoot != nil,
                    showsTree: showsTree,
                    onToggleTree: {
                        withAnimation(Theme.snappy) {
                            editor.showsFileTreeOverride = !showsTree
                        }
                    }
                )
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct FileEditorView: View {
    let inspector: InspectorModel
    let editor: FileEditorModel
    let canToggleTree: Bool
    let showsTree: Bool
    let onToggleTree: () -> Void

    @AppStorage(PreferenceKey.wrapsCodeLines) private var wrapsLines = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.hairline)
            if let conflict = editor.conflict, case .changedOnGateway = conflict {
                conflictNote
            }
            if let error = editor.saveError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.dangerWash)
            }
            if let reason = editor.markdownFallbackReason {
                fallbackNote(for: reason)
            }
            content
            if editor.hasLoaded {
                Divider().overlay(Theme.hairline)
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(Theme.tertiaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .frame(height: 24)
            }
        }
        .task { await editor.loadIfNeeded() }
    }

    private var header: some View {
        let pathParts = InspectorCodeLayout.splitRelativePath(relativePath)
        return HStack(spacing: 8) {
            if canToggleTree {
                // The button looks the same whether the tree is showing or not: the tree beside
                // it is the state, and a filled button here read as a second, unrelated control.
                Button(action: onToggleTree) {
                    Image(systemName: "list.bullet.indent")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.primaryText)
                        .frame(width: 28, height: 28)
                        .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(showsTree ? "Hide File Tree" : "Show File Tree")
                .accessibilityLabel("File Tree")
                .accessibilityValue(showsTree ? Text("Shown") : Text("Hidden"))
                .accessibilityAddTraits(.isToggle)
            }
            HStack(spacing: 0) {
                if let directory = pathParts.directory {
                    Text(directory)
                        .font(.caption)
                        .foregroundStyle(Theme.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(pathParts.fileName)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .help(editor.path)
            if editor.isEdited {
                TagLabel(title: String(localized: "Edited"), style: .warning)
            }
            if editor.hasLoaded, !editor.isBinary, editor.isMarkdownFile, editor.markdownFallbackReason == nil {
                Picker("View", selection: Binding(get: { editor.markdownMode }, set: { editor.markdownMode = $0 })) {
                    Text("Preview").tag(MarkdownFilePreview.Mode.preview)
                    Text("Source").tag(MarkdownFilePreview.Mode.source)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Markdown View")
            }
            if !editor.showsMarkdownPreview {
                // Ink while on, matching TurnChangesTabView's wrap toggle (`wrapLinesToggle`).
                Button {
                    wrapsLines.toggle()
                } label: {
                    Image(systemName: "text.word.spacing")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(wrapsLines ? Theme.inkForeground : Theme.primaryText)
                        .frame(width: 28, height: 28)
                        .background(wrapsLines ? Theme.ink : Theme.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Wrap Lines")
                .accessibilityLabel("Wrap Lines")
                .accessibilityValue(wrapsLines ? Text("On") : Text("Off"))
                .accessibilityAddTraits(.isToggle)
            }
            if editor.isEditable, !editor.showsMarkdownPreview || editor.isEdited {
                Button {
                    Task { await editor.save() }
                } label: {
                    if editor.isSaving {
                        Spinner()
                    } else {
                        Text("Save")
                    }
                }
                .font(.footnote.weight(.semibold))
                .inkFilledButton()
                .disabled(!editor.isEdited || editor.isSaving)
                .keyboardShortcut("s", modifiers: .command)
            }
            GatewayFileKeepButton(path: editor.path, profile: inspector.profile, client: inspector.backend)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }

    @ViewBuilder
    private var content: some View {
        if let error = editor.loadError {
            StateMessage(symbol: "doc.badge.ellipsis", title: String(localized: "Couldn't open this file"), message: error,
                         actionTitle: String(localized: "Try Again")) { Task { await editor.load() } }
        } else if !editor.hasLoaded {
            Spinner(size: .regular).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if editor.isBinary {
            StateMessage(symbol: "doc", title: String(localized: "This file isn't text"), message: nil)
        } else if editor.showsMarkdownPreview {
            FileMarkdownPreview(inspector: inspector, path: editor.path, text: editor.text)
        } else {
            CodeTextView(
                text: Binding(get: { editor.text }, set: { editor.text = $0 }),
                language: editor.language,
                isEditable: editor.isEditable,
                wrapsLines: wrapsLines,
                changedLines: CodeTextView.changedLines(from: editor.original, to: editor.text),
                onCaretLine: { editor.caretLine = $0 }
            )
        }
    }

    /// Explains why a large or truncated Markdown file stays in source mode.
    private func fallbackNote(for reason: MarkdownFilePreview.FallbackReason) -> some View {
        let message: String = switch reason {
        case .truncated:
            String(localized: "Showing source — this file is truncated at 512 KB.")
        case .tooLargeBytes(_, let limit):
            String(localized: "Showing source — this file is over \(Int64(limit).formatted(.byteCount(style: .file))), too large to render smoothly.")
        case .tooManyLines(_, let limit):
            String(localized: "Showing source — this file has over \(limit.formatted()) lines, too large to render smoothly.")
        }
        return HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
                .accessibilityHidden(true)
            Text(message)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.surface)
        .overlay(alignment: .bottom) { Divider().overlay(Theme.hairline) }
    }

    /// "Hermes changed this file": Reload or Keep Mine.
    private var conflictNote: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning)
            VStack(alignment: .leading, spacing: 1) {
                Text("Hermes changed this file")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                Text("It changed on \(inspector.gatewayMachineName) since you opened it.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
            }
            Spacer(minLength: 8)
            Button("Reload") { editor.takeTheirs() }
                .font(.footnote)
                .cardButton()
            Button("Keep Mine") { Task { await editor.keepMine() } }
                .font(.footnote.weight(.semibold))
                .inkFilledButton()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.warningTint)
    }

    private var relativePath: String {
        if let root = inspector.workingFolder, editor.path.hasPrefix(root + "/") { return String(editor.path.dropFirst(root.count + 1)) }
        return editor.path
    }

    /// "TypeScript · line 8 · you changed 1 line · Hermes sees your edit next turn".
    private var statusLine: String {
        var parts: [String] = []
        if let language = CodeHighlighter.displayName(for: editor.language) { parts.append(language) }
        if editor.showsMarkdownPreview {
            parts.append(String(localized: "Preview"))
        } else {
            parts.append(String(localized: "line \(editor.caretLine)"))
        }
        if editor.isTruncated { parts.append(String(localized: "first 512 KB, read only")) }
        let changed = editor.changedLines
        if changed > 0 {
            parts.append(changed == 1 ? String(localized: "you changed 1 line") : String(localized: "you changed \(changed) lines"))
        }
        if editor.savedOnce, !editor.isEdited { parts.append(String(localized: "Hermes sees your edit next turn")) }
        return parts.joined(separator: " · ")
    }
}

/// Read-only rendered Markdown view for `.md` files in the Inspector's File tab (`docs/inspector.md` §2).
/// Reuses `MarkdownView` and `HermesMarkdown` directly; disables chat-specific link embed cards,
/// widget echoes, and `@handle` mention pills while keeping safe gateway links and images wired.
private struct FileMarkdownPreview: View {
    let inspector: InspectorModel
    let path: String
    let text: String

    private var references: ReferenceContext {
        var context = ReferenceContext(workspace: inspector.workspace, conversation: inspector.conversation)
        context.vocabulary = ReferenceVocabulary()
        return context
    }

    var body: some View {
        ScrollView {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Empty file")
                    .font(.footnote)
                    .foregroundStyle(Theme.tertiaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
            } else {
                MarkdownView(text: text, caches: true)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .environment(\.selectsText, true)
                    .environment(\.markdownLinkCards, false)
                    .environment(\.widgetHost, nil)
                    .environment(\.markdownBasePath, path)
                    .environment(\.gatewayHosts, inspector.workspace?.bot.hosts ?? [])
                    .environment(\.references, references)
            }
        }
        .background(Theme.canvas)
    }
}
