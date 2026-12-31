import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The history store owns its durable JPEG representation; the player supplies only accepted pixels or cover bytes.
enum LiveHistoryJPEG {
    static func encodeFrame(_ frame: RGBFrame, maximumEdge: Int) -> Data? {
        let maxWidth = min(frame.width, max(1, Int(Double(frame.width) * Double(maximumEdge) / Double(max(frame.width, frame.height)))))
        guard let output = DriveFrameEncoder.encodeJPEG(frame, maxWidth: maxWidth), max(output.width, output.height) <= maximumEdge else { return nil }
        return output.data
    }

    static func normalizeCover(_ bytes: Data, maximumEdge: Int) -> Data? {
        guard let picture = try? ArtworkImageNormalizer.normalize(bytes, boxWidth: maximumEdge, boxHeight: maximumEdge) else { return nil }
        if picture.fileExtension == "jpg" { return picture.data }
        // Transparent covers are normalized to PNG by the artwork subsystem. Flatten those pixels to JPEG.
        guard let source = CGImageSourceCreateWithData(picture.data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(gray: 0, alpha: 1); ctx.fill(rect); ctx.draw(image, in: rect)
        let out = NSMutableData()
        guard let flat = ctx.makeImage(), let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, flat, [kCGImageDestinationLossyCompressionQuality: DriveFrameEncoder.defaultQuality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

/// Identifies this successful visit, not just this room. History IDs are monotonic, including on reopens.
struct LiveHistoryVisit: Equatable, Sendable {
    let id: Int64
    let historyID: Int64
    let path: String
    let revision: UInt64
}

extension MediaLibrary {
    /// Same durable set of recognized room pages for writing and erasing; a mixed platform's VOD stays a VOD.
    static func isLiveHistoryPage(_ url: URL) -> Bool {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return false }
        switch LinkClassifier.classify(url) {
        case .liveRoom: return true
        case .webPage: return LiveSiteRegistry.standard.detect(url) != nil
        case .videoPage, .directMedia, .shortLink: return false
        }
    }

    static func safeRoomText(_ value: String?, source: MediaSource) -> String? {
        guard let value else { return nil }
        var probe = source
        probe.title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probe.title.isEmpty, let safe = MediaPersistence.source(probe), !safe.title.isEmpty else { return nil }
        return safe.title
    }

    func roomVisitIsCurrent(_ visit: LiveHistoryVisit) -> Bool {
        guard historyRevision == visit.revision, let database else { return false }
        return (try? database.scalarInt("""
            SELECT (SELECT MAX(h.id) FROM history h WHERE h.media_id=m.id)
            FROM media m WHERE m.id=? AND m.path=? AND m.last_played IS NOT NULL
            """, [.integer(visit.id), .text(visit.path)])) == visit.historyID
    }

    /// Do not touch older history events, recreate deleted rows, or publish an unchanged name.
    func saveRoomStreamer(_ name: String, for visit: LiveHistoryVisit) {
        guard let database, let url = URL(string: visit.path),
              let safe = Self.safeRoomText(name, source: MediaSource(url: url)) else { return }
        let changed = try? database.transaction {
            guard roomVisitIsCurrent(visit) else { return false }
            return try database.run("UPDATE media SET artist=? WHERE id=? AND path=? AND COALESCE(artist,'')<>?",
                                    [.text(safe), .integer(visit.id), .text(visit.path), .text(safe)]) == 1
        }
        if changed == true { refreshRecent(); refreshFavorites(); notifyWatchStateChanged() }
    }

    private func roomPictureURL(_ path: String, requireDirectory: Bool = true) -> URL? {
        guard let page = URL(string: path), Self.isLiveHistoryPage(page) else { return nil }
        // Never follow a cache-directory symlink. The filename is derived only from a stored row identity.
        if requireDirectory {
            let attributes = try? FileManager.default.attributesOfItem(atPath: thumbnailsDirectory.path)
            guard attributes?[.type] as? FileAttributeType == .typeDirectory else { return nil }
        }
        let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return thumbnailsDirectory.appendingPathComponent(key + ".jpg")
    }

    @discardableResult
    func saveRoomPicture(_ jpeg: Data, for visit: LiveHistoryVisit) -> Bool {
        guard !jpeg.isEmpty, let database, historyRevision == visit.revision,
              let file = roomPictureURL(visit.path) else { return false }
        var wrote = false
        do {
            let changed = try database.transaction {
                guard roomVisitIsCurrent(visit) else { return false }
                // No suspension between rechecking the row, replacing one file, and committing its reference.
                guard try database.run("UPDATE media SET thumbnail_path=? WHERE id=? AND path=?",
                                       [.text(file.path), .integer(visit.id), .text(visit.path)]) == 1 else { return false }
                try SystemDriveFrameFileSystem().writePrivate(jpeg, to: file)
                wrote = true
                return true
            }
            if changed { refreshRecent(); refreshFavorites(); notifyWatchStateChanged() }
            return changed
        } catch {
            if wrote { removeOwnedRoomPicture(visit.path) }
            return false
        }
    }

    /// Opting out retires the picture written by the current visit, not pictures from earlier visits.
    /// The caller tracks its successful write; the durable row and the same owned path must still agree.
    func discardRoomPicture(for visit: LiveHistoryVisit) {
        guard let database, let file = roomPictureURL(visit.path, requireDirectory: false) else { return }
        do {
            let changed = try database.transaction {
                guard roomVisitIsCurrent(visit) else { return false }
                return try database.run("UPDATE media SET thumbnail_path=NULL WHERE id=? AND path=? AND thumbnail_path=?",
                                        [.integer(visit.id), .text(visit.path), .text(file.path)]) == 1
            }
            if changed {
                removeOwnedRoomPicture(visit.path)
                refreshRecent(); refreshFavorites(); notifyWatchStateChanged()
            }
        } catch { /* A failed transaction authorizes no file removal. */ }
    }

    func removeOwnedRoomPicture(_ path: String) {
        guard let file = roomPictureURL(path), let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// A retained room must look like a fresh row, using the opened address, never the adapter's expanded ID.
    func resetLiveRoomRows(_ rows: [[String: SQLiteValue]], in db: SQLiteDatabase) throws -> [String] {
        var paths: [String] = []
        for row in rows {
            guard let id = row["id"]?.intValue, let path = row["path"]?.stringValue,
                  let url = URL(string: path), Self.isLiveHistoryPage(url) else { continue }
            try db.run("""
                UPDATE media SET title=?,artist='',thumbnail_path=NULL,last_played=NULL,
                    resume_position=0,watched=0,play_count=0 WHERE id=?
                """, [.text(MediaSource(url: url).displayTitle), .integer(id)])
            paths.append(path)
        }
        return paths
    }
}
