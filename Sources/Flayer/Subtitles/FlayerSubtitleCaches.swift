import Foundation

/// Storage locations owned by the application, excluding exported or user-supplied subtitle files.
struct FlayerSubtitleCaches {
    let translations: URL
    let online: URL
    let classicOnline: URL

    static var application: Self {
        let caches = FlayerStorageLocations.caches
        let panelCache = FlayerUITestEnvironment.rootURL?
            .appendingPathComponent("05 面板缓存", isDirectory: true) ?? caches  // l10n-ignore
        return Self(translations: caches.appendingPathComponent("Translations", isDirectory: true),
                    online: panelCache.appendingPathComponent("OnlineSubtitles", isDirectory: true),
                    classicOnline: FlayerStorageLocations.applicationSupport.appendingPathComponent("Subtitles", isDirectory: true))
    }

    static func besideDatabase(_ databaseURL: URL) -> Self {
        let folder = databaseURL.deletingLastPathComponent()
        return Self(translations: folder.appendingPathComponent("Translations", isDirectory: true),
                    online: folder.appendingPathComponent("OnlineSubtitles", isDirectory: true),
                    classicOnline: folder.appendingPathComponent("Subtitles", isDirectory: true))
    }

    @MainActor private static var downloadGenerations: [URL: UUID] = [:]
    @MainActor var downloadGeneration: UUID? { Self.downloadGenerations[online] }

    @MainActor func clear(translationDirectory: URL?) throws {
        Self.downloadGenerations[online] = UUID()
        var firstError: (any Error)?
        let translationDirectories = Set([translations, translationDirectory].compactMap { $0?.standardizedFileURL })
        for folder in translationDirectories {
            do { try TranslationCacheStore.clear(directory: folder) }
            catch { firstError = firstError ?? error }
        }
        for folder in [online, classicOnline] {
            do { try FileManager.default.removeItem(at: folder) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }
}
