import Foundation
import SystemConfiguration

/// Ask the kernel whether either default route is usable; no DNS, requests or background service.
enum VodPlaybackRoute {
    static func available() -> Bool {
        func reachable<A>(_ address: inout A) -> Bool {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                    guard let ref = SCNetworkReachabilityCreateWithAddress(nil, pointer) else { return false }
                    var flags = SCNetworkReachabilityFlags()
                    return SCNetworkReachabilityGetFlags(ref, &flags) &&
                        flags.contains(.reachable) && !flags.contains(.connectionRequired)
                }
            }
        }
        var v4 = sockaddr_in()
        v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); v4.sin_family = sa_family_t(AF_INET)
        var v6 = sockaddr_in6()
        v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); v6.sin6_family = sa_family_t(AF_INET6)
        return reachable(&v4) || reachable(&v6)
    }
}


/// The stored flag may itself have been inferred on import, rather than explicitly set.
public enum VodSourceHiddenReason: Equatable, Sendable {
    case flag, nameMatch, flagAndNameMatch
}

extension VodStore {
    public var supplyOptions: VodSupplyOptions { preferencesProvider().value.vodSupply.options }
    /// Source-management rows, including user-disabled rows, after applying the visibility policy.
    public var sourceRowsForDisplay: [VodSource] { isEnabled ? sources.filter(sourceVisible) : [] }
    /// Management-only: revealing hidden rows never changes the eligible search or playback sources.
    public var hiddenSourceRows: [VodSource] { isEnabled ? sources.filter { !sourceVisible($0) } : [] }
    public func hiddenReason(for sourceID: UUID) -> VodSourceHiddenReason? {
        guard isEnabled, let row = sources.first(where: { $0.id == sourceID }) else { return nil }
        return visibilityReason(row)
    }
    public var sourceFeeds: [VodSourceFeed] {
        let settings = preferencesProvider().value
        return settings.allowsVod(.sourceFeeds) ? settings.vodSupply.feeds : []
    }
    public var sourceHealth: [UUID:VodSourceHealth] { isEnabled && supplyOptions.healthEnabled ? preferencesProvider().value.vodSupply.health : [:] }
    var healthRanks: [UUID:Int] { sourceHealth.mapValues(\.rankPercent) }
    private func visibilityReason(_ s: VodSource) -> VodSourceHiddenReason? {
        guard supplyOptions.hideAdult else { return nil }
        if VodContentClassification.adultLabel(s.name) { return s.adult ? .flagAndNameMatch : .nameMatch }
        return s.adult ? .flag : nil
    }
    func sourceVisible(_ s: VodSource) -> Bool { visibilityReason(s) == nil }
    func sourceCooling(_ id: UUID) -> Bool { sourceHealth[id]?.retryAt != nil }
    private func requireSupply(_ feature: Bool) throws {
        guard isEnabled && feature else { throw VodSupplyError.disabled }
    }
    public func setSupplyOptions(_ options: VodSupplyOptions) throws {
        try requireSupply(true)
        guard options.valid else { throw VodSupplyError.invalidOptions }
        guard options != supplyOptions else { return }
        supplyEpoch &+= 1
        for stop in supplyRequests.values { stop() }
        // No old stream/detail/probe may publish an adult result after filtering was enabled.
        invalidateSupplyResults()
        let store = preferencesProvider()
        var next = store.value; next.vodSupply.options = options
        try store.commitVodSupply(next)
        reconcileSources()
        scheduleSourceMaintenance()
    }
    public func configureSource(id: UUID, timeout: TimeInterval?, maximumPages: Int?, adult: Bool) throws {
        try requireSupply(true)
        guard timeout.map({ $0.isFinite && (0.25...60).contains($0) }) ?? true,
              maximumPages.map({ (1...20).contains($0) }) ?? true else { throw VodSupplyError.invalidOptions }
        let store = preferencesProvider()
        guard let i = store.value.vodSources.firstIndex(where: { $0.id == id }) else { throw VodSupplyError.unknownSource }
        var rows = store.value.vodSources
        rows[i].searchTimeout = timeout; rows[i].maximumSearchPages = maximumPages; rows[i].adult = adult
        var next = store.value; next.vodSources = rows
        try store.commitVodSupply(next); reconcileSources()
    }
    private func tracked<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let epoch = supplyEpoch, id = UUID(), task = Task { try await body() }
        supplyRequests[id] = { task.cancel() }
        defer { supplyRequests[id] = nil }
        let v: T
        do { v = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() } }
        catch {
            guard epoch == supplyEpoch && isEnabled else { throw VodSupplyError.stale }
            throw error
        }
        try Task.checkCancellation()
        guard epoch == supplyEpoch && isEnabled else { throw VodSupplyError.stale }
        return v
    }
    private func parsedFeed(_ url: URL) async throws -> VodImportReport {
        let net = client.publicTransport
        return try await tracked {
            let data = try await net.get(url, timeout: 8, cap: VodTVBoxImport.byteLimit)
            return try VodTVBoxImport.parse(data, base: url, transport: net)
        }
    }
    @discardableResult
    public func importSourceJSON(_ data: Data) throws -> VodImportReport {
        try requireSupply(supplyOptions.importEnabled)
        return try install(try VodTVBoxImport.parse(data, transport: client.publicTransport))
    }
    @discardableResult
    public func importSourceList(at address: String) async throws -> VodImportReport {
        try requireSupply(supplyOptions.importEnabled)
        let report = try await parsedFeed(client.publicTransport.feedURL(address))
        try requireSupply(supplyOptions.importEnabled)
        return try install(report)
    }
    /// Export only after user action. No feed URLs, health history, auth, network settings or media URLs are exported.
    public func exportSourceJSON() throws -> Data {
        try requireSupply(supplyOptions.importEnabled)
        return try VodTVBoxImport.export(sources)
    }
    public func exportSourceJSON(to destination: URL) throws {
        guard destination.isFileURL else { throw VodSupplyError.invalidAddress }
        try exportSourceJSON().write(to: destination, options: .atomic)
    }
    @discardableResult
    public func subscribeSourceList(_ address: String, everyDays: Int = 3) async throws -> VodSourceFeed {
        try requireSupply(supplyOptions.importEnabled && supplyOptions.subscriptionsEnabled)
        guard (1...90).contains(everyDays) else { throw VodSupplyError.invalidOptions }
        let u = try client.publicTransport.feedURL(address)
        guard !sourceFeeds.contains(where: { $0.url == u }) else { throw VodSupplyError.duplicateFeed }
        guard sourceFeeds.count < 32 else { throw VodSupplyError.tooManySources }
        let report = try await parsedFeed(u)
        guard !report.accepted.isEmpty else { throw VodSupplyError.invalidConfig }
        try requireSupply(supplyOptions.importEnabled && supplyOptions.subscriptionsEnabled)
        guard !sourceFeeds.contains(where: { $0.url == u }) else { throw VodSupplyError.duplicateFeed }
        guard sourceFeeds.count < 32 else { throw VodSupplyError.tooManySources }
        let f = VodSourceFeed(id: UUID(), url: u, intervalDays: everyDays, nextCheck: Date())
        _ = try install(report, feed: f)
        guard let stored = sourceFeeds.first(where: { $0.id == f.id }) else { throw VodSupplyError.stale }
        return stored
    }
    public func setSourceFeedInterval(_ days: Int, id: UUID) throws {
        try requireSupply(supplyOptions.importEnabled && supplyOptions.subscriptionsEnabled)
        guard (1...90).contains(days) else { throw VodSupplyError.invalidOptions }
        let store = preferencesProvider()
        guard let i = store.value.vodSupply.feeds.firstIndex(where: { $0.id == id }) else { throw VodSupplyError.unknownFeed }
        var feeds = store.value.vodSupply.feeds
        feeds[i].intervalDays = days; feeds[i].nextCheck = Date().addingTimeInterval(Double(days)*86400)
        var next = store.value; next.vodSupply.feeds = feeds
        try store.commitVodSupply(next); scheduleSourceMaintenance()
    }
    /// Unsubscribing stops future refreshes and keeps current source entries (now manually owned).
    public func unsubscribeSourceList(id: UUID) throws {
        try requireSupply(supplyOptions.importEnabled && supplyOptions.subscriptionsEnabled)
        let store = preferencesProvider()
        guard let f = sourceFeeds.first(where: { $0.id == id }) else { throw VodSupplyError.unknownFeed }
        var s = store.value.vodSupply; s.feeds.removeAll { $0.id == id }
        let stillShared = Set(s.feeds.flatMap(\.members))
        s.feedOwned.subtract(Set(f.members).subtracting(stillShared))
        var next = store.value; next.vodSupply = s
        try store.commitVodSupply(next); scheduleSourceMaintenance()
    }
    @discardableResult
    public func refreshSourceList(id: UUID) async throws -> VodImportReport {
        try requireSupply(supplyOptions.subscriptionsEnabled && supplyOptions.importEnabled)
        guard let f = sourceFeeds.first(where: { $0.id == id }) else { throw VodSupplyError.unknownFeed }
        guard refreshingFeedIDs.insert(id).inserted else { throw VodSupplyError.busy }
        defer { refreshingFeedIDs.remove(id); scheduleSourceMaintenance() }
        let epoch = supplyEpoch
        do {
            let report = try await parsedFeed(try client.publicTransport.feedURL(f.url.absoluteString))
            guard let live = sourceFeeds.first(where: { $0.id == id }) else { throw VodSupplyError.stale }
            // A feed that breaks, becomes executable-only or disappears never erases last-known-good sources.
            guard !report.accepted.isEmpty else { throw VodSupplyError.invalidConfig }
            return try install(report, feed: live)
        } catch {
            guard !Task.isCancelled, epoch == supplyEpoch, isEnabled else { throw error }
            let store = preferencesProvider()
            if let i = store.value.vodSupply.feeds.firstIndex(where: { $0.id == id }) {
                var feeds = store.value.vodSupply.feeds
                feeds[i].lastFailure = (error as? VodClientError).map(VodHealthCause.init) ?? .malformed
                feeds[i].nextCheck = Date().addingTimeInterval(1800)
                store.value.vodSupply.feeds = feeds
            }
            throw error
        }
    }
    private func install(_ input: VodImportReport, feed: VodSourceFeed? = nil) throws -> VodImportReport {
        let store = preferencesProvider()
        let (p, report) = try Self.mergingSourceList(input, feed: feed, into: store.value)
        try store.commitVodSupply(p); reconcileSources(); scheduleSourceMaintenance()
        return report
    }

    /// Merge a validated list without network or disk effects; only install() commits a successful result.
    static func mergingSourceList(_ input: VodImportReport, feed: VodSourceFeed?, into settings: FlayerPreferences)
        throws -> (FlayerPreferences, VodImportReport)
    {
        var p = settings, report = input, kept: [VodSource] = []
        var byAddress = Dictionary(p.vodSources.map { (VodSource.addressKey($0.baseURL),$0) }, uniquingKeysWith: { a,_ in a })
        for var candidate in input.accepted {
            let key = VodSource.addressKey(candidate.baseURL)
            if let existing = byAddress[key] {
                // Deduplication keeps the original source, including its creation provenance and network policy.
                kept.append(existing)
                // An explicit one-off import pins even a formerly feed-owned entry.
                if feed == nil { p.vodSupply.feedOwned.remove(existing.id) }
                continue
            }
            guard p.vodSources.count < 1024 else { throw VodSupplyError.tooManySources }
            candidate.origin = feed.map { .feed($0.id) } ?? .importedConfig
            candidate.publicNetworkOnly = true
            p.vodSources.append(candidate); byAddress[key] = candidate; kept.append(candidate); report.added += 1
            if feed != nil { p.vodSupply.feedOwned.insert(candidate.id) }
        }
        if var f = feed {
            let oldMembers = Set(f.members)
            f.setMembers(kept.map(\.id)); f.lastSuccess = Date(); f.lastFailure = nil
            f.nextCheck = Date().addingTimeInterval(Double(f.intervalDays)*86400)
            if let idx = p.vodSupply.feeds.firstIndex(where: { $0.id == f.id }) { p.vodSupply.feeds[idx] = f }
            else { p.vodSupply.feeds.append(f) }
            let orphan = oldMembers.intersection(p.vodSupply.feedOwned).subtracting(Set(p.vodSupply.feeds.flatMap(\.members)))
            p.vodSources.removeAll { orphan.contains($0.id) }
            p.vodSupply.feedOwned.subtract(orphan)
            for id in orphan {
                p.vodSupply.health[id] = nil
                p.vodSourcePolicies.rows[id.uuidString] = nil
            }
        }
        report.accepted = kept
        return (p, report)
    }
    static func cause(_ test: VodSourceTestResult) -> VodHealthCause? {
        switch test {
        case .reachable: return nil
        case .unsupportedEndpoint: return .unsupported
        case .invalidResponse: return .malformed
        case .timeout: return .timeout
        case .unreachable: return .unreachable
        }
    }
    func recordSearchHealth(_ result: VodSearchResult, attempted: [VodSource]) {
        guard result.queriedSourceCount > 0 else { return }
        let failed = Dictionary(result.failures.map { ($0.source.id, VodHealthCause($0.error)) }, uniquingKeysWith: { a,_ in a })
        recordSupplyHealth(attempted.filter { result.page <= min(supplyOptions.maxPages,$0.maximumSearchPages ?? 20) }.map { ($0.id,failed[$0.id]) })
    }
    func recordPlaybackFault(for url: URL, sourceID: UUID, cause: VodPlaybackFault) {
        guard isEnabled, supplyOptions.healthEnabled, let id = VodURLCodec.decode(url) else { return }
        let sameEpisode = playbackHealthEpisode?.titleKey == id.titleKey && playbackHealthEpisode?.number == id.episodeNumber
        guard !(sameEpisode && playbackFaultSources.contains(sourceID)),
              sources.contains(where: { $0.id == sourceID && $0.enabled && sourceVisible($0) }), playbackHasRoute() else { return }
        // An offline attempt must not change the tracked stretch: it can be recorded once the route returns.
        if !sameEpisode {
            playbackHealthEpisode = (id.titleKey, id.episodeNumber)
            playbackFaultSources.removeAll()
        }
        playbackFaultSources.insert(sourceID)
        recordSupplyHealth([], playback: (sourceID, cause))
    }

    func confirmedPlayback(sourceID: UUID) {
        guard sourceHealth[sourceID]?.playback != nil else { return }
        playbackFaultSources.remove(sourceID)
        recordSupplyHealth([], playback: (sourceID, nil))
    }

    func recordSupplyHealth(_ outcomes: [(UUID,VodHealthCause?)], now: Date = Date(), playback: (UUID, VodPlaybackFault?)? = nil) {
        guard isEnabled && supplyOptions.healthEnabled, !outcomes.isEmpty || playback != nil else { return }
        let store = preferencesProvider(), known = Set(sources.map(\.id))
        var h = store.value.vodSupply.health
        for (id,cause) in outcomes where known.contains(id) {
            var value = h[id] ?? VodSourceHealth()
            value.record(cause, at: now); h[id] = value
        }
        if let (id, cause) = playback, known.contains(id) {
            var value = h[id] ?? VodSourceHealth()
            value.recordPlayback(cause)
            h[id] = value
        }
        guard h != store.value.vodSupply.health else { return }
        store.value.vodSupply.health = h
        // A playback outcome cannot change which sources are enabled or schedule a retry.
        if !outcomes.isEmpty { publishActiveSourceSnapshot(); scheduleSourceMaintenance() }
    }
    public func restoreSource(id: UUID) throws {
        try requireSupply(supplyOptions.healthEnabled)
        guard sources.contains(where: { $0.id == id }) else { throw VodSupplyError.unknownSource }
        let store = preferencesProvider()
        var h = store.value.vodSupply.health[id] ?? VodSourceHealth(); h.restore()
        var next = store.value; next.vodSupply.health[id] = h
        try store.commitVodSupply(next); publishActiveSourceSnapshot(); scheduleSourceMaintenance()
    }
    /// No daemon and no second app. While the feature is on, sleep until the earliest due feed or health probe.
    func scheduleSourceMaintenance() {
        supplyTask?.cancel(); supplyTask = nil
        guard isEnabled && automaticMaintenance && !supplyMaintenanceRunning else { return }
        var dates = [Date]()
        if supplyOptions.importEnabled { dates += sourceFeeds.filter { !refreshingFeedIDs.contains($0.id) }.map(\.nextCheck) }
        dates += sources.compactMap { s in
            s.enabled && sourceVisible(s) && !testingHealthIDs.contains(s.id) ? sourceHealth[s.id]?.retryAt : nil
        }
        guard let next = dates.min() else { return }
        let delay = min(86400, max(0.15, next.timeIntervalSinceNow))
        supplyTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            // Detach the sleeping handle before recording outcomes reschedules the next wake.
            self.supplyTask = nil
            await self.runSourceMaintenance()
        }
    }
    public func runSourceMaintenance(at now: Date = Date()) async {
        guard isEnabled && !supplyMaintenanceRunning else { return }
        supplyMaintenanceRunning = true
        defer { supplyMaintenanceRunning = false; scheduleSourceMaintenance() }
        let g = supplyEpoch
        for f in sourceFeeds where supplyOptions.importEnabled && f.nextCheck <= now {
            guard !Task.isCancelled && isEnabled && g == supplyEpoch else { return }
            _ = try? await refreshSourceList(id: f.id)
        }
        let snapshot = sources
        for s in snapshot where s.enabled && sourceVisible(s) {
            guard !Task.isCancelled && isEnabled && g == supplyEpoch else { return }
            guard let due = sourceHealth[s.id]?.retryAt, due <= now,
                  testingHealthIDs.insert(s.id).inserted else { continue }
            let client = self.client
            do {
                let result = try await tracked { await client.testConnection(source: s, timeout: s.searchTimeout) }
                if isEnabled, !Task.isCancelled, sourceHealth[s.id]?.retryAt == due {
                    recordSupplyHealth([(s.id, Self.cause(result))], now: max(Date(),now))
                }
            } catch {}
            testingHealthIDs.remove(s.id)
        }
    }
    private func browseSource(_ id: UUID) throws -> VodSource {
        try requireSupply(supplyOptions.browsingEnabled)
        guard let s = sources.first(where: { $0.id == id }), s.enabled && sourceVisible(s) else { throw VodSupplyError.unknownSource }
        guard !sourceCooling(id) else { throw VodSupplyError.cooldown }
        return s
    }
    public func browseCategories(sourceID: UUID) async throws -> [VodSourceCategory] {
        let s = try browseSource(sourceID), hide = supplyOptions.hideAdult, client = self.client
        do {
            let list = try await tracked { try await client.categories(source: s, hideAdult: false) }
            _ = try browseSource(sourceID); recordSupplyHealth([(sourceID,nil)])
            supplyTaxonomy[sourceID] = (s.apiEndpointURL,VodCMSPage.hiddenCategoryIDs(list))
            var shell = VodCMSPage(page:1,pageCount:1,limit:1,total:0,items:[])
            shell.categories = list; shell.applyFilter(hideAdult:hide)
            return shell.categories
        } catch let error as VodClientError { recordSupplyHealth([(sourceID,.init(error))]); throw error }
    }
    public func browseTitles(sourceID: UUID, filter: VodBrowseFilter = .init(), page: Int = 1) async throws -> VodCMSPage {
        let s = try browseSource(sourceID), hide = supplyOptions.hideAdult, client = self.client
        let limit = min(supplyOptions.maxPages,s.maximumSearchPages ?? 20)
        guard (1...limit).contains(page) else { throw VodSupplyError.invalidOptions }
        do {
            var result = try await tracked { try await client.browse(source: s, filter: filter, page: page, hideAdult: hide, timeout: s.searchTimeout) }
            _ = try browseSource(sourceID); result.pageCount = min(result.pageCount,limit)
            if let cached = supplyTaxonomy[sourceID], cached.0 == s.apiEndpointURL {
                result.applyFilter(hideAdult:hide, filter:filter, knownHidden:cached.1)
            }
            recordSupplyHealth([(sourceID,nil)])
            return result
        } catch let error as VodClientError { recordSupplyHealth([(sourceID,.init(error))]); throw error }
    }
    public func explainLines(for title: VodTitle, episode: Int? = nil) throws -> [VodLineDecision] {
        try requireSupply(supplyOptions.explanationsEnabled)
        var rows = decisions(for: title, episode: episode, honorManual: true)
        // A source that timed out never supplied an offer: still report it, not an invented missing episode.
        var represented = Set(rows.map(\.sourceID))
        let failures = (results.contains(where: { $0.id == title.id }) ? searchFailures : [])
            + (selectedTitle?.id == title.id ? detailFailures : [])
        let current = Dictionary(failures.map { ($0.source.id, $0.error) }, uniquingKeysWith: { _,b in b })
        let scores = healthRanks
        for source in sourceRowsForDisplay where represented.insert(source.id).inserted {
            let reason: VodLineReason
            if let e = current[source.id] { reason = e == .timeout ? .timeout : .unreachable }
            else if sourceCooling(source.id) { reason = .cooldown }
            else if !source.enabled { reason = .disabled }
            else { continue } // No evidence about this source for this title.
            rows.append(.init(sourceID:source.id, line:nil, eligible:false, reason:reason, rank:nil,
                              rankScorePercent:0, healthPercent:scores[source.id] ?? 50, resolutionHeight:nil,
                              bitrate:nil, episodeCount:0, fluencyBand:nil))
        }
        return rows
    }
    func decisions(for title: VodTitle, episode: Int?, honorManual: Bool, byFollowLabel: Bool = false) -> [VodLineDecision] {
        let probes = probeResultsByTitleKey[title.titleKey] ?? [:], health = healthRanks, options = supplyOptions
        let playbackFaults = sourceHealth.compactMapValues { $0.playback?.count }
        let manual = honorManual ? manualSelections[title.titleKey] : nil
        let floor = permitsPassiveDiscovery(.subscriptions) && permitsPassiveDiscovery(.preferences)
            ? discovery.heightFloor(for: title, episode: episode) : nil
        var counts: [VodLineSelection:Int] = [:]
        var good = [VodLineSelection](), bad = [(UUID,VodLineSelection?,VodLineReason)]()
        let configured = Dictionary(sources.map { ($0.id,$0) }, uniquingKeysWith: { a,_ in a })
        for offer in title.offers {
            let live = configured[offer.source.id]
            let allowed = isEnabled && live?.baseURL == offer.source.baseURL && live.map { $0.enabled && sourceVisible($0) } == true
            let cooling = sourceCooling(offer.source.id)
            if offer.lines.isEmpty { bad.append((offer.source.id,nil,.noLines)) }
            for line in offer.lines {
                let key = VodLineSelection(sourceID: offer.source.id, vodID: offer.vodID, lineName: line.name, lineIndex: line.index)
                counts[key] = line.episodes.count
                let result = probes[key], reason: VodLineReason?
                if !allowed { reason = .disabled }
                else if cooling { reason = .cooldown }
                // Qualify before ranking: an ineligible top line must not hide a valid lower line.
                else if line.episodes.isEmpty || episode.map({ n in
                    guard n > 0 else { return false }
                    if byFollowLabel { return followPosition(n, in: title, on: key) == nil }
                    return !line.episodes.contains { $0.number == n }
                }) == true { reason = .missingEpisode }
                else if result?.canAttemptPlayback == false {
                    switch result?.failure { case .timeout: reason = .timeout; case .notVideo: reason = .notVideo; default: reason = .unreachable }
                } else if options.minimumHeight > 0 && (result?.resolutionHeight ?? 0) < options.minimumHeight { reason = result?.resolutionHeight == nil ? .qualityUnknown : .lowResolution }
                else if options.minimumBitrate > 0 && (result?.bandwidthBitsPerSecond ?? 0) < options.minimumBitrate { reason = result?.bandwidthBitsPerSecond == nil ? .qualityUnknown : .lowBitrate }
                else if manual != key, let floor,
                        min(result?.resolutionHeight ?? Int.max, floor.known[key] ?? Int.max) < floor.minimum {
                    reason = .lowResolution
                }
                else { reason = nil }
                if let reason { bad.append((key.sourceID,key,reason)) } else { good.append(key) }
            }
        }
        let probed = good.compactMap { probes[$0] }
        func orderedLines(faults: [UUID: Int]) -> (ordered: [VodLineSelection], promoted: VodLineSelection?) {
            var ordered = VodProbe.rank(probed, manualChoice: manual, sourceHealth: health, playbackFaults: faults).map(\.selection)
            let reported = Set(ordered)
            ordered += good.enumerated().filter { !reported.contains($0.element) }.sorted {
                let leftCount = counts[$0.element] ?? 0, rightCount = counts[$1.element] ?? 0
                if leftCount != rightCount { return leftCount > rightCount }
                let x = (faults[$0.element.sourceID] ?? 0) > 0
                let y = (faults[$1.element.sourceID] ?? 0) > 0
                if x != y { return !x }
                let a = health[$0.element.sourceID] ?? 50, b = health[$1.element.sourceID] ?? 50
                return a != b ? a > b : $0.offset < $1.offset
            }.map(\.element)
            // An opt-in subscription can move only an already eligible next-episode line. A valid manual choice still wins.
            var promoted: VodLineSelection?
            if let episode, episode > 0,
               let recommendation = subscriptionRecommendation(for: title, episode: episode, order: ordered, playbackFaults: faults),
               let i = ordered.firstIndex(of: recommendation.line), i > 0 {
                ordered.remove(at: i)
                ordered.insert(recommendation.line, at: 0)
                if recommendation.isUpgrade { promoted = recommendation.line }
            }
            if let manual, let i = ordered.firstIndex(of: manual), i > 0 {
                ordered.remove(at: i)
                ordered.insert(manual, at: 0)
            }
            return (ordered, promoted)
        }
        let (ordered, promoted) = orderedLines(faults: playbackFaults)
        var aheadWithoutOwnFault: [UUID: Set<VodLineSelection>] = [:]
        func demotedByOwnFault(_ key: VodLineSelection) -> Bool {
            // Equal fault status is not what separates two lines in the actual ranking.
            guard (playbackFaults[key.sourceID] ?? 0) > 0,
                  let chosen = ordered.first, (playbackFaults[chosen.sourceID] ?? 0) == 0 else { return false }
            if let ahead = aheadWithoutOwnFault[key.sourceID] { return ahead.contains(key) }
            var remaining = playbackFaults
            remaining[key.sourceID] = nil
            let alternate = orderedLines(faults: remaining).ordered
            let ahead = Set(alternate.prefix { $0 != chosen })
            aheadWithoutOwnFault[key.sourceID] = ahead
            return ahead.contains(key)
        }
        func row(_ id: UUID, _ key: VodLineSelection?, _ reason: VodLineReason, _ rank: Int?) -> VodLineDecision {
            let p = key.flatMap { probes[$0] }
            return .init(sourceID:id, line:key, eligible:rank != nil, reason:reason, rank:rank, rankScorePercent:rank.map { 100.0*Double(ordered.count+1-$0)/Double(ordered.count) } ?? 0, healthPercent:health[id] ?? 50,
                         resolutionHeight:p?.resolutionHeight, bitrate:p?.bandwidthBitsPerSecond, episodeCount:p?.episodeCount ?? key.flatMap { counts[$0] } ?? 0,
                         fluencyBand:p?.fluency?.rawValue, requiresPlaybackVerification:p?.requiresPlaybackVerification == true)
        }
        return ordered.enumerated().map { pos, k in
            let reason: VodLineReason
            if pos > 0 {
                if probes[k] == nil { reason = .unprobed }
                else if demotedByOwnFault(k) {
                    reason = .sourcePlaybackFault
                }
                else { reason = .lowerRank }
            }
            else if manual == k { reason = .manuallyPreferred }
            else { reason = promoted == k ? .followQualityUpgrade : .chosen }
            return row(k.sourceID, k, reason, pos + 1)
        } + bad.map { row($0.0,$0.1,$0.2,nil) }
    }
}
