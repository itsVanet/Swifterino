import Foundation
import Observation
import SwiftUI

/// Resolves the active 7TV paint for chatters from their Twitch IRC user ID.
/// The old `api.7tv.app/v2/cosmetics` catalog was retired (it now returns
/// 404), so paints are looked up through 7TV's current GraphQL user query.
@Observable
final class SevenTVPaintManager {
    /// Not observed directly. Every chat row reads a chatter's paint and
    /// badge, so observing these dictionaries as a whole re-rendered *every*
    /// visible row whenever *any* chatter's cosmetics were written, and
    /// `requestPaint` writes on every incoming message. Rows observe a
    /// `CosmeticsShard` instead (see `shard(for:)`), which is bumped only
    /// when a value really changes, and only for the logins it covers.
    @ObservationIgnored private var paintsByLogin: [String: SevenTVNamePaint] = [:]
    @ObservationIgnored private var badgesByLogin: [String: SevenTVBadge] = [:]
    @ObservationIgnored private var requestedTwitchIDs: Set<String> = []
    @ObservationIgnored private var loginsByTwitchID: [String: Set<String>] = [:]
    @ObservationIgnored private var cosmeticsByTwitchID: [String: SevenTVUserCosmetics] = [:]

    /// A change counter that rows read to learn that cosmetics of the logins
    /// in this shard changed. A fixed number of shards keeps memory constant
    /// however many chatters are seen, while a change re-renders only the
    /// handful of rows whose chatter hashes into the same shard.
    @Observable
    final class CosmeticsShard {
        var version = 0
    }
    @ObservationIgnored private let shards: [CosmeticsShard] = (0..<64).map { _ in CosmeticsShard() }

    private func shard(for login: String) -> CosmeticsShard {
        shards[Int(UInt(bitPattern: login.hashValue) % UInt(shards.count))]
    }

    func paint(for login: String) -> SevenTVNamePaint? {
        let key = login.lowercased()
        _ = shard(for: key).version
        return paintsByLogin[key]
    }

    func badge(for login: String) -> SevenTVBadge? {
        let key = login.lowercased()
        _ = shard(for: key).version
        return badgesByLogin[key]
    }

    /// Stores a chatter's cosmetics and notifies only if something changed.
    private func setCosmetics(_ paint: SevenTVNamePaint?, _ badge: SevenTVBadge?, forLogin login: String) {
        var changed = false
        if paintsByLogin[login] != paint {
            paintsByLogin[login] = paint
            changed = true
        }
        if badgesByLogin[login] != badge {
            badgesByLogin[login] = badge
            changed = true
        }
        if changed {
            shard(for: login).version += 1
            NotificationCenter.default.post(name: .chatCosmeticsChanged, object: nil, userInfo: ["login": login])
        }
    }

    /// Call as messages arrive and when recent history is restored. A sender
    /// is requested only once per app session, including users with no paint.
    func requestPaint(for login: String, twitchUserID: String?) {
        let normalizedLogin = login.lowercased()
        guard !normalizedLogin.isEmpty,
              let twitchUserID, !twitchUserID.isEmpty else { return }
        loginsByTwitchID[twitchUserID, default: []].insert(normalizedLogin)
        if let cached = cosmeticsByTwitchID[twitchUserID] {
            setCosmetics(cached.paint, cached.badge, forLogin: normalizedLogin)
        }
        guard requestedTwitchIDs.insert(twitchUserID).inserted else { return }

        Task {
            do {
                let cosmetics = try await fetchCosmetics(twitchUserID: twitchUserID)
                await MainActor.run {
                    self.cosmeticsByTwitchID[twitchUserID] = cosmetics
                    for login in self.loginsByTwitchID[twitchUserID] ?? [normalizedLogin] {
                        self.setCosmetics(cosmetics.paint, cosmetics.badge, forLogin: login)
                    }
                }
            } catch {
                // Permit a later message to retry a transient failure. A
                // successful response with no active paint remains cached.
                await MainActor.run { _ = self.requestedTwitchIDs.remove(twitchUserID) }
                print("7TV paint lookup failed for Twitch user \(twitchUserID): \(error)")
            }
        }
    }

