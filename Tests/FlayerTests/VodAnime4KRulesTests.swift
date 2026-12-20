import Testing
@testable import Flayer

struct VodAnime4KRulesTests {
    private func make(isVod: Bool = true, supported: Bool = true, mode: PictureEffectMode = .smart,
                      selected: PictureEffectAnimeChain? = .c) -> VodAnime4KRowData {
        FlayerL10n.$override.withValue(.zhHans) {
            VodAnime4KRules.data(isVod: isVod, supportsShaders: supported, globalMode: mode, selected: selected)
        }
    }

    @Test func unrelatedItemDoesNotInheritThePreviousChoice() {
        let row = make(isVod: false)
        #expect(!row.enabled && !row.chainsEnabled)
        #expect(row.selected == nil && row.title == "跟随全局")
        #expect(row.note == "播放影视时可用。")
    }

    @Test func unsupportedEngineDisablesTheWholeRow() {
        let row = make(supported: false)
        #expect(!row.enabled && !row.chainsEnabled)
        #expect(row.note == "只对正在播放的这部影视生效，不改变全局设置。")
    }

    @Test func blockedModesStillAllowFollowingTheGlobalChoice() {
        for mode in [PictureEffectMode.off, .custom] {
            let row = make(mode: mode)
            #expect(row.enabled && !row.chainsEnabled)
            #expect(row.selected == .c)
            #expect(row.note == "全局画面效果为“关闭”或“自定义”时，不能单独选择。")
        }
    }

    @Test func selectionIsShownWithoutChangingTheGlobalMode() {
        let global = make(selected: nil)
        #expect(global.enabled && global.chainsEnabled && global.title == "跟随全局")
        for chain in PictureEffectAnimeChain.allCases {
            let row = make(selected: chain)
            let expectedTitle = FlayerL10n.$override.withValue(.zhHans) { chain.title }
            #expect(row.enabled && row.chainsEnabled)
            #expect(row.selected == chain && row.title == expectedTitle)
        }
    }
}
