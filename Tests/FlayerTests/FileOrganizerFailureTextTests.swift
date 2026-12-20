import Foundation
import Testing
@testable import Flayer

@Suite("File organizer failure texts")
struct FileOrganizerFailureTextTests {
    private typealias Failure = LocalFileOrganizer.Failure

    private var all: [Failure] {
        [.unauthorized, .unsafeRoot, .unsafePath, .notFound, .notWritable, .unsupportedFilesystem, .notRegularFile, .destinationExists, .ambiguousPlan,
         .changed, .untrustedStorage, .invalidConfirmation, .expired, .tooManyPlans, .wrongState, .journalInvalid, .recoveryRequired(UUID()),
         .indexPending(UUID()), .indexConflict, .io(5)]
    }

    @Test func everyFailureHasAChineseTextThatNamesNoPathAndNoCase() {
        #expect(all.count == 20)
        FlayerL10n.$override.withValue(.zhHans) {
            for failure in all {
                for context in [FileOrganizerRules.Context.check, .preview, .execute, .undo] {
                    let text = FileOrganizerRules.message(for: failure, context: context)
                    #expect(!text.isEmpty, "\(failure)")
                    #expect(!text.contains("/Users") && !text.contains("/Volumes"), "\(failure): \(text)")
                    let caseName = String(describing: failure).split(separator: "(").first.map(String.init) ?? ""
                    #expect(!caseName.isEmpty)
                    #expect(!text.localizedCaseInsensitiveContains(caseName), "\(failure): \(text)")
                    #expect(text.range(of: "[a-z]{2,}[A-Z]", options: .regularExpression) == nil, "\(failure): no camelCase identifier in \(text)")
                    #expect(text.unicodeScalars.contains { $0.value >= 0x4E00 }, "\(failure): \(text)")
                }
            }
        }
    }

    @Test func changedReadsDifferentlyWhenTakingARunBackThanWhenRunningIt() {
        FlayerL10n.$override.withValue(.zhHans) {
            let undo = FileOrganizerRules.message(for: Failure.changed, context: .undo)
            #expect(undo == "有文件在整理后被改动或移走，无法整批撤回。没有改动任何文件。")
            for context in [FileOrganizerRules.Context.check, .preview, .execute] {
                #expect(FileOrganizerRules.message(for: Failure.changed, context: context) == "文件在预览后被改动了。为安全起见已停止，没有改动任何文件。")
            }
        }
    }

    @Test func anIOErrorNamesItsCode() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FileOrganizerRules.message(for: Failure.io(5), context: .execute) == "读写文件时出错（错误代码 5）。")
        }
    }

    @Test func theRecoveryRefusalsSendThePersonToTheRecords() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FileOrganizerRules.message(for: Failure.recoveryRequired(UUID()), context: .execute) == "整理在中途停止了。请在“整理记录”里点“继续处理”。")
            #expect(FileOrganizerRules.message(for: Failure.indexPending(UUID()), context: .execute) == "文件已整理好，但记录还没更新。请在“整理记录”里点“继续处理”。")
        }
    }

    @Test func otherErrorsUseTheirDescriptionOrTheCommonSentence() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FileOrganizerRules.message(for: LibraryCatalogError.rootUnavailable as Error, context: .check) == LibraryCatalogError.rootUnavailable.errorDescription)
            struct Plain: Error {}
            #expect(FileOrganizerRules.message(for: Plain(), context: .check) == "无法读取这个文件夹")
        }
    }

    @Test func everyTextIsTranslatedIntoTheLatinAndHangulLanguages() {
        for language in [FlayerL10n.Language.en, .ko, .es, .fr, .de, .ptBR, .ru] {
            FlayerL10n.$override.withValue(language) {
                for failure in all {
                    let text = FileOrganizerRules.message(for: failure, context: .execute)
                    #expect(!text.replacingOccurrences(of: "Flayer", with: "").unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }, "\(language) \(failure): \(text)")
                }
            }
        }
    }
}
