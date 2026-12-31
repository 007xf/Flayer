import Foundation
import Testing
@testable import Flayer

@Suite struct VodPanSouSaveTextTests {
    private static let obstacles: [QuarkFSSaveObstacle] = [.notInstalled, .tooOld, .versionNotSupported, .notRunning, .restartRequired, .disabled, .enabledUnavailable]
    private static let refusals: [QuarkFSSaveRefusal] = [
        .invalidRequest(field: nil), .invalidRequest(field: "name"), .notSignedIn, .accountChanged, .linkInvalid,
        .noSpace(requiredBytes: 20, freeBytes: 10), .noSpace(requiredBytes: nil, freeBytes: 10), .noSpace(requiredBytes: 20, freeBytes: nil),
        .destinationMissing(nil), .destinationMissing(.notFound), .destinationMissing(.idMismatch), .destinationMissing(.ambiguousName),
        .destinationMissing(.notResolvedWithinLimits), .shareNotSaveable(nil), .shareNotSaveable(.tooManyTopLevelItems), .shareNotSaveable(.empty),
        .shareNotSaveable(.nameConflict), .shareNotSaveable(.changedSinceInspection), .shareNotSaveable(.collisionCheckIncomplete), .shareNotSaveable(.own),
        .rateLimited(retryAfterSeconds: 30), .busy(retryAfterSeconds: nil), .unknownCause(nil, httpStatus: 400, providerCode: 41_013),
        .unknownCause(.identityUnavailable, httpStatus: nil, providerCode: nil), .unknownCause(.credentialUnavailable, httpStatus: nil, providerCode: nil),
        .unknownCause(.timeout, httpStatus: nil, providerCode: nil), .unknownCause(.journalCorrupt, httpStatus: nil, providerCode: nil),
        .unknownCause(.collisionCheckIncomplete, httpStatus: nil, providerCode: nil)
    ]
    private static let ownErrors: [VodPanSouError] = [
        .invalidEndpoint, .invalidInput, .invalidResponse, .responseTooLarge, .redirectRefused, .credentialUnavailable, .unauthenticated, .forbidden,
        .rateLimited, .noSpace, .network, .timeout, .server(500), .staleSession, .disabled, .unsupportedWrite, .invalidDestination, .invalidLink
    ]
    private static let uncertain = VodPanSouSaveNotice(message: "无法确认是否已保存，请到网盘查看", isUncertain: true)

    private func size(_ bytes: Int64) -> String { "\(bytes) B" }
    private func verdict(_ error: any Error, _ moment: VodPanSouSaveMoment) -> VodPanSouSaveVerdict { VodPanSouSaveText.verdict(error, moment, size: size) }
    private func notice(_ error: any Error, _ moment: VodPanSouSaveMoment) throws -> VodPanSouSaveNotice {
        guard case .stop(let notice) = verdict(error, moment) else { throw VodPanSouError.invalidResponse }
        return notice
    }

    /// Saving came with QuarkFS 2.1.0. "Update" alone does not tell whether the version at hand is new enough.
    @Test(arguments: FlayerL10n.Language.allCases) func anOldQuarkFSIsToldWhichVersionIsNeeded(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) { #expect(VodPanSouSaveText.text(.tooOld).contains("2.1.0")) }
    }

