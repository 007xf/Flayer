import Foundation
import Testing
@testable import Flayer

@Suite("Organizer recovery watch")
@MainActor
struct OrganizerRecoveryWatchTests {
    private func source(_ id: String, _ kind: CinemaSourceKind, online: Bool = true) -> CinemaSource {
        CinemaSource(id: id, kind: kind, name: id, path: "/x/" + id, isOnline: online)
    }

    @Test func onlyOnlineLocalSourcesAreInspectedAndNothingElseIsTouched() async {
        var inspected: [String] = []
        let watch = OrganizerRecoveryWatch(isEnabled: { true }, inspect: { source in
            inspected.append(source.id)
            return source.id == "a" ? [UUID()] : nil
        })
        await watch.check(sources: [source("a", .localFolder), source("b", .removableVolume), source("c", .webDAV), source("d", .mountedShare),
                                    source("e", .localFolder, online: false), source("f", .oneDrive)])
        #expect(inspected == ["a", "b"])
        #expect(watch.unfinished.map(\.sourceID) == ["a"])
    }

    @Test func theNoticeSaysOneOrManyAndIsNilWhenNothingIsLeft() async {
        let ids = [UUID(), UUID()]
        let watch = OrganizerRecoveryWatch(isEnabled: { true }, inspect: { $0.id == "a" ? ids : nil })
        await FlayerL10n.$override.withValue(.zhHans) {
            #expect(watch.noticeText == nil)
            await watch.check(sources: [source("a", .localFolder)])
            #expect(watch.noticeText == FileOrganizerRules.unfinishedNotice(count: 2))
            #expect(FileOrganizerRules.unfinishedNotice(count: 1) == "有一次整理没有完成")
            #expect(FileOrganizerRules.unfinishedNotice(count: 3) == "有 3 次整理没有完成")
            #expect(FileOrganizerRules.unfinishedNotice(count: 0) == nil)
            await watch.check(sources: [])
            #expect(watch.noticeText == nil)
        }
    }

    @Test func switchingTheFileOrganizerOffSilencesTheNoticeAndClearsTheList() async {
        var on = true
        let watch = OrganizerRecoveryWatch(isEnabled: { on }, inspect: { _ in [UUID()] })
        await watch.check(sources: [source("a", .localFolder)])
        #expect(watch.noticeText != nil)
        on = false
        #expect(watch.noticeText == nil)
        await watch.check(sources: [source("a", .localFolder)])
        #expect(watch.unfinished.isEmpty)
    }

    @Test func theSessionWatchIsBuiltOnceAndNeverRegistersASource() async throws {
        let made = try FormSessions.make()
        defer { FormSessions.clean(made) }
        let watch = made.session.organizerRecovery
        #expect(watch === made.session.organizerRecovery)
        let before = made.session.controller.library.folders.count
        await watch.check(sources: [source("a", .localFolder)])
        #expect(made.session.controller.library.folders.count == before, "a check never registers the folder")
        #expect(watch.noticeText == nil)
        #expect(!made.session.hasCinemaLoaded)
    }
}
