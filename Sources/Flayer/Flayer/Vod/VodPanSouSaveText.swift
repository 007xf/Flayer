import Foundation

/// Why a save ended without one, or may have. Every text is final.
struct VodPanSouSaveNotice: Equatable, Sendable {
    /// What the row offers beside 知道了.
    enum Remedy: Equatable, Sendable { case handOff, changeFolder, searchAgain }
    var message: String
    var remedies: [Remedy] = []
    /// The share may have been saved: nothing starts from this row until the user has read that.
    var isUncertain = false
}

/// How far the save had come when an error arrived. Until the user confirmed it, nothing can have been saved.
enum VodPanSouSaveMoment: Sendable { case looking, saving }

enum VodPanSouSaveVerdict: Equatable, Sendable {
    case askPasscode(wrong: Bool)
    /// The confirmation came too late. Nothing was sent.
    case confirmAgain
    case stop(VodPanSouSaveNotice)
}

/// What a failed look into a folder, or a failed new folder, does to the window that asked.
enum VodPanSouFolderVerdict: Equatable, Sendable {
    /// No folder can be chosen now. The row says why.
    case close(VodPanSouSaveNotice)
    case backToTop(String)
    /// `unsure`: the folder may exist by now, so the list has to be read again before anything else.
    case stay(String, unsure: Bool)
}

/// The words of a save. The switches name every case: a new error has to be put in one group, "not saved" or "may have been saved".
enum VodPanSouSaveText {
    static var uncertain: VodPanSouSaveNotice { .init(message: FL("无法确认是否已保存，请到网盘查看"), isUncertain: true) }

    static func verdict(_ error: any Error, _ moment: VodPanSouSaveMoment, size: (Int64) -> String) -> VodPanSouSaveVerdict {
        switch error {
        case let error as QuarkFSSaveError:
            switch error {
            case .unavailable(let obstacle): .stop(.init(message: text(obstacle), remedies: [.handOff]))
            case .refused(let refusal): verdict(refusal, moment, size: size)
            case .notSent: .stop(.init(message: FL("没能连上 QuarkFS，什么都没有存。请再试一次。"), remedies: [.handOff]))
            case .noAnswer, .outcomeUnknown: noAnswer(moment)
            }
        case let error as VodPanSouError: verdict(error)
        default: noAnswer(moment)
        }
    }

    private static func noAnswer(_ moment: VodPanSouSaveMoment) -> VodPanSouSaveVerdict {
        switch moment {
        case .looking: .stop(.init(message: FL("QuarkFS 没有回答。什么都没有存，请再试一次。"), remedies: [.handOff]))
        case .saving: .stop(uncertain)
        }
    }

    static func text(_ obstacle: QuarkFSSaveObstacle) -> String {
        switch obstacle {
        case .notInstalled: FL("没有找到 QuarkFS。装好并打开它以后，再点“转存…”。")
        case .tooOld: FL("这个版本的 QuarkFS 还不能转存。请更新到 2.1.0 或更新版本后再试。")
        case .versionNotSupported: FL("QuarkFS 和 Flayer 的版本对不上。请把两个应用都更新到最新版。")
        case .notRunning: FL("QuarkFS 没有运行。请打开 QuarkFS，再点“转存…”。")
        case .restartRequired: FL("QuarkFS 已经更新，但旧的还在运行。请退出并重新打开 QuarkFS。")
        case .disabled: FL("QuarkFS 还没有允许转存。请在 QuarkFS 的“组件与账号”里找到“播放器转存”，勾选“允许本机播放器把夸克分享存到我的网盘”。")
        case .enabledUnavailable: FL("QuarkFS 已经允许转存，但没能准备好。请到 QuarkFS 的“组件与账号”里看原因，或重新打开 QuarkFS。")
        }
    }

    static var signedOut: VodPanSouSaveNotice { .init(message: FL("QuarkFS 还没有登录夸克账号，或登录已失效。请在 QuarkFS 里登录后再试。")) }
    static var signInUnreadable: VodPanSouSaveNotice { .init(message: FL("QuarkFS 读不到登录信息。请在 QuarkFS 里检查登录状态后再试。")) }

