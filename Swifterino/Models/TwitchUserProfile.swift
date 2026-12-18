import Foundation

/// A chatter's Helix profile info, fetched on demand for the user card
/// shown when clicking a username in chat (see `UserCardView`).
struct TwitchUserProfile: Equatable {
    let id: String
    let login: String
    let displayName: String
    let profileImageURL: URL?
    let createdAt: Date?
}
