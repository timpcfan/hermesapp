"""Run python3 Tools/test-transcript-warm-boundary.py from the repo root on Mac.

Compiles the real L2 save, restore and cache with Swift 6 Command Line Tools.
Only the UI, store, model surroundings and unrelated row payloads are stand-ins.
The render range is supplied directly. No window or SwiftUI event loop is needed.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

kit = Path("Packages/HermesKit/Sources/HermesKit/Transcript")
rows = (kit / "Transcript.swift").read_text()
view = Path("App/Views/Chat/TranscriptView.swift").read_text()
model = Path("App/Model/ConversationModel.swift").read_text()


def decl(source, prefix):
    start = source.index(prefix)
    indent = source[source.rfind("\n", 0, start) + 1:start]
    assert not indent.strip(), prefix
    return source[start:source.index("\n" + indent + "}", start)] + "\n}\n"


# Keep production row fields and constructors. The payloads of unrelated features are opaque.
code = "import CoreGraphics\n" + (kit / "TranscriptWarmCache.swift").read_text() + "\n"
code += decl(rows, "public enum TranscriptWindow")
code += decl((kit / "SlashCommands.swift").read_text(), "public struct CommandEntry")
code += rows[rows.index("public enum TranscriptItem"):rows.index("    /// Compared by hand")] + "}\n"
for name in ("MessageParts FinishedWork SettledQuestion AssistantStep PlanItem TokenUsage "
             "SteerNote AgentAudio ReplyAttachment ProviderProblem").split():
    code += "public struct " + name + ": Hashable, Sendable {}\n"

code += r"""
public enum DeliverySource: Hashable, Sendable { case routine(String) }
struct Unread {
    func canWarmOpenWithoutUnread(_ key: String, in rows: [TranscriptItem]) -> Bool { true }
}
@MainActor final class BotWorkspace {
    let id = UUID(), unread = Unread()
}
@MainActor final class ConversationModel {
    enum Load { case loaded }
    struct Disclosures { var revision: UInt64 = 0 }
    let id = UUID(), inboxKey: String? = "chat", sessionID = "s", stableKey = "s"
    let loadState = Load.loaded
    var disclosures = Disclosures()
    var completedTurns = 0, lastLineVersion = 1
    var searchFocus: String?, pendingUser: UserEntry?, liveOutline: AssistantTurn?
    var rowAliases: [String: String] = [:]
    var listRows: [TranscriptItem] = []
    var items: [TranscriptItem] { listRows }
    var redirectedParts: [TranscriptItem] = []
    var calls = 0
"""
code += decl(model, "func displayID(for item:").replace("rowAliases[item.id]", "calls += 1\n        return rowAliases[item.id]")
code += next(line for line in model.splitlines() if "var rowAliasVersion:" in line) + "\n"
code += r"""
}
@MainActor final class TranscriptWarmStore {
    var cache = TranscriptWarmCache()
    func lookup(_ probe: TranscriptWarmProbe) -> TranscriptWarmDecision { cache.lookup(probe) }
    func save(_ snapshot: TranscriptWarmSnapshot, for key: TranscriptWarmKey, generation: UInt64) {
        precondition(cache.save(snapshot, for: key, generation: generation))
    }
    func isCurrent(generation: UInt64, for key: TranscriptWarmKey) -> Bool {
        cache.isCurrent(generation: generation, for: key)
    }
}
@MainActor final class TranscriptView {
    let conversation = ConversationModel(), workspace = BotWorkspace()
    let windowID = UUID(), warmStore: TranscriptWarmStore? = TranscriptWarmStore()
    struct EdgeTracker {
"""
code += view[view.index("        struct StoredRevision:"):view.index("        var pillFlags:")]
code += r"""
        var warmWindow: WarmWindow?
        var warmGeneration: UInt64 = 0, isDisappeared = false, landing = false
        var container: CGFloat = 640, columnWidth: CGFloat = 760, top: CGFloat = 97.5
        var visibleKeys: [String] = [], isScrolledPastTop = true
        var droppedAbove: [(key: String, height: CGFloat)] = [], droppedAboveWidth: CGFloat? = 760
        var dividerTop: CGFloat?, dividerHeight: CGFloat = 0
    }
    var edge = EdgeTracker()
    let settled = true, isGliding = false, isPrepending = false, isAppending = false
    let runway = 0, pageDue = true, openCalls = Set<UUID>(), divider: String? = nil
    static let rowSpacing: CGFloat = 30
    var firstShownKey: String?, lastShownKey: String?, isFollowing = false, aboveRoom: CGFloat = 0
    func pageStart(in all: [TranscriptItem], above end: Int) -> Int { fatalError() }
    func openingRows(in all: [TranscriptItem]) -> Int { fatalError() }
"""
if "struct WarmWindow: Equatable" in view:
    code += decl(view, "struct WarmWindow: Equatable")
else:
    code += "struct WarmWindow { let range: Range<Int>, count: Int, revision: Int }\n"
for signature in ["private func firstShownIndex(", "private func storedRevision(", "private func windowIndex(",
                  "private func windowEnd(", "static func warmKey(",
                  "private var warmKey:", "private var isCurrentWarmSession:", "private func saveWarmSnapshot("]:
    code += decl(view, signature)
code += view[view.index("    private nonisolated static func warmContent("):view.index("    private var warmKey:")]
drop = decl(view, "private func dropAbove()")
trim = decl(view, "private func trimHeldWindow()")
# Exercise the same measurement hooks used by both paths, substituting only frames.
def drop_line(fragment):
    return next(line for line in drop.splitlines() if fragment in line).strip()


capture = commit = ""
if "private func warmDrop(" in view:
    capture = drop_line("let warmDrop =")
    commit = drop_line("recordWarmDrop(")
    assert capture in trim and commit in trim
    field = next(line for line in view.splitlines() if "var warmMeasurements:" in line)
    code = code.replace("var warmWindow: WarmWindow?", "var warmWindow: WarmWindow?\n" + field)
code += f"""
    static let fillStep = TranscriptWindow.fillStep
    func dropMarks(first: Int, firstVisible: Int) -> [Int] {{
        let target = TranscriptWindow.firstAfterDropAbove(firstVisible: firstVisible, first: first)!
        {drop_line("var marks =")}
        {drop_line("marks.append(target)")}
        return marks
    }}
    func measure(_ all: [TranscriptItem], _ marks: [Int], interrupted: Bool = false) {{
        {drop_line("let keys = marks.map")}
        {capture}
        if interrupted {{ conversation.lastLineVersion += 1 }}
        let frames = marks.map {{ CGRect(x: 0, y: CGFloat(10 * $0), width: 760, height: 10) }}
        {drop_line("let dropped = zip(keys")}
        {commit}
        {drop_line("edge.droppedAbove.append")}
    }}
"""
code += r"""
    func check(_ name: String, _ before: [TranscriptItem], _ after: [TranscriptItem],
               _ starts: [String], hit: Bool, tail: Bool = false, revision: Int = 2,
               aliases: [String: String] = [:], room: CGFloat? = nil, saves: Int = 1,
               savedAliases: [String: String] = [:], marks: [[Int]] = [],
               measuredRows: [TranscriptItem]? = nil, measuredAliases: [String: String]? = nil,
               disclosureChange: Bool = false, interrupted: Bool = false, pop: Int = 0) -> Bool {
        conversation.rowAliases = measuredAliases ?? savedAliases
        conversation.listRows = measuredRows ?? before
        if marks.isEmpty {
            // The original E6 checks supply start keys and synthetic heights.
            let ids = conversation.listRows.map { conversation.displayID(for: $0) }
            let cuts = (starts + ["v"]).compactMap { ids.firstIndex(of: $0) }
            if !starts.isEmpty, cuts.count == starts.count + 1 {
                measure(conversation.listRows, cuts)
            }
            edge.droppedAbove = starts.enumerated().map { ($0.element, CGFloat(10 * ($0.offset + 1))) }
        } else {
            for group in marks { measure(conversation.listRows, group, interrupted: interrupted) }
            edge.droppedAbove.removeLast(pop)
        }
        conversation.listRows = before
        conversation.rowAliases = savedAliases
        if disclosureChange { conversation.disclosures.revision += 1 }
        firstShownKey = "v"
        lastShownKey = tail ? nil : "w"
        edge.visibleKeys = ["v"]
        aboveRoom = room ?? edge.droppedAbove.reduce(0) { $0 + $1.height }
        edge.warmGeneration = warmStore!.cache.activate(warmKey!)
        let first = firstShownIndex(in: before)
        let end = windowEnd(in: before, from: first)
        edge.warmWindow = WarmWindow(range: first..<end, count: before.count, revision: conversation.lastLineVersion)
        conversation.calls = 0
        for _ in 0..<saves { saveWarmSnapshot() }
        precondition(warmStore!.cache.count == 1)
        let calls = conversation.calls
        warmStore!.cache.activate(.init(windowID: windowID, workspaceID: workspace.id, conversationKey: "next"))
        conversation.listRows = after
        conversation.rowAliases = aliases
        conversation.lastLineVersion = revision
        let result = Self.warmRestore(for: conversation, workspace: workspace, warmStore: warmStore,
                                      windowID: windowID, columnWidth: 760)
        if let start = marks.first?.first, let batch = edge.droppedAbove.first {
            let ids = after.map { conversation.displayID(for: $0) }
            let next = edge.droppedAbove.dropFirst().first?.key ?? "v"
            let now = ids.firstIndex(of: batch.key)!
            let height = 10 * (ids.firstIndex(of: next)! - now)
            print("boundary", name, "measured", start..<end, "current", now..<end, "height",
                  batch.height, "->", height, "restored", result?.droppedAbove.first?.height as Any)
        }
        let matched = hit ? (result?.scrollTarget == .offset(97.5) && result?.anchorKey == "v"
                     && result?.aboveRoom == Double(aboveRoom)
                     && result?.droppedAbove.map(\.height) == edge.droppedAbove.map { Double($0.height) }) : result == nil
        let ok = matched && (saves == 1 || calls <= saves * (2 * TranscriptWarmContent.maxRows + 4))
        print(ok ? "PASS" : "FAIL", name, "hit=\(result != nil)", "savedDisplayCalls=\(calls)")
        return ok
    }
}
func user(_ id: String) -> TranscriptItem { .user(.init(id: id, text: "x")) }
let suffix = ["v", "w", "tail"].map(user)
let base = ["a", "b", "c"].map(user) + suffix
let moved = ["a", "c", "b"].map(user) + suffix
let batches = ["a", "b"]
var checks: [Bool] = []
// Distinct stored IDs allow one additional alias without changing the other row.
let old = ["second": "a"]
let fresh = ["second": "a", "a": "p"]
let heads = ["h", "a", "second"].map(user)
let cut = heads + (0...252).map { user("r\($0)") } + ["v", "w", "t"].map(user)
let cutMarks = [1] + Array(stride(from: 3, to: 256, by: TranscriptWindow.fillStep)) + [256]
checks.append(TranscriptView().check("257-cut-alias", cut, cut, [], hit: false,
    aliases: fresh, savedAliases: old, marks: [cutMarks]))