    /// Forgets cosmetics of chatters who are no longer in any buffered message.
    /// These maps otherwise grow with every chatter ever seen in a busy chat.
    /// Nothing on screen is affected (every visible row's sender is in a
    /// buffer); a pruned chatter is simply looked up again when they next speak.
    func prune(keepingLogins keep: Set<String>) {
        paintsByLogin = paintsByLogin.filter { keep.contains($0.key) }
        badgesByLogin = badgesByLogin.filter { keep.contains($0.key) }
        for (twitchUserID, logins) in loginsByTwitchID {
            // Still being fetched (no result yet): leave it to finish.
            guard cosmeticsByTwitchID[twitchUserID] != nil else { continue }
            let remaining = logins.intersection(keep)
            if remaining.isEmpty {
                loginsByTwitchID[twitchUserID] = nil
                cosmeticsByTwitchID[twitchUserID] = nil
                requestedTwitchIDs.remove(twitchUserID)
            } else if remaining.count != logins.count {
                loginsByTwitchID[twitchUserID] = remaining
            }
        }
    }

    func reload() async {
        let users = loginsByTwitchID
        await MainActor.run {
            self.requestedTwitchIDs.removeAll()
            self.paintsByLogin.removeAll()
            self.badgesByLogin.removeAll()
            for shard in self.shards { shard.version += 1 }
        }
        for (twitchUserID, logins) in users {
            for login in logins {
                requestPaint(for: login, twitchUserID: twitchUserID)
            }
        }
    }

    private func fetchCosmetics(twitchUserID: String) async throws -> SevenTVUserCosmetics {
        guard let url = URL(string: "https://7tv.io/v3/gql") else {
            return SevenTVUserCosmetics(paint: nil, badge: nil)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Swifterino", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": """
                query ($id: String!) {
                  userByConnection(platform: TWITCH, id: $id) {
                    style {
                      badge {
                        id
                        name
                        tooltip
                        host {
                          url
                          files { name static_name format width height frame_count }
                        }
                      }
                      paint { id }
                    }
                  }
                }
                """,
            "variables": ["id": twitchUserID]
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if response.statusCode == 404 { return SevenTVUserCosmetics(paint: nil, badge: nil) }
        guard (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        let result = try JSONDecoder().decode(GraphQLResponse.self, from: data)
        if let error = result.errors?.first?.message {
            if error.localizedCaseInsensitiveContains("not found") {
                return SevenTVUserCosmetics(paint: nil, badge: nil)
            }
            throw SevenTVLookupError.graphQL(error)
        }
        guard let user = result.data?.userByConnection else { return SevenTVUserCosmetics(paint: nil, badge: nil) }
        let paint: SevenTVNamePaint?
        if let paintReference = user.style.paint {
            paint = try await fetchPaint(id: paintReference.id)
        } else {
            paint = nil
        }
        return SevenTVUserCosmetics(paint: paint, badge: user.style.badge)
    }

    /// The user's style only contains a paint reference. The actual paint
    /// definition (gradients, shadows, and text styling) is resolved through
    /// the separate `cosmetics(list:)` field. Many active paints still use
    /// 7TV's legacy shape, with function/stops/image URL on the paint itself
    /// and an empty `gradients` array, so request both representations.
    private func fetchPaint(id: String) async throws -> SevenTVNamePaint? {
        guard let url = URL(string: "https://7tv.io/v3/gql") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Swifterino", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": """
                query ($ids: [ObjectID!]!) {
                  cosmetics(list: $ids) {
                    paints {
                      id
                      name
                      color
                      function
                      angle
                      shape
                      image_url
                      repeat
                      stops { at color }
                      gradients {
                        function
                        angle
                        shape
                        image_url
                        repeat
                        at
                        canvas_size
                        canvas_repeat
                        stops { at color }
                      }
                      shadows { x_offset y_offset radius color }
                      text {
                        weight
                        transform
                        stroke { width color }
                        shadows { x_offset y_offset radius color }
                      }
                    }
                  }
                }
                """,
            "variables": ["ids": [id]]
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        let result = try JSONDecoder().decode(PaintGraphQLResponse.self, from: data)
        if let error = result.errors?.first?.message {
            throw SevenTVLookupError.graphQL(error)
        }
        return result.data?.cosmetics.paints.first
    }

    private struct GraphQLResponse: Decodable {
        let data: QueryData?
        let errors: [GraphQLError]?
    }
    private struct QueryData: Decodable { let userByConnection: User? }
    private struct User: Decodable { let style: Style }
    private struct Style: Decodable { let paint: PaintReference?; let badge: SevenTVBadge? }
    private struct PaintReference: Decodable { let id: String }
    private struct PaintGraphQLResponse: Decodable {
        let data: PaintQueryData?
        let errors: [GraphQLError]?
    }
    private struct PaintQueryData: Decodable { let cosmetics: CosmeticsPayload }
    private struct CosmeticsPayload: Decodable { let paints: [SevenTVNamePaint] }
    private struct GraphQLError: Decodable { let message: String }
    private enum SevenTVLookupError: Error { case graphQL(String) }
}

private struct SevenTVUserCosmetics {
    let paint: SevenTVNamePaint?
    let badge: SevenTVBadge?
}

struct SevenTVBadge: Decodable, Equatable {
    struct Host: Decodable, Equatable {
        struct File: Decodable, Equatable {
            let name: String
            let width: Int
            let height: Int
            let frameCount: Int

            enum CodingKeys: String, CodingKey {
                case name, width, height
                case frameCount = "frame_count"
            }
        }

        let url: String
        let files: [File]
    }

    let id: String
    let name: String
    let tooltip: String
    let host: Host

    /// Use the closest 2x asset for crisp 20pt chat badges. 7TV publishes
    /// animated WebP variants in the same file list; keep the animated
    /// filename when available and fall back to its static counterpart.
    var imageURL: URL? {
        let candidates = host.files.filter { $0.width > 0 && $0.height > 0 }
        let file = candidates.first(where: { $0.frameCount > 1 && $0.width >= 36 })
            ?? candidates.filter({ $0.frameCount > 1 }).max(by: { $0.width < $1.width })
            ?? candidates.first(where: { $0.name == "2x.webp" })
            ?? candidates.max(by: { $0.width < $1.width })
        guard let file else { return nil }
        var base = host.url
        if base.hasPrefix("//") { base = "https:" + base }
        guard let url = URL(string: base.hasSuffix("/") ? base + file.name : base + "/" + file.name) else { return nil }
        return url
    }

    var isAnimated: Bool { host.files.contains(where: { $0.frameCount > 1 }) }
}

/// 7TV has returned both absolute and protocol-relative image URLs across
/// its cosmetic APIs. URLSession cannot load a URL without a scheme, so
/// normalize those forms before the animated image cache receives them.
private func sevenTVImageURL(_ rawValue: String?) -> URL? {
    guard let rawValue else { return nil }
    let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    if value.hasPrefix("//") { return URL(string: "https:\(value)") }
    if URLComponents(string: value)?.scheme == nil { return URL(string: "https://\(value)") }
    return URL(string: value)
}

struct SevenTVNamePaint: Decodable, Equatable {
    struct Stop: Decodable, Equatable {
        let at: Double
        let color: UInt32

        private enum CodingKeys: String, CodingKey { case at, color }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            at = try values.decode(Double.self, forKey: .at)
            // 7TV sends packed RGBA as a signed 32-bit integer. Keep its bits
            // intact when converting to SwiftUI's unsigned channel form.
            color = UInt32(truncatingIfNeeded: try values.decode(Int64.self, forKey: .color))
        }
    }
    struct Shadow: Decodable, Equatable {
        let x_offset: Double
        let y_offset: Double
        let radius: Double
        let color: UInt32

        private enum CodingKeys: String, CodingKey { case x_offset, y_offset, radius, color }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            x_offset = try values.decodeIfPresent(Double.self, forKey: .x_offset) ?? 0
            y_offset = try values.decodeIfPresent(Double.self, forKey: .y_offset) ?? 0
            radius = try values.decodeIfPresent(Double.self, forKey: .radius) ?? 0
            color = UInt32(truncatingIfNeeded: try values.decode(Int64.self, forKey: .color))
        }
    }

