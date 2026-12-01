import Foundation

/// Coordinates the shared per-origin (`scheme://host:port`) connection budget across all
/// `RemoteRangeFetcher` instances on a `RemoteCacheSessionPool`.
///
/// Each origin allows at most `connectionLimit` (3) simultaneous requests in flight — matching
/// `URLSessionConfiguration.httpMaximumConnectionsPerHost` (which CFNetwork pools per origin, so
/// two loopback drives on different ports do not share one budget). A permit is acquired BEFORE
/// the transport builds and authorises the `URLRequest`, and held until `URLSession` finishes the
/// task (`didCompleteWithError`). Because the pool never dispatches more tasks for an origin than
/// its session allows concurrently, newly authorised requests are sent immediately on a free
/// connection instead of queueing inside `URLSession` with an older authorisation check.
///
/// While any `.player` reader is registered on an origin, `.background` requests for that origin
/// are capped at `backgroundLimitWithPlayer` (1) in flight and `.player` waiters are always
/// served ahead of `.background` waiters. When the last `.player` reader unregisters, waiting
/// `.background` requests wake and regain the full `connectionLimit` lanes.
final class RemoteCacheHostScheduler: @unchecked Sendable {
    static let connectionLimit = 3
    static let backgroundLimitWithPlayer = 1

    /// Eviction priority when a `.player` request finds all `connectionLimit` permits of an origin held (M6).
    /// Lower raw values are preempted first; `.activePlayer` is never preempted.
    enum PreemptionKind: Int, Sendable {
        case background = 0
        case suspendedOrphanRun = 1
        case suspendedOwnedRun = 2
        case activePlayer = 3
    }

    /// Normalizes a request URL to its HTTP origin (`scheme://host:port`), filling default ports
    /// (80/443) and bracketing IPv6 hosts so distinct loopback ports get independent budgets.
    static func originKey(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty else {
            return nil
        }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let host = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
        return "\(scheme)://\(host):\(port)"
    }

    final class Permit: @unchecked Sendable {
        private let lock = NSLock()
        private var onRelease: (@Sendable () -> Void)?
        private var onUpdate: (@Sendable (PreemptionKind, (@Sendable () -> Void)?) -> Void)?

        fileprivate init(onRelease: @escaping @Sendable () -> Void,
                         onUpdate: @escaping @Sendable (PreemptionKind, (@Sendable () -> Void)?) -> Void) {
            self.onRelease = onRelease
            self.onUpdate = onUpdate
        }

        func updatePreemption(_ kind: PreemptionKind, onPreempt: (@Sendable () -> Void)?) {
            let updater = lock.withLock { onUpdate }
            updater?(kind, onPreempt)
        }

        func release() {
            let callback = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { onRelease = nil; onUpdate = nil }
                return onRelease
            }
            callback?()
        }

