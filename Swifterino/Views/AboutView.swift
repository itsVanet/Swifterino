import SwiftUI
import AppKit

/// Content of the About window (Swifterino ▸ About Swifterino). A window of
/// its own rather than the standard panel, whose credits area is a small
/// scrolling box that can't show a longer description.
struct AboutView: View {
    private var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }
    private var version: String { info["CFBundleShortVersionString"] as? String ?? "1.0.1" }
    private var build: String { info["CFBundleVersion"] as? String ?? "1" }
    private var credit: String { info["NSHumanReadableCopyright"] as? String ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .padding(.bottom, 10)

            Text("Swifterino")
                .font(.title2.weight(.semibold))
            Text("Version \(version) (\(build))")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            Text("A native macOS client for Twitch chat, built to stay smooth with many busy chats open at once.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)

            VStack(alignment: .leading, spacing: 6) {
                feature("rectangle.split.3x1", "Split view with several channels side by side")
                feature("face.smiling", "7TV, BTTV and FrankerFaceZ emotes, 7TV paints and badges")
                feature("bell", "Mentions feed, whispers, pinned messages and chat search")
                feature("pip", "Popup overlay, emote picker and customizable hotkeys")
            }
            .padding(.top, 14)

            if !credit.isEmpty {
                Text(credit)
                    .font(.callout)
                    .padding(.top, 18)
            }
            Text("Not affiliated with or endorsed by Twitch.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
        .padding(.horizontal, 28)
        .padding(.top, 36)
        .padding(.bottom, 24)
        .frame(width: 380)
    }

    private func feature(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
