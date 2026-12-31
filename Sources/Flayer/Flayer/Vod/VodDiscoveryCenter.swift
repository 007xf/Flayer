import Foundation
import Observation

extension VodChartKind {
    var usesTMDB: Bool {
        switch self {
        case .movies, .tvSeries, .variety: return true
        case .calendar, .popular: return false
        }
    }
}

/// Separate from `VodFollowError.disabled` so missing TMDB consent never suppresses Bangumi charts.
public enum VodChartConsentError: Error, Equatable, Sendable {
    case consentRequired
}

/// Stateful native backend. All mutable state and published versions are main-actor serialized;
/// catalog and chart transport are asynchronous and individually cancelable.
@MainActor @Observable public final class VodDiscoveryCenter {
    typealias Lookup =
        @MainActor @Sendable (VodFollowRecord, Bool, @escaping @MainActor @Sendable () -> Bool) async throws -> VodFollowListing
    typealias ChartLookup = @Sendable (VodChartKind, @escaping @Sendable () async -> Bool) async throws -> [VodChartEntry]
    @ObservationIgnored private let disk: VodFollowPersistence
    @ObservationIgnored private let master: @MainActor () -> Bool
    @ObservationIgnored private var readPolicy: (@MainActor (VodFollowFeature) -> Bool)?
    @ObservationIgnored private var writePolicy: (@MainActor (VodFollowFeature, Bool) throws -> Void)?
    @ObservationIgnored private var allowsTMDBChartsReader: @MainActor () -> Bool
    @ObservationIgnored private let lookup: Lookup
    @ObservationIgnored private let chartLookup: ChartLookup
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private let scheduling: Bool
    @ObservationIgnored private var state: VodFollowState
    @ObservationIgnored private var loadFailed = false
    @ObservationIgnored private var followNotifier: any VodFollowNotifying = VodSystemFollowNotifier()
    @ObservationIgnored private var notificationGeneration: UInt64 = 0
    @ObservationIgnored private var notificationGates = (subscriptions: false, optedIn: false)
    @ObservationIgnored private var deferredChecks: [UUID: Date] = [:]
    @ObservationIgnored private var nextHeights: [UUID: (episode: Int, heights: [VodLineSelection: Int])] = [:]
    @ObservationIgnored private var jobs: [UUID: (token: UUID, task: Task<VodFollowRecord, Error>, committed: Bool)] = [:]
    @ObservationIgnored private var chartJobs: [VodChartKind: (UUID, Task<VodChartPage, Error>)] = [:]
    @ObservationIgnored private var cachedCharts: [VodChartKind: VodChartPage] = [:]
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var timerID = UUID()
    @ObservationIgnored private var sleepingUntil: Date?
    @ObservationIgnored private var retryNotBefore: Date?
    /// Observe and then list or drain. Events survive restart; no transient source URLs or errors are stored.
    public private(set) var revision = 0
    public private(set) var checkingIDs: Set<UUID> = []
    public private(set) var lastCheckErrors: [UUID: VodFollowError] = [:]

