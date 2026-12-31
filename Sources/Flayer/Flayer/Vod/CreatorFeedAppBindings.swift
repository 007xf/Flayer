import Foundation

extension FlayerSession {
    /// Shared by windows attached to this preferences owner; opening a screen does not start networking.
    var creatorSubscriptions: CreatorSubscriptionStore { (attachedPreferences ?? .shared).creatorSubscriptions }
    @discardableResult
    func openFollowedCreator(_ id: UUID) async throws -> CreatorActivation {
        let service = creatorSubscriptions, action = try await service.creatorAction(id)
        let prefs = attachedPreferences ?? .shared, epoch = prefs.creatorGrant
        return try await CreatorFeedRouting.activate(action,homepage:true,stillCurrent:{
            guard let epoch, prefs.creatorGrant == epoch,
                  let current = try? await service.creatorAction(id) else { return false }
            return current == action && prefs.creatorGrant == epoch
        },play:{ _,_ in false },browse:{ FlayerPlatformActions.openURL($0) })
    }
    @discardableResult
    func openSubscriptionItem(feed: UUID, item: String, originalOnly: Bool = false,
                              using input: CreatorSubscriptionStore? = nil,
                              browse: CreatorFeedRouting.Browser = { FlayerPlatformActions.openURL($0) }) async throws -> CreatorActivation {
        let prefs = attachedPreferences ?? .shared, epoch = prefs.creatorGrant
        let service = input ?? creatorSubscriptions, action = try await service.itemAction(feed:feed,item:item,originalOnly:originalOnly)
        var mark = openingMark
        return try await CreatorFeedRouting.activate(action,stillCurrent:{ [weak self] in
            guard let self, let epoch, prefs.creatorGrant == epoch, self.isStill(mark),
                  let current = try? await service.itemAction(feed:feed,item:item,originalOnly:originalOnly) else { return false }
            return current == action && prefs.creatorGrant == epoch && self.isStill(mark)
        },play:{ [weak self] url, title in
            guard let self else { throw CancellationError() }
            // Refused before anything is opened: the camera hears nothing of it, and a way back goes on to the page with the notice.
            try Task.checkCancellation()
            guard !self.controller.mpvDiagnosticLogIsOn() else { throw CreatorFeedError.privateDiagnostics }
            mark = self.openingMark.opened
            // The player opens it directly, so the camera is told here. It goes in without a still.
            let order = self.cameraBegins(.init(source: .text(""), startTime: nil))
            defer { if let order { self.cameraEnds(order) } }
            return try await self.controller.openCreatorMedia(url,title:title)
        },browse:browse)
    }
}
