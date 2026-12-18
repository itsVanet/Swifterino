import Foundation

/// The few Twitch GraphQL calls that Helix cannot make for ordinary viewers.
///
/// Helix "Get Pinned Chat Message" answers only the broadcaster and their
/// moderators, so a viewer, VIP or subscriber never saw a pin that was
/// already up when they joined. Twitch's own web player reads it through the
/// public `GetPinnedChat` persisted query, which needs no login and works
/// for everyone.
///
/// Best-effort by nature: the persisted-query hash and the web client ID are
/// Twitch's, not ours, so a failure or an unreadable answer comes back as an
/// error / `.unknown` and the caller falls back to Helix.
enum TwitchGQLClient {
    private static let endpoint = URL(string: "https://gql.twitch.tv/gql")!
    /// The web player's public client ID.
    private static let webClientID = "kimne78kx3ncx6brgo4mv6wki5h1ko"
    private static let getPinnedChatHash = "2d099d4c9b6af80a07d8440140c4f3dbb04d516b35c401aab7ce8f60765308d5"

    /// What is pinned in `channel` (numeric ID `channelID`). Network and HTTP
    /// errors throw, so a transient failure is never mistaken for "no pin".
    static func currentPin(channelID: String, channel: String) async throws -> PinLookup {
        let payload: [[String: Any]] = [[
            "operationName": "GetPinnedChat",
            "variables": ["channelID": channelID, "count": 1],
            "extensions": [
                "persistedQuery": ["version": 1, "sha256Hash": getPinnedChatHash]
            ]
        ]]
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(webClientID, forHTTPHeaderField: "Client-Id")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        let root = try JSONSerialization.jsonObject(with: data)
        return PinnedChatMessage.fromGQL(response: root, channel: channel)
    }
}
