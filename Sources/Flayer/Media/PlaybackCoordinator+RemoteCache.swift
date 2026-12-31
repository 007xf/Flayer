import CoreGraphics
import Foundation

/// Routing of remote playback through the persistent byte cache (RemoteMediaCache). Every step falls back
/// to the original source: a cache that is off, a source that cannot be identified, a slow metadata
/// request, a failed registration or a failed start through the cache all mean "play directly".
extension PlaybackCoordinator {
    /// True when this open is expected to play through the byte cache (cache enabled, engine may use it,
    /// mpv diagnostic log off, and AirPlay not intended).
    func expectsRemoteCacheRoute(stable: MediaSource, playable: MediaSource,
                                 engine: FlayerEngineKind, mayFallbackToMPV: Bool,
                                 airPlayHandoff: Bool, isManifest: Bool = false, token: UInt64) async -> Bool {
        guard !airPlayHandoff, !isManifest, let cache = remoteCache, generation == token, !Task.isCancelled,
              !playable.isLiveStream, !stable.isLiveStream, stable.kind != .virtual, playable.kind != .virtual,
              !stable.url.isFileURL, RemoteCacheRouting.mayRoute(playable.url) else { return false }
        if mpvDiagnosticLogIsOn(), engine == .mpv || mayFallbackToMPV { return false }
        if engine == .avfoundation, route.externalPlaybackActive || route.airPlayIntended { return false }
        await remoteCacheControlTask?.value
        guard generation == token, !Task.isCancelled else { return false }
        return await cache.isEnabled
    }