    init(
        file: URL?, master: @escaping @MainActor () -> Bool, lookup: @escaping Lookup, charts: @escaping ChartLookup,
        allowsTMDBCharts: @escaping @MainActor () -> Bool = { false },
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, min(seconds, 605_000)) * 1e9))
        },
        scheduling: Bool = true
    ) {
        self.master = master
        self.lookup = lookup
        self.chartLookup = charts
        self.allowsTMDBChartsReader = allowsTMDBCharts
        self.now = now
        self.sleep = sleep
        self.scheduling = scheduling
        let disk = VodFollowPersistence(url: file)
        self.disk = disk
        do { self.state = try disk.load() } catch {
            self.state = .init()
            self.loadFailed = true
        }
        syncNotificationGates()
        reschedule()
    }
    deinit {
        timer?.cancel()
        for job in jobs.values { job.task.cancel() }
        for (_, task) in chartJobs.values { task.cancel() }
    }
    func installPolicy(
        read: @escaping @MainActor (VodFollowFeature) -> Bool, write: @escaping @MainActor (VodFollowFeature, Bool) throws -> Void
    ) {
        readPolicy = read
        writePolicy = write
        configurationChanged()
    }
    func installTMDBChartsPolicy(_ allowed: @escaping @MainActor () -> Bool) {
        allowsTMDBChartsReader = allowed
        clearTMDBCharts()
    }
    public var allowsTMDBCharts: Bool {
        _ = revision
        return allowsTMDBChartsReader()
    }
    func clearTMDBCharts() {
        for kind in VodChartKind.allCases where kind.usesTMDB { clearChart(kind) }
    }
    public func isOn(_ f: VodFollowFeature) -> Bool {
        _ = revision
        return master() && !loadFailed && (readPolicy?(f) ?? state.allows(f))
    }
    private func require(_ f: VodFollowFeature) throws {
        guard !loadFailed else { throw VodFollowError.storage }
        guard isOn(f) else { throw VodFollowError.disabled }
    }
    private func change(_ body: (inout VodFollowState) throws -> Void) throws {
        guard !loadFailed else { throw VodFollowError.storage }
        var next = state
        try body(&next)
        do { try disk.save(next) } catch VodFollowError.conflict {
            do {
                state = try disk.load()
                revision &+= 1
            } catch { loadFailed = true }
            // Set the same backoff as checkDue before replacing its timer. The replacement
            // can start before the cancelled timer's caller resumes to handle this error.
            if !checkingIDs.isEmpty { retryNotBefore = now().addingTimeInterval(300) }
            invalidate()
            bindNotificationOpens()
            reschedule()
            throw VodFollowError.conflict
        }
        state = next
        revision &+= 1
    }
    /// Bind during application launch. A click navigates; it does not acknowledge the home event.
    @ObservationIgnored public var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)? {
        didSet { bindNotificationOpens() }
    }

    // Settings can be queried before opt-in. Only a falling edge (including VOD off)
    // invalidates an in-flight result; switching back on cannot revive an old request.
    private func syncNotificationGates() {
        let subscriptions = isOn(.subscriptions)
        let optedIn = state.systemNotificationsEnabled == true
        if (notificationGates.subscriptions && !subscriptions) || (notificationGates.optedIn && !optedIn) {
            notificationGeneration &+= 1
        }
        notificationGates = (subscriptions, optedIn)
    }

    private func bindNotificationOpens() {
        guard onNotificationOpened != nil, systemNotificationsEnabled else {
            followNotifier.onNotificationOpened = nil
            return
        }
        let generation = notificationGeneration
        followNotifier.onNotificationOpened = { [weak self] id in
            guard let self, self.notificationGeneration == generation, self.systemNotificationsEnabled,
                  (try? self.pendingEvents().contains(where: { $0.id == id })) == true
            else { return }
            self.onNotificationOpened?(id)
        }
    }

    public func installFollowNotifier(_ notifier: any VodFollowNotifying) {
        guard followNotifier !== notifier else { return }
        notificationGeneration &+= 1
        followNotifier.onNotificationOpened = nil
        followNotifier = notifier
        bindNotificationOpens()
    }
    public var systemNotificationsEnabled: Bool { isOn(.subscriptions) && state.systemNotificationsEnabled == true }
    public func setSystemNotificationsEnabled(_ enabled: Bool) throws {
        if enabled { try require(.subscriptions) }
        guard !loadFailed else { throw VodFollowError.storage }
        guard (state.systemNotificationsEnabled == true) != enabled else { return }
        try change { $0.systemNotificationsEnabled = enabled }
        syncNotificationGates()
        bindNotificationOpens()
    }
    public func notificationAuthorization() async -> VodFollowNotificationAuthorization {
        guard isOn(.subscriptions) else { return .unavailable }
        let generation = notificationGeneration
        let result = await followNotifier.authorization()
        return generation == notificationGeneration && isOn(.subscriptions) ? result : .unavailable
    }
    public func requestNotificationAuthorization() async throws -> VodFollowNotificationAuthorization {
        try require(.subscriptions)
        guard systemNotificationsEnabled else { throw VodFollowError.disabled }
        let generation = notificationGeneration
        let result = try await followNotifier.requestAuthorization()
        guard generation == notificationGeneration, systemNotificationsEnabled else { throw VodFollowError.stale }
        return result
    }
    /// The home event is authoritative. Never request permission here, repeat an old event, or treat
    /// an OS delivery error as a failed source check. Revalidate after each suspension.
    private func notify(
        _ record: VodFollowRecord, excluding prior: Set<UUID>, permit: @MainActor () -> Bool
    ) async {
        let events = state.events.filter { event in
            event.subscriptionID == record.id && !prior.contains(event.id) && event.isVisible { isOn($0) }
        }
        guard !events.isEmpty, systemNotificationsEnabled, permit() else { return }
        let generation = notificationGeneration
        let authorization = await followNotifier.authorization()
        guard authorization == .authorized || authorization == .provisional else { return }
        for event in events {
            guard generation == notificationGeneration, systemNotificationsEnabled, permit() else { break }
            guard state.events.contains(where: { $0.id == event.id }),
                event.isVisible(allowing: { isOn($0) }),
                let current = state.records.first(where: { $0.id == record.id }),
                event.episodes.contains(where: { !current.hasWatched($0) }) else { continue }
            try? await followNotifier.post(event, title: record.title)
        }
    }
    public func setEnabled(_ feature: VodFollowFeature, _ value: Bool) throws {
        guard master() || !value else { throw VodFollowError.disabled }
        guard !loadFailed else { throw VodFollowError.storage }
        if let writePolicy {
            try writePolicy(feature, value)
            configurationChanged()
            return
        }
        guard state.allows(feature) != value else { return }
        try change { s in
            switch feature {
            case .subscriptions:
                s.subscriptionsEnabled = value
                if !value { s.events.removeAll() }
            case .preferences: s.preferencesEnabled = value
            case .upcoming: s.upcomingEnabled = value
            case .upgrades:
                s.upgradesEnabled = value
                if !value {
                    for i in s.records.indices { s.records[i].lastUpgrade = nil }
                    s.events.removeAll { $0.kind == .qualityUpgrade }
                }
            case .calendar: s.calendarEnabled = value
            case .popular: s.popularEnabled = value
            }
        }
        switch feature {
        case .calendar: clearChart(.calendar)
        case .popular:
            for kind in VodChartKind.allCases where kind != .calendar { clearChart(kind) }
        case .subscriptions, .preferences, .upgrades, .upcoming: configurationChanged()
        }
    }
    /// Call on a master switch or configuration change, even if no view is open.
    func configurationChanged() {
        defer { bindNotificationOpens() }
        revision &+= 1
        invalidate()
        let subs = isOn(.subscriptions)
        let ups = isOn(.upgrades)
        let upcoming = isOn(.upcoming)
        let hidden = Set(state.records.filter { $0.isUpcoming && $0.waitingForPremiere && !upcoming }.map(\.id))
        let discardUpgrade = !subs || !ups
        if state.events.contains(where: {
            !subs || hidden.contains($0.subscriptionID) || (discardUpgrade && $0.kind == .qualityUpgrade)
        }) || state.records.contains(where: { $0.lastUpgrade != nil && (discardUpgrade || hidden.contains($0.id)) }) {
            try? change { s in
                s.events.removeAll { !subs || hidden.contains($0.subscriptionID) || (discardUpgrade && $0.kind == .qualityUpgrade) }
                for i in s.records.indices where discardUpgrade || hidden.contains(s.records[i].id) { s.records[i].lastUpgrade = nil }
            }
        }
        reschedule()
    }
    private func cancelFollows() {
        timerID = UUID()
        timer?.cancel()
        timer = nil
        sleepingUntil = nil
        syncNotificationGates()
        // A source change invalidates a lookup, not notification delivery for a saved event.
        // Keep that task coalesced and individually cancellable until delivery finishes.
        let subscriptions = notificationGates.subscriptions
        for (id, job) in jobs where !subscriptions || !job.committed {
            job.task.cancel()
            jobs[id] = nil
            checkingIDs.remove(id)
        }
        lastCheckErrors.removeAll()
        if !subscriptions { deferredChecks.removeAll() }
    }
    private func clearChart(_ k: VodChartKind) {
        chartJobs.removeValue(forKey: k)?.1.cancel()
        cachedCharts[k] = nil
    }
    /// In-flight checks captured the previous source list and filters. Do not clear
    /// unrelated charts or interrupt notification delivery for already committed checks.
    func sourcePolicyChanged() {
        nextHeights.removeAll()
        cancelFollows()
        reschedule()
    }
    private func invalidate() {
        nextHeights.removeAll()
        cancelFollows()
        for kind in VodChartKind.allCases { clearChart(kind) }
    }
    private func cancel(_ id: UUID, preservingDelivery: Bool = false) {
        nextHeights[id] = nil
        // A local edit invalidates a pending lookup, not a saved event still awaiting authorization.
        if !preservingDelivery || jobs[id]?.committed != true {
            jobs.removeValue(forKey: id)?.task.cancel()
            checkingIDs.remove(id)
        }
        lastCheckErrors[id] = nil
        deferredChecks[id] = nil
    }
    public func cancelCheck(_ id: UUID) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        job.task.cancel()
        checkingIDs.remove(id)
        guard !job.committed else { return }
        // A due record should not be restarted on the very next timer tick. No persisted mutation,
        // no increase of the failure counter, and an explicit check may always start immediately.
        deferredChecks[id] = now().addingTimeInterval(300)
    }
    private func dueDate(_ record: VodFollowRecord) -> Date {
        max(record.nextCheck, deferredChecks[record.id] ?? .distantPast)
    }
    private func index(_ id: UUID) throws -> Int {
        guard let i = state.records.firstIndex(where: { $0.id == id }) else { throw VodFollowError.notFound }
        return i
    }
    private func active(_ r: VodFollowRecord) -> Bool { r.enabled && (!r.isUpcoming || !r.waitingForPremiere || isOn(.upcoming)) }
    public func list() throws -> [VodFollowRecord] {
        try require(.subscriptions)
        return state.records
    }
    public func subscribeUpcoming(title: String, year: Int? = nil, season: Int? = nil) throws -> VodFollowRecord {
        try require(.upcoming)
        return try subscribe(title: title, year: year, season: season, upcoming: true)
    }
    public func checkIntervalHours() throws -> Int {
        try require(.subscriptions)
        return state.intervalHours
    }
    public func setCheckInterval(hours: Int) throws {
        try require(.subscriptions)
        guard (1...168).contains(hours) else { throw VodFollowError.invalidInput }
        let date = now()
        try change { s in
            s.intervalHours = hours
            for i in s.records.indices {
                s.records[i].nextCheck = min(s.records[i].nextCheck, date.addingTimeInterval(Double(hours) * 3600))
            }
        }
        reschedule()
    }
    @discardableResult public func subscribe(
        title: String, year: Int? = nil, season: Int? = nil, watchedThrough: Int = 0,
        preferences: VodFollowPreferences = .init(), upcoming: Bool = false
    ) throws -> VodFollowRecord {
        try require(.subscriptions)
        if upcoming { try require(.upcoming) }
        try validatePreferenceAccess(preferences, replacing: .init())
        guard let title = VodFollowState.plain(title), !VodNormalizedTitle.parse(title).normalizedTitle.isEmpty,
            year.map({ (1900...2100).contains($0) }) != false, season.map({ (0...99).contains($0) }) != false,
            (0...VodFollowState.maximumEpisodes).contains(watchedThrough), VodFollowState.valid(preferences)
        else { throw VodFollowError.invalidInput }
        let normalized = VodNormalizedTitle.parse(title)
        if let stated = normalized.season, let season, stated != season { throw VodFollowError.invalidInput }
        let season = season ?? normalized.season
        if let r = state.records.first(where: {
            VodNormalizedTitle.parse($0.title).normalizedTitle == normalized.normalizedTitle && $0.year == year && $0.season == season
        }) {
            return r
        }
        guard state.records.count < VodFollowState.maximumSubscriptions else { throw VodFollowError.limit }
        let date = now()
        var r = VodFollowRecord(
            id: UUID(), title: title, year: year, season: season, subscribedAt: date, watchedThrough: watchedThrough,
            preferences: preferences, nextCheck: date)
        r.isUpcoming = upcoming
        try change { $0.records.append(r) }
        reschedule()
        return r
    }
    public func unsubscribe(_ id: UUID) throws {
        try require(.subscriptions)
        let i = try index(id)
        try change {
            $0.records.remove(at: i)
            $0.events.removeAll { $0.subscriptionID == id }
        }
        cancel(id)
        reschedule()
    }
    public func setSubscriptionEnabled(_ id: UUID, _ enabled: Bool) throws {
        try require(.subscriptions)
        let i = try index(id)
        guard state.records[i].enabled != enabled else { return }
        try change { s in
            s.records[i].enabled = enabled
            s.records[i].lastUpgrade = nil
            s.records[i].nextCheck = now()
            s.events.removeAll { $0.subscriptionID == id }
        }
        cancel(id)
        reschedule()
    }
    private func validatePreferenceAccess(_ p: VodFollowPreferences, replacing old: VodFollowPreferences) throws {
        if p.preferredSourceID != old.preferredSourceID || p.minimumHeight != old.minimumHeight || p.preferredLine != old.preferredLine
        {
            try require(.preferences)
        }
        if p.allowUpgrade != old.allowUpgrade { try require(.upgrades) }
    }
    public func setPreferences(_ preferences: VodFollowPreferences, for id: UUID) throws {
        try require(.subscriptions)
        let i = try index(id)
        try validatePreferenceAccess(preferences, replacing: state.records[i].preferences)
        guard VodFollowState.valid(preferences) else { throw VodFollowError.invalidInput }
        try change { s in
            s.records[i].preferences = preferences
            s.records[i].lastUpgrade = nil
            s.records[i].nextCheck = now()
            s.events.removeAll { $0.subscriptionID == id && $0.kind == .qualityUpgrade }
        }
        cancel(id, preservingDelivery: true)
        reschedule()
    }
    public func markWatched(_ episode: Int, for id: UUID) throws {
        try require(.subscriptions)
        let i = try index(id)
        let row = state.records[i]
        guard active(row) else { throw VodFollowError.disabled }
        guard (1...VodFollowState.maximumEpisodes).contains(episode) else { throw VodFollowError.invalidInput }
        guard !row.hasWatched(episode) else { return }
        try change { s in
            var r = s.records[i]
            r.watchedLater.insert(episode)
            while r.watchedLater.remove(r.watchedThrough + 1) != nil { r.watchedThrough += 1 }
            r.nextCheck = min(r.nextCheck, now())
            if r.lastUpgrade?.episode != r.suggestedEpisode { r.lastUpgrade = nil }
            s.records[i] = r
            s.events.removeAll { $0.subscriptionID == id && $0.kind == .qualityUpgrade && $0.upgrade?.episode != r.suggestedEpisode }
        }
        cancel(id, preservingDelivery: true)
        reschedule()
    }
    public func pendingEvents() throws -> [VodFollowEvent] {
        try require(.subscriptions)
        return state.events.filter { event in
            (event.kind != .qualityUpgrade || isOn(.upgrades))
                && state.records.contains { $0.id == event.subscriptionID && active($0) }
        }
    }
    public func acknowledgeEvents(_ ids: Set<UUID>) throws {
        try require(.subscriptions)
        if !ids.isEmpty { try change { $0.events.removeAll { ids.contains($0.id) } } }
    }
    public func checkNow(_ id: UUID) async throws -> VodFollowRecord {
        try require(.subscriptions)
        let i = try index(id)
        let record = state.records[i]
        guard active(record) else { throw VodFollowError.disabled }
        if let existing = jobs[id] { return try await existing.task.value }
        let token = UUID()
        let signed =
            isOn(.upgrades) && record.preferences.allowUpgrade && record.upgradeEpisode != nil
            && record.previousHeight != nil
        let job = Task { @MainActor [weak self] () throws -> VodFollowRecord in
            guard let self else { throw VodFollowError.stale }
            let permit: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return !Task.isCancelled && self.jobs[id]?.token == token && self.isOn(.subscriptions)
                    && self.state.records.contains { $0.id == id && self.active($0) }
            }
            defer {
                if self.jobs[id]?.token == token {
                    self.jobs[id] = nil
                    self.checkingIDs.remove(id)
                }
            }
            var committing = false
            do {
                guard permit() else { throw VodFollowError.stale }
                let listing = try await self.lookup(
                    record, signed || (self.isOn(.preferences) && record.preferences.minimumHeight > 0), permit)
                guard permit() else { throw VodFollowError.stale }
                let prior = self.systemNotificationsEnabled ? Set(self.state.events.map(\.id)) : nil
                committing = true
                let updated = try self.apply(listing, id: id, signed: signed)
                // apply() is the commit point. Delivery remains best effort even if cancelled.
                self.jobs[id]?.committed = true
                self.lastCheckErrors[id] = nil
                if let prior { await self.notify(updated, excluding: prior, permit: permit) }
                return updated
            } catch VodFollowError.conflict where committing {
                // Reloading another writer's snapshot invalidates this job, not the error.
                throw VodFollowError.conflict
            } catch {
                guard permit() else { throw VodFollowError.stale }
                let reason = error as? VodFollowError ?? .unavailable
                if reason != .stale { self.lastCheckErrors[id] = reason }
                guard ![.conflict, .storage, .limit, .invalidInput, .stale].contains(reason) else { throw reason }
                let i = try self.index(id)
                let date = self.now()
                try self.change { s in
                    s.records[i].failures = min(s.records[i].failures + 1, 16)
                    s.records[i].nextCheck = date.addingTimeInterval(
                        min(Double(s.intervalHours) * 3600, 300 * pow(2, Double(s.records[i].failures - 1))))
                }
                // Only shorten an outstanding sleep. The automatic loop computes its own next
                // delay after checkDue returns and must never cancel its own in-flight work.
                if let wake = self.sleepingUntil,
                   max(self.dueDate(self.state.records[i]), self.retryNotBefore ?? .distantPast) < wake {
                    self.reschedule()
                }
                throw reason
            }
        }
        deferredChecks[id] = nil
        jobs[id] = (token, job, false)
        checkingIDs.insert(id)
        return try await job.value
    }
    private func apply(_ listing: VodFollowListing, id: UUID, signed: Bool) throws -> VodFollowRecord {
        let i = try index(id)
        let date = now()
        let canPrefer = isOn(.preferences)
        try change { s in
            var r = s.records[i]
            let old = r.knownEpisodes
            let high = old.max() ?? 0
            let floor = canPrefer ? r.preferences.minimumHeight : 0
            let new = Set(listing.lines.filter { line in
                line.usable && (line.height.map { $0 >= floor } ?? true)
            }.flatMap(\.episodes)).filter {
                (1...VodFollowState.maximumEpisodes).contains($0)
            }
            if let year = listing.year { r.resolvedYear = year }
            if let card = listing.card { r.resolvedCard = card }
            r.knownEpisodes.formUnion(new)
            r.lastAvailableEpisodes = new
            let unseen = new.subtracting(old).filter { !r.hasWatched($0) }
            func post(_ kind: VodFollowEvent.Kind, _ numbers: [Int], _ upgrade: VodFollowUpgrade? = nil) {
                guard !numbers.isEmpty else { return }
                s.events.append(
                    .init(id: UUID(), subscriptionID: id, kind: kind, episodes: numbers.sorted(), upgrade: upgrade, createdAt: date))
            }
            if old.isEmpty {
                post(.firstAvailable, Array(unseen))
            } else {
                post(.gapsFilled, unseen.filter { $0 <= high }.sorted())
                post(.episodesAdded, unseen.filter { $0 > high }.sorted())
            }
            let previous = r.lastUpgrade
            r.lastUpgrade = nil
            var effective = r
            if !canPrefer { effective.preferences = .init(allowUpgrade: r.preferences.allowUpgrade) }
            if signed, let baseline = r.previousHeight,
                let best = Self.best(listing.lines, for: effective, requireQuality: true), let h = best.height, h > baseline,
                let name = VodFollowState.plain(best.selection.lineName, max: 100),
                let exact = VodFollowCatalog.routeKey(best.selection)
            {
                var up = VodFollowUpgrade(episode: r.suggestedEpisode, sourceID: best.selection.sourceID, line: name, height: h)
                up.routeKey = exact
                r.lastUpgrade = up
                if up != previous { post(.qualityUpgrade, [up.episode], up) }
            }
            s.events.removeAll { $0.subscriptionID == id && $0.kind == .qualityUpgrade && $0.upgrade != r.lastUpgrade }
            r.failures = 0
            r.lastSuccess = date
            r.nextCheck = date.addingTimeInterval(Double(s.intervalHours) * 3600)
            s.records[i] = r
            if s.events.count > 256 { s.events.removeFirst(s.events.count - 256) }
        }
        let target = state.records[i].suggestedEpisode
        let verified = listing.lines.compactMap { c -> (VodLineSelection, Int)? in
            guard c.usable, c.aligned.contains(target), let h = c.height, (1...8640).contains(h) else { return nil }
            return (c.selection, h)
        }
        nextHeights[id] = (target, Dictionary(verified, uniquingKeysWith: min))
        return state.records[i]
    }
    private static func best(_ lines: [VodFollowCandidate], for r: VodFollowRecord, requireQuality: Bool) -> VodFollowCandidate? {
        let prefs = r.preferences
        var best: VodFollowCandidate?
        func rank(_ c: VodFollowCandidate) -> (Int, Int, Int) {
            (
                prefs.preferredSourceID == c.selection.sourceID ? 1 : 0,
                prefs.preferredLine.map { $0.caseInsensitiveCompare(c.selection.lineName) == .orderedSame } == true ? 1 : 0,
                c.height ?? 0
            )
        }
        for c in lines
        where c.usable && (prefs.preferredSourceID == nil || c.selection.sourceID == prefs.preferredSourceID)
            && (prefs.preferredLine == nil || prefs.preferredLine?.caseInsensitiveCompare(c.selection.lineName) == .orderedSame)
            && c.aligned.contains(r.suggestedEpisode) && (!requireQuality || c.height != nil)
            && (prefs.minimumHeight == 0 || (c.height ?? 0) >= prefs.minimumHeight)
        {
            if best == nil || rank(c) > rank(best!) { best = c }
        }
        return best
    }
    private func matching(_ title: VodTitle) -> VodFollowRecord? {
        guard isOn(.subscriptions) else { return nil }
        let rows = state.records.filter {
            active($0) && ($0.year != nil || $0.resolvedYear != nil || $0.resolvedCard != nil) && VodFollowCatalog.matches(title, $0)
        }
        return rows.first { $0.year != nil } ?? (rows.count == 1 ? rows[0] : nil)
    }
    private func hasFreshMeasurements(_ record: VodFollowRecord) -> Bool {
        record.lastSuccess.map { (0...Double(state.intervalHours * 3600)).contains(now().timeIntervalSince($0)) } == true
    }

    /// Honor a recent follow probe only for the episode it measured. No measurement is not a rejection.
    func heightFloor(for title: VodTitle, episode: Int?) -> (minimum: Int, known: [VodLineSelection: Int])? {
        guard isOn(.preferences), let record = matching(title), record.preferences.minimumHeight > 0 else { return nil }
        let sample = nextHeights[record.id]
        let applies = sample?.episode == (episode ?? record.suggestedEpisode) && hasFreshMeasurements(record)
        return (record.preferences.minimumHeight, applies ? sample?.heights ?? [:] : [:])
    }

    func preferredLine(
        for title: VodTitle, episode: Int, probes: [VodLineSelection: VodLineProbeResult],
        order: [VodLineSelection]? = nil,
        playbackFaultSourceIDs: Set<UUID> = []
    ) -> VodLineSelection? {
        recommendation(for: title, episode: episode, probes: probes, order: order,
                       playbackFaultSourceIDs: playbackFaultSourceIDs)?.line
    }
    func recommendation(
        for title: VodTitle, episode: Int, probes: [VodLineSelection: VodLineProbeResult],
        order: [VodLineSelection]? = nil,
        playbackFaultSourceIDs: Set<UUID> = []
    ) -> (line: VodLineSelection, isUpgrade: Bool)? {
        guard var r = matching(title), episode == r.suggestedEpisode, r.previousEpisode != episode else { return nil }
        if !isOn(.preferences) { r.preferences = .init(allowUpgrade: r.preferences.allowUpgrade) }
        let preference =
            r.preferences.preferredSourceID != nil || r.preferences.preferredLine != nil || r.preferences.minimumHeight > 0
        let upgrade = isOn(.upgrades) && r.preferences.allowUpgrade && r.lastUpgrade?.episode == episode ? r.lastUpgrade : nil
        guard preference || upgrade != nil else { return nil }
        let fresh = hasFreshMeasurements(r)
        let allowedOrder = order.map(Set.init)
        var choices: [VodFollowCandidate] = []
        for o in title.offers {
            for l in o.lines {
                let e = l.episodes.filter { VodFollowCatalog.logical($0, season: r.season) == episode }
                guard e.count == 1, e[0].number == episode else { continue }
                let sel = VodLineSelection(sourceID: o.source.id, vodID: o.vodID, lineName: l.name, lineIndex: l.index)
                if let allowedOrder, !allowedOrder.contains(sel) { continue }
                let up = r.lastUpgrade
                let remembered =
                    (up?.sourceID == sel.sourceID && up?.line == sel.lineName && up?.episode == episode && up?.routeKey != nil
                        && up?.routeKey == VodFollowCatalog.routeKey(sel) && isOn(.upgrades))
                    ? up?.height : nil
                let probe = probes[sel]
                let observation = nextHeights[r.id]
                let measured = fresh ? ((observation?.episode == episode ? observation?.heights[sel] : nil) ?? remembered) : nil
                // A generic line score may describe a different episode: it can veto a downgrade, never prove next-episode quality.
                let verifiedHeight = measured.map { min($0, probe?.resolutionHeight ?? $0) }
                choices.append(
                    .init(
                        selection: sel, episodes: [episode], aligned: [episode], height: verifiedHeight,
                        usable: probe?.canAttemptPlayback != false))
            }
        }
        func isUpgrade(_ candidate: VodFollowCandidate) -> Bool {
            guard let up = upgrade, let key = up.routeKey, let baseline = r.previousHeight else { return false }
            return candidate.usable && probes[candidate.selection]?.playable != false && candidate.selection.sourceID == up.sourceID && candidate.selection.lineName == up.line
                && VodFollowCatalog.routeKey(candidate.selection) == key && (candidate.height ?? 0) > baseline
        }
        if !preference {
            guard let candidate = choices.first(where: isUpgrade) else { return nil }
            return (candidate.selection, true)
        }
        let preferred = choices.filter { c in
            (r.preferences.preferredSourceID == nil || c.selection.sourceID == r.preferences.preferredSourceID)
                && (r.preferences.preferredLine == nil
                    || r.preferences.preferredLine?.caseInsensitiveCompare(c.selection.lineName) == .orderedSame)
        }
        let bySelection = Dictionary(preferred.map { ($0.selection, $0) }, uniquingKeysWith: { a, _ in a })
        let ranked = order?.compactMap { bySelection[$0] } ?? preferred
        guard var usual = Self.best(ranked, for: r, requireQuality: false) else { return nil }
        // Keep the route we announced among equally preferred, equally verified lines.
        if let announced = ranked.first(where: isUpgrade), announced.height == usual.height {
            usual = announced
        }
        let usualIsUpgrade = isUpgrade(usual)
        if let order, playbackFaultSourceIDs.contains(usual.selection.sourceID),
           let usualIndex = order.firstIndex(of: usual.selection) {
            if let replacement = order[..<usualIndex].first(where: { sel in
                guard !playbackFaultSourceIDs.contains(sel.sourceID),
                      let c = bySelection[sel],
                      c.usable && c.aligned.contains(r.suggestedEpisode),
                      r.preferences.minimumHeight == 0 || (c.height ?? 0) >= r.preferences.minimumHeight,
                      c.height == usual.height else { return false }
                return true
            }) {
                return (replacement, usualIsUpgrade)
            }
        }
        return (usual.selection, usualIsUpgrade)
    }
    func allowsPromotion(for title: VodTitle) -> Bool {
        isOn(.subscriptions) && isOn(.upgrades) && matching(title)?.preferences.allowUpgrade == true
    }

    /// Read before recording the confirmed episode: recording consumes its upgrade evidence.
    func confirmedPromotion(
        for title: VodTitle, episode: Int, line: VodLineSelection,
        probes: [VodLineSelection: VodLineProbeResult], observedHeight: Int?,
        order: [VodLineSelection]? = nil,
        playbackFaultSourceIDs: Set<UUID> = []
    ) -> VodLinePromotion? {
        guard isOn(.subscriptions), isOn(.upgrades), let record = matching(title),
              let baseline = record.previousHeight, let upgrade = record.lastUpgrade,
              let choice = recommendation(for: title, episode: episode, probes: probes,
                                          order: order, playbackFaultSourceIDs: playbackFaultSourceIDs),
              choice.isUpgrade, choice.line == line else { return nil }
        // A real measurement can disprove even a previously verified higher-quality route.
        let height = observedHeight.flatMap { $0 > 0 ? $0 : nil } ?? upgrade.height
        guard height > baseline, height <= 8640 else { return nil }
        return .init(titleKey: title.titleKey, episode: episode, sourceID: line.sourceID,
                     lineName: line.lineName, height: height)
    }

    func playback(title: VodTitle, episode: Int, selection: VodLineSelection, height: Int?, finished: Bool) {
        guard episode > 0, let r = matching(title), let i = try? index(r.id) else { return }
        let name = VodFollowState.plain(selection.lineName, max: 100)
        let h = height.flatMap { (1...8640).contains($0) ? $0 : nil }
        let same = r.previousEpisode == episode && r.previousSourceID == selection.sourceID && r.previousLine == name
        if !same || (h != nil && r.previousHeight != h) {
            try? change { s in
                s.records[i].previousSourceID = selection.sourceID
                s.records[i].previousLine = name
                s.records[i].previousEpisode = episode
                s.records[i].previousHeight = same ? (h ?? r.previousHeight) : h
                if r.preferences.allowUpgrade && isOn(.upgrades) && h != nil {
                    s.records[i].nextCheck = min(s.records[i].nextCheck, now())
                }
                if s.records[i].lastUpgrade?.episode == episode {
                    s.records[i].lastUpgrade = nil
                    s.events.removeAll { $0.subscriptionID == r.id && $0.kind == .qualityUpgrade && $0.upgrade?.episode == episode }
                }
            }
            cancel(r.id, preservingDelivery: true)
            reschedule()
        }
        if finished { try? markWatched(episode, for: r.id) }
    }
    /// Deterministic trigger also used after waking. Never performs playback or downloads a file.
    public func checkDue() async {
        guard isOn(.subscriptions) else { return }
        let ids = state.records.filter { active($0) && dueDate($0) <= now() }.sorted { $0.nextCheck < $1.nextCheck }.map(\.id)
        for id in ids {
            guard !Task.isCancelled, isOn(.subscriptions) else { break }
            guard let i = try? index(id), active(state.records[i]), dueDate(state.records[i]) <= now() else { continue }
            do { _ = try await checkNow(id) } catch let e as VodFollowError
                where [.storage, .conflict, .limit, .invalidInput].contains(e)
            {
                retryNotBefore = now().addingTimeInterval(300)
                break
            } catch { continue }
        }
    }
    private func reschedule() {
        timer?.cancel()
        timer = nil
        timerID = UUID()
        sleepingUntil = nil
        guard scheduling, isOn(.subscriptions), state.records.contains(where: active) else { return }
        let token = timerID
        let sleeper = sleep
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.delay(token) else { return }
                do { try await sleeper(delay) } catch {
                    if self?.timerID == token { self?.sleepingUntil = nil }
                    return
                }
                guard !Task.isCancelled, self?.timerID == token else { return }
                self?.sleepingUntil = nil
                await self?.checkDue()
            }
        }
    }
    private func delay(_ token: UUID) -> TimeInterval? {
        guard token == timerID, isOn(.subscriptions), let earliest = state.records.filter(active).map(dueDate).min() else {
            return nil
        }
        let date = now()
        let delay = max(1, min(3600, max(earliest, retryNotBefore ?? .distantPast).timeIntervalSince(date)))
        sleepingUntil = date.addingTimeInterval(delay)
        return delay
    }

    public static func bangumiWeekday(on date: Date, timeZone: TimeZone = .current) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return (cal.component(.weekday, from: date) + 5) % 7 + 1
    }
    public func today(timeZone: TimeZone = .current) async throws -> VodChartPage {
        try await chart(.calendar, weekday: Self.bangumiWeekday(on: now(), timeZone: timeZone))
    }
    private func chartFeature(_ kind: VodChartKind) -> VodFollowFeature {
        kind == .calendar ? .calendar : .popular
    }
    private func requireChartAccess(_ kind: VodChartKind) throws {
        try require(chartFeature(kind))
        if kind.usesTMDB, !allowsTMDBChartsReader() {
            clearChart(kind)
            throw VodChartConsentError.consentRequired
        }
    }
    public func chart(_ kind: VodChartKind, weekday: Int? = nil, refresh: Bool = false) async throws -> VodChartPage {
        try requireChartAccess(kind)
        guard weekday.map({ kind == .calendar && (1...7).contains($0) }) != false else { throw VodFollowError.invalidInput }
        let page: VodChartPage
        if !refresh, let cache = cachedCharts[kind],
            (0..<(kind == .calendar ? 21600.0 : 3600.0)).contains(now().timeIntervalSince(cache.fetchedAt))
        {
            page = cache
        } else if let job = chartJobs[kind] {
            page = try await job.1.value
        } else {
            let token = UUID()
            let task = Task { @MainActor [weak self] () throws -> VodChartPage in
                guard let self else { throw VodFollowError.stale }
                defer { if self.chartJobs[kind]?.0 == token { self.chartJobs[kind] = nil } }
                let live: @Sendable () async -> Bool = { [weak self] in await self?.canChart(kind, token: token) == true }
                if kind.usesTMDB, !self.allowsTMDBChartsReader() { throw VodChartConsentError.consentRequired }
                guard await live() else { throw VodFollowError.stale }
                let rows: [VodChartEntry]
                do { rows = try await self.chartLookup(kind, live) } catch {
                    if kind.usesTMDB, !self.allowsTMDBChartsReader() { throw VodChartConsentError.consentRequired }
                    guard await live() else { throw VodFollowError.stale }
                    throw error as? VodFollowError ?? .unavailable
                }
                if kind.usesTMDB, !self.allowsTMDBChartsReader() { throw VodChartConsentError.consentRequired }
                guard await live() else { throw VodFollowError.stale }
                let fresh = VodChartPage(entries: rows, fetchedAt: self.now())
                self.cachedCharts[kind] = fresh
                return fresh
            }
            chartJobs[kind] = (token, task)
            page = try await task.value
        }
        try requireChartAccess(kind)
        guard cachedCharts[kind] == page else { throw VodFollowError.stale }
        return VodChartPage(
            entries: weekday.map { day in page.entries.filter { $0.weekday == day } } ?? page.entries, fetchedAt: page.fetchedAt)
    }
    private func canChart(_ k: VodChartKind, token: UUID) -> Bool {
        chartJobs[k]?.0 == token && isOn(chartFeature(k)) && (!k.usesTMDB || allowsTMDBChartsReader()) && !Task.isCancelled
    }
    public func searchTitle(for entry: VodChartEntry, from kind: VodChartKind) throws -> String {
        try requireChartAccess(kind)
        guard let current = cachedCharts[kind], current.entries.contains(entry) else { throw VodFollowError.stale }
        return entry.title
    }
}
