import Foundation

/// What a Mac window shows at its width (`docs/chat.md` §4). The Inspector floats over the chat
/// without changing the room available to the sidebar.
///
/// Below 700 pt the sidebar collapses on its own and its button brings it back over the chat.
/// Past 700 pt it returns, unless the person hid it: a choice the person made is never undone by
/// a resize.
public struct WindowLayout: Equatable, Sendable {
    /// Narrower than this, the sidebar steps aside.
    public static let sidebarCutoff = 700.0
    /// Narrower than this, the Inspector fills the chat except for its insets.
    public static let inspectorCutoff = 840.0
    /// The former sidebar cutoff for a side-by-side Inspector.
    public static let inspectorHidesSidebarBelow = 1400.0

    /// The window's width; 0 until it's measured.
    public private(set) var width = 0.0
    /// The person hid the sidebar (its button or View > Hide Sidebar) while it was beside the chat.
    public private(set) var personHidSidebar = false
    /// A narrow window shows the sidebar over the chat.
    public private(set) var showsSidebarOver = false
    /// The Inspector is open in this window.
    public private(set) var inspectorIsOpen = false

    public init() {}

    /// Too narrow for the sidebar beside the chat. An unmeasured window counts as wide.
    public var isNarrow: Bool { width > 0 && width < Self.sidebarCutoff }

    /// The Inspector opens over the chat even before the first width measurement.
    public var inspectorOverlays: Bool { true }

    /// The sidebar sits beside the chat.
    public var docksSidebar: Bool { !isNarrow && !personHidSidebar }

    /// Whether the sidebar shows at all, beside the chat or over it: what View > Show/Hide Sidebar
    /// reads.
    public var showsSidebar: Bool { isNarrow ? showsSidebarOver : docksSidebar }

    /// The window was resized. Growing past the cutoff puts away the sidebar shown over the chat;
    /// whether it then docks is up to what the person chose.
    public mutating func resize(to newWidth: Double) {
        width = newWidth
        if !isNarrow { showsSidebarOver = false }
    }

    /// The sidebar button or ⌃⌘S: over the chat in a narrow window, beside it otherwise.
    public mutating func toggleSidebar() {
        if isNarrow {
            showsSidebarOver.toggle()
        } else if docksSidebar {
            personHidSidebar = true
        } else {
            personHidSidebar = false
        }
    }

    /// The split view reported the sidebar shown or hidden. In a wide window a change this type
    /// didn't ask for is the person's own (the system's sidebar button, dragging the divider shut).
    public mutating func sidebarChanged(shown: Bool) {
        guard !isNarrow, shown != docksSidebar else { return }
        if shown {
            personHidSidebar = false
        } else {
            personHidSidebar = true
        }
    }

    /// Picking a chat, clicking the chat or Esc puts the sidebar over the chat away.
    public mutating func closeSidebarOver() {
        showsSidebarOver = false
    }

    /// Only one panel covers the chat at a time. A docked sidebar stays where the person put it.
    public mutating func inspectorChanged(open: Bool) {
        inspectorIsOpen = open
        if open { closeSidebarOver() }
    }
}