    static var playerWasClosed: VodPanSouSaveNotice { .init(message: FL("播放器窗口已经关闭，没法再向你确认，没有存。请再点一次“转存…”。")) }

    static func noSpace(required: Int64?, free: Int64?, size: (Int64) -> String) -> VodPanSouSaveNotice {
        guard let required, let free else { return .init(message: FL("网盘空间不够，没有存。")) }
        return .init(message: FL("网盘空间不够：至少需要 \(verbatim: size(required))，还剩 \(verbatim: size(free))。没有存。"))
    }

    /// Why QuarkFS will not save a share it was only asked about. It may name a reason of a later version.
    static func notSaveable(_ reason: String?) -> VodPanSouSaveNotice { text(reason.flatMap(QuarkFSSaveRefusal.Share.init)) }

    private static func verdict(_ refusal: QuarkFSSaveRefusal, _ moment: VodPanSouSaveMoment, size: (Int64) -> String) -> VodPanSouSaveVerdict {
        switch refusal {
        case .passcodeRequired: .askPasscode(wrong: false)
        case .passcodeWrong: .askPasscode(wrong: true)
        case .invalidRequest: .stop(.init(message: FL("QuarkFS 没有接受这次请求，没有存。请把 QuarkFS 和 Flayer 都更新到最新版再试。"), remedies: [.handOff]))
        case .notSignedIn: .stop(signedOut)
        case .accountChanged: .stop(.init(message: FL("QuarkFS 登录的账号变了，没有存。请再点一次“转存…”，重新选文件夹。")))
        case .linkInvalid: .stop(expired)
        case .noSpace(let required, let free): .stop(noSpace(required: required, free: free, size: size))
        case .destinationMissing(let reason): .stop(.init(message: text(reason), remedies: [.changeFolder]))
        case .shareNotSaveable(let reason): .stop(text(reason))
        case .rateLimited: .stop(tooMany)
        case .busy: .stop(.init(message: FL("QuarkFS 正在忙别的，没有存。过一会儿再试。")))
        case .unknownCause(let reason, _, _): .stop(text(reason, moment))
        }
    }

    private static var expired: VodPanSouSaveNotice { .init(message: FL("这个分享已经失效，没有存。")) }
    private static var tooMany: VodPanSouSaveNotice { .init(message: FL("请求太多了，没有存。过一会儿再试。")) }
    private static var unclearNames: VodPanSouSaveNotice {
        .init(message: FL("没能查清这个文件夹里有没有同名文件，没有存。请换一个文件夹。"), remedies: [.changeFolder])
    }
    private static var noReason: VodPanSouSaveNotice {
        .init(message: FL("没有存，原因不明。请到 QuarkFS 里检查登录状态，或过一会儿再试。"), remedies: [.handOff])
    }

    private static func text(_ reason: QuarkFSSaveRefusal.Destination?) -> String {
        switch reason {
        case .notFound, .idMismatch, nil: FL("原来的文件夹不见了，没有存。请重新选一个。")
        case .ambiguousName: FL("网盘里有两个同名的文件夹，分不清是哪一个，没有存。请换一个。")
        case .notResolvedWithinLimits: FL("文件夹里的内容太多，没能找到要存的位置，没有存。请换一个。")
        }
    }

    private static func text(_ reason: QuarkFSSaveRefusal.Share?) -> VodPanSouSaveNotice {
        switch reason {
        case .tooManyTopLevelItems: .init(message: FL("这个分享最外层超过 100 项，这里存不了。请到夸克里处理。"), remedies: [.handOff])
        case .empty: .init(message: FL("这个分享是空的，没有存。"), remedies: [.handOff])
        case .own: .init(message: FL("这是你自己的分享，不用转存。请到夸克里查看。"), remedies: [.handOff])
        case .nameConflict:
            .init(message: FL("已经有同名的内容，没有存。可以换一个文件夹再试；如果还不行，请到夸克里处理。"), remedies: [.changeFolder, .handOff])
        case .changedSinceInspection: .init(message: FL("分享的内容刚刚变了，没有存。请到夸克里看看再决定。"), remedies: [.handOff])
        case .collisionCheckIncomplete: unclearNames
        case nil: .init(message: FL("这个分享在这里存不了。请到夸克里处理。"), remedies: [.handOff])
        }
    }