    /// Registers the file(s) the engine is about to load. nil: load resolved directly.
    /// stable is the item's persistable source, resolved what the engine would load (drive resolution or web rendition).
    func makeRemoteCacheRoute(stable: MediaSource, resolved: MediaSource,
                              driveID: String? = nil, requiresRequestAuth: Bool = false,
                              engine: FlayerEngineKind, web: RemoteCacheWebRendition?, token: UInt64,
                              mayFallbackToMPV: Bool = false,
                              prefetchedVersion: RemoteDriveVersion? = nil,
                              versionTask: Task<RemoteDriveVersion?, Never>? = nil) async -> RemoteCacheRoute? {
        defer { versionTask?.cancel() }
        guard let cache = remoteCache, generation == token, !Task.isCancelled,
              !resolved.isLiveStream, !stable.isLiveStream, stable.kind != .virtual, resolved.kind != .virtual,
              !stable.url.isFileURL, RemoteCacheRouting.mayRoute(resolved.url) else { return nil }
        // mpv's diagnostic log would record the loopback secret; the existing credential checks apply to the direct source.
        if mpvDiagnosticLogIsOn(), engine == .mpv || mayFallbackToMPV { return nil }
        // An AirPlay receiver fetches the address itself and cannot reach this Mac's loopback interface.
        // Check airPlayIntended too because route.willOpen() clears externalPlaybackActive before startEngine runs.
        if engine == .avfoundation, route.externalPlaybackActive || route.airPlayIntended { return nil }
        let resolver = drives
        let resolvedDriveID = driveID ?? stable.driveID ?? resolver.driveID(of: stable.url)
        let needsRequestAuth = requiresRequestAuth || resolver.requiresRequestAuthorization(for: stable.url)
        let isDrive = web == nil && (needsRequestAuth || resolver.owns(stable.url))
        // Preferences may still be applying the enabled switch when the first item opens.
        await remoteCacheControlTask?.value
        guard generation == token, !Task.isCancelled else { return nil }
        guard await cache.isEnabled, generation == token, !Task.isCancelled else { return nil }
        let persistent = configuration.persistHistory && remoteCacheHistoryRecording
        let proxy = configuredRemoteCacheProxy
        let options = RemoteCacheOptions(cacheOnly: false, priority: .player, persistent: persistent)
        let initialHeaders = RemoteCacheRouting.requestHeaders(resolved)
        let hadInitialAuth = initialHeaders.keys.contains { $0.lowercased() == "authorization" }
        let authorize = needsRequestAuth
            ? resolver.byteCacheAuthorizer(for: stable, driveID: resolvedDriveID, hadAuthorization: hadInitialAuth)
            : nil
        let upstream = RemoteCacheUpstream(url: resolved.url, headers: initialHeaders, proxy: proxy, authorize: authorize)
        let transport = remoteCacheProbeTransport
        let fileExtension = [resolved.url.pathExtension, stable.url.pathExtension].first { !$0.isEmpty }
        var main: RemoteCacheDescriptor?
        var audio: RemoteCacheDescriptor?
        if let web {
            guard web.transport == .http else { return nil }
            let probeDeadline = remoteCacheMetadataDeadline
            let probe = await RemoteCacheRouting.withDeadline(probeDeadline) { await RemoteCacheProbe.probe(upstream, transport: transport) }
            if let identity = RemoteCacheRouting.webIdentity(page: web.page, formatID: web.formatID, totalLength: probe?.totalLength) {
                main = RemoteCacheDescriptor(identity: identity, upstream: upstream, refresh: web.refreshVideo, options: options,
                                             contentType: probe?.contentType, fileExtension: fileExtension)
            }
            if main != nil, let audioURL = resolved.audioURL, RemoteCacheRouting.mayRoute(audioURL) {
                let audioUpstream = RemoteCacheUpstream(url: audioURL, headers: initialHeaders, proxy: proxy)
                let audioProbe = await RemoteCacheRouting.withDeadline(probeDeadline) { await RemoteCacheProbe.probe(audioUpstream, transport: transport) }
                if let identity = RemoteCacheRouting.webIdentity(page: web.page, formatID: web.formatID + "#audio",
                                                                 totalLength: audioProbe?.totalLength) {
                    audio = RemoteCacheDescriptor(identity: identity, upstream: audioUpstream, refresh: web.refreshAudio, options: options,
                                                  contentType: audioProbe?.contentType,
                                                  fileExtension: audioURL.pathExtension.isEmpty ? nil : audioURL.pathExtension)
                }
            }
        } else if isDrive {
            guard let resolvedDriveID else { return nil }
            let owner = RemoteCacheCoordinatorReference(self)
            let version: RemoteDriveVersion?
            if let prefetchedVersion {
                version = prefetchedVersion
            } else if let versionTask {
                version = await withTaskCancellationHandler { await versionTask.value } onCancel: { versionTask.cancel() }
            } else if let cached = resolver.cachedVersion(of: stable) {
                version = cached
            } else {
                let deadline = driveVersionDeadline
                version = await RemoteCacheRouting.withDeadline(deadline) { try? await resolver.version(of: stable) }
            }
            if let identity = RemoteCacheRouting.driveIdentity(driveID: resolvedDriveID, stable: stable.url, version: version) {
                let deadline = driveVersionDeadline
                // Registered credential recovery on an opaque cloud file ID (Google Drive)
                // replays the rejected Range on the same media endpoint. Do not send an extra
                // metadata request for that token-only retry. Path-based DAV never qualifies.
                let credentialEndpoint = authorize?.onUnauthorized != nil &&
                    CloudDriveAddress.resourceRoot(for: stable.url.absoluteString, driveID: resolvedDriveID) != nil
                    ? upstream.url : nil
                let refresh: RemoteRangeFetcher.Refresh = {
                    let fresh = try await resolver.resolve(stable)
                    if fresh.url != credentialEndpoint {
                        // The signed URL expired, but the stable path may now identify another
                        // file. Ask the provider again (not the five-minute listing), never the
                        // CDN: its ETag may not be the file's. Only a new open can change identity.
                        let renewedVersion = await RemoteCacheRouting.withDeadline(deadline) {
                            try? await resolver.version(of: stable)
                        }
                        // Let a healthy local helper rotate credentials during playback. The request
                        // authorizer still verifies each hop. Subsequent opens use a fresh partition.
                        guard RemoteCacheRouting.driveIdentity(driveID: resolvedDriveID, stable: stable.url,
                                                               version: renewedVersion,
                                                               comparingWithOpenGeneration: version?.helperGeneration) == identity else {
                            throw RemoteCacheFetchError.changed
                        }
                    }
                    try Task.checkCancellation()
                    guard resolver.driveID(of: stable.url) == resolvedDriveID else { throw RemoteCacheFetchError.changed }
                    let freshProxy = await owner.configuredRemoteCacheProxy()
                    return RemoteCacheUpstream(url: fresh.url, headers: RemoteCacheRouting.requestHeaders(fresh),
                                               proxy: freshProxy, authorize: authorize)
                }
                // Even with a helper-side VFS cache, cache-only hover and offline seek need the
                // byte store's own verified coverage. A helper version cannot attest to its bytes.
                main = RemoteCacheDescriptor(identity: identity, upstream: upstream, refresh: refresh, options: options,
                                             fileExtension: fileExtension, isQuarkFSDrive: resolvedDriveID == "quarkfs")
            }
        } else if resolved.audioURL == nil {
            let probeDeadline = remoteCacheMetadataDeadline
            let probe = await RemoteCacheRouting.withDeadline(probeDeadline) { await RemoteCacheProbe.probe(upstream, transport: transport) }
            if let identity = RemoteCacheRouting.directIdentity(resolved.url, probe: probe) {
                main = RemoteCacheDescriptor(identity: identity, upstream: upstream, options: options,
                                             contentType: probe?.contentType, fileExtension: fileExtension)
            }
        }
        guard let main, generation == token, !Task.isCancelled else { return nil }
        guard let local = await cache.localURL(for: main) else { return nil }
        let mainFetcher = await cache.fetcher(for: local)
        var localURLs = [local]
        guard generation == token, !Task.isCancelled else {
            releaseRemoteCacheURLs(localURLs, from: cache)
            return nil
        }
        if let mainFetcher {
            remoteCacheFetcher = mainFetcher
            remoteCacheFetcherGeneration = token
            if persistent, remoteCacheHistoryRecording,
               let initialReadAhead = RemotePlaybackReadAhead.initial(persistent: main.options.persistent,
                   totalLength: main.identity.totalLength, knownBitrate: knownBitrateEstimate(for: stable, fileBytes: main.identity.totalLength)) {
                lastAppliedReadAhead = initialReadAhead
                await enqueueReadAhead(initialReadAhead, for: mainFetcher).value
            } else {
                lastAppliedReadAhead = nil
            }
        }
        var audioLocal: URL?
        if let audio, let url = await cache.localURL(for: audio) {
            audioLocal = url
            localURLs.append(url)
        }
        guard generation == token, !Task.isCancelled else {
            releaseRemoteCacheURLs(localURLs, from: cache)
            return nil
        }
        // mpv chooses `http-proxy` per load from the main URL (`""` for loopback), which would
        // fetch an uncached separate audio URL unproxied. When the direct path would proxy that
        // audio stream, play the whole item directly so both video and audio use the proxy.
        if let audioURL = resolved.audioURL, audioLocal == nil, engine == .mpv || mayFallbackToMPV {
            var audioSource = resolved
            audioSource.url = audioURL
            if !mpvProxy(for: audioSource, stable: stable).isEmpty {
                releaseRemoteCacheURLs(localURLs, from: cache)
                return nil
            }
        }
        if engine == .avfoundation, route.externalPlaybackActive || route.airPlayIntended {
            releaseRemoteCacheURLs(localURLs, from: cache)
            return nil
        }
        var routed = resolved
        routed.url = local
        if routed.title.isEmpty { routed.title = stable.displayTitle }
        if let audioLocal { routed.audioURL = audioLocal }
        // The proxy holds the request headers. A separate audio file that is not cached still needs them.
        if resolved.audioURL == nil || audioLocal != nil {
            routed.headers = [:]; routed.userAgent = nil; routed.referer = nil
        }
        return RemoteCacheRoute(cache: cache, generation: token, source: routed, direct: resolved,
                                main: main, audio: audioLocal == nil ? nil : audio, localURLs: localURLs)
    }