        deinit { release() }
    }

    private final class PendingAcquire: @unchecked Sendable {
        let id = UUID()
        let priority: RemoteCachePriority
        let preemptionKind: PreemptionKind
        let onPreempt: (@Sendable () -> Void)?
        var cancelled = false
        var continuation: CheckedContinuation<Permit, Error>?

        init(priority: RemoteCachePriority, preemptionKind: PreemptionKind,
             onPreempt: (@Sendable () -> Void)?) {
            self.priority = priority
            self.preemptionKind = preemptionKind
            self.onPreempt = onPreempt
        }
    }

    private struct ActivePermit {
        let id: UUID
        let sequence: UInt64
        let priority: RemoteCachePriority
        var kind: PreemptionKind
        var onPreempt: (@Sendable () -> Void)?
        var preempting = false
    }

    private struct HostState {
        var players: Set<UUID> = []
        var waitingForFirstByte: Set<UUID> = []
        var activePermits: [UUID: ActivePermit] = [:]
        var inFlightTotal = 0
        var inFlightBackground = 0
        var playerWaiters: [PendingAcquire] = []
        var backgroundWaiters: [PendingAcquire] = []

        var isEmpty: Bool {
            players.isEmpty && waitingForFirstByte.isEmpty && activePermits.isEmpty
                && inFlightTotal == 0 && inFlightBackground == 0
                && playerWaiters.isEmpty && backgroundWaiters.isEmpty
        }
    }

    private let lock = NSLock()
    private var nextSequence: UInt64 = 0
    private var hosts: [String: HostState] = [:]
    private var playerHosts: [UUID: Set<String>] = [:]
    private var firstByteHosts: [UUID: Set<String>] = [:]
    private var playerObservers: [UUID: @Sendable (Bool) -> Void] = [:]
    private var originPlayerObservers: [UUID: (origin: String, handler: @Sendable () -> Void)] = [:]

    func waiterCount(for host: String) -> Int {
        lock.withLock {
            guard let state = hosts[host] else { return 0 }
            return state.playerWaiters.count + state.backgroundWaiters.count
        }
    }

    func inFlightCount(for host: String) -> Int {
        lock.withLock { hosts[host]?.inFlightTotal ?? 0 }
    }

    func hasActivePlayer(for host: String) -> Bool {
        lock.withLock { !(hosts[host]?.players.isEmpty ?? true) }
    }

    func isWaitingForPlayerFirstByte(for host: String) -> Bool {
        lock.withLock { !(hosts[host]?.waitingForFirstByte.isEmpty ?? true) }
    }

    var hasAnyActivePlayer: Bool {
        lock.withLock { !playerHosts.isEmpty }
    }

    func beginPlayerFirstByteWait(_ token: UUID, host: String) {
        lock.withLock {
            firstByteHosts[token, default: []].insert(host)
            hosts[host, default: HostState()].waitingForFirstByte.insert(token)
        }
    }

    func endPlayerFirstByteWait(_ token: UUID) {
        let woken: [(CheckedContinuation<Permit, Error>, Permit)] = lock.withLock {
            guard let trackedHosts = firstByteHosts.removeValue(forKey: token) else { return [] }
            var resumed: [(CheckedContinuation<Permit, Error>, Permit)] = []
            for host in trackedHosts {
                guard var state = hosts[host] else { continue }
                state.waitingForFirstByte.remove(token)
                resumed.append(contentsOf: drainLocked(host: host, state: &state))
                if state.isEmpty { hosts.removeValue(forKey: host) }
                else { hosts[host] = state }
            }
            return resumed
        }
        for (continuation, permit) in woken {
            continuation.resume(returning: permit)
        }
    }

    func observePlayerChanges(_ handler: @escaping @Sendable (Bool) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { playerObservers[id] = handler }
        return id
    }

    func removePlayerObserver(_ id: UUID) {
        lock.withLock { _ = playerObservers.removeValue(forKey: id) }
    }

    /// Invoked whenever a player registers on `host` (including redirected delivery hosts tracked during `acquire`).
    func observePlayerRegistered(for host: String, _ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { originPlayerObservers[id] = (host, handler) }
        return id
    }

    func removeOriginPlayerObserver(_ id: UUID) {
        lock.withLock { _ = originPlayerObservers.removeValue(forKey: id) }
    }

    func register(_ reader: UUID, host: String) {
        let (notify, originHandlers): ((Bool, [@Sendable (Bool) -> Void])?, [@Sendable () -> Void]) = lock.withLock {
            let wasActive = !playerHosts.isEmpty
            playerHosts[reader, default: []].insert(host)
            hosts[host, default: HostState()].players.insert(reader)
            let nowActive = !playerHosts.isEmpty
            let global: (Bool, [@Sendable (Bool) -> Void])? =
                (wasActive != nowActive && !playerObservers.isEmpty) ? (nowActive, Array(playerObservers.values)) : nil
            let perOrigin = originPlayerObservers.values.compactMap { $0.origin == host ? $0.handler : nil }
            return (global, perOrigin)
        }
        // Pre-empt in-flight picture chunks on `host` first so lanes free immediately (R2-S2).
        for handler in originHandlers { handler() }
        if let (active, observers) = notify {
            for observer in observers { observer(active) }
        }
    }

    func unregister(_ reader: UUID) {
        let (woken, notify): ([(CheckedContinuation<Permit, Error>, Permit)], (Bool, [@Sendable (Bool) -> Void])?) = lock.withLock {
            let wasActive = !playerHosts.isEmpty
            guard let registeredHosts = playerHosts.removeValue(forKey: reader) else { return ([], nil) }
            var resumed: [(CheckedContinuation<Permit, Error>, Permit)] = []
            for host in registeredHosts {
                guard var state = hosts[host] else { continue }
                state.players.remove(reader)
                resumed.append(contentsOf: drainLocked(host: host, state: &state))
                if state.isEmpty { hosts.removeValue(forKey: host) }
                else { hosts[host] = state }
            }
            let nowActive = !playerHosts.isEmpty
            let observerUpdate: (Bool, [@Sendable (Bool) -> Void])? =
                (wasActive != nowActive && !playerObservers.isEmpty) ? (nowActive, Array(playerObservers.values)) : nil
            return (resumed, observerUpdate)
        }
        for (continuation, permit) in woken {
            continuation.resume(returning: permit)
        }
        if let (active, observers) = notify {
            for observer in observers { observer(active) }
        }
    }

    func acquire(host: String, priority: RemoteCachePriority, playerReader: UUID? = nil,
                 firstByteToken: UUID? = nil, preemptionKind: PreemptionKind? = nil,
                 onPreempt: (@Sendable () -> Void)? = nil) async throws -> Permit {
        try Task.checkCancellation()
        let effectiveKind = preemptionKind ?? (priority == .player ? .activePlayer : .background)
        let pending = PendingAcquire(priority: priority, preemptionKind: effectiveKind, onPreempt: onPreempt)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Decision { case granted(Permit), cancelled, parked }
                let (decision, redirectedOriginHandlers, preemptHandlers):
                    (Decision, [@Sendable () -> Void], [@Sendable () -> Void]) = lock.withLock {
                    var originHandlers: [@Sendable () -> Void] = []
                    // Track redirected hosts of an active player reader so background fetchers on
                    // the delivery host also yield immediately while the player is registered.
                    if priority == .player, let reader = playerReader, playerHosts[reader] != nil {
                        if playerHosts[reader]?.insert(host).inserted == true {
                            hosts[host, default: HostState()].players.insert(reader)
                            originHandlers = originPlayerObservers.values.compactMap { $0.origin == host ? $0.handler : nil }
                        }
                    }
                    if priority == .player, let token = firstByteToken, firstByteHosts[token] != nil {
                        if firstByteHosts[token]?.insert(host).inserted == true {
                            hosts[host, default: HostState()].waitingForFirstByte.insert(token)
                        }
                    }
                    if pending.cancelled || Task.isCancelled {
                        return (.cancelled, originHandlers, [])
                    }
                    if let permit = tryGrantLocked(host: host, priority: priority, kind: effectiveKind, onPreempt: onPreempt) {
                        return (.granted(permit), originHandlers, [])
                    }
                    pending.continuation = continuation
                    var state = hosts[host, default: HostState()]
                    var evictions: [@Sendable () -> Void] = []
                    if priority == .player {
                        state.playerWaiters.append(pending)
                        evictions = selectPreemptionsForPlayerWaitersLocked(state: &state)
                    } else {
                        state.backgroundWaiters.append(pending)
                    }
                    hosts[host] = state
                    return (.parked, originHandlers, evictions)
                }
                for handler in redirectedOriginHandlers { handler() }
                for handler in preemptHandlers { handler() }
                switch decision {
                case .granted(let permit):
                    continuation.resume(returning: permit)
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .parked:
                    break
                }
            }
        } onCancel: {
            let (continuation, woken): (CheckedContinuation<Permit, Error>?, [(CheckedContinuation<Permit, Error>, Permit)]) = lock.withLock {
                pending.cancelled = true
                guard let waiter = pending.continuation else { return (nil, []) }
                pending.continuation = nil
                var resumed: [(CheckedContinuation<Permit, Error>, Permit)] = []
                if var state = hosts[host] {
                    if priority == .player {
                        state.playerWaiters.removeAll { $0.id == pending.id }
                        resumed = drainLocked(host: host, state: &state)
                    } else {
                        state.backgroundWaiters.removeAll { $0.id == pending.id }
                    }
                    if state.isEmpty { hosts.removeValue(forKey: host) }
                    else { hosts[host] = state }
                }
                return (waiter, resumed)
            }
            continuation?.resume(throwing: CancellationError())
            for (waiter, permit) in woken {
                waiter.resume(returning: permit)
            }
        }
    }

    private func tryGrantLocked(host: String, priority: RemoteCachePriority,
                                kind: PreemptionKind, onPreempt: (@Sendable () -> Void)?) -> Permit? {
        var state = hosts[host, default: HostState()]
        switch priority {
        case .player:
            guard state.inFlightTotal < Self.connectionLimit else { return nil }
            let permit = registerPermitLocked(host: host, state: &state, priority: .player, kind: kind, onPreempt: onPreempt)
            hosts[host] = state
            return permit
        case .background:
            guard state.playerWaiters.isEmpty,
                  state.waitingForFirstByte.isEmpty,
                  state.inFlightTotal < Self.connectionLimit,
                  state.players.isEmpty || state.inFlightBackground < Self.backgroundLimitWithPlayer else {
                return nil
            }
            let permit = registerPermitLocked(host: host, state: &state, priority: .background, kind: kind, onPreempt: onPreempt)
            hosts[host] = state
            return permit
        }
    }

    private func registerPermitLocked(host: String, state: inout HostState, priority: RemoteCachePriority,
                                      kind: PreemptionKind, onPreempt: (@Sendable () -> Void)?) -> Permit {
        let permitID = UUID()
        nextSequence &+= 1
        state.inFlightTotal += 1
        if priority == .background { state.inFlightBackground += 1 }
        state.activePermits[permitID] = ActivePermit(id: permitID, sequence: nextSequence, priority: priority,
                                                     kind: kind, onPreempt: onPreempt)
        return Permit(onRelease: { [weak self] in
            self?.releasePermit(host: host, permitID: permitID, priority: priority)
        }, onUpdate: { [weak self] newKind, newOnPreempt in
            self?.updatePermitPreemption(host: host, permitID: permitID, kind: newKind, onPreempt: newOnPreempt)
        })
    }

    private func updatePermitPreemption(host: String, permitID: UUID, kind: PreemptionKind,
                                        onPreempt: (@Sendable () -> Void)?) {
        let evictions: [@Sendable () -> Void] = lock.withLock {
            guard var state = hosts[host], var entry = state.activePermits[permitID] else { return [] }
            entry.kind = kind
            entry.onPreempt = onPreempt
            state.activePermits[permitID] = entry
            let handlers = selectPreemptionsForPlayerWaitersLocked(state: &state)
            hosts[host] = state
            return handlers
        }
        for handler in evictions { handler() }
    }

    /// Selects enough lowest-priority preemptable permits to satisfy queued player waiters.
    /// Eviction order (M6): `.background` -> `.suspendedOrphanRun` -> `.suspendedOwnedRun`.
    private func selectPreemptionsForPlayerWaitersLocked(state: inout HostState) -> [@Sendable () -> Void] {
        guard !state.playerWaiters.isEmpty else { return [] }
        let alreadyPreempting = state.activePermits.values.reduce(into: 0) { count, entry in
            if entry.preempting { count += 1 }
        }
        var needed = state.playerWaiters.count - alreadyPreempting
        guard needed > 0 else { return [] }
        let candidates = state.activePermits.values
            .filter { !$0.preempting && $0.kind != .activePlayer && $0.onPreempt != nil }
            .sorted { lhs, rhs in
                if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
                return lhs.sequence < rhs.sequence
            }
        var handlers: [@Sendable () -> Void] = []
        for candidate in candidates {
            guard needed > 0 else { break }
            state.activePermits[candidate.id]?.preempting = true
            if let handler = candidate.onPreempt { handlers.append(handler) }
            needed -= 1
        }
        return handlers
    }

    private func releasePermit(host: String, permitID: UUID, priority: RemoteCachePriority) {
        let woken: [(CheckedContinuation<Permit, Error>, Permit)] = lock.withLock {
            guard var state = hosts[host] else { return [] }
            state.activePermits.removeValue(forKey: permitID)
            state.inFlightTotal = max(0, state.inFlightTotal - 1)
            if priority == .background {
                state.inFlightBackground = max(0, state.inFlightBackground - 1)
            }
            let resumed = drainLocked(host: host, state: &state)
            if state.isEmpty { hosts.removeValue(forKey: host) }
            else { hosts[host] = state }
            return resumed
        }
        for (continuation, permit) in woken {
            continuation.resume(returning: permit)
        }
    }

    private func drainLocked(host: String, state: inout HostState) -> [(CheckedContinuation<Permit, Error>, Permit)] {
        var resumed: [(CheckedContinuation<Permit, Error>, Permit)] = []
        while state.inFlightTotal < Self.connectionLimit, !state.playerWaiters.isEmpty {
            let waiter = state.playerWaiters.removeFirst()
            guard let continuation = waiter.continuation else { continue }
            waiter.continuation = nil
            let permit = registerPermitLocked(host: host, state: &state, priority: .player,
                                              kind: waiter.preemptionKind, onPreempt: waiter.onPreempt)
            resumed.append((continuation, permit))
        }
        while state.playerWaiters.isEmpty,
              state.waitingForFirstByte.isEmpty,
              state.inFlightTotal < Self.connectionLimit,
              state.players.isEmpty || state.inFlightBackground < Self.backgroundLimitWithPlayer,
              !state.backgroundWaiters.isEmpty {
            let waiter = state.backgroundWaiters.removeFirst()
            guard let continuation = waiter.continuation else { continue }
            waiter.continuation = nil
            let permit = registerPermitLocked(host: host, state: &state, priority: .background,
                                              kind: waiter.preemptionKind, onPreempt: waiter.onPreempt)
            resumed.append((continuation, permit))
        }
        return resumed
    }
}
