import AppKit
import Testing
@testable import Flayer

@MainActor
@Suite("T5 follow surfaces and translations")
struct VodFollowStringsTests {
    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func everyVisibleKeyHasARealTableEntry(_ language: FlayerL10n.Language) throws {
        let root = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer")
        let url = root.appendingPathComponent("Resources/Localization/\(language.rawValue).json")
        let raw = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let table = try #require(raw["strings"] as? [String: String])
        var keys = Set<String>()
        for path in ["Vod/VodFollowListView.swift", "Vod/VodUpcomingDialog.swift",
                     "Creators/CreatorFollowView.swift", "Creators/CreatorFeedDialogs.swift"] {
            let url = root.appendingPathComponent("Flayer/Features/" + path)
            let text = try String(contentsOf: url, encoding: .utf8)
            for literal in SwiftLiteralScanner.literals(in: text)
            where literal.wrappedInFL && FlayerLocalizationTests.hasCJK(literal.key) {
                keys.insert(literal.context.map { literal.key + "|" + $0 } ?? literal.key)
            }
        }
        #expect(keys.count >= 164)
        #expect(keys.contains("删除|creator"))
        #expect(keys.contains("删除|feed"))
        #expect(!keys.contains("删除"))
        for key in keys.sorted() {
            let value = try #require(table[key], "\(language.rawValue) \(key)")
            #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value),
                    "\(language.rawValue) \(key): \(value)")
        }
    }

    @Test(arguments: FlayerL10n.Language.allCases)
    func followReferencesUseTheExistingPageLabels(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let settingsPath = [FL("设置"), FL("影视"), FL("追更")].joined(separator: " › ")
            #expect(VodFollowListRules.footer(hours: 1).contains(settingsPath))
            #expect(VodFollowListRules.footer(hours: 6).contains(settingsPath))
            #expect(FL("源里出现第 1 集时，会在首页和“追更”里提醒你。").contains(FL("追更")))
            #expect(FL("在影视详情里点“追更”。有新一集时，这里和首页都会显示。").contains(FL("追更", context: "按钮")))
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func releasedEpisodeTextLabelsTheIDsNotTheQuantity(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            for episodes in [[3], [8, 9]] {
                let release = VodFollowEvent(id: UUID(), subscriptionID: UUID(), kind: .episodesAdded,
                                             episodes: episodes, upgrade: nil, createdAt: VodFollowSamples.date)
                let label = language == .de ? "Jetzt verfügbar · Folge " : "Доступно · серия № "
                #expect(VodFollowListRules.eventText(release) == label + VodFollowListRules.episodeList(episodes, limit: 3))
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func eachSurfaceLaysOutWithoutConstructingStores(_ language: FlayerL10n.Language) throws {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("flayer-render-follow-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    var options = FlayerRenderOptions()
                    options.language = language
                    let names = FlayerRenderExpected.vodFollow
                    #expect(Set(names).count == 20)
                    #expect(Set(FlayerRenderSurfaces.vodFollow.map(\.name)) == Set(names))
                    try FlayerL10n.$override.withValue(language) {
                        for name in names {
                            let surface = try #require(FlayerRenderSurfaces.vodFollow.first { $0.name == name })
                            let env = FlayerRenderEnv(fixture: fixture, options: options, appearance: .light,
                                                      frame: nil, size: surface.size)
                            let built = try surface.build(env)
                            let size = built.size ?? surface.size
                            #expect(size.width > 0 && size.height > 0, "\(name)")
                            built.view.frame = NSRect(origin: .zero, size: size)
                            built.view.layoutSubtreeIfNeeded()
                            #expect(!fixture.session.hasVodLoaded, "\(name)")
                            #expect(!fixture.session.hasCinemaLoaded, "\(name)")
                            #expect(fixture.session.offlineIfLoaded == nil, "\(name)")
                        }
                    }
                }
            }
        }
    }
}