    struct Layer: Decodable, Equatable {
        let function: String
        let angle: Double
        let shape: String?
        let imageURL: URL?
        let repeatGradient: Bool
        let position: [Double]
        let size: [Double]
        let canvasRepeat: String?
        let stops: [Stop]

        private enum CodingKeys: String, CodingKey {
            case function, angle, shape, image_url, at, canvas_repeat, stops
            case canvasSize = "canvas_size"
            case repeatGradient = "repeat"
        }

        init(
            function: String, angle: Double, shape: String?, imageURL: URL?,
            repeatGradient: Bool, position: [Double], size: [Double],
            canvasRepeat: String?, stops: [Stop]
        ) {
            self.function = function
            self.angle = angle
            self.shape = shape
            self.imageURL = imageURL
            self.repeatGradient = repeatGradient
            self.position = position
            self.size = size
            self.canvasRepeat = canvasRepeat
            self.stops = stops
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            function = (try values.decodeIfPresent(String.self, forKey: .function) ?? "")
                .lowercased()
                .replacingOccurrences(of: "_", with: "-")
            angle = try values.decodeIfPresent(Double.self, forKey: .angle) ?? 0
            shape = try values.decodeIfPresent(String.self, forKey: .shape)
            let imageURLString = try values.decodeIfPresent(String.self, forKey: .image_url)
            imageURL = sevenTVImageURL(imageURLString)
            repeatGradient = try values.decodeIfPresent(Bool.self, forKey: .repeatGradient) ?? false
            position = try values.decodeIfPresent([Double].self, forKey: .at) ?? []
            size = try values.decodeIfPresent([Double].self, forKey: .canvasSize) ?? []
            canvasRepeat = try values.decodeIfPresent(String.self, forKey: .canvas_repeat)
            stops = try values.decodeIfPresent([Stop].self, forKey: .stops) ?? []
        }

    }

