import Foundation

/// Finds renaming and moving that a cinema source's organizer left unfinished and offers to continue it.
@MainActor @Observable final class OrganizerRecoveryWatch {
    /// One record that stopped before it was done.
    struct Unfinished: Equatable {
        let sourceID: String
        let receiptID: UUID
    }

    /// The records left unfinished, by source in the order the sources are listed.
    private(set) var unfinished: [Unfinished] = []

    @ObservationIgnored private let isEnabled: () -> Bool
    /// The unfinished records of a source: nil when the source is not one the organizer was ever used on.
    @ObservationIgnored private let inspect: (CinemaSource) async -> [UUID]?

    init(isEnabled: @escaping () -> Bool = { true }, inspect: @escaping (CinemaSource) async -> [UUID]? = { _ in nil }) {
        self.isEnabled = isEnabled
        self.inspect = inspect
    }

    /// The line of the notice on the cinema page; nil when nothing is left over or the file organizer is off.
    var noticeText: String? {
        guard isEnabled() else { return nil }
        return FileOrganizerRules.unfinishedNotice(count: unfinished.count)
    }

    /// Looks at every online local source whose folder is already registered in the library (one the organizer was used on); no
    /// source is registered for this.
    func check(sources: [CinemaSource]) async {
        guard isEnabled() else { unfinished = []; return }
        var found: [Unfinished] = []
        for source in sources where source.kind == .localFolder || source.kind == .removableVolume {
            guard source.isOnline, let ids = await inspect(source) else { continue }
            found += ids.map { Unfinished(sourceID: source.id, receiptID: $0) }
        }
        guard isEnabled() else { unfinished = []; return }
        unfinished = found
    }

    /// 继续处理: opens the form of the first source with an unfinished record, on its records.
    func continueFirst(session: FlayerSession) {
        guard isEnabled(), let first = unfinished.first,
              let source = session.cinema.sources.first(where: { $0.id == first.sourceID }) else { return }
        FileOrganizerDialog.present(session: session, source: source, window: session.window, startOn: .history)
    }

    /// Whether the session's preferences let the organizer's entry points show: the master switch, the cinema and the organizer's own.
    static func isAllowed(in session: FlayerSession?) -> Bool {
        guard let session else { return false }
        return (session.attachedPreferences ?? .shared).value.allowsLocal(.fileOrganizer)
    }

    /// The watch over a session's library. `inspect` replaces the look into the library's records (tests).
    static func live(session: FlayerSession, inspect: ((CinemaSource) async -> [UUID]?)? = nil) -> OrganizerRecoveryWatch {
        OrganizerRecoveryWatch(isEnabled: { [weak session] in isAllowed(in: session) }, inspect: inspect ?? { [weak session] source in
            await Self.unfinishedRecords(of: source, in: session)
        })
    }

    private static func unfinishedRecords(of source: CinemaSource, in session: FlayerSession?) async -> [UUID]? {
        guard let session, let url = try? CinemaVolumeResolver().resolve(source) else { return nil }
        let library = session.controller.library
        guard let folder = library.folders.first(where: { $0.url.standardizedFileURL.path == url.standardizedFileURL.path }),
              let organizer = try? library.fileOrganizer(folderID: folder.id),
              let history = try? await organizer.history() else { return nil }
        return history.filter { FileOrganizerRules.isUnfinished($0.phase) }.map(\.id)
    }
}

private let organizerRecoveryKey = FlayerSessionSlotKey<OrganizerRecoveryWatch>("library-tools.organizerRecovery")

extension FlayerSession {
    /// The watch of this run; built when first read.
    var organizerRecovery: OrganizerRecoveryWatch { slots.value(for: organizerRecoveryKey, orInsert: { OrganizerRecoveryWatch.live(session: self) }) }
}
