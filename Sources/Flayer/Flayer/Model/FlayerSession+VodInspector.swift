import Foundation

extension FlayerSession {
    /// A selection belongs to the playing title. The backend alone changes it; a failed command must leave the menu as it was.
    func selectVodAnime4K(_ chain: PictureEffectAnimeChain?) {
        do {
            guard (attachedPreferences ?? .shared).value.allowsVod(.anime4K) else { throw VodPlayerError.disabled }
            guard let url = controller.originalSource?.url else { throw VodPlayerError.notVodPlayback }
            try vodPlayback.selectAnime4K(chain, for: url)
            ui.vodPlayback.revision &+= 1
            let message = chain.map { FL("本部影视改用 \($0.title)") } ?? FL("本部影视跟随全局画面效果")
            ui.showOSD(message, symbol: "sparkles.tv")
        } catch let error as VodPlayerError {
            ui.showOSD(VodPlayerErrorText.message(error, context: .playback), symbol: "exclamationmark.triangle")
        } catch {
            ui.showOSD(FL("操作没有完成。"), symbol: "exclamationmark.triangle")
        }
    }

    /// Only the current series; this does not change the user's preference or the tracks already playing.
    func forgetSeriesTrackChoices() {
        guard (attachedPreferences ?? .shared).value.allowsLocal(.seriesTracks),
              controller.configuration.persistHistory, controller.isSeriesTrackMemoryActive else { return }
        let removed = controller.forgetCurrentSeriesTracks()
        ui.showOSD(removed ? FL("已忘记本剧的选择") : FL("本剧没有记住的选择"), symbol: "captions.bubble")
    }
}
