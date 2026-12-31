import SwiftUI

/// Every kind of wide tile beside the others. See the note of the surface `design-tiles`.
struct FlayerTileGallery: View {
    static let size = CGSize(width: 1264, height: 1480)

    private typealias Art = FlayerRenderTileArt
    private let posters: [String]
    private let still: String
    private let cover: String
    private let upright: String

    private static let names = ["雾港的回声", "时轨之门", "星环战记", "晴空物语", "红砂", "霓虹渡口"] // l10n-ignore

    init(folder: URL) {
        posters = zip(Art.Film.allCases, Self.names).map { film, name in Art.write(Art.poster(film, title: name), to: folder.appendingPathComponent("poster-\(film.rawValue).jpg")).path }
        still = Art.write(Art.still(.lighthouse), to: folder.appendingPathComponent("still.jpg")).path
        cover = Art.write(Art.cover(.city, size: CGSize(width: 640, height: 360)), to: folder.appendingPathComponent("cover.jpg")).path
        upright = Art.write(Art.cover(.train, size: CGSize(width: 360, height: 640)), to: folder.appendingPathComponent("upright.jpg")).path
    }

    private func tile(_ name: String, _ caption: String, _ wanted: RoomTilePicture<DriveGeneratedTile>.Wanted, width: CGFloat, progress: Double? = nil, finished: Bool = false,
                      size: FlayerPosterTileSize = .feature) -> some View {
        FlayerPosterTile(title: name, caption: caption, progress: progress, isFinished: finished, aspect: 16 / 9,
                         pictureContent: AnyView(RoomTilePicture(wanted: wanted, name: name)), size: size) {}
            .frame(width: width)
    }

    private func room(_ hex: UInt32, _ name: String, _ caption: String?, platform: String, number: String?, cover: String? = nil, width: CGFloat, lines: Int = 1) -> some View {
        let wanted: RoomTilePicture<LiveRoomBlank>.Wanted = cover.map { .art(.cover(path: $0, modified: Date(timeIntervalSince1970: 0), width: RoomTileArt.Width.tile)) } ?? .none
        return FlayerPosterTile(title: name, caption: caption, aspect: 16 / 9, pictureContent: AnyView(RoomTilePicture(wanted: wanted, seed: platform) { LiveRoomBlank(platform: platform, number: number, brandHex: hex) }),
                                size: .feature, captionLineLimit: lines, footnote: platform + " · 昨天", footnoteDot: hex) {} // l10n-ignore
            .frame(width: width)
    }

    private func poster(_ index: Int) -> RoomTilePicture<DriveGeneratedTile>.Wanted { .art(.poster(path: posters[index], width: RoomTileArt.Width.tile)) }
    private func collage(_ range: Range<Int>) -> RoomTilePicture<DriveGeneratedTile>.Wanted { .art(.collage(paths: Array(posters[range]), width: RoomTileArt.Width.tile)) }

    private func row<V: View>(_ gap: CGFloat = 18, @ViewBuilder _ content: () -> V) -> some View { HStack(alignment: .top, spacing: gap, content: content) }

    var body: some View {
        let names = Self.names
        ZStack(alignment: .topLeading) {
            if let ground = FlayerRoomGalleryPicture.ground(Self.size) { Image(decorative: ground.soft, scale: 1).resizable().frame(width: Self.size.width, height: Self.size.height) }
            VStack(alignment: .leading, spacing: FlayerSpace.xxl) {
                row {
                    tile(names[0], "剩余 38 分钟", .art(.still(path: still, width: RoomTileArt.Width.tile)), width: 280, progress: 0.6) // l10n-ignore
                    tile(names[1], "第 2 季 · 第 5 集 · 剩余 12 分钟", poster(1), width: 280, progress: 0.3) // l10n-ignore
                    tile(names[3], "已看完", poster(3), width: 280, finished: true) // l10n-ignore
                    tile("北纬线", "剩余 12 分钟", .none, width: 280, progress: 0.8) // l10n-ignore
                }
                row {
                    tile(names[4], "2021", poster(4), width: 280).environment(\.flayerHoverOverride, true)
                    tile("周末片单", "4 个视频", collage(1..<4), width: 280) // l10n-ignore
                    tile("旅行录像", "2 个视频", collage(3..<5), width: 280) // l10n-ignore
                    tile("山", "文件夹", .none, width: 280) // l10n-ignore
                }
                row(14) {
                    tile(names[5], "2019", poster(5), width: 188, size: .wall)
                    tile(names[2], "2020", poster(2), width: 188, size: .wall)
                    tile("小镇", "文件夹", .none, width: 188, size: .wall) // l10n-ignore
                    tile("Documents", "Folder", .none, width: 188, size: .wall)
                    tile("2024", "Folder", .none, width: 188, size: .wall)
                    tile("正在读取", "文件夹", .waiting, width: 188, size: .wall) // l10n-ignore
                }
                row {
                    room(0x00A1D6, "老街机厅", "通宵打通旧作，今晚一定通关", platform: "哔哩哔哩直播", number: "21452505", cover: cover, width: 280) // l10n-ignore
                    room(0xFE2C55, "阿港出海", "早晨的渔港", platform: "抖音直播", number: "80017709309", cover: upright, width: 280) // l10n-ignore
                    room(0xFFAE00, "星环放映室", nil, platform: "虎牙", number: "660000", width: 280) // l10n-ignore
                    room(0x9146FF, "Harbor Cam", nil, platform: "Twitch", number: nil, width: 280)
                }
                row {
                    tile(names[0], "剩余 38 分钟", poster(0), width: 280, progress: 0.6) // l10n-ignore
                    tile("周末片单", "4 个视频", collage(0..<3), width: 280) // l10n-ignore
                    tile("一日", "文件夹", .none, width: 280) // l10n-ignore
                    room(0x00A1D6, "房间 21452505", nil, platform: "哔哩哔哩直播", number: "21452505", width: 280) // l10n-ignore
                }
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(increaseContrast: true))
                row {
                    tile(names[1], "剩余 12 分钟", poster(1), width: 280, progress: 0.3) // l10n-ignore
                    tile("北纬线", "剩余 12 分钟", .none, width: 280) // l10n-ignore
                    room(0xFF5D00, "深夜电台", "一首歌，一个故事，讲到天亮为止，欢迎点歌", platform: "斗鱼", number: "60937", width: 280, lines: 2) // l10n-ignore
                    room(0x252525, "Quiet Room", "Short", platform: "Niconico Live", number: "lv1001", width: 280, lines: 2)
                }
                .environment(\.flayerTextScale, 1.5)
            }
            .padding(FlayerSpace.xxl)
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .clipped()
        .flayerFamilyRoot(.room)
    }
}
