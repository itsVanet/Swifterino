import AppKit
import Darwin

/// How much memory a component should give back.
enum MemoryTrimLevel: Int, Comparable {
    /// The app has been in the background for a while: drop what is cheap to rebuild.
    case idle
    /// macOS reports memory pressure.
    case warning
    /// macOS reports critical memory pressure: keep only what is on screen.
    case critical

    static func < (lhs: MemoryTrimLevel, rhs: MemoryTrimLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Implemented by anything that holds memory it can rebuild later.
/// Must never discard what is currently on screen.
protocol MemoryTrimmable: AnyObject {
    func trimMemory(_ level: MemoryTrimLevel)
}

/// One place that decides *when* to shed memory; each `MemoryTrimmable` decides
/// *what*. Entirely event-driven (no polling timer):
/// * the system's memory-pressure notification (`.warning` / `.critical`);
/// * the app staying inactive or hidden for `idleDelay` (`.idle`).
final class MemoryPressureMonitor {
    static let shared = MemoryPressureMonitor()

    /// Participants are held weakly, so a closed window's store just drops out.
    private let participants = NSHashTable<AnyObject>.weakObjects()
    private var pressureSource: DispatchSourceMemoryPressure?
    private var observers: [NSObjectProtocol] = []
    private var idleTask: Task<Void, Never>?
    private var lastTrim: (level: MemoryTrimLevel, at: Date)?

    private static let idleDelay: Duration = .seconds(180)
    /// Repeated events of the same or a lower level inside this window are ignored.
    private static let throttle: TimeInterval = 15

    private init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.handlePressureEvent() }
        }
        source.resume()
        pressureSource = source

        let center = NotificationCenter.default
        for name in [NSApplication.didResignActiveNotification, NSApplication.didHideNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleIdleTrim() }
            })
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didUnhideNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelIdleTrim() }
            })
        }
    }

    /// Freed memory stays in the process's malloc zones until asked back, so
    /// the app's footprint would not shrink after a cache is emptied. This hands
    /// those free pages to the system; run off the main thread because it can
    /// take a moment.
    ///
    /// It holds the malloc zone lock while it works, which stalls allocations
    /// on the render path, so it runs at most once a minute unless `force`d.
    static func returnFreedMemoryToSystem(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastRelief >= 60 else { return }
        lastRelief = now
        Task.detached(priority: .utility) { _ = malloc_zone_pressure_relief(nil, 0) }
    }
    private static var lastRelief: TimeInterval = 0

    func register(_ participant: MemoryTrimmable) {
        participants.add(participant)
    }

    /// Asks every participant to shed memory now.
    func trim(_ level: MemoryTrimLevel) {
        if let last = lastTrim, level <= last.level, Date().timeIntervalSince(last.at) < Self.throttle { return }
        lastTrim = (level, Date())
        for case let participant as MemoryTrimmable in participants.allObjects {
            participant.trimMemory(level)
        }
        Self.returnFreedMemoryToSystem(force: level >= .critical)
    }

    private func handlePressureEvent() {
        guard let event = pressureSource?.data else { return }
        trim(event.contains(.critical) ? .critical : .warning)
    }

    private func scheduleIdleTrim() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleDelay)
            guard !Task.isCancelled else { return }
            self?.trim(.idle)
        }
    }

    private func cancelIdleTrim() {
        idleTask?.cancel()
        idleTask = nil
    }
}

extension ChannelStore: MemoryTrimmable {}