// A two-row first batch and two remaining rows cannot result from a single normal drop.
precondition(TranscriptWindow.firstAfterDropAbove(firstVisible: 7, first: 1) == nil)
precondition(TranscriptWindow.firstAfterDropAbove(firstVisible: cut.count - 1, first: 1)! < 256)
let policy = heads + history(250) + ["v", "d", "e", "f", "w", "t"].map(user)
let policyMarks = stride(from: 1, to: 253, by: 9).map {
    TranscriptView().dropMarks(first: $0, firstVisible: $0 + 9 + TranscriptWindow.keptBeyond)
}
precondition(policyMarks.first == [1, 4, 7, 10] && policyMarks.last?.last == 253)
print("policy", policyMarks.count, "drops", policyMarks.first!, policyMarks.last!)
checks.append(TranscriptView().check("policy-257-alias", policy, policy, [], hit: false,
    aliases: fresh, savedAliases: old, marks: policyMarks))
checks.append(TranscriptView().check("policy-257-clean-frames", policy, policy, [], hit: false,
    aliases: fresh, savedAliases: old, marks: policyMarks, measuredAliases: [:]))
let within = heads + history(249) + ["v", "d", "e", "f", "w", "t"].map(user)
let withinMarks = Array(policyMarks.dropLast()) + [TranscriptView().dropMarks(first: 244, firstVisible: 256)]
checks.append(TranscriptView().check("policy-256-tail", within, within + [user("new")], [], hit: true,
    marks: withinMarks))
