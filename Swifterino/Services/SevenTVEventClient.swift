import Foundation
import SwiftUI

// MARK: - 7TV live stream

/// 7TV's EventAPI (v3, WebSocket): pushes `emote_set.update` events for the
/// emote sets we subscribe to.
///
/// Protocol notes: the server sends Hello (op 1) first, with the heartbeat
/// interval; subscriptions are sent as op 35 / 36 and must not be duplicated
/// on one connection (the server closes it with code 4009); op 4 / 7 mean
/// "reconnect". Three missed heartbeats mean the connection is dead.
final class SevenTVEventClient {
    var onChanges: ((String, EmoteProviders.SevenTVSetChanges) -> Void)?
    /// Fired after a *re*connect, when events may have been missed.
    var onResync: (() -> Void)?

    private static let endpoint = URL(string: "wss://events.7tv.io/v3")!
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private var wanted: Set<String> = []
    /// Sets subscribed on the *current* socket.
    private var subscribed: Set<String> = []
    private var socket: URLSessionWebSocketTask?
    private var isReady = false
    private var runTask: Task<Void, Never>?
    private var runID = 0
    private var hasConnectedBefore = false
    private var lastActivity = Date()
    private var heartbeatInterval: TimeInterval = 45

    private nonisolated struct OpDTO: Decodable { let op: Int }
    private nonisolated struct HelloDTO: Decodable {
        struct Payload: Decodable { let heartbeat_interval: Double? }
        let d: Payload
    }

    /// The complete list of sets to watch. Connects when there is something
    /// to watch and disconnects when there is not.
    func setWantedSets(_ sets: Set<String>) {
        guard sets != wanted else { return }
        wanted = sets
        if sets.isEmpty {
            stop()
        } else if runTask == nil {
            runID += 1
            let id = runID
            runTask = Task { [weak self] in await self?.run(id: id) }
        } else {
            reconcile()
        }
    }

    private func stop() {
        runID += 1
        runTask?.cancel()
        runTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        isReady = false
        subscribed = []
    }

    /// Brings the socket's subscriptions in line with `wanted`.
    private func reconcile() {
        guard isReady, let socket else { return }
        for setID in wanted.subtracting(subscribed) {
            send(op: 35, setID: setID, on: socket)
            subscribed.insert(setID)
        }
        for setID in subscribed.subtracting(wanted) {
            send(op: 36, setID: setID, on: socket)
            subscribed.remove(setID)
        }
    }

    private func send(op: Int, setID: String, on socket: URLSessionWebSocketTask) {
        let payload: [String: Any] = [
            "op": op,
            "d": ["type": "emote_set.update", "condition": ["object_id": setID]]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    private func run(id: Int) async {
        var failures = 0
        while !Task.isCancelled, runID == id, !wanted.isEmpty {
            let gotHello = await connectAndListen()
            guard !Task.isCancelled, runID == id, !wanted.isEmpty else { break }
            failures = gotHello ? 0 : failures + 1
            // 2 s, 4 s, 8 s … at most two minutes between attempts.
            let delay = min(120, 2 * pow(2, Double(min(failures, 6))))
            try? await Task.sleep(for: .seconds(delay))
        }
        if runID == id { runTask = nil }
    }

    /// One connection, until it ends. Returns whether the server said Hello.
    private func connectAndListen() async -> Bool {
        let socket = Self.session.webSocketTask(with: Self.endpoint)
        self.socket = socket
        isReady = false
        subscribed = []
        lastActivity = Date()
        socket.resume()

        let watchdog = Task { [weak self, weak socket] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, let socket else { return }
                if Date().timeIntervalSince(self.lastActivity) > max(30, self.heartbeatInterval * 3) {
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                }
            }
        }
        defer {
            watchdog.cancel()
            socket.cancel(with: .goingAway, reason: nil)
            if self.socket === socket {
                self.socket = nil
                isReady = false
                subscribed = []
            }
        }

        var gotHello = false
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do { message = try await socket.receive() } catch { return gotHello }
            lastActivity = Date()

            let data: Data
            switch message {
            case .string(let text): data = Data(text.utf8)
            case .data(let bytes): data = bytes
            @unknown default: continue
            }
            guard let op = try? JSONDecoder().decode(OpDTO.self, from: data).op else { continue }

            switch op {
            case 1: // Hello
                gotHello = true
                if let interval = (try? JSONDecoder().decode(HelloDTO.self, from: data))?.d.heartbeat_interval, interval > 0 {
                    heartbeatInterval = interval / 1000
                }
                isReady = true
                if hasConnectedBefore { onResync?() }
                hasConnectedBefore = true
                reconcile()
            case 0: // Dispatch
                if let update = EmoteProviders.parseSevenTVSetChanges(data) {
                    onChanges?(update.setID, update.changes)
                }
            case 4, 7: // Reconnect / End of stream
                return gotHello
            default: // Heartbeat, Ack, Error
                break
            }
        }
        return gotHello
    }
}
