import Foundation

/// Public, nonvisual application service. Opening a store only examines its own local directory.
public actor OfflineEpisodeService {
    public typealias EventSink = @Sendable (OfflineEpisodeEvent) -> Void
    private let disk: OfflineEpisodeDisk, limits: OfflineEpisodeLimits
    private var catalog: OfflineEpisodeCatalog
    private let recoverConfirmedRemovals: Bool
    private let library: MediaLibrary?
    private var leases: [UUID: String] = [:]
    private var active: (id: UUID, policyKey: String, keys: Set<String>, task: Task<[OfflineEpisodeOutcome], Error>)?
    public init(cacheParent: URL, limits: OfflineEpisodeLimits = .init()) throws {
        try self.init(cacheParent: cacheParent, limits: limits, recoverConfirmedRemovals: false)
    }
    init(cacheParent: URL, limits: OfflineEpisodeLimits = .init(), recoverConfirmedRemovals: Bool, library: MediaLibrary? = nil) throws {
        self.library = library
        self.recoverConfirmedRemovals = recoverConfirmedRemovals
        guard limits.valid else { throw OfflineEpisodeError.invalidPolicy }
        let disk = try OfflineEpisodeDisk(parent: cacheParent)
        var c = try disk.load()
        try disk.reconcile(&c)
        self.disk = disk; self.catalog = c; self.limits = limits
    }
    private func scope(_ titleKey: String, _ source: OfflinePersonalFileSource) throws -> String {
        guard !titleKey.isEmpty, titleKey.utf8.count <= 4096 else { throw OfflineEpisodeError.invalidPolicy }
        return offlineHash(source.scope + "|" + titleKey)
    }
    public func setPolicy(_ policy: OfflineEpisodePolicy, for titleKey: String, source: OfflinePersonalFileSource) throws {
        let key = try scope(titleKey, source)
        try setPolicy(policy, for: titleKey, source: source, displayTitle: catalog.policyDisplayTitles?[key])
    }

    /// Only a separate display label supplied by the caller is retained, never the opaque title key.
    public func setPolicy(_ policy: OfflineEpisodePolicy, for titleKey: String, source: OfflinePersonalFileSource,
                          displayTitle: String?) throws {
        let key = try scope(titleKey, source)
        guard policy.valid else { throw OfflineEpisodeError.invalidPolicy }
        if policy.nextCount > 0, !source.permissionIsCurrent() { throw OfflineEpisodeError.permissionRequired }
        var next = catalog
        var labels = next.policyDisplayTitles ?? [:]
        if policy.nextCount == 0 {
            next.policies.removeValue(forKey: key)
            labels.removeValue(forKey: key)
        } else {
            next.policies[key] = policy
            labels[key] = offlineDisplayTitle(displayTitle)
        }
        next.policyDisplayTitles = labels.isEmpty ? nil : labels
        guard next.policies.count <= OfflineEpisodeLimits.entries else { throw OfflineEpisodeError.quota }
        try disk.save(next); catalog = next
        if active?.policyKey == key { active?.task.cancel() }
    }
    public struct PrefetchSeries: Sendable {
        public let id: String
        public let displayTitle: String?
        public let policy: OfflineEpisodePolicy
    }
    /// Opaque IDs let the user disable legacy policies even after disconnecting a server.
    public func prefetchSeries() -> [PrefetchSeries] {
        catalog.policies.keys.sorted().compactMap { id in
            guard let policy = catalog.policies[id], policy.nextCount > 0 else { return nil }
            return PrefetchSeries(id: id, displayTitle: catalog.policyDisplayTitles?[id], policy: policy)
        }
    }
    public func disablePrefetch(id: String) throws {
        guard let policy = catalog.policies[id], policy.nextCount > 0 else { throw OfflineEpisodeError.notFound }
        var next = catalog
        next.policies.removeValue(forKey: id)
        next.policyDisplayTitles?.removeValue(forKey: id)
        if next.policyDisplayTitles?.isEmpty == true { next.policyDisplayTitles = nil }
        try disk.save(next); catalog = next
        if active?.policyKey == id { active?.task.cancel() }
    }

    public struct Summary: Sendable {
        public let activeJobID: UUID?
        public let activeSeriesID: String?
        public let usedBytes: Int
        public let quotaBytes: Int
        public let volumeFreeBytes: Int?
        public let minimumFreeBytes: Int
        public let pinnedBytes: Int
        public let episodeCount: Int
    }
    /// Quota counts committed media and sidecars. Any retained files already reduce
    /// the volume's real free space and are not charged a second time as playable data.
    public func summary() -> Summary {
        var used = 0, pinned = 0
        for entry in catalog.episodes.values {
            used += min(Int.max - used, entry.bytes)
            if entry.pinned { pinned += entry.bytes }
        }
        return Summary(activeJobID: active?.id, activeSeriesID: active?.policyKey,
                       usedBytes: used, quotaBytes: limits.quotaBytes, volumeFreeBytes: try? disk.volumeFree(),
                       minimumFreeBytes: limits.minimumFreeBytes, pinnedBytes: pinned, episodeCount: catalog.episodes.count)
    }
    public func policy(for titleKey: String, source: OfflinePersonalFileSource) throws -> OfflineEpisodePolicy {
        catalog.policies[try scope(titleKey, source)] ?? .init()
    }
    public nonisolated static func identity(_ ref: OfflineEpisodeRef, source: OfflinePersonalFileSource) throws -> OfflineEpisodeIdentity {
        try source.check(ref)
        return .init(source: source.scope, locator: offlineHash(ref.url.absoluteString), mediaID: ref.mediaID)
    }

    /// The playing copy's own sidecar has no episode pattern. A user file with the same name is a new selection.
    private func isStoredCaption(_ file: URL, of ref: OfflineEpisodeRef, source: OfflinePersonalFileSource) -> Bool {
        guard file.isFileURL, let identity = try? Self.identity(ref, source: source),
              let current = catalog.episodes[OfflineEpisodeDisk.key(identity)], let caption = current.caption else { return false }
        let dir = disk.directory(current.directory, temporary: false)
        return file.standardizedFileURL.path == dir.appendingPathComponent("caption." + caption.ext).standardizedFileURL.path &&
            disk.validFiles(current)
    }

    /// Runs on the service actor. The pattern keeps every release and language
    /// tag. More than one match, or a partial directory listing, is not a choice.
    private static func siblingCaptions(in title: TitleDetailLocal, current: OfflineEpisodeRef,
                                        plan: [OfflineEpisodeRef], selected: URL) throws -> [Int64: URL] {
        guard selected.isFileURL, OfflinePersonalFileSource.captionExtensions.contains(selected.pathExtension.lowercased()),
              (try? OfflineEpisodeDisk.regular(selected, managed: false).close()) != nil else { return [:] }
        let files = title.files + title.seasons.flatMap(\.episodes) + title.relatedSeries.flatMap(\.episodes)
        func episode(_ ref: OfflineEpisodeRef) -> TitleDetailFile? {
            files.first { file in
                (file.id == ref.mediaID || file.alternateSources.contains { $0.id == ref.mediaID }) &&
                file.episode != nil && file.episodeEnd == nil && file.seasonEnd == nil && file.fractionalEpisode == nil
            }
        }
        let stem = selected.deletingPathExtension().lastPathComponent
        func matches(_ name: String, _ file: TitleDetailFile) -> Bool {
            let parsed = MediaTitleParser.parse(name: name)
            return parsed.episode == file.episode && parsed.season == file.season &&
                parsed.episodeEnd == nil && parsed.seasonEnd == nil && parsed.fractionalEpisode == nil
        }
        guard let playing = episode(current), let number = playing.episode, matches(stem, playing),
              let digits = try? NSRegularExpression(pattern: "[0-9]+") else { return [:] }
        let runs = digits.matches(in: stem, range: NSRange(stem.startIndex..., in: stem))
        var expected: [String: Set<Int64>] = [:]
        for ref in plan {
            guard let next = episode(ref), next.season == playing.season, let n = next.episode, n != number else { continue }
            for run in runs {
                guard let range = Range(run.range, in: stem), Int(stem[range]) == number else { continue }
                let replacement = String(repeating: "0", count: max(0, run.range.length - String(n).count)) + String(n)
                let name = stem.replacingCharacters(in: range, with: replacement)
                guard matches(name, next) else { continue }
                expected[name, default: []].insert(ref.mediaID)
            }
        }
        let interrupted = Progress(totalUnitCount: 1)
        guard !expected.isEmpty, let entries = FileManager.default.enumerator(
            at: selected.deletingLastPathComponent(), includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants], errorHandler: { _, _ in interrupted.cancel(); return false }
        ) else { return [:] }
        var matchesByID: [Int64: [URL]] = [:]
        for (index, value) in entries.enumerated() {
            try Task.checkCancellation()
            guard index < 2_000 else { return [:] }
            guard let file = value as? URL, OfflinePersonalFileSource.captionExtensions.contains(file.pathExtension.lowercased()),
                  let ids = expected[file.deletingPathExtension().lastPathComponent], ids.count == 1, let id = ids.first else { continue }
            matchesByID[id, default: []].append(file)
        }
        guard !interrupted.isCancelled else { return [:] }
        return matchesByID.compactMapValues { files in files.count == 1 ? files.first : nil }
    }

    /// Normal frontend entry point. Call only after the user enabled this series for this source.
    /// No implicit observer, automatic startup network activity or dependency on the UI layer.
    public func retainNext(jobID: UUID = UUID(), in title: TitleDetailLocal, playing url: URL,
                           source: OfflinePersonalFileSource, selectedLocalCaptions: [Int64: URL] = [:],
                           missing: Set<Int64> = [], drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                           onEvent: @escaping EventSink = { _ in }) async throws -> [OfflineEpisodeOutcome] {
        guard try policy(for: title.titleKey, source: source).nextCount > 0 else { throw OfflineEpisodeError.disabled }
        let ordered = try OfflineEpisodeQueue.rows(in: title, playing: url, missing: missing, drives: drives)
        let keyURL = url.isFileURL ? url.standardizedFileURL : url
        guard let current = ordered.first(where: { ($0.url.isFileURL ? $0.url.standardizedFileURL : $0.url) == keyURL }) else {
            throw OfflineEpisodeError.unknownCurrent
        }
        return try await retain(jobID: jobID, titleKey: title.titleKey, after: current.mediaID, ordered: ordered,
                                source: source, selectedLocalCaptions: selectedLocalCaptions, title: title, onEvent: onEvent)
    }

    /// Supply the actual playback queue; the Title Detail bridge builds it with OfflineEpisodeQueue.rows.
    /// Exactly the next N unique rows count, not the next N downloadable rows arbitrarily far ahead.
    public func retainNext(jobID: UUID = UUID(), titleKey: String, after currentID: Int64, ordered: [OfflineEpisodeRef],
                           source: OfflinePersonalFileSource, selectedLocalCaptions: [Int64: URL] = [:],
                           onEvent: @escaping EventSink = { _ in }) async throws -> [OfflineEpisodeOutcome] {
        try await retain(jobID: jobID, titleKey: titleKey, after: currentID, ordered: ordered, source: source,
                         selectedLocalCaptions: selectedLocalCaptions, title: nil, onEvent: onEvent)
    }

    private func retain(jobID: UUID, titleKey: String, after currentID: Int64, ordered: [OfflineEpisodeRef],
                        source: OfflinePersonalFileSource, selectedLocalCaptions: [Int64: URL], title: TitleDetailLocal?,
                        onEvent: @escaping EventSink) async throws -> [OfflineEpisodeOutcome] {
        let key = try scope(titleKey, source)
        guard let policy = catalog.policies[key], policy.nextCount > 0 else { throw OfflineEpisodeError.disabled }
        guard source.permissionIsCurrent() else { throw OfflineEpisodeError.permissionRequired }
        guard active == nil else { throw OfflineEpisodeError.busy }
        try Task.checkCancellation()
        let resolver = title == nil ? nil : library
        guard let current = ordered.firstIndex(where: { $0.mediaID == currentID }) else { throw OfflineEpisodeError.unknownCurrent }
        if currentID <= 0 {
            guard resolver != nil else { throw OfflineEpisodeError.unknownCurrent }
            try source.check(ordered[current], allowingPageID: true)
        }
        var ids = [Int64: URL]()
        for item in ordered where item.mediaID > 0 || resolver != nil {
            if let old = ids.updateValue(item.url, forKey: item.mediaID), old != item.url { throw OfflineEpisodeError.ambiguousIdentity }
        }
        var seen = Set(ordered[...current].map(\.mediaID)), selected: [OfflineEpisodeRef] = []
        for ref in ordered.dropFirst(current + 1) where seen.insert(ref.mediaID).inserted {
            selected.append(ref); if selected.count == policy.nextCount { break }
        }
        // Protect an existing copy against eviction even before its turn resolves the page ID.
        var reserved = Set(selected.compactMap { ref in
            (try? Self.identity(ref, source: source)).map(OfflineEpisodeDisk.key)
        })
        if resolver != nil {
            let pending = Set(selected.filter { $0.mediaID < 0 }.map { offlineHash($0.url.absoluteString) })
            if !pending.isEmpty {
                for (key, item) in catalog.episodes where item.identity.source == source.scope && pending.contains(item.identity.locator) {
                    reserved.insert(key)
                }
            }
        }
        let plan = selected, initialKeys = reserved
        let displayTitle = catalog.policyDisplayTitles?[key]
        let operation = Task { () throws -> [OfflineEpisodeOutcome] in
            onEvent(.started(jobID, selected: plan.count)); defer { onEvent(.finished(jobID)) }
            var siblings: [Int64: URL] = [:]
            var usingStoredCaption = false
            if policy.includeSelectedCaptions, let title, let file = selectedLocalCaptions[currentID] {
                var playing = ordered[current]
                if playing.mediaID < 0, let id = await resolver?.existingOfflineMediaID(for: playing.url) {
                    playing = .init(mediaID: id, url: playing.url)
                }
                usingStoredCaption = isStoredCaption(file, of: playing, source: source)
                if !usingStoredCaption {
                    // Sibling captions are keyed by the original page IDs, not the persistent ones.
                    let eligible = plan.filter { (try? source.check($0, allowingPageID: resolver != nil)) != nil }
                    siblings = try Self.siblingCaptions(in: title, current: ordered[current], plan: eligible, selected: file)
                }
            }
            var results: [OfflineEpisodeOutcome] = []
            var protected = initialKeys
            for ref in plan {
                try Task.checkCancellation()
                let outcome: OfflineEpisodeOutcome
                do {
                    let identity: OfflineEpisodeIdentity
                    if let resolver {
                        identity = try await resolver.beginOfflineTransfer(ref, source: source, jobID: jobID)
                        try Task.checkCancellation()
                        if protected.insert(OfflineEpisodeDisk.key(identity)).inserted { active?.keys = protected }
                    } else {
                        identity = try Self.identity(ref, source: source)
                    }
                    let target = OfflineEpisodeRef(mediaID: identity.mediaID, url: ref.url)
                    onEvent(.transferring(jobID, identity))
                    outcome = try await store(target, identity: identity, source: source, protected: protected, displayTitle: displayTitle,
                                              caption: policy.includeSelectedCaptions ? selectedLocalCaptions[ref.mediaID] : nil,
                                              sibling: siblings[ref.mediaID], usingStoredCaption: usingStoredCaption)
                } catch is CancellationError { throw CancellationError() }
                catch let error as OfflineEpisodeError { outcome = .skipped(ref.mediaID, error) }
                catch { outcome = .skipped(ref.mediaID, .transferFailed) }
                try Task.checkCancellation()
                results.append(outcome); onEvent(.result(jobID, outcome))
            }
            return results
        }
        active = (jobID, key, initialKeys, operation)
        let unregister = source.savedGrant?.onRevoke { operation.cancel() }
        defer { unregister?(); active = nil }
        let result = await withTaskCancellationHandler(operation: { await operation.result }, onCancel: { operation.cancel() })
        await resolver?.finishOfflineTransfers(jobID)
        return try result.get()
    }
    public func cancel(jobID: UUID) { if active?.id == jobID { active?.task.cancel() } }
    private func store(_ ref: OfflineEpisodeRef, identity: OfflineEpisodeIdentity, source: OfflinePersonalFileSource,
                       protected: Set<String>, displayTitle: String?, caption: URL?, sibling: URL?,
                       usingStoredCaption: Bool) async throws -> OfflineEpisodeOutcome {
        let key = OfflineEpisodeDisk.key(identity)
        let v: OfflineFileVersion
        do { v = try await source.versionLookup(ref.url) }
        catch is CancellationError { throw CancellationError() }
        catch let e as OfflineEpisodeError { throw e }
        catch { throw OfflineEpisodeError.identityUnavailable }
        try Task.checkCancellation()
        try source.check(ref)
        guard v.bytes <= limits.perFileBytes, v.bytes <= limits.quotaBytes else { throw OfflineEpisodeError.quota }
        // A manually supplied caption stays strict. A stale or malformed discovered
        // sibling can only omit that optional sidecar, never prevent media retention.
        let side = try caption.map(OfflineEpisodeDisk.selectedCaption) ??
            sibling.flatMap { try? OfflineEpisodeDisk.selectedCaption($0) }
        func versionKey(_ ext: String?, _ hash: String?) -> String {
            offlineHash([identity.locator, String(v.bytes), v.etag ?? "", v.sha256 ?? "", ext ?? "", hash ?? ""].joined(separator: "\n"))
        }
        let version = versionKey(side?.ext, side?.hash)
        if let old = catalog.episodes[key] {
            guard disk.validFiles(old) else { throw OfflineEpisodeError.corruptAsset }
            // Compare with this episode's own sidecar only. A new media version still publishes its actual files.
            if old.version == version || (usingStoredCaption && side == nil && old.caption != nil &&
                old.version == versionKey(old.caption?.ext, old.caption?.hash)) {
                var next = catalog
                next.episodes[key]?.touched = Date()
                if let displayTitle { next.episodes[key]?.displayTitle = displayTitle }
                try disk.save(next); catalog = next
                return .alreadyReady(identity)
            }
            guard !old.pinned, !leases.values.contains(key) else { throw OfflineEpisodeError.pinnedOrPlaying }
            guard disk.removable(disk.directory(old.directory, temporary: false), matching: old) != nil else { throw OfflineEpisodeError.storeUnavailable }
        }
        try reserve(bytes: v.bytes + (side?.data.count ?? 0), protected: protected, newKey: key)
        try Task.checkCancellation()
        let id = UUID(), dir = try disk.start(id), ext = ref.url.pathExtension.lowercased()
        var published = false
        defer {
            disk.cleanup(dir)
            if !published { disk.cleanup(disk.directory(id, temporary: false)) }
        }
        let mediaURL = dir.appendingPathComponent("media." + ext)
        let digest = try await source.get(ref.url, version: v, destination: mediaURL)
        try Task.checkCancellation()
        try source.check(ref)
        let media = try OfflineEpisodeDisk.mediaPart(mediaURL, digest: digest)
        guard media.stamp.bytes == v.bytes else { throw OfflineEpisodeError.partialResponse }
        var subtitle: OfflineStoredPart?
        if let side {
            let u = dir.appendingPathComponent("caption." + side.ext)
            try OfflineEpisodeDisk.writeNew(side.data, u)
            let f = try OfflineEpisodeDisk.regular(u); defer { try? f.close() }
            subtitle = .init(ext: side.ext, hash: side.hash, stamp: try OfflineEpisodeDisk.stamp(f))
        }
        try Task.checkCancellation()
        let old = catalog.episodes[key]
        // setPinned or lease may have interleaved while the network request was outstanding.
        guard old?.pinned != true, !leases.values.contains(key) else { throw OfflineEpisodeError.pinnedOrPlaying }
        if let old {
            guard disk.removable(disk.directory(old.directory, temporary: false), matching: old) != nil else {
                throw OfflineEpisodeError.corruptAsset
            }
        }
        try disk.publish(id)
        let entry = OfflineStoredEpisode(identity: identity, directory: id, version: version, media: media,
                                         caption: subtitle, pinned: false, touched: Date(), displayTitle: displayTitle)
        guard disk.validFiles(entry) else { throw OfflineEpisodeError.corruptAsset }
        var next = catalog; next.episodes[key] = entry
        try Task.checkCancellation()
        try source.check(ref)
        try disk.save(next, retiring: old.map { [$0] } ?? []); catalog = next; published = true
        if let old { disk.cleanup(disk.directory(old.directory, temporary: false), matching: old) }
        return .ready(identity)
    }
    /// Rank from memory first. Disk ownership, file stamps and removable contents are still checked
    /// for every selected victim, but not for the rest of the library once both budgets are met.
    static func evictionPlan(in episodes: [String: OfflineStoredEpisode], protected: Set<String>,
                             excessBytes: Int, excessCount: Int,
                             removable: (OfflineStoredEpisode) -> Bool) throws -> [OfflineStoredEpisode] {
        try Task.checkCancellation()
        guard excessBytes > 0 || excessCount > 0 else { return [] }
        let candidates = episodes.filter { !protected.contains($0.key) && !$0.value.pinned }
            .sorted { ($0.value.touched, $0.key) < ($1.value.touched, $1.key) }
        var bytes = excessBytes, count = excessCount
        var victims: [OfflineStoredEpisode] = []
        for (_, entry) in candidates {
            try Task.checkCancellation()
            guard removable(entry) else { continue }
            victims.append(entry)
            bytes -= entry.bytes; count -= 1
            if bytes <= 0 && count <= 0 {
                try Task.checkCancellation()
                return victims
            }
        }
        try Task.checkCancellation()
        throw OfflineEpisodeError.quota
    }

    /// Media quota includes staged bytes: never overwrite the last valid version to make a new one fit.
    private func reserve(bytes: Int, protected: Set<String>, newKey: String) throws {
        try Task.checkCancellation()
        guard bytes <= limits.quotaBytes else { throw OfflineEpisodeError.quota }
        func excesses() throws -> (bytes: Int, entries: Int) {
            let total = catalog.episodes.values.reduce(0) { $0 + min(Int.max - $0, $1.bytes) }
            let excess = max(total - (limits.quotaBytes - bytes), (bytes + limits.minimumFreeBytes) - (try disk.volumeFree()))
            let count = catalog.episodes.count + (catalog.episodes[newKey] == nil ? 1 : 0)
            return (excess, count - OfflineEpisodeLimits.entries)
        }
        let (excess, excessCount) = try excesses()
        guard excess > 0 || excessCount > 0 else { return }
        let victims = try Self.evictionPlan(in: catalog.episodes, protected: protected.union(leases.values),
                                            excessBytes: excess, excessCount: excessCount) { entry in
            disk.removable(disk.directory(entry.directory, temporary: false), matching: entry) != nil
        }
        var next = catalog
        for victim in victims { next.episodes.removeValue(forKey: OfflineEpisodeDisk.key(victim.identity)) }
        // Cancellation before the commit leaves every asset in place. Once removal is durable,
        // finish cleanup even if the transfer has since been cancelled.
        try Task.checkCancellation()
        try disk.save(next, retiring: victims); catalog = next
        var failed = false
        for victim in victims {
            let d = disk.directory(victim.directory, temporary: false)
            disk.cleanup(d, matching: victim)
            if !disk.isAbsent(d) { failed = true }
        }
        guard !failed else { throw OfflineEpisodeError.storeUnavailable }
        // A folder disappearing (e.g. to the Trash) does not mean its bytes were freed.
        // Recheck both budgets before creating a stage or starting a transfer.
        let remaining = try excesses()
        guard remaining.bytes <= 0, remaining.entries <= 0 else { throw OfflineEpisodeError.quota }
    }
    /// Start offline playback without resolving/networking. Use mediaURL only as engine input; write
    /// progress against lease.identity.mediaID. Release on stop, replacement and failure.
    public func lease(_ identity: OfflineEpisodeIdentity) throws -> OfflinePlaybackLease {
        let key = OfflineEpisodeDisk.key(identity)
        guard var record = catalog.episodes[key] else { throw OfflineEpisodeError.notFound }
        guard disk.validFiles(record) else { throw OfflineEpisodeError.corruptAsset }
        record.touched = Date()
        var next = catalog; next.episodes[key] = record; try disk.save(next); catalog = next
        let id = UUID(); leases[id] = key; let d = disk.directory(record.directory, temporary: false)
        return .init(id: id, identity: identity, mediaURL: d.appendingPathComponent("media." + record.media.ext),
                     subtitleURL: record.caption.map { d.appendingPathComponent("caption." + $0.ext) })
    }
    func lease(_ identity: OfflineEpisodeIdentity, beside database: URL) throws -> OfflinePlaybackLease {
        guard database.isFileURL,
              database.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path ==
                disk.root.deletingLastPathComponent().standardizedFileURL.path else { throw OfflineEpisodeError.permissionRequired }
        return try lease(identity)
    }
    public func release(_ leaseID: UUID) { leases.removeValue(forKey: leaseID) }
    public func setPinned(_ pinned: Bool, identity: OfflineEpisodeIdentity) throws {
        let key = OfflineEpisodeDisk.key(identity)
        guard catalog.episodes[key] != nil else { throw OfflineEpisodeError.notFound }
        var next = catalog; next.episodes[key]?.pinned = pinned; try disk.save(next); catalog = next
    }
    public func remove(_ identity: OfflineEpisodeIdentity) throws {
        let key = OfflineEpisodeDisk.key(identity)
        guard let entry = catalog.episodes[key] else { throw OfflineEpisodeError.notFound }
        guard active?.keys.contains(key) != true else { throw OfflineEpisodeError.busy }
        guard !entry.pinned, !leases.values.contains(key) else { throw OfflineEpisodeError.pinnedOrPlaying }
        let d = disk.directory(entry.directory, temporary: false)
        if recoverConfirmedRemovals {
            guard disk.owns(d) || disk.isAbsent(d) else { throw OfflineEpisodeError.storeUnavailable }
        } else {
            guard disk.validFiles(entry) else { throw OfflineEpisodeError.corruptAsset }
            guard disk.removable(d, matching: entry) != nil else { throw OfflineEpisodeError.storeUnavailable }
        }
        var next = catalog; next.episodes.removeValue(forKey: key)
        try disk.save(next, retiring: [entry]); catalog = next; disk.cleanup(d, matching: entry)
        guard disk.isAbsent(d) else { throw OfflineEpisodeError.storeUnavailable }
    }
    public struct InventoryEntry: Sendable {
        public let identity: OfflineEpisodeIdentity, bytes: Int, isPinned: Bool, isPlayable: Bool
        public internal(set) var displayTitle: String? = nil
    }
    func storedIdentities(for scope: String) -> [OfflineEpisodeIdentity] {
        catalog.episodes.values.compactMap { $0.identity.source == scope ? $0.identity : nil }
    }
    func canPlay(_ identity: OfflineEpisodeIdentity) -> Bool {
        guard let record = catalog.episodes[OfflineEpisodeDisk.key(identity)] else { return false }
        return disk.validFiles(record)
    }
    public func inventory() -> [InventoryEntry] {
        catalog.episodes.values.sorted { ($0.identity.source, $0.identity.mediaID) < ($1.identity.source, $1.identity.mediaID) }
            .map { .init(identity: $0.identity, bytes: $0.bytes, isPinned: $0.pinned, isPlayable: disk.validFiles($0),
                         displayTitle: $0.displayTitle) }
    }
}