var replaced = policy
replaced[1] = user("p")
checks.append(TranscriptView().check("policy-257-replace", policy, replaced, [], hit: false,
    aliases: old, savedAliases: old, marks: policyMarks))
checks.append(TranscriptView().check("shift-before-save", moved, moved, [], hit: false,
    marks: [[0, 1, 3]], measuredRows: base))
checks.append(TranscriptView().check("text-before-save", base, base, [], hit: false,
    marks: [[0, 1, 3]], measuredRows: [user("a"), user("b"), .user(.init(id: "c", text: "y"))] + suffix))
checks.append(TranscriptView().check("disclosure-before-save", base, base, [], hit: false,
    marks: [[0, 1, 3]], disclosureChange: true))
checks.append(TranscriptView().check("frame-revision-changed", base, base, [], hit: false,
    marks: [[0, 1, 3]], interrupted: true))
checks.append(TranscriptView().check("popped-nearest", base, base, [], hit: true,
    marks: [[0, 1, 3, 4]], pop: 1))
checks.append(TranscriptView().check("ordered", base, base, batches, hit: true))
checks.append(TranscriptView().check("cross-batch", base, moved, batches, hit: false))
let e4 = ["m0", "m3", "m6", "m9"].map(user) + suffix
let duplicate = ["m3", "m0", "m3", "m9"].map(user) + suffix
checks.append(TranscriptView().check("E4-shortened", e4, duplicate, ["m0", "m3"], hit: false))
let prefix = ["h", "d"].map(user)
checks.append(TranscriptView().check("E4-prefix", prefix + e4, [user("h"), user("m3")] + e4,
                                     ["m0", "m3"], hit: false))
