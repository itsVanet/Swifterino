import SwiftUI

struct LoginView: View {
    var authManager: TwitchAuthManager

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "message.badge.filled.fill")
                .font(.system(size: 56))
                .foregroundStyle(.purple.gradient)

            Text("Connect your Twitch account")
                .font(.title2.bold())

            Text("Sign in to read and chat in your channels.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let error = authManager.authError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            Button {
                authManager.signIn()
            } label: {
                Label("Sign in with Twitch", systemImage: "person.fill")
                    .frame(width: 200, height: 40)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        }
        .padding(50)
        .frame(minWidth: 420, minHeight: 320)
        // Expand the same material across the full hidden-titlebar window.
        // Keeping it on the intrinsic login card produced two visibly
        // different background regions above and below the form.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .sheet(isPresented: Binding(
            get: { authManager.pendingAuthURL != nil },
            set: { isPresented in
                if !isPresented { authManager.cancelSignIn() }
            }
        )) {
            if let authURL = authManager.pendingAuthURL {
                VStack(spacing: 0) {
                    HStack {
                        Text("Sign in with Twitch")
                            .font(.headline)
                        Spacer()
                        Button("Cancel") { authManager.cancelSignIn() }
                    }
                    .padding()

                    Divider()

                    TwitchAuthWebView(url: authURL) { redirectURL in
                        authManager.handleRedirectAttempt(redirectURL)
                    }
                }
                .frame(minWidth: 480, minHeight: 640)
            }
        }
    }
}
