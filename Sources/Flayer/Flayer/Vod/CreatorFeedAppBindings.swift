import AppKit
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
        },play:{ _,_ in false },browse:{ NSWorkspace.shared.open($0) })
    }
    @discardableResult
    func openSubscriptionItem(feed: UUID, item: String, originalOnly: Bool = false,
                              using input: CreatorSubscriptionStore? = nil,
                              browse: CreatorFeedRouting.Browser = { NSWorkspace.shared.open($0) }) async throws -> CreatorActivation {
        let prefs = attachedPreferences ?? .shared, epoch = prefs.creatorGrant
        let service = input ?? creatorSubscriptions, action = try await service.itemAction(feed:feed,item:item,originalOnly:originalOnly)
        var expected = controller.generation
        return try await CreatorFeedRouting.activate(action,stillCurrent:{ [weak self] in
            guard let self, let epoch, prefs.creatorGrant == epoch, self.controller.generation == expected,
                  let current = try? await service.itemAction(feed:feed,item:item,originalOnly:originalOnly) else { return false }
            return current == action && prefs.creatorGrant == epoch && self.controller.generation == expected
        },play:{ [weak self] url, title in
            guard let self else { throw CancellationError() }
            expected = self.controller.generation &+ 1
            return try await self.controller.openCreatorMedia(url,title:title)
        },browse:browse)
    }
}