    /// Unregisters a route that no engine uses (a failed, superseded or replaced start).
    @discardableResult
    func releaseRemoteCacheRoute(_ route: RemoteCacheRoute?) -> Task<Void, Never>? {
        guard let route else { return nil }
        return releaseRemoteCacheURLs(route.localURLs, from: route.cache)
    }

    @discardableResult
    func releaseRemoteCacheURLs(_ urls: [URL], from cache: RemoteMediaCache) -> Task<Void, Never>? {
        guard !urls.isEmpty else { return nil }
        let id = UUID()
        let release = Task { [weak self] in
            for url in urls { await cache.release(url) }
            await MainActor.run { self?.pendingRemoteCacheReleases.removeValue(forKey: id) }
        }
        pendingRemoteCacheReleases[id] = release
        remoteCacheRelease = release
        return release
    }

    /// Waits until every in-flight cache registration release has finished (shutdown and tests).
    func waitForRemoteCacheReleases() async {
        while !pendingRemoteCacheReleases.isEmpty {
            let snapshot = Array(pendingRemoteCacheReleases.values)
            for task in snapshot { await task.value }
        }
    }

    /// The engine now plays route: it becomes the item's route, a route of an earlier start is released.
    func adoptRemoteCacheRoute(_ route: RemoteCacheRoute) {
        let previous = remoteCacheRoute
        remoteCacheRoute = route
        if let previous, previous.localURLs != route.localURLs { releaseRemoteCacheRoute(previous) }
        if remoteCacheThumbnailsAvailable, !model.capabilities.supportsThumbnails {
            model.capabilities.supportsThumbnails = true
        }
        bufferStatus.setPersistentCache(canExtendBufferAheadOnDisk)
        if bufferStatus.generation == route.generation {
            bufferStatus.configureReadMeter(enabled: true,
                                            fetcher: remoteCacheFetcherGeneration == route.generation ? remoteCacheFetcher : nil,
                                            byteCacheRoute: true, localURL: route.source.url)
        }
        syncRemoteCacheReadAheadForCurrentItem()
        observeRemoteCacheProgress(route)
    }

