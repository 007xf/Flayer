import CoreGraphics

extension FlayerMetrics {
    /// Below this content width the page header takes its narrow form.
    static let cinemaNarrowBreakpoint: CGFloat = 720
    static let cinemaSearchFieldWidth: CGFloat = 240
    /// The poster of the detail card (the same value as the 影视 detail's, named apart so that neither feature depends on the other).
    static let cinemaDetailPosterWidth: CGFloat = 184
    static let cinemaSourcesDialogWidth: CGFloat = 560
    static let cinemaSourcesListMinHeight: CGFloat = 240
    static let cinemaSourcesListMaxHeight: CGFloat = 360
    static let cinemaSkeletonShelfCount = 2
    static let cinemaSkeletonTileCount = 6
    static let cinemaEmptyAreaMinHeight: CGFloat = 300
}