checks.append(TranscriptView().check("same-text-role", base, [user("a"), user("b"),
    .assistant(.init(id: "c", answer: "x"))] + suffix, batches, hit: false))
// Measure ranges by their actual first indices, using ten synthetic points per row.
func heights(_ rows: [TranscriptItem]) -> [Int] {
    let indices = (batches + ["v"]).map { rows.map(\.id).firstIndex(of: $0)! }
    return zip(indices, indices.dropFirst()).map { ($1 - $0) * 10 }
}
precondition(heights(base) == [10, 20] && heights(moved) == [20, 10])
print("synthetic heights", heights(base), "->", heights(moved))

// Use a target produced by the actual drop policy, including its shorter last batch.
let target = TranscriptWindow.firstAfterDropAbove(firstVisible: 9, first: 0)!
let actual = history(target) + suffix
let starts = stride(from: 0, to: target, by: TranscriptWindow.fillStep).map { actual[$0].id }
var shifted = actual
shifted.swapAt(TranscriptWindow.fillStep - 1, TranscriptWindow.fillStep)
checks.append(TranscriptView().check("drop-policy-control", actual, actual, starts, hit: true))
checks.append(TranscriptView().check("drop-policy-shift", actual, shifted, starts, hit: false))

checks.append(TranscriptView().check("unchanged-tail-growth", base, base + [user("extra")], batches, hit: true))
checks.append(TranscriptView().check("shift-with-tail-growth", base, moved + [user("extra")], batches, hit: false))
checks.append(TranscriptView().check("old-window-at-tail", base, base, batches, hit: true, tail: true))
checks.append(TranscriptView().check("shift-at-tail", base, moved, batches, hit: false, tail: true))
checks.append(TranscriptView().check("open-window-grew", base, base + [user("extra")], batches, hit: false, tail: true))
checks.append(TranscriptView().check("empty-batches", base, moved, [], hit: true))
checks.append(TranscriptView().check("missing-batch", base, base, [], hit: false, room: 10))
checks.append(TranscriptView().check("single-batch", base, base, ["a"], hit: true))
checks.append(TranscriptView().check("single-interior-swap", base, moved, ["a"], hit: false))
checks.append(TranscriptView().check("duplicate-start-in-snapshot", base, base, ["a", "a"], hit: false))
checks.append(TranscriptView().check("reversed-starts", base, base, ["b", "a"], hit: false))
checks.append(TranscriptView().check("same-revision-alias", base, base, batches, hit: false,
                                     revision: 1, aliases: ["c": "renamed"]))
checks.append(TranscriptView().check("duplicate-end", base, base + [user("b")], batches, hit: false))
checks.append(TranscriptView().check("duplicate-interior", base, base, batches, hit: false, aliases: ["c": "b"]))
checks.append(TranscriptView().check("duplicate-window", base, base + [user("v")], [], hit: false))
checks.append(TranscriptView().check("unmeasured-duplicate", prefix + base, prefix + base + [user("h")],
                                     batches, hit: true))
