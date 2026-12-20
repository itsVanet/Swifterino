import Foundation
import SwiftUI

// MARK: - Provider requests and parsing

/// Network + JSON for the 7TV / BTTV / FFZ APIs. Everything here is
/// `nonisolated`: requests are awaited off the main actor and the (for big
/// 7TV channels, multi-megabyte) JSON is decoded on a background thread.
///
/// Every function returns `nil` when the provider could not be reached or
/// answered with something unusable, and an array (possibly empty) when it
/// answered. `EmoteManager` relies on that difference.
nonisolated enum EmoteProviders {
    /// One channel's answer: its emotes, plus (7TV only) the id of the
    /// emote set they came from, which the live-update stream subscribes to.
    nonisolated struct ChannelResult: Sendable {
        var emotes: [EmoteInfo]
        var sevenTVSetID: String? = nil
    }

    /// One request and how to read its answer; shared by the network path
    /// and the disk-cache path so both always parse identically.
    private nonisolated struct Request<T: Sendable>: Sendable {
        let url: String
        let ifNotFound: T?
        let parse: @Sendable (Data) throws -> T
    }

    private static func globalRequest(_ source: EmoteSource) -> Request<[EmoteInfo]>? {
        switch source {
        case .sevenTV: return Request(url: "https://7tv.io/v3/emote-sets/global", ifNotFound: nil, parse: parseSevenTVSet)
        case .bttv: return Request(url: "https://api.betterttv.net/3/cached/emotes/global", ifNotFound: nil, parse: parseBTTVGlobal)
        case .ffz: return Request(url: "https://api.frankerfacez.com/v1/set/global", ifNotFound: nil, parse: parseFFZ)
        case .twitchNative: return nil
        }
    }

    private static func channelRequest(_ source: EmoteSource, userID: String) -> Request<ChannelResult>? {
        let none = ChannelResult(emotes: [])
        switch source {
        case .sevenTV:
            return Request(url: "https://7tv.io/v3/users/twitch/\(userID)", ifNotFound: none, parse: parseSevenTVUser)
        case .bttv:
            return Request(url: "https://api.betterttv.net/3/cached/users/twitch/\(userID)", ifNotFound: none) {
                ChannelResult(emotes: try parseBTTVChannel($0))
            }
        case .ffz:
            // By numeric ID: stable across login renames.
            return Request(url: "https://api.frankerfacez.com/v1/room/id/\(userID)", ifNotFound: none) {
                ChannelResult(emotes: try parseFFZ($0))
            }
        case .twitchNative:
            return nil
        }
    }

    static func global(_ source: EmoteSource) async -> [EmoteInfo]? {
        guard let request = globalRequest(source) else { return [] }
        return await fetch(request.url, ifNotFound: request.ifNotFound, persist: true, parse: request.parse)
    }

    static func channel(_ source: EmoteSource, login: String, userID: String) async -> ChannelResult? {
        guard let request = channelRequest(source, userID: userID) else { return ChannelResult(emotes: []) }
        return await fetch(request.url, ifNotFound: request.ifNotFound, persist: true, parse: request.parse)
    }

    /// The last successful answer for `global(_:)` still within the disk
    /// cache's TTL, or `nil`. Never touches the network.
    static func cachedGlobal(_ source: EmoteSource) async -> [EmoteInfo]? {
        guard let request = globalRequest(source) else { return nil }
        return await cached(request.url, parse: request.parse)
    }

    /// Same as `cachedGlobal(_:)` for `channel(_:login:userID:)`.
    static func cachedChannel(_ source: EmoteSource, userID: String) async -> ChannelResult? {
        guard let request = channelRequest(source, userID: userID) else { return nil }
        return await cached(request.url, parse: request.parse)
    }

    private static func cached<T: Sendable>(_ urlString: String, parse: @escaping @Sendable (Data) throws -> T) async -> T? {
        guard let url = URL(string: urlString) else { return nil }
        return await Task.detached(priority: .utility) { () -> T? in
            guard let data = EmoteDiskCache.shared.freshData(for: url, maxAge: EmoteLimits.diskTTL) else { return nil }
            return try? parse(data)
        }.value
    }

    // MARK: Transport

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        // Right after launch or wake the network is often not up yet. Wait
        // for it instead of failing at once (which used to leave the
        // provider empty for the whole session).
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

    /// `ifNotFound`: what an HTTP 404 means for this request ("this channel
    /// has no emotes here"); `nil` makes a 404 a failure like any other.
    ///
    /// `persist`: keep the raw answer in `EmoteDiskCache` once it parses, for
    /// `cached(_:parse:)`. Only emote lists use it.
    private static func fetch<T: Sendable>(
        _ urlString: String,
        ifNotFound: T?,
        persist: Bool = false,
        parse: @escaping @Sendable (Data) throws -> T
    ) async -> T? {
        guard let url = URL(string: urlString) else { return nil }
        for attempt in 0..<3 {
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if http.statusCode == 404, let ifNotFound { return ifNotFound }
                guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
                return try await Task.detached(priority: .utility) {
                    let value = try parse(data)
                    // Only answers that really parse are worth keeping.
                    if persist { EmoteDiskCache.shared.store(data, for: url) }
                    return value
                }.value
            } catch {
                if Task.isCancelled { return nil }
                if attempt < 2 {
                    try? await Task.sleep(for: .seconds(1.5 * Double(attempt + 1)))
                }
            }
        }
        print("Emote fetch failed: \(urlString)")
        return nil
    }

    // MARK: Parsing

    /// Decodes one array element, turning a malformed element into `nil`
    /// instead of failing the whole array. One bad emote used to discard an
    /// entire provider's set.
    private nonisolated struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    /// Providers have returned protocol-relative ("//cdn…"), https and http
    /// URLs. URLSession cannot load the first form and App Transport
    /// Security blocks the last.
    private static func absoluteURLString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        if trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("http://") { return "https://" + String(trimmed.dropFirst(7)) }
        return nil
    }

    /// Integer from a JSON number, or `nil` if it is missing or nonsensical.
    private static func wholeNumber(_ value: Double?) -> Int? {
        guard let value, value.isFinite, value >= 0, value < 1_000_000_000 else { return nil }
        return Int(value.rounded())
    }

    // 7TV (v3)
    //
    // Every optional field below is decoded with `try?`: metadata 7TV adds or
    // retypes later must never cost us the emote itself.

    private nonisolated struct SevenTVUserDTO: Decodable {
        let emote_set: SevenTVSetDTO?
        /// Also reported at the top level; a fallback for `emote_set.id`.
        let emote_set_id: String?
    }
    private nonisolated struct SevenTVSetDTO: Decodable {
        let id: String?
        let emotes: [Lossy<SevenTVEmoteDTO>]?
    }
    /// An "active emote": an emote as it sits in one set, under that set's
    /// name for it (which may be an alias) and with that set's flags.
    private nonisolated struct SevenTVEmoteDTO: Decodable {
        let id: String
        let name: String
        /// Active-emote flags; bit 0 = zero-width in this set.
        let flags: Int64?
        let data: SevenTVDataDTO?

        private enum CodingKeys: String, CodingKey { case id, name, flags, data }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            flags = try? values.decodeIfPresent(Int64.self, forKey: .flags)
            data = try? values.decodeIfPresent(SevenTVDataDTO.self, forKey: .data)
        }
    }
    private nonisolated struct SevenTVDataDTO: Decodable {
        /// Emote flags; bit 8 = the uploader recommends zero-width.
        let flags: Int64?
        let animated: Bool?
        let host: SevenTVHostDTO?

        private enum CodingKeys: String, CodingKey { case flags, animated, host }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            flags = try? values.decodeIfPresent(Int64.self, forKey: .flags)
            animated = try? values.decodeIfPresent(Bool.self, forKey: .animated)
            host = try? values.decodeIfPresent(SevenTVHostDTO.self, forKey: .host)
        }
    }
    private nonisolated struct SevenTVHostDTO: Decodable {
        let url: String?
        let files: [Lossy<SevenTVFileDTO>]?

        private enum CodingKeys: String, CodingKey { case url, files }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            url = try? values.decodeIfPresent(String.self, forKey: .url)
            files = try? values.decodeIfPresent([Lossy<SevenTVFileDTO>].self, forKey: .files)
        }
    }
    private nonisolated struct SevenTVFileDTO: Decodable {
        let name: String
        let width: Double?
        let height: Double?
        let frameCount: Double?
        let size: Double?

        private enum CodingKeys: String, CodingKey {
            case name, width, height, size
            case frameCount = "frame_count"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            name = try values.decode(String.self, forKey: .name)
            width = try? values.decodeIfPresent(Double.self, forKey: .width)
            height = try? values.decodeIfPresent(Double.self, forKey: .height)
            frameCount = try? values.decodeIfPresent(Double.self, forKey: .frameCount)
            size = try? values.decodeIfPresent(Double.self, forKey: .size)
        }
    }

    private static func parseSevenTVUser(_ data: Data) throws -> ChannelResult {
        let decoded = try JSONDecoder().decode(SevenTVUserDTO.self, from: data)
        let set = decoded.emote_set
        let emotes = (set?.emotes ?? []).compactMap { sevenTVEmote($0.value) }
        let setID = (set?.id ?? decoded.emote_set_id).flatMap { $0.isEmpty ? nil : $0 }
        return ChannelResult(emotes: emotes, sevenTVSetID: setID)
    }

    private static func parseSevenTVSet(_ data: Data) throws -> [EmoteInfo] {
        let decoded = try JSONDecoder().decode(SevenTVSetDTO.self, from: data)
        return (decoded.emotes ?? []).compactMap { sevenTVEmote($0.value) }
    }

    private static func sevenTVEmote(_ emote: SevenTVEmoteDTO?) -> EmoteInfo? {
        guard let emote, !emote.name.isEmpty else { return nil }
        // host.url is normally protocol-relative ("//cdn.7tv.app/emote/<id>").
        // The CDN layout is fixed, so an emote without host data still gets
        // a working URL instead of being dropped.
        let host = emote.data?.host
        let base = host?.url.flatMap(absoluteURLString) ?? "https://cdn.7tv.app/emote/\(emote.id)"
        // 2x is what a chat line needs (56 px tall for a 28 px base emote).
        // Pick from the files 7TV says exist so a missing 2x doesn't 404.
        let files = (host?.files ?? []).compactMap { $0.value }
        let available = Set(files.map(\.name))
        let preferred = ["2x.webp", "3x.webp", "1x.webp", "4x.webp"]
        let webpFile = available.isEmpty ? "2x.webp" : (preferred.first(where: { available.contains($0) }) ?? "2x.webp")

        // What 7TV reports about the file we picked.
        var file = webpFile
        var entry = files.first { $0.name == webpFile }
        var frames = wholeNumber(entry?.frameCount).map { max(1, $0) }
            ?? (emote.data?.animated == false ? 1 : nil)

        // The same size as AVIF when this Mac reads it (smaller download and
        // disk file than WebP): static emotes always, animated ones only
        // while animated AVIF has not failed here. A failing AVIF load falls
        // back to the WebP file (`EmoteImageLoader.load`).
        let avifName = webpFile.replacingOccurrences(of: ".webp", with: ".avif")
        if AVIFSupport.decodes, available.contains(avifName),
           (frames ?? 2) <= 1 || AVIFSupport.animatedWorks,
           let avifEntry = files.first(where: { $0.name == avifName }) {
            file = avifName
            entry = avifEntry
            frames = wholeNumber(avifEntry.frameCount).map { max(1, $0) } ?? frames
        }
        guard let url = URL(string: base.hasSuffix("/") ? base + file : base + "/" + file) else { return nil }
        // Either flag counts: the set's own (bit 0) or the
        // uploader's recommendation on the emote (bit 8).
        let zeroWidth = ((emote.flags ?? 0) & 1) != 0 || ((emote.data?.flags ?? 0) & (Int64(1) << 8)) != 0

        return EmoteInfo(
            id: emote.id, name: emote.name, imageURL: url, source: .sevenTV,
            pixelWidth: wholeNumber(entry?.width).flatMap { $0 > 0 ? $0 : nil },
            pixelHeight: wholeNumber(entry?.height).flatMap { $0 > 0 ? $0 : nil },
            frameCount: frames,
            fileSize: wholeNumber(entry?.size).flatMap { $0 > 0 ? $0 : nil },
            isZeroWidth: zeroWidth
        )
    }

    // 7TV live changes (EventAPI `emote_set.update`)

    /// What one `emote_set.update` event did to a set.
    nonisolated struct SevenTVSetChanges: Sendable {
        nonisolated struct Removal: Sendable { let id: String; let name: String }
        nonisolated struct Rename: Sendable {
            let id: String
            let oldName: String
            let newName: String
            /// New zero-width state when the event carries flags, else `nil`.
            let zeroWidth: Bool?
        }
        var added: [EmoteInfo] = []
        var removed: [Removal] = []
        var renamed: [Rename] = []
        var isEmpty: Bool { added.isEmpty && removed.isEmpty && renamed.isEmpty }
    }

    private nonisolated struct SevenTVChangeDTO: Decodable {
        let key: String
        let value: SevenTVEmoteDTO?
        let oldValue: SevenTVEmoteDTO?

        private enum CodingKeys: String, CodingKey {
            case key, value
            case oldValue = "old_value"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            key = try values.decode(String.self, forKey: .key)
            // `value` is an emote for the "emotes" key and something else
            // for every other key; those simply decode to `nil` here.
            value = try? values.decodeIfPresent(SevenTVEmoteDTO.self, forKey: .value)
            oldValue = try? values.decodeIfPresent(SevenTVEmoteDTO.self, forKey: .oldValue)
        }
    }
    private nonisolated struct SevenTVSetBodyDTO: Decodable {
        let id: String
        let pushed: [Lossy<SevenTVChangeDTO>]?
        let pulled: [Lossy<SevenTVChangeDTO>]?
        let updated: [Lossy<SevenTVChangeDTO>]?
    }
    private nonisolated struct SevenTVDispatchDTO: Decodable {
        let type: String
        let body: SevenTVSetBodyDTO
    }
    private nonisolated struct SevenTVDispatchEnvelope: Decodable { let d: SevenTVDispatchDTO }

    /// Parses one WebSocket text frame. `nil` for anything that is not an
    /// `emote_set.update` dispatch.
    static func parseSevenTVSetChanges(_ data: Data) -> (setID: String, changes: SevenTVSetChanges)? {
        guard let envelope = try? JSONDecoder().decode(SevenTVDispatchEnvelope.self, from: data),
              envelope.d.type == "emote_set.update" else { return nil }
        let body = envelope.d.body
        var changes = SevenTVSetChanges()

        for wrapped in body.pushed ?? [] {
            guard let change = wrapped.value, change.key == "emotes",
                  let emote = sevenTVEmote(change.value) else { continue }
            changes.added.append(emote)
        }
        for wrapped in body.pulled ?? [] {
            guard let change = wrapped.value, change.key == "emotes", let old = change.oldValue else { continue }
            changes.removed.append(.init(id: old.id, name: old.name))
        }
        for wrapped in body.updated ?? [] {
            guard let change = wrapped.value, change.key == "emotes",
                  let new = change.value, let old = change.oldValue else { continue }
            changes.renamed.append(.init(
                id: new.id, oldName: old.name, newName: new.name,
                zeroWidth: new.flags.map { ($0 & 1) != 0 }
            ))
        }
        return changes.isEmpty ? nil : (body.id, changes)
    }

    // BTTV

    private nonisolated struct BTTVEmoteDTO: Decodable {
        let id: String
        let code: String
        let animated: Bool?

        private enum CodingKeys: String, CodingKey { case id, code, animated }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            code = try values.decode(String.self, forKey: .code)
            animated = try? values.decodeIfPresent(Bool.self, forKey: .animated)
        }
    }
    private nonisolated struct BTTVChannelDTO: Decodable {
        let channelEmotes: [Lossy<BTTVEmoteDTO>]?
        let sharedEmotes: [Lossy<BTTVEmoteDTO>]?
    }

    private static func parseBTTVGlobal(_ data: Data) throws -> [EmoteInfo] {
        let decoded = try JSONDecoder().decode([Lossy<BTTVEmoteDTO>].self, from: data)
        return decoded.compactMap { bttvEmote($0.value) }
    }

    private static func parseBTTVChannel(_ data: Data) throws -> [EmoteInfo] {
        let decoded = try JSONDecoder().decode(BTTVChannelDTO.self, from: data)
        let all = (decoded.channelEmotes ?? []) + (decoded.sharedEmotes ?? [])
        return all.compactMap { bttvEmote($0.value) }
    }

    private static func bttvEmote(_ emote: BTTVEmoteDTO?) -> EmoteInfo? {
        // WebP: smaller than the GIF/PNG original, and
        // animated when the emote is. BTTV does not report dimensions.
        guard let emote, !emote.code.isEmpty,
              let url = URL(string: "https://cdn.betterttv.net/emote/\(emote.id)/2x.webp") else { return nil }
        return EmoteInfo(
            id: emote.id, name: emote.code, imageURL: url, source: .bttv,
            frameCount: emote.animated == false ? 1 : nil
        )
    }

    // FFZ

    private nonisolated struct FFZResponseDTO: Decodable { let sets: [String: Lossy<FFZSetDTO>] }
    private nonisolated struct FFZSetDTO: Decodable { let emoticons: [Lossy<FFZEmoticonDTO>]? }
    private nonisolated struct FFZEmoticonDTO: Decodable {
        let id: Int
        let name: String
        let width: Double?
        let height: Double?
        /// Scales the emote doesn't have come back as `null`; a plain
        /// `[String: String]` failed to decode the whole set because of one.
        let urls: [String: String?]?
        /// Present (same shape as `urls`, WebP files) only for animated emotes.
        let animated: [String: String?]?

        private enum CodingKeys: String, CodingKey { case id, name, width, height, urls, animated }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(Int.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            width = try? values.decodeIfPresent(Double.self, forKey: .width)
            height = try? values.decodeIfPresent(Double.self, forKey: .height)
            urls = try? values.decodeIfPresent([String: String?].self, forKey: .urls)
            animated = try? values.decodeIfPresent([String: String?].self, forKey: .animated)
        }
    }

    /// Global (`/set/global`) and room (`/room/id/…`) responses share one shape.
    private static func parseFFZ(_ data: Data) throws -> [EmoteInfo] {
        let decoded = try JSONDecoder().decode(FFZResponseDTO.self, from: data)
        return decoded.sets.values
            .compactMap { $0.value }
            .flatMap { $0.emoticons ?? [] }
            .compactMap { ffzEmote($0.value) }
    }

    private static func ffzEmote(_ emote: FFZEmoticonDTO?) -> EmoteInfo? {
        guard let emote, !emote.name.isEmpty else { return nil }
        func pick(_ urls: [String: String?]?) -> URL? {
            guard let urls,
                  let raw = (urls["2"] ?? nil) ?? (urls["1"] ?? nil) ?? (urls["4"] ?? nil),
                  let absolute = absoluteURLString(raw) else { return nil }
            return URL(string: absolute)
        }
        // Animated emotes prefer their animated files; a
        // broken animated map still falls back to the static image.
        let animatedURL = pick(emote.animated)
        guard let url = animatedURL ?? pick(emote.urls) else { return nil }
        let isAnimated = animatedURL != nil
        // FFZ reports the 1x size; only its aspect ratio is used.
        return EmoteInfo(
            id: String(emote.id), name: emote.name, imageURL: url, source: .ffz,
            pixelWidth: wholeNumber(emote.width).flatMap { $0 > 0 ? $0 : nil },
            pixelHeight: wholeNumber(emote.height).flatMap { $0 > 0 ? $0 : nil },
            frameCount: isAnimated ? nil : 1
        )
    }

    // MARK: Badges (FFZ, BTTV)
    //
    // Both providers publish one catalog covering every user they have a
    // badge for, keyed by Twitch user ID. One request each therefore serves
    // the whole session; nothing is looked up per chatter.

    /// FFZ's developer/supporter/bot badges.
    static func ffzBadgeCatalog() async -> BadgeCatalog? {
        await fetch("https://api.frankerfacez.com/v1/badges/ids", ifNotFound: nil, parse: parseFFZBadges)
    }

    /// BTTV's developer/support/approver badges. Tries the Twitch-only list
    /// first, then the older all-providers one (same payload shape).
    static func bttvBadgeCatalog() async -> BadgeCatalog? {
        if let catalog = await fetch("https://api.betterttv.net/3/cached/badges/twitch", ifNotFound: nil, parse: parseBTTVBadges) {
            return catalog
        }
        return await fetch("https://api.betterttv.net/3/cached/badges", ifNotFound: nil, parse: parseBTTVBadges)
    }

    /// A user ID as a provider sends it. FFZ uses numbers today; accepting a
    /// string too keeps a change on their side from emptying the catalog.
    private nonisolated struct FlexibleID: Decodable {
        let value: String
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Int.self) {
                value = String(number)
            } else {
                value = try container.decode(String.self)
            }
        }
    }

    private nonisolated struct FFZBadgeDTO: Decodable {
        let id: Int
        let name: String?
        let title: String?
        /// Background colour FFZ draws behind the (white) badge art, "#RRGGBB".
        let color: String?
        let urls: [String: String?]?

        private enum CodingKeys: String, CodingKey { case id, name, title, color, urls }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(Int.self, forKey: .id)
            name = try? values.decodeIfPresent(String.self, forKey: .name)
            title = try? values.decodeIfPresent(String.self, forKey: .title)
            color = try? values.decodeIfPresent(String.self, forKey: .color)
            urls = try? values.decodeIfPresent([String: String?].self, forKey: .urls)
        }
    }

    /// `badges` describes each badge; `users` maps a badge ID to the Twitch
    /// IDs that have it.
    private nonisolated struct FFZBadgesDTO: Decodable {
        let badges: [Lossy<FFZBadgeDTO>]
        let users: [String: [Lossy<FlexibleID>]]?
    }

    private static func parseFFZBadges(_ data: Data) throws -> BadgeCatalog {
        let decoded = try JSONDecoder().decode(FFZBadgesDTO.self, from: data)
        var catalog = BadgeCatalog()
        var indexByBadgeID: [Int: Int] = [:]
        for entry in decoded.badges {
            guard let badge = entry.value, let url = ffzBadgeURL(badge.urls) else { continue }
            indexByBadgeID[badge.id] = catalog.badges.count
            catalog.badges.append(ChatBadge(
                id: "ffz:\(badge.id)",
                title: badge.title ?? badge.name ?? "FrankerFaceZ badge",
                imageURL: url,
                backgroundHex: badge.color
            ))
        }
        // Ordered by badge ID so a user with several badges always shows them
        // in the same order.
        let users = (decoded.users ?? [:]).sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }
        for (badgeKey, userIDs) in users {
            guard let badgeID = Int(badgeKey), let index = indexByBadgeID[badgeID] else { continue }
            for entry in userIDs {
                guard let userID = entry.value?.value, !userID.isEmpty else { continue }
                catalog.badgeIndexesByUser[userID, default: []].append(index)
            }
        }
        return catalog
    }

    /// FFZ publishes 18, 36 and 72 px art (scales "1", "2", "4"); the
    /// largest keeps badges crisp at the biggest size Settings allows.
    private static func ffzBadgeURL(_ urls: [String: String?]?) -> URL? {
        guard let urls else { return nil }
        for scale in ["4", "2", "1"] {
            if let raw = urls[scale].flatMap({ $0 }), let absolute = absoluteURLString(raw) {
                return URL(string: absolute)
            }
        }
        return nil
    }

    private nonisolated struct BTTVBadgeDTO: Decodable {
        struct Art: Decodable {
            let description: String?
            let svg: String?
        }
        let providerId: FlexibleID?
        let badge: Art?
    }

    private static func parseBTTVBadges(_ data: Data) throws -> BadgeCatalog {
        let decoded = try JSONDecoder().decode([Lossy<BTTVBadgeDTO>].self, from: data)
        var catalog = BadgeCatalog()
        // Most users share one of a handful of badges: store each once.
        var indexByKey: [String: Int] = [:]
        for entry in decoded {
            guard let dto = entry.value,
                  let userID = dto.providerId?.value, !userID.isEmpty,
                  let raw = dto.badge?.svg, let absolute = absoluteURLString(raw),
                  let url = URL(string: absolute) else { continue }
            let title = dto.badge?.description ?? "BetterTTV badge"
            let key = absolute + "|" + title
            let index: Int
            if let existing = indexByKey[key] {
                index = existing
            } else {
                index = catalog.badges.count
                indexByKey[key] = index
                catalog.badges.append(ChatBadge(id: "bttv:\(key)", title: title, imageURL: url, backgroundHex: nil))
            }
            catalog.badgeIndexesByUser[userID] = [index]
        }
        return catalog
    }
}
