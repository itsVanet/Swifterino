import SwiftUI
import AppKit

/// One message in a whisper conversation, iMessage style: the other person's
/// on the left in a neutral bubble, the signed-in user's on the right in the
/// accent color. No avatar or name — the pane header already shows who the
/// conversation is with.
struct WhisperBubbleRow: View {
    let message: TwitchMessage
    let isOutgoing: Bool
    /// A centered time label above the bubble, shown after a pause in the
    /// conversation (see `ChatView.whisperTimeHeaderIDs`).
    let showsTimeHeader: Bool
    /// The last bubble of a run from the same side gets a small tail.
    let showsTail: Bool

    private static let textFont: Font = .system(size: 15)
    private static let cornerRadius: CGFloat = 18
    /// Keeps a bubble from spanning the whole row, like iMessage.
    private static let minOppositeGap: CGFloat = 56

    /// Shared: building a data detector per row would be needlessly costly.
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    var body: some View {
        VStack(spacing: 4) {
            if showsTimeHeader {
                Text(Self.timeHeader(for: message.timestamp))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }

            if message.isSystemMessage {
                Text(message.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
            } else {
                HStack(spacing: 0) {
                    if isOutgoing { Spacer(minLength: Self.minOppositeGap) }
                    bubble
                    if !isOutgoing { Spacer(minLength: Self.minOppositeGap) }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        // A little extra air after a run, like iMessage.
        .padding(.bottom, showsTail ? 4 : 0)
    }

    private var bubble: some View {
        Text(Self.linkified(message.text))
            .font(Self.textFont)
            .foregroundStyle(isOutgoing ? Color.white : Color.primary)
            .tint(isOutgoing ? Color.white : Color(nsColor: .controlAccentColor))
            // AppKit's text-selection menu would swallow the right click, so
            // selection is off and the bubble offers its own Copy action.
            .textSelection(.disabled)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                BubbleShape(cornerRadius: Self.cornerRadius, isOutgoing: isOutgoing, hasTail: showsTail)
                    .fill(isOutgoing ? Color(nsColor: .controlAccentColor) : Color.primary.opacity(0.10))
            )
            .contextMenu {
                Button("Copy message", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.text, forType: .string)
                }
            }
            .help(message.timestamp.formatted(date: .abbreviated, time: .shortened))
    }

    private static func linkified(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        // Plain text without a dot can't contain a link; skip the detector.
        guard text.contains("."), let linkDetector else { return attributed }
        let ns = text as NSString
        for match in linkDetector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let url = match.url,
                  let stringRange = Range(match.range, in: text),
                  let range = Range(stringRange, in: attributed) else { continue }
            attributed[range].link = url
            attributed[range].underlineStyle = .single
        }
        return attributed
    }

    private static func timeHeader(for date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// A rounded bubble with an optional iMessage-style tail at the bottom
/// corner on the sender's side (right for outgoing, left for incoming). The
/// tail extends a few points past the rect, so it never changes layout.
private struct BubbleShape: Shape {
    let cornerRadius: CGFloat
    let isOutgoing: Bool
    let hasTail: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect, cornerRadius: cornerRadius, style: .continuous)
        guard hasTail else { return path }

        // Built point by point (rather than mirrored with a transform) for
        // the incoming side: a mirrored subpath winds the opposite way, and
        // where it overlaps the body the non-zero fill rule cancels the two,
        // leaving a hole.
        let w = rect.width, h = rect.height
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: isOutgoing ? x : w - x, y: y)
        }
        var tail = Path()
        tail.move(to: p(w - 16, h - 16))
        if isOutgoing {
            tail.addLine(to: p(w, h - 16))
            tail.addCurve(to: p(w + 5, h), control1: p(w, h - 6), control2: p(w + 1, h - 1))
            tail.addCurve(to: p(w - 14, h), control1: p(w - 3, h), control2: p(w - 8, h))
        } else {
            // Same outline traversed in the body's winding direction.
            tail.addLine(to: p(w - 14, h))
            tail.addCurve(to: p(w + 5, h), control1: p(w - 8, h), control2: p(w - 3, h))
            tail.addCurve(to: p(w, h - 16), control1: p(w + 1, h - 1), control2: p(w, h - 6))
        }
        tail.closeSubpath()
        path.addPath(tail.offsetBy(dx: rect.minX, dy: rect.minY))
        return path
    }
}
