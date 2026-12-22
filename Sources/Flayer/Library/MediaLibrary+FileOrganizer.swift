import Foundation

extension MediaLibrary {
    /// Resolve a local folder from this library. UI or CLI callers cannot use an arbitrary
    /// path as a new organizer root. Keep this actor from preview through confirmation;
    /// after relaunch, reacquire it by folderID and look at history before offering recovery.
    public func fileOrganizer(folderID: Int64) throws -> LocalFileOrganizer {
        guard let folder = folders.first(where: { $0.id == folderID }), database != nil else {
            throw LocalFileOrganizer.Failure.unauthorized
        }
        return try fileOrganizer(root: folder.url, registered: folder, didCommit: nil)
    }

    /// A Cinema source can be previewed before it is in the library. Reuse this
    /// actor (including its original file stamps) when the ticket is confirmed.
    func fileOrganizer(root url: URL, registered folder: LibraryFolder?,
                       didCommit: (@MainActor @Sendable (LocalFileOrganizer.Receipt) -> Void)?) throws -> LocalFileOrganizer {
        let recursive = folder?.recursive ?? true
        let sink = try OrganizerLibraryIndex(databaseURL: databaseURL, root: url, folderID: folder?.id)
        try sink.checkCatalogScope([])
        let binding = organizerBinding(sink, recursive: recursive)
        let register: LocalFileOrganizer.Register?
        if folder == nil {
            register = { [weak self] in
                guard let self else { throw LocalFileOrganizer.Failure.unauthorized }
                let registered = try self.registerOrganizerRoot(sink)
                var binding = self.organizerBinding(sink.registered(as: registered.id), recursive: recursive)
                binding.rollback = { [weak self] in try self?.rollbackOrganizerRoot(registered) }
                return binding
            }
        } else {
            register = nil
        }
        return try LocalFileOrganizer(root: url, stateParent: databaseURL.deletingLastPathComponent(),
                                      authorized: binding.authorized, eligible: { relative in
            guard recursive || !relative.contains("/") else { return false }
            let ext = (relative as NSString).pathExtension.lowercased()
            return PlaylistStore.mediaExtensions.contains(ext) || FlayerSystemCommandService.subtitleExtensions.contains(ext)
        }, scope: { paths in
            try sink.checkCatalogScope(paths)
        }, registerOnRun: register, index: binding.index, didFinish: { [weak self] receipt in
            didCommit?(receipt)
            await self?.organizerDidFinish(receipt, root: url)
        })
    }

    private func organizerBinding(_ sink: OrganizerLibraryIndex, recursive: Bool) -> LocalFileOrganizer.Registration {
        .init(authorized: { [weak self] in
            guard let folderID = sink.folderID, let db = self?.database,
                  let found = try? db.query("SELECT path, recursive FROM folders WHERE id = ?", [.integer(folderID)]).first,
                  found["path"]?.stringValue == sink.root.path else { return false }
            return found["recursive"]?.boolValue == recursive
        }, index: { record, pass in try sink.sync(record, pass) })
    }
}