    @Test func eachObstacleHasItsOwnWordsAndTheManualWay() throws {
        for moment in [VodPanSouSaveMoment.looking, .saving] {
            let notices = try Self.obstacles.map { try notice(QuarkFSSaveError.unavailable($0), moment) }
            #expect(Set(notices.map(\.message)).count == Self.obstacles.count)
            #expect(notices.allSatisfy { $0.remedies == [.handOff] && !$0.isUncertain })
        }
        #expect(VodPanSouSaveText.text(QuarkFSSaveObstacle.disabled).contains("勾选"))
        for word in ["勾选", "开关", "没有允许"] { #expect(!VodPanSouSaveText.text(QuarkFSSaveObstacle.enabledUnavailable).contains(word)) }
    }

    /// Each refusal in the words of the design, and the same words before and after the confirmation but for the one without a reason.
    @Test func aRefusalAlwaysSaysThatNothingWasSavedAndWhatToDo() throws {
        func unknown(_ reason: QuarkFSSaveRefusal.Unknown?) -> QuarkFSSaveRefusal { .unknownCause(reason, httpStatus: 400, providerCode: 41_013) }
        let words: [(QuarkFSSaveRefusal, String)] = [
            (.invalidRequest(field: nil), "QuarkFS 没有接受这次请求，没有存。请把 QuarkFS 和 Flayer 都更新到最新版再试。"),
            (.accountChanged, "QuarkFS 登录的账号变了，没有存。请再点一次“转存…”，重新选文件夹。"),
            (.linkInvalid, "这个分享已经失效，没有存。"),
            (.destinationMissing(.notFound), "原来的文件夹不见了，没有存。请重新选一个。"),
            (.destinationMissing(.idMismatch), "原来的文件夹不见了，没有存。请重新选一个。"),
            (.destinationMissing(.ambiguousName), "网盘里有两个同名的文件夹，分不清是哪一个，没有存。请换一个。"),
            (.destinationMissing(.notResolvedWithinLimits), "文件夹里的内容太多，没能找到要存的位置，没有存。请换一个。"),
            (.shareNotSaveable(.nameConflict), "已经有同名的内容，没有存。可以换一个文件夹再试；如果还不行，请到夸克里处理。"),
            (.shareNotSaveable(.changedSinceInspection), "分享的内容刚刚变了，没有存。请到夸克里看看再决定。"),
            (.shareNotSaveable(.collisionCheckIncomplete), "没能查清这个文件夹里有没有同名文件，没有存。请换一个文件夹。"),
            (.shareNotSaveable(.empty), "这个分享是空的，没有存。"),
            (.rateLimited(retryAfterSeconds: 30), "请求太多了，没有存。过一会儿再试。"),
            (.busy(retryAfterSeconds: nil), "QuarkFS 正在忙别的，没有存。过一会儿再试。"),
            (unknown(.timeout), "夸克没有及时回答，没有存。过一会儿再试。"),
            (unknown(.journalCorrupt), "QuarkFS 暂停了转存，没有存。请到 QuarkFS 的“组件与账号”里看原因。"),
            (unknown(.collisionCheckIncomplete), "没能查清这个文件夹里有没有同名文件，没有存。请换一个文件夹。")
        ]
        // These speak of what cannot be done here, or of the sign-in, before anything could have been saved.
        let without: [(QuarkFSSaveRefusal, String)] = [
            (.notSignedIn, "QuarkFS 还没有登录夸克账号，或登录已失效。请在 QuarkFS 里登录后再试。"),
            (unknown(.identityUnavailable), "QuarkFS 读不到登录信息。请在 QuarkFS 里检查登录状态后再试。"),
            (unknown(.credentialUnavailable), "QuarkFS 读不到登录信息。请在 QuarkFS 里检查登录状态后再试。"),
            (.shareNotSaveable(.tooManyTopLevelItems), "这个分享最外层超过 100 项，这里存不了。请到夸克里处理。"),
            (.shareNotSaveable(.own), "这是你自己的分享，不用转存。请到夸克里查看。"),
            (.shareNotSaveable(nil), "这个分享在这里存不了。请到夸克里处理。")
        ]
        for moment in [VodPanSouSaveMoment.looking, .saving] {
            for (refusal, text) in words + without { #expect(try notice(QuarkFSSaveError.refused(refusal), moment).message == text) }
            for refusal in Self.refusals { #expect(try !notice(QuarkFSSaveError.refused(refusal), moment).isUncertain, "\(refusal)") }
        }
        #expect(words.allSatisfy { $0.1.contains("没有存") })
        #expect(try notice(QuarkFSSaveError.refused(unknown(nil)), .looking).message == "这个分享打不开，没有存。可能已经过期，也可能是网络问题。")
        #expect(try notice(QuarkFSSaveError.refused(unknown(nil)), .saving).message == "没有存，原因不明。请到 QuarkFS 里检查登录状态，或过一会儿再试。")
        #expect(verdict(QuarkFSSaveError.refused(.passcodeRequired), .looking) == .askPasscode(wrong: false))
        #expect(verdict(QuarkFSSaveError.refused(.passcodeWrong), .saving) == .askPasscode(wrong: true))
        #expect(verdict(VodPanSouError.linkLocked, .looking) == .askPasscode(wrong: false))
        #expect(verdict(VodPanSouError.confirmationRequired, .saving) == .confirmAgain)
    }

    @Test func remediesFollowTheReason() throws {
        func remedies(_ refusal: QuarkFSSaveRefusal) throws -> [VodPanSouSaveNotice.Remedy] { try notice(QuarkFSSaveError.refused(refusal), .saving).remedies }
        #expect(try remedies(.destinationMissing(.notFound)) == [.changeFolder])
        #expect(try remedies(.shareNotSaveable(.nameConflict)) == [.changeFolder, .handOff])
        #expect(try remedies(.shareNotSaveable(.changedSinceInspection)) == [.handOff])
        #expect(try remedies(.unknownCause(.collisionCheckIncomplete, httpStatus: nil, providerCode: nil)) == [.changeFolder])
        #expect(try remedies(.accountChanged).isEmpty)
        #expect(try remedies(.rateLimited(retryAfterSeconds: nil)).isEmpty)
        #expect(try notice(VodPanSouError.staleSession, .looking).remedies == [.searchAgain])
    }

    @Test func spaceIsNamedOnlyWhenBothNumbersAreKnown() throws {
        #expect(try notice(QuarkFSSaveError.refused(.noSpace(requiredBytes: 20, freeBytes: 10)), .saving).message == "网盘空间不够：至少需要 20 B，还剩 10 B。没有存。")
        #expect(try notice(QuarkFSSaveError.refused(.noSpace(requiredBytes: nil, freeBytes: 10)), .saving).message == "网盘空间不够，没有存。")
    }

    /// The rule the whole feature stands on: once a save was sent, only an answer that says so means that nothing was saved.
    @Test func whateverIsNotAnAnswerIsUncertainOnceASaveWasSent() {
        struct Strange: Error {}
        let unanswered: [any Error] = [QuarkFSSaveError.noAnswer, QuarkFSSaveError.outcomeUnknown, CancellationError(), Strange(), URLError(.timedOut),
                                       VodPanSouError.writeOutcomeUnknown]
        for error in unanswered { #expect(verdict(error, .saving) == .stop(Self.uncertain), "\(error)") }
        for error in unanswered.dropLast() {
            guard case .stop(let notice) = verdict(error, .looking) else { Issue.record("\(error)"); continue }
            #expect(notice.message == "QuarkFS 没有回答。什么都没有存，请再试一次。" && !notice.isUncertain)
        }
    }

    @Test func anUncertainSaveOffersNothingThatCouldSaveAgain() {
        #expect(VodPanSouSaveText.uncertain == Self.uncertain)
        #expect(!Self.uncertain.message.contains("重试") && !Self.uncertain.message.contains("再试"))
    }

    @Test func flayersOwnErrorsSayThatNothingWasSaved() throws {
        for error in Self.ownErrors {
            let notice = try notice(error, .saving)
            #expect(notice.message.contains("没有存") && !notice.isUncertain, "\(error)")
        }
    }

    @Test func aReasonOfALaterQuarkFSStillHasWords() {
        #expect(VodPanSouSaveText.notSaveable("empty_share").message == "这个分享是空的，没有存。")
        #expect(VodPanSouSaveText.notSaveable("own_share").message.hasPrefix("这是你自己的分享"))
        for unknown in ["reason_of_2030", nil] {
            #expect(VodPanSouSaveText.notSaveable(unknown) == .init(message: "这个分享在这里存不了。请到夸克里处理。", remedies: [.handOff]))
        }
    }

    @Test func noTextNamesAnInnerPart() throws {
        var texts = Self.obstacles.map { VodPanSouSaveText.text($0) }
        for moment in [VodPanSouSaveMoment.looking, .saving] {
            texts += try Self.refusals.map { try notice(QuarkFSSaveError.refused($0), moment).message }
            texts += try Self.ownErrors.map { try notice($0, moment).message }
        }
        texts += [VodPanSouSaveText.wasUncertain, VodPanSouSaveText.tookTooLong, VodPanSouSaveText.connectionIsOff, VodPanSouSaveText.notThereYet,
                  VodPanSouSaveText.keptByAnotherReader, VodPanSouSaveText.notPlayableYet, VodPanSouSaveText.connectionNeeded]
        for word in ["票据", "凭证", "通道", "套接字", "WebDAV", "缓存", "http", "41013", "您"] {
            #expect(!texts.contains { $0.contains(word) }, "\(word)")
        }
    }

    /// Whatever goes wrong with playing, the share stays saved.
    @Test func everyTextAboutPlayingBeginsWithTheSave() {
        for text in [VodPanSouSaveText.opening, VodPanSouSaveText.notThereYet, VodPanSouSaveText.keptByAnotherReader, VodPanSouSaveText.notPlayableYet,
                     VodPanSouSaveText.connectionNeeded] { #expect(text.hasPrefix("已转存")) }
    }

    @Test func aFailedFolderEitherClosesTheWindowGoesUpOrStays() {
        func folder(_ error: any Error, creating: Bool) -> VodPanSouFolderVerdict { VodPanSouSaveText.folderVerdict(error, creating: creating, size: size) }
        for creating in [false, true] {
            #expect(folder(QuarkFSSaveError.unavailable(.notRunning), creating: creating)
                == .close(.init(message: VodPanSouSaveText.text(QuarkFSSaveObstacle.notRunning), remedies: [.handOff])))
            #expect(folder(QuarkFSSaveError.refused(.notSignedIn), creating: creating) == .close(VodPanSouSaveText.signedOut))
            #expect(folder(QuarkFSSaveError.refused(.unknownCause(.credentialUnavailable, httpStatus: nil, providerCode: nil)), creating: creating)
                == .close(VodPanSouSaveText.signInUnreadable))
            guard case .close = folder(QuarkFSSaveError.refused(.accountChanged), creating: creating) else { Issue.record("account"); continue }
            #expect(folder(QuarkFSSaveError.refused(.destinationMissing(.notFound)), creating: creating) == .backToTop("这个文件夹不见了，已回到最上层。"))
        }
        // Looking changes nothing, so every other failure is just a failed look.
        for error in [QuarkFSSaveError.noAnswer, .outcomeUnknown, .notSent, .refused(.busy(retryAfterSeconds: 1)), .refused(.invalidRequest(field: "name")),
                      .refused(.unknownCause(nil, httpStatus: 500, providerCode: nil))] {
            #expect(folder(error, creating: false) == .stay("没能读到文件夹，请再试一次。", unsure: false), "\(error)")
        }
        // A new folder may exist although nobody said so. Only then the list has to be read again.
        for error in [QuarkFSSaveError.noAnswer, .outcomeUnknown] as [any Error] + [CancellationError(), URLError(.timedOut)] {
            guard case .stay(_, unsure: true) = folder(error, creating: true) else { Issue.record("\(error)"); continue }
        }
        for refusal in Self.refusals {
            if case .stay(_, unsure: true) = folder(QuarkFSSaveError.refused(refusal), creating: true) { Issue.record("\(refusal)") }
        }
        #expect(folder(QuarkFSSaveError.notSent, creating: true) == .stay("没有新建成功，请再试一次。", unsure: false))
        #expect(folder(QuarkFSSaveError.refused(.invalidRequest(field: "name")), creating: true) == .stay("已经有一个同名的文件，不能新建。请换个名字。", unsure: false))
        let words: [(QuarkFSSaveRefusal, String)] = [
            (.destinationMissing(.ambiguousName), "网盘里已经有两个这样的同名文件夹，不能新建。请换个名字。"),
            (.noSpace(requiredBytes: nil, freeBytes: nil), "网盘空间不够，没有新建。"), (.rateLimited(retryAfterSeconds: 9), "请求太多了，没有新建。过一会儿再试。"),
            (.busy(retryAfterSeconds: nil), "QuarkFS 正在忙别的，没有新建。过一会儿再试。"),
            (.unknownCause(.journalCorrupt, httpStatus: nil, providerCode: nil), "QuarkFS 暂停了写入，没有新建。请到 QuarkFS 的“组件与账号”里看原因。"),
            (.unknownCause(.collisionCheckIncomplete, httpStatus: nil, providerCode: nil), "没能查清这里有没有同名的文件夹，没有新建。请换个名字，或到夸克里新建。"),
            (.unknownCause(nil, httpStatus: 500, providerCode: nil), "没有新建成功，请再试一次。")
        ]
        for (refusal, text) in words { #expect(folder(QuarkFSSaveError.refused(refusal), creating: true) == .stay(text, unsure: false)) }
    }
}