    let name: String
    let function: String
    let color: UInt32?
    let angle: Double
    let repeatGradient: Bool
    let stops: [Stop]
    let imageURL: URL?
    let dropShadows: [Shadow]
    let layers: [Layer]

    private enum CodingKeys: String, CodingKey {
        case name, function, color, angle, stops, image_url, drop_shadows, shadows, gradients
        case repeatGradient = "repeat"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        function = (try values.decodeIfPresent(String.self, forKey: .function) ?? "")
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        color = try values.decodeIfPresent(Int64.self, forKey: .color).map { UInt32(truncatingIfNeeded: $0) }
        angle = try values.decodeIfPresent(Double.self, forKey: .angle) ?? 90
        repeatGradient = try values.decodeIfPresent(Bool.self, forKey: .repeatGradient) ?? false
        stops = try values.decodeIfPresent([Stop].self, forKey: .stops) ?? []
        let imageURLString = try values.decodeIfPresent(String.self, forKey: .image_url)
        imageURL = sevenTVImageURL(imageURLString)
        dropShadows = try values.decodeIfPresent([Shadow].self, forKey: .shadows)
            ?? values.decodeIfPresent([Shadow].self, forKey: .drop_shadows)
            ?? []
        layers = try values.decodeIfPresent([Layer].self, forKey: .gradients) ?? []
    }

    /// 7TV stores colors as packed RGBA integers (R in the highest byte).
    func swiftUIColor(_ rgba: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((rgba >> 24) & 0xFF) / 255,
            green: Double((rgba >> 16) & 0xFF) / 255,
            blue: Double((rgba >> 8) & 0xFF) / 255,
            opacity: Double(rgba & 0xFF) / 255
        )
    }

    func gradientStops(for layer: Layer) -> [Gradient.Stop] {
        layer.stops.sorted { $0.at < $1.at }.map {
            Gradient.Stop(color: swiftUIColor($0.color), location: CGFloat(min(max($0.at, 0), 1)))
        }
    }

    var gradientStops: [Gradient.Stop] {
        stops.sorted { $0.at < $1.at }.map {
            Gradient.Stop(color: swiftUIColor($0.color), location: CGFloat(min(max($0.at, 0), 1)))
        }
    }

    /// New 7TV paints can stack multiple CSS background layers. Older paints
    /// expose the same data on the paint itself, so normalize that shape here.
    var effectiveLayers: [Layer] {
        if !layers.isEmpty { return layers }
        guard !function.isEmpty else { return [] }
        return [Layer(
            function: function,
            angle: angle,
            shape: nil,
            imageURL: imageURL,
            repeatGradient: repeatGradient,
            position: [],
            size: [],
            canvasRepeat: nil,
            stops: stops
        )]
    }

    /// Paints follow CSS/7TV's linear-gradient angle convention: 0°
    /// points up, 90° right, and the gradient line spans the element's box.
    /// UnitPoint endpoints must account for the text's aspect ratio; a fixed
    /// half-unit vector makes diagonal paints run a different distance than
    /// they should, especially on short usernames.
    func startPoint(in size: CGSize, angle: Double? = nil) -> UnitPoint {
        gradientEndpoint(in: size, angle: angle ?? self.angle, direction: -1)
    }

    func endPoint(in size: CGSize, angle: Double? = nil) -> UnitPoint {
        gradientEndpoint(in: size, angle: angle ?? self.angle, direction: 1)
    }

    private func gradientEndpoint(in size: CGSize, angle: Double, direction: CGFloat) -> UnitPoint {
        guard size.width > 0, size.height > 0 else { return .center }
        let radians = angle * .pi / 180
        let dx = sin(radians)
        let dy = -cos(radians)
        let halfLength = (abs(dx) * size.width + abs(dy) * size.height) / 2
        return UnitPoint(
            x: CGFloat(0.5) + direction * CGFloat(dx * halfLength / size.width),
            y: CGFloat(0.5) + direction * CGFloat(dy * halfLength / size.height)
        )
    }
}