    private static func text(_ reason: QuarkFSSaveRefusal.Unknown?, _ moment: VodPanSouSaveMoment) -> VodPanSouSaveNotice {
        switch reason {
        case .identityUnavailable, .credentialUnavailable: signInUnreadable
        case .timeout: .init(message: FL("夸克没有及时回答，没有存。过一会儿再试。"))
        case .journalCorrupt: .init(message: FL("QuarkFS 暂停了转存，没有存。请到 QuarkFS 的“组件与账号”里看原因。"))
        case .collisionCheckIncomplete: unclearNames
        case nil:
            switch moment {
            // An expired link was never seen to be named as one.
            case .looking: .init(message: FL("这个分享打不开，没有存。可能已经过期，也可能是网络问题。"), remedies: [.handOff])
            case .saving: noReason
            }
        }
    }

    /// Flayer's own answers. All but `writeOutcomeUnknown` come before anything was sent.
    private static func verdict(_ error: VodPanSouError) -> VodPanSouSaveVerdict {
        switch error {
        case .writeOutcomeUnknown: .stop(uncertain)
        case .confirmationRequired: .confirmAgain
        case .linkLocked: .askPasscode(wrong: false)
        case .invalidLink: .stop(expired)
        case .staleSession, .invalidEndpoint:
            .stop(.init(message: FL("搜索结果已经过期，没有存。请重新搜索后再试。"), remedies: [.searchAgain]))
        case .disabled: .stop(.init(message: FL("“网盘资源”已经关闭，没有存。")))
        case .rateLimited: .stop(tooMany)
        case .noSpace: .stop(noSpace(required: nil, free: nil, size: { _ in "" }))
        case .invalidInput, .invalidResponse, .responseTooLarge, .redirectRefused, .credentialUnavailable, .unauthenticated, .forbidden, .network,
             .timeout, .server, .unsupportedWrite, .invalidDestination: .stop(noReason)
        }
    }

    // MARK: Choosing a folder

    /// `creating` is true for the answer to 新建, false for the answer to a look into a folder.
    static func folderVerdict(_ error: any Error, creating: Bool, size: (Int64) -> String) -> VodPanSouFolderVerdict {
        let failed = creating ? FL("没有新建成功，请再试一次。") : FL("没能读到文件夹，请再试一次。")
        guard let error = error as? QuarkFSSaveError else { return .stay(creating ? unsureFolder : failed, unsure: creating) }
        switch error {
        case .unavailable(let obstacle): return .close(.init(message: text(obstacle), remedies: [.handOff]))
        case .notSent: return .stay(failed, unsure: false)
        case .noAnswer, .outcomeUnknown: return .stay(creating ? unsureFolder : failed, unsure: creating)
        case .refused(let refusal):
            switch refusal {
            case .notSignedIn, .accountChanged, .unknownCause(.identityUnavailable, _, _), .unknownCause(.credentialUnavailable, _, _):
                guard case .stop(let notice) = verdict(refusal, .looking, size: size) else { return .stay(failed, unsure: false) }
                return .close(notice)
            case .destinationMissing(.ambiguousName) where creating:
                return .stay(FL("网盘里已经有两个这样的同名文件夹，不能新建。请换个名字。"), unsure: false)
            case .destinationMissing: return .backToTop(FL("这个文件夹不见了，已回到最上层。"))
            case .invalidRequest(field: "name") where creating: return .stay(FL("已经有一个同名的文件，不能新建。请换个名字。"), unsure: false)
            case .noSpace where creating: return .stay(FL("网盘空间不够，没有新建。"), unsure: false)
            case .rateLimited where creating: return .stay(FL("请求太多了，没有新建。过一会儿再试。"), unsure: false)
            case .busy where creating: return .stay(FL("QuarkFS 正在忙别的，没有新建。过一会儿再试。"), unsure: false)
            case .unknownCause(.journalCorrupt, _, _) where creating:
                return .stay(FL("QuarkFS 暂停了写入，没有新建。请到 QuarkFS 的“组件与账号”里看原因。"), unsure: false)
            case .unknownCause(.collisionCheckIncomplete, _, _) where creating, .shareNotSaveable(.collisionCheckIncomplete) where creating:
                return .stay(FL("没能查清这里有没有同名的文件夹，没有新建。请换个名字，或到夸克里新建。"), unsure: false)
            case .invalidRequest, .linkInvalid, .passcodeRequired, .passcodeWrong, .noSpace, .shareNotSaveable, .rateLimited, .busy, .unknownCause:
                return .stay(failed, unsure: false)
            }
        }
    }
    private static var unsureFolder: String { FL("无法确认是否已经新建。请重新载入，看看有没有这个文件夹。") }

