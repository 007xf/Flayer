import Foundation
import Testing
@testable import Flayer

@Suite("Drive menus: the cinema item")
struct DriveMenusCinemaTests {
    private func shape(_ entries: [DriveMenuEntry]) -> [String] { entries.map { $0.role == .divider ? "-" : $0.title } }

    private func context(_ kind: DriveItemKind = .video, selection: Int? = nil, resumable: Bool = false, detail: Bool = true, watched: Bool = false,
                         history: Bool = true, cinema: DriveCinemaMenuState? = nil) -> [DriveMenuEntry] {
        DriveMenus.context(kind: kind, isInSelection: selection != nil, selectionCount: selection ?? 0, isResumable: resumable, hasDetail: detail,
                           isWatched: watched, historyOn: history, cinema: cinema)
    }

    @Test func withoutTheCinemaStateTheMenusAreExactlyToday() {
        #expect(shape(context()) == [FL("播放"), FL("查看详情"), "-", FL("标记为已看"), "-", FL("拷贝文件名")])
        #expect(shape(context(resumable: true)) == [FL("播放"), FL("从头播放"), FL("查看详情"), "-", FL("标记为已看"), "-", FL("拷贝文件名")])
        #expect(shape(context(.folder)) == [FL("打开"), "-", FL("将文件夹内全部标记为已看"), FL("将文件夹内全部标记为未看")])
        #expect(shape(context(.subtitle)) == [FL("拷贝文件名")])
        #expect(shape(context(selection: 2)) == [FL("播放所选"), "-", FL("标记 \(2) 项为已看"), FL("标记 \(2) 项为未看")])
        for kind in [DriveItemKind.video, .audio, .folder, .subtitle] {
            #expect(context(kind) == context(kind, cinema: nil), "the default and an explicit nil are the same menu")
        }
    }

    @Test func aVideoGetsTheItemBetweenTheMarkAndTheCopyEntry() {
        let add = context(cinema: .canAdd)
        #expect(shape(add) == [FL("播放"), FL("查看详情"), "-", FL("标记为已看"), "-", CinemaMenuItems.title(isInCinema: false), "-", FL("拷贝文件名")])
        let item = add.first { $0.action == .addToCinema }
        #expect(item?.title == FL("添加到影院") && item?.help == FL("把这个视频加到影院") && item?.isEnabled == true)
        let remove = context(cinema: .isInCinema)
        let removeItem = remove.first { $0.action == .removeFromCinema }
        #expect(removeItem?.title == CinemaMenuItems.title(isInCinema: true))
        #expect(!remove.contains { $0.action == .addToCinema } && !add.contains { $0.action == .removeFromCinema })
        #expect(Set(add.map(\.id)).count == add.count && Set(remove.map(\.id)).count == remove.count, "every entry has its own id")
    }

    @Test func aFolderGetsTheItemAfterTheMarkEntries() {
        let add = context(.folder, cinema: .canAdd)
        #expect(shape(add) == [FL("打开"), "-", FL("将文件夹内全部标记为已看"), FL("将文件夹内全部标记为未看"), "-", CinemaMenuItems.title(isInCinema: false)])
        #expect(add.last?.action == .addToCinema && add.last?.help == FL("把这个文件夹加为影院的来源"))
        #expect(context(.folder, cinema: .isInCinema).last?.action == .removeFromCinema)
        #expect(Set(add.map(\.id)).count == add.count)
    }

    @Test func aSelectionAndASubtitleFileNeverGetTheItem() {
        for state in [DriveCinemaMenuState.canAdd, .isInCinema] {
            #expect(context(selection: 3, cinema: state) == context(selection: 3))
            #expect(context(.subtitle, cinema: state) == context(.subtitle))
        }
    }

    @Test func theHelpTextsAreTranslated() {
        FlayerL10n.$override.withValue(.en) {
            #expect(context(cinema: .canAdd).first { $0.action == .addToCinema }?.help == "Add this video to Cinema")
            #expect(context(.folder, cinema: .canAdd).first { $0.action == .addToCinema }?.help == "Add this folder as a source for Cinema")
        }
    }
}
