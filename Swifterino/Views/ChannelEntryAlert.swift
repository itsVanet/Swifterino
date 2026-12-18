import SwiftUI

extension View {
    /// The "Choose a channel" prompt used both by an empty split's
    /// "Pick a channel for this split" picker and the sidebar's "+" button,
    /// so the two ways of adding a channel look and behave identically.
    /// `confirmTitle` is the only thing that differs between call sites
    /// ("Open" for a split, "Add" for the sidebar).
    func channelEntryAlert(
        isPresented: Binding<Bool>,
        channelName: Binding<String>,
        confirmTitle: String,
        title: String = "Choose a channel",
        message: String = "Enter a Twitch channel name, with or without #.",
        onConfirm: @escaping () -> Void
    ) -> some View {
        alert(title, isPresented: isPresented) {
            TextField("Channel name", text: channelName)
            Button("Cancel", role: .cancel) {}
            Button(confirmTitle, action: onConfirm)
        } message: {
            Text(message)
        }
    }
}

/// Strips a leading "#" and normalizes case/whitespace the same way for
/// every entry point that lets someone type a raw channel name.
func normalizedChannelName(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        .lowercased()
}