    /// The item is closed, replaced or plays a source that does not go through the cache.
    func dropRemoteCacheRoute() {
        remoteCacheProgressTask?.cancel(); remoteCacheProgressTask = nil
        if let previous = remoteCacheRoute, bufferStatus.generation == previous.generation {
            // A quality switch may drop the cache yet continue the same network item directly.
            let stillPlaying = originalSource != nil && generation == previous.generation && model.engine == .mpv
            bufferStatus.configureReadMeter(enabled: stillPlaying, fetcher: nil, byteCacheRoute: false)
        }
        releaseRemoteCacheRoute(remoteCacheRoute)
        remoteCacheRoute = nil
        remoteCacheFetcher = nil
        remoteCacheFetcherGeneration = nil
        lastAppliedReadAhead = nil
        bufferStatus.setPersistentCache(false)
        if originalSource?.isLocalFile != true, model.capabilities.supportsThumbnails {
            model.capabilities.supportsThumbnails = false
        }
        remoteCacheStatus.reset()
    }

    private func observeRemoteCacheProgress(_ route: RemoteCacheRoute) {
        remoteCacheProgressTask?.cancel()
        remoteCacheStatus.begin(generation: route.generation, totalLength: route.identity.totalLength, persistent: route.persistent)
        let cache = route.cache, identity = route.identity, item = route.generation, thumbnails = self.thumbnails
        let fetcher = remoteCacheFetcherGeneration == item ? remoteCacheFetcher : nil
        remoteCacheProgressTask = Task { [weak self] in
            let updates = await cache.progress(for: identity)
            var hadCachedBytes = false
            for await progress in updates {
                guard !Task.isCancelled else { break }
                let ranges = await cache.displayCoveredRanges(for: identity)
                let lead = await fetcher?.sequentialLeadBytes()
                if hadCachedBytes, ranges.isEmpty {
                    await thumbnails.clearRemote(identity: identity.key)
                }
                hadCachedBytes = !ranges.isEmpty
                let measurement = await fetcher?.readMeasurement(for: route.source.url)
                guard let self, !Task.isCancelled else { break }
                self.remoteCacheStatus.update(generation: item, coveredRanges: ranges, progress: progress)
                if let measurement {
                    self.bufferStatus.updateRemoteCache(generation: item, measurement: measurement, leadBytes: lead)
                } else {
                    self.bufferStatus.updateByteCacheAhead(generation: item, leadBytes: lead)
                }
            }
        }
    }

    var configuredRemoteCacheProxy: RemoteCacheUpstream.Proxy {
        guard let text = configuration.httpProxy?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              ["http", "https", "socks5"].contains(scheme), url.host?.isEmpty == false else {
            return .override(nil)
        }
        return .override(url)
    }

    @discardableResult
    func enqueueRemoteCacheControl(_ operation: @escaping @Sendable (RemoteMediaCache) async -> Void) -> Task<Void, Never>? {
        guard let cache = remoteCache else { return nil }
        let previous = remoteCacheControlTask
        let task = Task {
            await previous?.value
            await operation(cache)
        }
        remoteCacheControlTask = task
        return task
    }

    /// Cache settings (Settings: enabled switch and capacity cap). Off: later opens play directly; what is
    /// on disk stays until it is cleared or evicted.
    @discardableResult
    func configureRemoteCache(enabled: Bool, capacity: Int64) -> Task<Void, Never>? {
        enqueueRemoteCacheControl { await $0.configure(enabled: enabled, capacity: capacity) }
    }

    /// History recording switched: with history off nothing new is written (also for the item playing now).
    @discardableResult
    func remoteCacheHistoryDidChange(_ recording: Bool) -> Task<Void, Never>? {
        remoteCacheHistoryRecording = recording
        if !recording, let fetcher = remoteCacheFetcher {
            lastAppliedReadAhead = nil
            enqueueReadAhead(nil, for: fetcher)
        }
        bufferStatus.setPersistentCache(canExtendBufferAheadOnDisk)
        if recording { syncRemoteCacheReadAheadForCurrentItem() }
        let horizon = remoteReadAheadControlTask
        let persistence = enqueueRemoteCacheControl { await $0.setPersistence(allowed: recording) }
        guard horizon != nil || persistence != nil else { return nil }
        return Task {
            await persistence?.value
            await horizon?.value
        }
    }