checks.append(TranscriptView().check("outside-edit", prefix + base, [user("h"), user("other")] + base,
                                     batches, hit: true))
checks.append(TranscriptView().check("same-display-different-row", base, [user("a"), user("b"), user("other")] + suffix,
                                     batches, hit: false, aliases: ["other": "c"]))
var changed = base
changed[2] = .user(.init(id: "c", text: "\n"))
checks.append(TranscriptView().check("equal-byte-body", base, changed, batches, hit: false, revision: 1))
changed[2] = .user(.init(id: "c", text: "x", imagePlaceholderCount: 1))
checks.append(TranscriptView().check("image-layout", base, changed, batches, hit: false))
changed[2] = .notice(.init(id: "c", kind: "background", text: "x"))
let notice = changed
changed[2] = .notice(.init(id: "c", kind: "failed_turn", text: "x"))
checks.append(TranscriptView().check("notice-kind", notice, changed, batches, hit: false))
let time = Date(timeIntervalSince1970: 0)
changed[2] = .command(.init(id: "c", name: "test", argument: nil, outcome: .note("x"), timestamp: time))
let command = changed
changed[2] = .command(.init(id: "c", name: "test", argument: nil, outcome: .failed("x"), timestamp: time))
checks.append(TranscriptView().check("outcome-layout", command, changed, batches, hit: false, revision: 1))
checks.append(TranscriptView().check("unchanged-command", command, command, batches, hit: true, revision: 1))
var current = base
current[3] = .assistant(.init(id: "v", answer: "x"))
checks.append(TranscriptView().check("visible-type", base, current, [], hit: false))

func history(_ n: Int) -> [TranscriptItem] { (0..<n).map { user("history-\($0)") } }
let exact = history(254) + suffix
let over = history(255) + suffix
checks.append(TranscriptView().check("256-rows", exact, exact, ["history-0"], hit: true))
checks.append(TranscriptView().check("257-rows", over, over, ["history-0"], hit: false, revision: 1))
checks.append(TranscriptView().check("257-rows-tail-growth", over, over + [user("extra")], ["history-0"], hit: false))
let wide = history(300) + suffix
checks.append(TranscriptView().check("300-batches", wide, wide, history(300).map(\.id), hit: false, revision: 1))
for extra in [0, 1] {
    var big = base
    big[2] = .user(.init(id: "c", text: String(repeating: "x", count: 256 * 1024 - 4 + extra)))
    checks.append(TranscriptView().check("256KiB+\(extra)", big, big, batches, hit: extra == 0, revision: 1))
    checks.append(TranscriptView().check("256KiB+\(extra)-new-revision", big, big + [user("extra")], batches,
                                         hit: extra == 0))
}
for extra in [0, 1] {
    var multi = base
    let text = String(repeating: "🙂", count: 65_535) + String(repeating: "x", count: extra)
    precondition(text.utf8.count + 4 == 256 * 1024 + extra)
    multi[2] = .user(.init(id: "c", text: text))
    checks.append(TranscriptView().check("utf8-256KiB+\(extra)", multi, multi, batches,
                                         hit: extra == 0, revision: 1))
    checks.append(TranscriptView().check("utf8-256KiB+\(extra)-tail", multi, multi + [user("extra")],
                                         batches, hit: extra == 0))
}
// Count display-ID resolution in the save itself, excluding list rendering and lookup.
for count in [1_000, 50_000] {
    let deep = history(count) + base
    checks.append(TranscriptView().check("deep-\(count)", deep, deep, batches, hit: true, saves: 10))
}
print("passed", checks.filter { $0 }.count, "of", checks.count)
if checks.contains(false) { exit(1) }
"""
out = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(tempfile.mkdtemp(prefix="warm-boundary-"))
out = out.resolve()
out.mkdir(parents=True, exist_ok=True)
source = out / "main.swift"
source.write_text(code)
binary = out / "check"
cmd = ["swiftc", "-j", "1", "-swift-version", "6", "-warnings-as-errors", "-module-cache-path",
       str(Path(os.getenv("TMPDIR", str(out))) / "swift"), str(source), "-o", str(binary)]
print("compile", *cmd, flush=True)
if subprocess.run(cmd).returncode:
    sys.exit(2)
print("compile OK", flush=True)
sys.exit(subprocess.run([str(binary)]).returncode)
