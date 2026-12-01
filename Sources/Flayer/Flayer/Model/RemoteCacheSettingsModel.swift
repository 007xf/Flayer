import Foundation
import Observation

/// Logic of the Settings section for the network video cache (no view): the enabled switch, the capacity
/// cap, current usage and a clear action. The switch and the cap are stored in FlayerPreferences
/// (remoteCacheEnabled, remoteCacheCapacity) and reach the running cache through the preferences store.
/// The cache follows the history switch: with history recording off nothing is written to disk
/// (followsHistory / isRecording), and clearing the play history clears the cache too.
@MainActor @Observable
final class RemoteCacheSettingsModel {
    /// The caps the section offers, in bytes (1, 2, 4, 8, 16, 32 and 64 GiB). A stored value outside the list stays as it is.
    static let capacityChoices: [Int64] = [1, 2, 4, 8, 16, 32, 64].map { Int64($0) * 1024 * 1024 * 1024 }

    @ObservationIgnored private let preferences: FlayerPreferencesStore
    @ObservationIgnored private let cache: () -> RemoteMediaCache?

    /// Bytes on disk and the number of cached file versions (videos), as of the last refresh().
    private(set) var usageBytes: Int64 = 0
    private(set) var entryCount = 0
    /// True while refresh() or clear() runs.
    private(set) var isBusy = false

    /// cache is read on every use, so a cache the player receives later is picked up.
    init(preferences: FlayerPreferencesStore, cache: @escaping () -> RemoteMediaCache?) {
        self.preferences = preferences
        self.cache = cache
    }

    var isEnabled: Bool {
        get { preferences.value.remoteCacheEnabled }
        set { preferences.value.remoteCacheEnabled = newValue }
    }

    var capacityBytes: Int64 {
        get { preferences.value.remoteCacheCapacity }
        set { preferences.value.remoteCacheCapacity = max(0, newValue) }
    }

    /// False while history recording is off: the cache then keeps nothing new on disk.
    var isRecording: Bool { preferences.value.persistHistory }

    /// Usage line values for "%@ / %@ · %d 个视频": used bytes, the cap and the number of videos.
    var usageSummary: (used: Int64, capacity: Int64, videos: Int) { (usageBytes, capacityBytes, entryCount) }

    /// Reads usage from the cache. Without a cache (tests, the renderer) usage is zero.
    func refresh() async {
        guard let cache = cache() else { usageBytes = 0; entryCount = 0; return }
        isBusy = true
        defer { isBusy = false }
        let used = await cache.usage(), count = await cache.entryCount()
        usageBytes = used; entryCount = count
    }

    /// Removes every cached byte (also of the video playing now: it is read from the network from then on).
    func clear() async {
        guard let cache = cache() else { return }
        isBusy = true
        defer { isBusy = false }
        await cache.clear()
        let used = await cache.usage(), count = await cache.entryCount()
        usageBytes = used; entryCount = count
    }
}
