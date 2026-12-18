import SwiftUI
import WebKit

/// Embeds the Twitch login/authorize page in a WKWebView and watches every
/// navigation it's about to make. Twitch's registered redirect_uri
/// (`http://localhost:3000`) has nothing actually listening on it — the
/// point is never to let the web view really navigate there. Instead, the
/// navigation delegate below inspects each URL *before* it loads, and the
/// moment one matches our redirect_uri, `onRedirect` is called and the
/// navigation is cancelled, so the web view never attempts the doomed
/// connection to localhost that would otherwise show a "can't connect"
/// error page.
struct TwitchAuthWebView: NSViewRepresentable {
    let url: URL
    /// Called for every URL the web view is about to load. Return `true` to
    /// cancel that navigation (because it was our redirect and has been
    /// handled), or `false` to let it load normally (Twitch's own pages).
    let onRedirect: (URL) -> Bool

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onRedirect: onRedirect)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onRedirect: (URL) -> Bool

        init(onRedirect: @escaping (URL) -> Bool) {
            self.onRedirect = onRedirect
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            decisionHandler(onRedirect(url) ? .cancel : .allow)
        }
    }
}