    // MARK: The confirmation

    static var wasUncertain: String { FL("上次转存这个分享时没能确认结果，可能已经存好了。请先到网盘里看看，再决定要不要存。") }
    static func wasSaved(to folder: String) -> String { FL("这个分享刚才已经存到“\(verbatim: folder)”了。") }
    static var tookTooLong: String { FL("刚才停留得有点久，已经重新查过，请再确认一次。") }
    static var connectionIsOff: String { FL("QuarkFS 的连接还没启动。现在可以转存，但要先在 QuarkFS 的“连接概览”里启动连接，才能播放。") }
    static var spaceIsUnknown: String { FL("无法判断剩余空间够不够。") }
    static var savesAll: String { FL("会保存整个分享。存好后直接播放；有多个视频时先放第一个。") }
    static var savesAllForNow: String { FL("会保存整个分享。") }
    static var savesAllWithoutPlaying: String { FL("会保存整个分享。文件太多，存好后请自己选要播放的视频。") }
    static var closesCurrent: String { FL("开始播放时，会关闭现在打开的视频。") }

    // MARK: Afterwards

    static func saved(to folder: String) -> String { FL("已转存到“\(verbatim: folder)”。") }
    static var savedInPart: String { FL("已转存。文件太多，这里只列出一部分。") }
    static var savedWithoutVideo: String { FL("已转存，但里面没有能播放的视频。") }
    static var savedWithoutFullList: String { FL("已转存。文件太多，没能列全，请到网盘里看。") }
    static var savedWithoutFiles: String { FL("已转存，但没找到文件，请到网盘里看。") }
    static func skipped(_ count: Int) -> String { FL("有 \(count) 个文件的名字无法识别，没有列出来。") }

    static var opening: String { FL("已转存，正在打开…") }
    static var notThereYet: String { FL("已转存，但文件还没出现在 QuarkFS 里。过一会儿再点“播放”。") }
    static var keptByAnotherReader: String { FL("已转存，但文件还没出现。可能有别的窗口或播放器正开着网盘里的视频，关掉它再点“播放”。") }
    static var notPlayableYet: String { FL("已转存，但文件还不能播放。过一会儿再点“播放”。") }
    static var connectionNeeded: String { FL("已转存。请打开 QuarkFS，在“连接概览”里确认连接已启动，再点“播放”。") }

    // MARK: When the page is gone

    static var savedElsewhere: String { FL("已转存到夸克网盘") }
    static var stoppedElsewhere: String { FL("没有转存，回到结果页可以看原因") }

    // MARK: The passcode

    static var passcodeTitle: String { FL("输入提取码") }
    static var passcodeMessage: String { FL("这个分享需要提取码。退出 Flayer 后就不再保留，不会存到电脑上。") }
    static var passcodeWrong: String { FL("提取码不对，请重新输入。") }
    static var passcodeProblem: String { FL("提取码不能有空格，也不能太长。") }
}