    /// Clearing the history clears the cached bytes too (they reveal what was watched).
    @discardableResult
    func clearRemoteCache() -> Task<Void, Never>? {
        let thumbnails = self.thumbnails
        return enqueueRemoteCacheControl { cache in
            await cache.clear()
            await thumbnails.clearRemote()
        }
    }

    /// Hover picture of a network item: decoded only from bytes already on disk (cacheOnly), for the
    /// current item only. An uncached position, missing first/last block, another item or a closed item gives nil.
    func remoteCacheThumbnail(at seconds: Double, maxPixelWidth: Int) async -> CGImage? {
        guard let route = remoteCacheRoute, route.generation == generation, route.persistent else { return nil }
        let token = generation
        let coveredRanges = await route.cache.displayCoveredRanges(for: route.identity)
        guard token == generation, !Task.isCancelled, remoteCacheRoute?.identity == route.identity else { return nil }
        guard RemoteCacheItemStatus.allowsThumbnail(at: seconds, duration: model.duration,
                                                    coveredRanges: coveredRanges,
                                                    totalLength: route.identity.totalLength) else { return nil }
        var descriptor = route.main
        descriptor.options = RemoteCacheOptions(cacheOnly: true, priority: .background, persistent: true)
        guard let local = await route.cache.localURL(for: descriptor) else { return nil }
        guard token == generation, !Task.isCancelled, remoteCacheRoute?.identity == route.identity else {
            await route.cache.release(local)
            return nil
        }
        let image = await thumbnails.thumbnail(cachedRemote: local, identity: route.identity.key, seconds: seconds,
                                               maxPixelWidth: maxPixelWidth, generation: token)
        await route.cache.release(local)
        guard token == generation, remoteCacheRoute?.identity == route.identity else { return nil }
        return image
    }

    /// True when the current item can show hover pictures from cached bytes.
    var remoteCacheThumbnailsAvailable: Bool {
        guard let route = remoteCacheRoute else { return false }
        return route.generation == generation && route.persistent
    }

    /// The registration an audio extraction of source reads through, when it is the current item's file.
    func transcriptionCacheRoute(for source: MediaSource, expectedGeneration: UInt64? = nil) async -> RemoteCacheRelayRoute? {
        guard let route = remoteCacheRoute, route.generation == generation else { return nil }
        if let expectedGeneration, route.generation != expectedGeneration { return nil }
        guard var descriptor = source.audioURL == nil ? route.main : route.audio else { return nil }
        // The explicit playback transcription job supplies its generation. No background caller or
        // separate rendition can borrow the adopted main registration's origin budget.
        if expectedGeneration == route.generation, source.audioURL == nil, descriptor.isExclusivePlayer,
           let origin = RemoteCacheHostScheduler.originKey(for: source.url),
           origin == RemoteCacheHostScheduler.originKey(for: descriptor.upstream.url) {
            descriptor.transcriptionScope = await route.cache.transcriptionScope(for: route.source.url)
            guard !Task.isCancelled, generation == route.generation,
                  remoteCacheRoute?.source.url == route.source.url else { return nil }
        }
        descriptor.options = RemoteCacheOptions(cacheOnly: false, priority: .background,
                                                persistent: route.persistent && configuration.persistHistory)
        return RemoteCacheRelayRoute(cache: route.cache, descriptor: descriptor)
    }
}

/// A Sendable weak reference for cache refresh closures, which outlive neither the item nor the coordinator.
final class RemoteCacheCoordinatorReference: @unchecked Sendable {
    // Set once at init and only read afterwards; weak loads are thread-safe.
    private weak var coordinator: PlaybackCoordinator?
    init(_ coordinator: PlaybackCoordinator) { self.coordinator = coordinator }

    func configuredRemoteCacheProxy() async -> RemoteCacheUpstream.Proxy {
        await MainActor.run { coordinator?.configuredRemoteCacheProxy ?? .override(nil) }
    }

    func refreshedWebUpstream(page: URL, variantID: String, audio: Bool) async throws -> RemoteCacheUpstream {
        guard let coordinator else { throw CancellationError() }
        return try await coordinator.refreshedWebUpstream(page: page, variantID: variantID, audio: audio)
    }
}
