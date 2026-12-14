import HermesKit
import SwiftUI

/// A new chat: the profile's face and one line of speech from it.
///
/// The face and the greeting used to be three stacked rows (face, profile name, greeting), which
/// said the same thing twice and left the greeting as an afterthought. They're now one group: the
/// face beside a speech bubble that carries the greeting, with the profile this chat starts in on
/// the bubble's second line.
struct EmptyChatView: View {
    let workspace: BotWorkspace
    let conversation: ConversationModel
    let centersComposer: Bool

    @State private var appeared = false

    var body: some View {
        generalHome
    }

    /// The getting-started checklist (`firstChat`) until it's dismissed or done.
    private var showsChecklist: Bool { !WelcomeProgress.shared.checklistHidden }

    /// The profile this chat will run in: `newChatProfile` is nil for the gateway's own, and New
    /// Chat can start in any profile (`docs/inbox.md` §9). Reading it — not the rail's selection —
    /// is what makes the empty chat say where this chat starts.
    private var profileName: String {
        ProfileRows.profileName(conversation.newChatProfile, home: workspace.bot.profileName)
    }

    /// Who is talking, and what it says, as one group (`docs/chat.md`, "empty chat": the face, then
    /// a bubble). The face is the rail's own — photo, drawn face, or the monogram in its colour.
    private var hello: some View {
        HStack(alignment: .center, spacing: 10) {
            ChatProfileAvatar(profile: profileName, workspace: workspace, size: centersComposer ? 52 : 44)
                .scaleEffect(appeared ? 1 : 0.9)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                // One utterance. "New chat in <profile>" repeated the header right above it, which
                // already names the profile; the face and the bubble's tail carry the identity.
                Text(greeting)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background {
                // No stroke: an outline redraws the tail's join as a seam, and the fill alone
                // separates the bubble from the canvas in both appearances. The tail draws outside
                // this frame, into the HStack's spacing.
                SpeechBubble().fill(Theme.surfaceRaised)
            }
        }
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 6)
        .accessibilityElement(children: .combine)
    }

    private var generalHome: some View {
        // Short spaces (landscape with the keyboard up) drop the checklist, then the greeting.
        ViewThatFits(in: .vertical) {
            if showsChecklist { firstChat }
            full
            Color.clear
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.8).delay(0.05)) {
                appeared = true
            }
        }
    }

    /// The first chat (`firstChat`): the greeting and the getting-started checklist.
    private var firstChat: some View {
        VStack(alignment: centersComposer ? .center : .leading, spacing: 16) {
            if !centersComposer { Spacer().frame(height: 92) } else { Spacer(minLength: 24) }
            hello
            GetStartedCard(workspace: workspace)
                .frame(maxWidth: 480)
                .opacity(appeared ? 1 : 0)
            if centersComposer {
                Spacer().frame(height: 28)
            } else {
                Spacer(minLength: 24)
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: centersComposer ? .center : .topLeading)
    }

    private var full: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            hello
            // Centred on iPad and Mac: the greeting sits right above the composer, which the chat
            // screen lifts to the middle (and glides down on the first send).
            if centersComposer {
                Spacer().frame(height: 28)
            } else {
                Spacer(minLength: 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// "Good morning, Sam" once Settings → Chat → You has their name.
    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: .now)
        let name = WelcomeProgress.shared.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            return switch hour {
            case 5..<12: String(localized: "Good morning")
            case 12..<18: String(localized: "Good afternoon")
            case 18..<23: String(localized: "Good evening")
            default: String(localized: "Up late?")
            }
        }
        return switch hour {
        case 5..<12: String(localized: "Good morning, \(name)")
        case 12..<18: String(localized: "Good afternoon, \(name)")
        case 18..<23: String(localized: "Good evening, \(name)")
        default: String(localized: "Up late, \(name)?")
        }
    }
}

/// A bubble with a tail on its leading edge, so it reads as speech from the face beside it.
///
/// One continuous path, not a rectangle with a wedge added: the tail grows out of the left edge, so
/// there is no join to show a seam and no second subpath to cancel against the first under the
/// non-zero fill rule. Its sides leave that edge along the edge's own direction and curve to a tip
/// level with the middle — the height of the face it answers.
nonisolated struct SpeechBubble: Shape {
    var radius: CGFloat = 16
    var tailWidth: CGFloat = 10
    var tailHeight: CGFloat = 18

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.height / 2, rect.width / 2)
        let tip = CGPoint(x: rect.minX - tailWidth, y: rect.midY)
        let baseTop = CGPoint(x: rect.minX, y: rect.midY - tailHeight / 2)
        let baseBottom = CGPoint(x: rect.minX, y: rect.midY + tailHeight / 2)

        var path = Path()
        // Start on the left edge above the tail and go round clockwise, so the tail is the only part
        // of the outline that leaves the rectangle.
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r,
            startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r,
            startAngle: .degrees(270), endAngle: .degrees(360), clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r,
            startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r,
            startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false
        )
        // Up the left edge, out into the tail's lower side, back in above it, on to the start. The
        // tail's sides leave and re-enter the edge straight up — the edge's own direction — so the
        // outline flows instead of kinking at the join.
        path.addLine(to: baseBottom)
        path.addQuadCurve(to: tip, control: CGPoint(x: rect.minX, y: rect.midY + tailHeight * 0.15))
        path.addQuadCurve(to: baseTop, control: CGPoint(x: rect.minX, y: rect.midY - tailHeight * 0.15))
        path.closeSubpath()
        return path
    }
}
