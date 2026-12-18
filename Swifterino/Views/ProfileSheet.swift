import SwiftUI
import AppKit

/// The signed-in account, shown as a sheet over the main window from the
/// sidebar's avatar button: who is signed in, plus the account actions.
struct ProfileSheet: View {
    var authManager: TwitchAuthManager

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @State private var isConfirmingSignOut = false

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                ProfileImageView(url: authManager.profileImageURL)
                    .frame(width: 80, height: 80)
                    .clipShape(Circle())
                    .accessibilityHidden(true)

                VStack(spacing: 2) {
                    Text(authManager.displayName ?? authManager.loginName ?? "")
                        .font(.title2.weight(.semibold))
                    if let login = authManager.loginName {
                        Text("@\(login)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
            }

            VStack(alignment: .leading, spacing: 8) {
                actionButton("Open in Browser", systemImage: "safari") {
                    guard let login = authManager.loginName,
                          let url = URL(string: "https://twitch.tv/\(login)") else { return }
                    NSWorkspace.shared.open(url)
                    dismiss()
                }
                .disabled(authManager.loginName == nil)

                actionButton("Settings…", systemImage: "gearshape") {
                    // Closed first: the main window shouldn't stay blocked
                    // behind the Settings window.
                    dismiss()
                    openSettings()
                }

                actionButton("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    isConfirmingSignOut = true
                }
            }

            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(width: 300)
        .confirmationDialog(
            "Sign out of Swifterino?",
            isPresented: $isConfirmingSignOut,
            titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive) {
                dismiss()
                authManager.signOut()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll need to sign in again to read and send chat.")
        }
    }

    private func actionButton(
        _ title: String,
        systemImage: String,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            // Fixed content width: the glass style sizes the label to its
            // ideal width and centers it, so a flexible Spacer would not
            // push the icon/text to the leading edge.
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .frame(width: 20)
                Text(title)
            }
            .frame(width: 158, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
    }
}
