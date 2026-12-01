import Foundation
import Testing
@testable import Flayer

struct CLIParserTests {
    @Test(arguments: [
        ["-AppleLanguages", "(en)"],
        ["-AppleLocale", "en_US"],
        ["-AppleTextDirection", "YES"],
        ["-ApplePersistenceIgnoreState", "YES"],
        ["-NSRequiresAquaSystemAppearance", "NO"],
        ["-nsExampleSetting", "help"]
    ])
    func cocoaPairsDoNotCreateOpenItems(_ pair: [String]) {
        let directory = "/fixture/forwarded"
        let movie = URL(fileURLWithPath: directory + "/sample.mkv")
        for arguments in [pair + ["sample.mkv"], ["sample.mkv"] + pair] {
            let options = CLIParser.parse(arguments: arguments, currentDirectory: directory)
            #expect(options.files.map(\.url) == [movie])
            #expect(options.directItems == [movie])
            #expect(options.playlistFiles.isEmpty)
            #expect(!CLIParser.requestedHelp(in: arguments))
        }
        let onlyCocoa = CLIParser.parse(arguments: pair)
        #expect(onlyCocoa.files.isEmpty)
        #expect(onlyCocoa.directItems.isEmpty)
        #expect(!onlyCocoa.hasLaunchActions)
    }

    @Test(arguments: ["-psn_0_123", "-AppleLocale=en_US", "-unknown"])
    func singleIgnoredTokensPreserveTheFollowingFile(_ token: String) {
        let movie = URL(fileURLWithPath: "/fixture/sample.mkv")
        let options = CLIParser.parse(arguments: [token, movie.path])
        #expect(options.files.map(\.url) == [movie])
        #expect(options.directItems == [movie])
    }

    @Test func missingCocoaValuesPreserveFlayerSwitchesAndFiles() {
        let movie = URL(fileURLWithPath: "/fixture/sample.mkv")
        let arguments = ["-NSFlag", "/volume=40", "-AppleFlag", "--add", "-NSFlag", "config=Fixture", movie.path,
                         "-NSTrailingFlag"]
        let options = CLIParser.parse(arguments: arguments)
        #expect(options.files.map(\.url) == [movie])
        #expect(options.directItems == [movie])
        #expect(options.volume == 0.4)
        #expect(options.add)
        #expect(options.configName == "Fixture")
        #expect(CLIParser.requestedHelp(in: ["-NSFlag", "/help"]))
    }

    @Test func endOfOptionsMakesCocoaKeysAndFlayerSwitchesPositional() {
        let directory = "/fixture/forwarded"
        let arguments = ["-AppleLocale", "en_US", "-NSFlag", "--", "-AppleLanguages", "(en)",
                         "--help", "/add", "config=Fixture"]
        let options = CLIParser.parse(arguments: arguments, currentDirectory: directory)
        let paths = [directory + "/-AppleLanguages", directory + "/(en)", directory + "/--help", "/add",
                     directory + "/config=Fixture"]
        #expect(options.files.map(\.url.path) == paths)
        #expect(options.directItems.map(\.path) == paths)
        #expect(!options.add)
        #expect(options.configName == nil)
        #expect(!CLIParser.requestedHelp(in: arguments))
    }
}
