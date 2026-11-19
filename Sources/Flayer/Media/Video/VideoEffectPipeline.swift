//
//  VideoEffectPipeline.swift
//  Flayer
//
//  Port of the classic video post-processing chain (brightness / contrast /
//  saturation / hue / gamma / levels / ProcAmp / sharpen / denoise / night
//  vision) plus the classic effect catalog on top of AVFoundation.
//
//  Implementation strategy
//  -----------------------
//  * Standard VideoSettings controls are applied with Core Image filters inside
//    AVVideoComposition(asset:applyingCIFiltersWithHandler:). They are cheap,
//    GPU resident and need no Metal round-trip.
//  * Advanced classic effect ports are applied through MetalEffectLibrary's CIImage
//    bridge (MetalEffectFilter) in the same composition handler. They are
//    runtime-compiled MSL and are listed in Resources/Shaders/shader_manifest.json.
//  * Rotation, horizontal/vertical flip and aspect-ratio overrides are done with
//    CIImage affine transforms inside the handler.
//
//  AVFoundation contract notes (verified against the macOS 14+ SDK header):
//  * For videoCompositionWithAsset:applyingCIFiltersWithHandler: the provided
//    sourceImage already has the video track's preferredTransform applied, and
//    the composition renderSize already encompasses that transform. We therefore
//    never re-apply preferredTransform here.
//  * That composition's renderSize is private/immutable. Rotating 90/270 or
//    forcing a different display aspect therefore happens *inside* the source
//    display canvas: content is transformed and letterboxed/pillarboxed, and the
//    output frame keeps the source display size. A true swapped output size
//    needs a custom AVVideoCompositing (documented limitation in REPORT.md).
//
//  Contract with AppState (Lead-owned):
//    effects.apply(to: item, settings: settings.settings.video)
//    effects.apply(to: item)
//    effects.makeVideoComposition(for: asset, settings: settings.settings.video)
//  The older ARCHITECTURE.md sketch (init(settings: SettingsStore),
//  VideoEffectSettings) was superseded by the Lead's wiring contract; the
//  settings-based initialisers below cover both call styles.
//

import Foundation
import AVFoundation
import CoreImage
import CoreGraphics
import Combine
import Metal

// MARK: - Errors

public enum VideoEffectError: LocalizedError, Equatable {
    case metalUnavailable
    case noVideoTrack
    case compositionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            return "Metal effects are unavailable on this Mac"
        case .noVideoTrack:
            return "The asset has no video track"
        case let .compositionFailed(message):
            return "Video composition failed: \(message)"
        }
    }
}

// MARK: - Pipeline

/// Applies VideoSettings (standard procamp controls, sharpen, denoise, levels,
/// night vision, rotation/flip/aspect) and selected classic effects to an
/// AVPlayerItem through AVVideoComposition and Core Image.
@MainActor
public final class VideoEffectPipeline: ObservableObject {
    // MARK: Active Metal effects

    /// One enabled classic-derived Metal effect in the render order.
    public struct ActiveEffect: Identifiable, Hashable, @unchecked Sendable {
        public let effectID: String
        public var configuration: MetalEffectConfiguration
        public var isEnabled: Bool

        public var id: String { effectID }

        public init(effectID: String,
                    configuration: MetalEffectConfiguration = MetalEffectConfiguration(),
                    isEnabled: Bool = true) {
            self.effectID = effectID
            self.configuration = configuration
            self.isEnabled = isEnabled
        }

        public init(effect: MetalEffect, configuration: MetalEffectConfiguration? = nil, isEnabled: Bool = true) {
            self.effectID = effect.id
            self.configuration = configuration ?? MetalEffectConfiguration(defaultsFor: effect)
            self.isEnabled = isEnabled
        }
    }

    // MARK: Published state

    /// Standard video settings (mirrors VideoSettings in Core/Settings.swift).
    @Published public var settings: VideoSettings
    /// Ordered list of the classic Metal effects applied after the standard chain.
    @Published public var activeEffects: [ActiveEffect] = []
    /// Last composition error, surfaced to the UI/OSD.
    @Published public private(set) var lastError: String?

    /// Metal library used for the classic effect catalog. Nil on machines without Metal;
    /// the standard Core Image chain still works in that case.
    public let metalLibrary: MetalEffectLibrary?

    /// All classic effect ports available for activation.
    public var availableEffects: [MetalEffect] { MetalEffectLibrary.builtins }

    // MARK: Init

    public init() {
        self.settings = VideoSettings()
        self.metalLibrary = MetalEffectLibrary.shared
    }

    public init(settings: VideoSettings) {
        self.settings = settings
        self.metalLibrary = MetalEffectLibrary.shared
    }

    public init(settings: VideoSettings, metalLibrary: MetalEffectLibrary?) {
        self.settings = settings
        self.metalLibrary = metalLibrary
    }

    // MARK: Public API (Lead contract)

    /// Installs (or clears) the video composition on an AVPlayerItem. Nil-safe:
    /// calling this with no item is a no-op, which keeps the settings observer in
    /// AppState simple.
    public func apply(to item: AVPlayerItem?, settings: VideoSettings) {
        apply(to: item, settings: settings, hdr: HDRMetadata(), stereoHint: "")
    }

    /// Installs the composition with HDR/3D signalling recovered from the media.
    public func apply(to item: AVPlayerItem?, settings: VideoSettings,
                      hdr: HDRMetadata, stereoHint: String) {
        guard let item else { return }
        self.settings = settings
        item.videoComposition = makeVideoComposition(for: item.asset, settings: settings,
                                                     hdr: hdr, stereoHint: stereoHint)
    }

    /// Installs the composition built from the current published settings.
    public func apply(to item: AVPlayerItem?) {
        apply(to: item, settings: settings)
    }

    /// Builds an AVVideoComposition for the asset, or nil when the configuration
    /// is neutral (no work for AVFoundation to do).
    public func makeVideoComposition(for asset: AVAsset, settings: VideoSettings) -> AVVideoComposition? {
        makeVideoComposition(for: asset, settings: settings, hdr: HDRMetadata(), stereoHint: "")
    }

    /// Builds the composition including HDR tone mapping and stereoscopic/VR handling.
    public func makeVideoComposition(for asset: AVAsset, settings: VideoSettings,
                                     hdr: HDRMetadata, stereoHint: String) -> AVVideoComposition? {
        let effects = activeEffects.filter { $0.isEnabled }
        let threeD = Self.resolveThreeD(settings: settings, stereoHint: stereoHint)
        let neutral = Self.isNeutral(settings: settings, activeEffects: effects, hdr: hdr) && threeD == nil
        guard !neutral else { return nil }
        guard let track = asset.tracks(withMediaType: .video).first else {
            Log.media.debug("VideoEffectPipeline: asset has no video track, skipping composition")
            return nil
        }
        _ = track
        let toneMap = HDRToneMapper.shouldToneMap(mode: settings.hdrMode, hdr: hdr)
        let cubeData = toneMap ? HDRToneMapper.makeCubeData(hdr: hdr, targetNits: settings.hdrTargetNits) : nil
        let plan = RenderPlan(settings: settings, activeEffects: effects,
                              threeD: threeD, toneMapCube: cubeData)
        let library = metalLibrary

        let composition = AVVideoComposition(asset: asset) { request in
            request.finish(with: Self.filteredImage(request: request, plan: plan, library: library), context: nil)
        }
        return composition
    }

    public func makeVideoComposition(for asset: AVAsset) -> AVVideoComposition? {
        makeVideoComposition(for: asset, settings: settings)
    }

    // MARK: Effect activation helpers (UI wiring)

    public func setActiveEffects(_ effectIDs: [String]) {
        activeEffects = effectIDs.compactMap { effectID in
            guard let effect = MetalEffectLibrary.builtin(id: effectID) else { return nil }
            return ActiveEffect(effect: effect)
        }
    }

    public func activate(effectID: String, configuration: MetalEffectConfiguration? = nil) {
        guard let effect = MetalEffectLibrary.builtin(id: effectID) else { return }
        if let index = activeEffects.firstIndex(where: { $0.effectID == effectID }) {
            activeEffects[index].isEnabled = true
            if let configuration { activeEffects[index].configuration = configuration }
            return
        }
        activeEffects.append(ActiveEffect(effect: effect, configuration: configuration))
    }

    public func deactivate(effectID: String) {
        activeEffects.removeAll { $0.effectID == effectID }
    }

    @discardableResult
    public func toggle(effectID: String) -> Bool {
        if let index = activeEffects.firstIndex(where: { $0.effectID == effectID }) {
            activeEffects[index].isEnabled.toggle()
            return activeEffects[index].isEnabled
        }
        activate(effectID: effectID)
        return true
    }

    public func configuration(for effectID: String) -> MetalEffectConfiguration? {
        activeEffects.first { $0.effectID == effectID }?.configuration
    }

    public func updateConfiguration(for effectID: String,
                                    _ configure: (inout MetalEffectConfiguration) -> Void) {
        guard let index = activeEffects.firstIndex(where: { $0.effectID == effectID }) else { return }
        var configuration = activeEffects[index].configuration
        configure(&configuration)
        activeEffects[index].configuration = configuration
    }

    public func resetActiveEffects() {
        activeEffects = []
    }

    public func reportError(_ message: String) {
        lastError = message
        Log.media.error("VideoEffectPipeline: \(message, privacy: .public)")
    }

    // MARK: Neutral detection

    nonisolated public static func isNeutral(settings: VideoSettings, activeEffects: [ActiveEffect] = [],
                                             hdr: HDRMetadata = HDRMetadata()) -> Bool {
        if activeEffects.contains(where: { $0.isEnabled }) { return false }
        if settings.threeDMode != .off { return false }
        if settings.sphericalProjection != .off { return false }
        if HDRToneMapper.shouldToneMap(mode: settings.hdrMode, hdr: hdr) { return false }
        if settings.threeDSwapEyes || settings.threeDFlipHorizontal { return false }
        if settings.rotate % 360 != 0 { return false }
        if settings.flipHorizontal || settings.flipVertical { return false }
        if settings.aspectRatio != .original { return false }
        if settings.deinterlace == .blend || settings.deinterlace == .yadif { return false }
        if abs(settings.brightness) > 0.0001 { return false }
        if abs(settings.contrast - 1.0) > 0.0001 { return false }
        if abs(settings.saturation - 1.0) > 0.0001 { return false }
        if abs(settings.hue) > 0.0001 { return false }
        if abs(settings.gamma - 1.0) > 0.0001 { return false }
        if abs(settings.sharpen) > 0.0001 { return false }
        if abs(settings.denoise) > 0.0001 { return false }
        if settings.nightVision { return false }
        if settings.levels != LevelsSettings() { return false }
        if settings.procamp != ProCampSettings() { return false }
        return true
    }

    public var isNeutral: Bool {
        Self.isNeutral(settings: settings, activeEffects: activeEffects.filter { $0.isEnabled })
    }

    // MARK: Filter chain

    /// Core Image filter chain implementing the standard VideoSettings controls.
    /// Filters are returned without an input image; callers set kCIInputImageKey
    /// and read outputImage sequentially. The order is:
    /// procamp (brightness/contrast/saturation/hue) -> gamma -> levels ->
    /// night vision -> sharpen -> denoise -> deinterlace(blend).
    nonisolated public static func buildFilterChain(settings: VideoSettings) -> [CIFilter] {
        var filters: [CIFilter] = []

        // ProcAmp + explicit brightness/contrast/saturation/hue controls are
        // combined into one CIColorControls + CIHueAdjust pair.
        let brightness = settings.brightness + settings.procamp.brightness
        let contrast = settings.contrast * settings.procamp.contrast
        let saturation = settings.saturation * settings.procamp.saturation
        let hue = settings.hue + settings.procamp.hue
        if abs(brightness) > 0.0001 || abs(contrast - 1.0) > 0.0001 || abs(saturation - 1.0) > 0.0001 {
            if let controls = CIFilter(name: "CIColorControls", parameters: [
                kCIInputBrightnessKey: brightness,
                kCIInputContrastKey: max(0, contrast),
                kCIInputSaturationKey: max(0, saturation),
            ]) {
                filters.append(controls)
            }
        }
        if abs(hue) > 0.0001 {
            if let hueFilter = CIFilter(name: "CIHueAdjust", parameters: [
                kCIInputAngleKey: hue * .pi / 180.0,
            ]) {
                filters.append(hueFilter)
            }
        }
        if abs(settings.gamma - 1.0) > 0.0001 {
            if let gammaFilter = CIFilter(name: "CIGammaAdjust", parameters: [
                "inputPower": max(0.01, settings.gamma),
            ]) {
                filters.append(gammaFilter)
            }
        }

        // Levels: input range -> optional gamma -> output range.
        let levels = settings.levels
        if levels != LevelsSettings() {
            let span = max(0.0001, levels.inputMax - levels.inputMin)
            if let range = CIFilter(name: "CIColorControls", parameters: [
                kCIInputContrastKey: 1.0 / span,
                kCIInputBrightnessKey: -levels.inputMin / span,
                kCIInputSaturationKey: 1.0,
            ]) {
                filters.append(range)
            }
            if abs(levels.gamma - 1.0) > 0.0001 {
                if let gammaFilter = CIFilter(name: "CIGammaAdjust", parameters: [
                    "inputPower": max(0.01, levels.gamma),
                ]) {
                    filters.append(gammaFilter)
                }
            }
            let outSpan = levels.outputMax - levels.outputMin
            if abs(outSpan - 1.0) > 0.0001 || abs(levels.outputMin) > 0.0001 {
                if let matrix = CIFilter(name: "CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: outSpan, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: outSpan, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: outSpan, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: levels.outputMin, y: levels.outputMin,
                                                z: levels.outputMin, w: 0),
                ]) {
                    filters.append(matrix)
                }
            }
        }

        // Night vision: green-only weighted luma (classic NightVision.txt equivalent).
        if settings.nightVision {
            if let matrix = CIFilter(name: "CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0.375, y: 0.5, z: 0.125, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ]) {
                filters.append(matrix)
            }
        }

        // Sharpen: CIUnsharpMask approximates classic Sharpen / Unsharp mask
        // effects; the faithful pixel-exact versions are in the Metal
        // catalog (sharpen, sharpen3x3, unsharpMask, ...).
        if settings.sharpen > 0.0001 {
            let amount = min(max(settings.sharpen, 0), 1)
            if let unsharp = CIFilter(name: "CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 1.6,
                kCIInputIntensityKey: amount * 1.2,
            ]) {
                filters.append(unsharp)
            }
            if let luminance = CIFilter(name: "CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: amount * 0.8,
            ]) {
                filters.append(luminance)
            }
        }

        // Denoise: CINoiseReduction + median for stronger settings.
        if settings.denoise > 0.0001 {
            let amount = min(max(settings.denoise, 0), 1)
            if let noise = CIFilter(name: "CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.02 + amount * 0.12,
                kCIInputSharpnessKey: 0.4,
            ]) {
                filters.append(noise)
            }
            if amount > 0.5, let median = CIFilter(name: "CIMedianFilter") {
                filters.append(median)
            }
        }

        // Deinterlace. YADIF needs temporal history that this composition API
        // does not expose, so .yadif falls back to the shipped blend shader.
        if settings.deinterlace == .blend || settings.deinterlace == .yadif {
            if let blend = try? MetalEffectLibrary.shared?.makeCIImageFilter(effectID: "deinterlaceBlend") {
                filters.append(blend)
            }
        }

        return filters
    }

    /// Human-readable description of the active chain for OSD/settings UI.
    nonisolated public static func describeFilterChain(settings: VideoSettings) -> [String] {
        var names: [String] = []
        if abs(settings.brightness) > 0.0001 { names.append("brightness") }
        if abs(settings.contrast - 1.0) > 0.0001 { names.append("contrast") }
        if abs(settings.saturation - 1.0) > 0.0001 { names.append("saturation") }
        if abs(settings.hue) > 0.0001 { names.append("hue") }
        if abs(settings.gamma - 1.0) > 0.0001 { names.append("gamma") }
        if settings.levels != LevelsSettings() { names.append("levels") }
        if settings.procamp != ProCampSettings() { names.append("procamp") }
        if settings.sharpen > 0.0001 { names.append("sharpen") }
        if settings.denoise > 0.0001 { names.append("denoise") }
        if settings.nightVision { names.append("nightVision") }
        if settings.deinterlace == .blend || settings.deinterlace == .yadif { names.append("deinterlaceBlend") }
        if settings.rotate % 360 != 0 { names.append("rotate") }
        if settings.flipHorizontal { names.append("flipH") }
        if settings.flipVertical { names.append("flipV") }
        if settings.aspectRatio != .original { names.append("aspect") }
        return names
    }

    // MARK: Composition handler

    /// Immutable per-composition snapshot of everything the handler needs.
    private struct RenderPlan: @unchecked Sendable {
        let settings: VideoSettings
        let activeEffects: [ActiveEffect]
        let threeD: ResolvedThreeD?
        let toneMapCube: Data?
    }

    /// Spherical (360/180) projection configuration captured for the handler.
    private struct SphericalPlan: @unchecked Sendable {
        let mode: SphericalProjection
        let fov: Double
        let yaw: Double
        let pitch: Double
    }

    /// Resolved stereoscopic layout + eye output mode.
    private struct ResolvedThreeD: @unchecked Sendable {
        let layout: ThreeDMode
        let eyes: AnaglyphMode
        let swapEyes: Bool
        let flipHorizontal: Bool
        let horizontalOffset: Double
        let verticalOffset: Double
    }

    nonisolated private static func resolveThreeD(settings: VideoSettings, stereoHint: String) -> ResolvedThreeD? {
        var layout = settings.threeDMode
        let hint = stereoHint.lowercased()
        if layout == .off, settings.autoEnable3D, !hint.isEmpty {
            if hint.contains("tab") { layout = .topAndBottom }
            else if hint.contains("sbs") || hint.contains("3d") { layout = .sideBySide }
        }
        if layout == .auto {
            if hint.contains("tab") { layout = .topAndBottom }
            else if hint.contains("sbs") { layout = .sideBySide }
            else if hint.contains("3d") { layout = .sideBySide }
            else { layout = .off }
        }
        guard layout != .off else { return nil }
        return ResolvedThreeD(layout: layout, eyes: settings.anaglyphMode,
                              swapEyes: settings.threeDSwapEyes,
                              flipHorizontal: settings.threeDFlipHorizontal,
                              horizontalOffset: settings.threeDHorizontalOffset,
                              verticalOffset: settings.threeDVerticalOffset)
    }

    /// Runs the full effect chain for one composition request. Static so the
    /// handler closure does not capture the MainActor-isolated pipeline instance.
    nonisolated private static func filteredImage(request: AVAsynchronousCIImageFilteringRequest,
                                      plan: RenderPlan,
                                      library: MetalEffectLibrary?) -> CIImage {
        let canvas = request.renderSize
        let canvasRect = CGRect(origin: .zero, size: canvas)
        guard canvas.width > 1, canvas.height > 1 else { return request.sourceImage }

        // 1. Normalise the source origin (renderTransform is already applied by
        // AVFoundation, so no preferredTransform work is required here).
        var image = request.sourceImage
        if image.extent.origin != .zero {
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x,
                                                           y: -image.extent.origin.y))
        }

        // 1a. Spherical (360/180) projection for the VR feature set.
        if plan.settings.sphericalProjection != .off {
            let spherical = SphericalPlan(mode: plan.settings.sphericalProjection,
                                          fov: plan.settings.projectionFOV,
                                          yaw: plan.settings.projectionYaw,
                                          pitch: plan.settings.projectionPitch)
            if let projected = SphericalProjectionProcessor.project(image: image,
                                                                   mode: spherical.mode,
                                                                   fovDegrees: spherical.fov,
                                                                   yawDegrees: spherical.yaw,
                                                                   pitchDegrees: spherical.pitch,
                                                                   canvas: canvas) {
                image = projected
            }
        }

        // 1b. Stereoscopic layout -> anaglyph / single eye (3D Video Mode).
        if let threeD = plan.threeD {
            image = Self.stereoscopicImage(image: image, canvas: canvas,
                                           layout: threeD.layout, eyes: threeD.eyes,
                                           swapEyes: threeD.swapEyes,
                                           flipHorizontal: threeD.flipHorizontal,
                                           horizontalOffset: threeD.horizontalOffset,
                                           verticalOffset: threeD.verticalOffset)
        }

        // 1c. HDR tone mapping (ST2084/HLG/HDR10+ mastering metadata) before color work.
        if let cube = plan.toneMapCube, let filter = CIFilter(name: "CIColorCube") {
            filter.setValue(HDRToneMapper.cubeDimension, forKey: "inputCubeDimension")
            filter.setValue(cube, forKey: "inputCubeData")
            filter.setValue(image, forKey: kCIInputImageKey)
            if let mapped = filter.outputImage {
                image = mapped.cropped(to: canvasRect)
            }
        }

        // 2. Rotate / flip inside the fixed render canvas.
        let rotate = ((plan.settings.rotate % 360) + 360) % 360
        let needsGeometry = rotate != 0 || plan.settings.flipHorizontal || plan.settings.flipVertical
        if needsGeometry {
            image = transform(image: image, canvas: canvas, rotate: rotate,
                              flipHorizontal: plan.settings.flipHorizontal,
                              flipVertical: plan.settings.flipVertical)
        }

        // 3. Aspect-ratio override: scale the content into the target-AR window.
        if let target = targetAspect(for: plan.settings) {
            image = stretch(image: image, canvas: canvas, targetAspect: target)
        } else if plan.settings.aspectRatio == .fillScreen {
            image = fill(image: image, canvas: canvas)
        }

        let needsCanvasComposite = needsGeometry
            || plan.settings.aspectRatio != .original
        if needsCanvasComposite {
            let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: canvasRect)
            image = image.composited(over: black).cropped(to: canvasRect)
        }

        // 4. Standard Core Image chain.
        let filters = buildFilterChain(settings: plan.settings)
        if !filters.isEmpty {
            image = image.clampedToExtent()
            for filter in filters {
                filter.setValue(image, forKey: kCIInputImageKey)
                if let output = filter.outputImage { image = output }
            }
            image = image.cropped(to: canvasRect)
        }

        // 5. Classic effect catalog (Metal) effects in activation order.
        if !plan.activeEffects.isEmpty, let library {
            let time = Float(CMTimeGetSeconds(request.compositionTime))
            for active in plan.activeEffects where active.isEnabled {
                guard let effect = MetalEffectLibrary.builtin(id: active.effectID) else { continue }
                do {
                    image = try library.render(effect: effect,
                                               configuration: active.configuration,
                                               time: time,
                                               input: image)
                } catch {
                    Log.media.error("Metal effect '\(active.effectID, privacy: .public)' skipped: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        // 6. Guarantee a canvas-sized opaque frame for the composition.
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: canvasRect)
        return image.cropped(to: canvasRect).composited(over: black).cropped(to: canvasRect)
    }

    // MARK: Stereoscopic helpers

    /// Splits a side-by-side / top-and-bottom frame into two eyes and builds an
    /// anaglyph
    /// or keeps one eye.
    nonisolated private static func stereoscopicImage(image: CIImage, canvas: CGSize,
                                            layout: ThreeDMode, eyes: AnaglyphMode,
                                            swapEyes: Bool, flipHorizontal: Bool,
                                            horizontalOffset: Double, verticalOffset: Double) -> CIImage {
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return image }
        let leftRect: CGRect
        var rightRect: CGRect
        switch layout {
        case .sideBySide:
            let half = extent.width / 2
            leftRect = CGRect(x: extent.minX, y: extent.minY, width: half, height: extent.height)
            rightRect = CGRect(x: extent.minX + half, y: extent.minY, width: half, height: extent.height)
        case .topAndBottom:
            let half = extent.height / 2
            leftRect = CGRect(x: extent.minX, y: extent.minY + half, width: extent.width, height: half)
            rightRect = CGRect(x: extent.minX, y: extent.minY, width: extent.width, height: half)
        default:
            return image
        }
        // Recovered 3D Video Mode actions 1316-1319: shift the right/bottom image.
        if horizontalOffset != 0 || verticalOffset != 0 {
            let dx = CGFloat(horizontalOffset) * extent.width
            let dy = CGFloat(verticalOffset) * extent.height
            rightRect = rightRect.offsetBy(dx: dx, dy: dy)
                .intersection(CGRect(x: extent.minX, y: extent.minY, width: extent.width, height: extent.height))
            if rightRect.isNull || rightRect.isEmpty { rightRect = leftRect }
        }
        var leftSource = scaleToCanvas(image.cropped(to: leftRect), canvas: canvas)
        var rightSource = scaleToCanvas(image.cropped(to: rightRect), canvas: canvas)
        if swapEyes { swap(&leftSource, &rightSource) }
        if flipHorizontal {
            let flip = CGAffineTransform(translationX: canvas.width, y: 0).scaledBy(x: -1, y: 1)
            leftSource = leftSource.transformed(by: flip)
            rightSource = rightSource.transformed(by: flip)
        }
        switch eyes {
        case .leftEyeOnly: return leftSource
        case .rightEyeOnly: return rightSource
        case .sideBySideOutput:
            let half = CGSize(width: canvas.width / 2, height: canvas.height)
            let leftHalf = scaleToCanvas(leftSource, canvas: half)
            let rightHalf = scaleToCanvas(rightSource, canvas: half)
            return rightHalf.transformed(by: CGAffineTransform(translationX: canvas.width / 2, y: 0))
                .composited(over: leftHalf)
        case .topBottomOutput:
            let half = CGSize(width: canvas.width, height: canvas.height / 2)
            let topHalf = scaleToCanvas(leftSource, canvas: half)
                .transformed(by: CGAffineTransform(translationX: 0, y: canvas.height / 2))
            let bottomHalf = scaleToCanvas(rightSource, canvas: half)
            return topHalf.composited(over: bottomHalf)
        case .redCyan:
            return combineAnaglyph(left: channel(leftSource, red: 1, green: 0, blue: 0),
                                   right: channel(rightSource, red: 0, green: 1, blue: 1))
        case .greenMagenta:
            return combineAnaglyph(left: channel(leftSource, red: 0, green: 1, blue: 0),
                                   right: channel(rightSource, red: 1, green: 0, blue: 1))
        }
    }

    /// Reduces an image to luminance before channel isolation (anaglyph convention).
    nonisolated private static func channel(_ image: CIImage, red: CGFloat, green: CGFloat, blue: CGFloat) -> CIImage {
        let mono = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1.0])
        let matrix = CIFilter(name: "CIColorMatrix")
        matrix?.setValue(mono, forKey: kCIInputImageKey)
        matrix?.setValue(CIVector(x: red, y: 0, z: 0, w: 0), forKey: "inputRVector")
        matrix?.setValue(CIVector(x: 0, y: green, z: 0, w: 0), forKey: "inputGVector")
        matrix?.setValue(CIVector(x: 0, y: 0, z: blue, w: 0), forKey: "inputBVector")
        matrix?.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
        return matrix?.outputImage ?? mono
    }

    nonisolated private static func combineAnaglyph(left: CIImage, right: CIImage) -> CIImage {
        left.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: right])
    }

    nonisolated private static func scaleToCanvas(_ image: CIImage, canvas: CGSize) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scaleX = canvas.width / extent.width
        let scaleY = canvas.height / extent.height
        var result = image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        let scaled = result.extent
        result = result.transformed(by: CGAffineTransform(translationX: -scaled.minX, y: -scaled.minY))
        return result.cropped(to: CGRect(origin: .zero, size: canvas))
    }

    // MARK: Geometry helpers

    /// Rotates and mirrors the image around the canvas centre, scaling it to fit.
    /// Because the composition renderSize is immutable the rotated result keeps
    /// the original canvas: a 90/270 degree rotation is pillarboxed.
    nonisolated private static func transform(image: CIImage, canvas: CGSize,
                                  rotate: Int, flipHorizontal: Bool, flipVertical: Bool) -> CIImage {
        let extent = image.extent
        var transform = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
        if rotate != 0 {
            let radians = CGFloat(-rotate) * .pi / 180.0
            transform = transform.concatenating(CGAffineTransform(rotationAngle: radians))
        }
        if flipHorizontal {
            transform = transform.concatenating(CGAffineTransform(scaleX: -1, y: 1))
        }
        if flipVertical {
            transform = transform.concatenating(CGAffineTransform(scaleX: 1, y: -1))
        }
        var result = image.transformed(by: transform)
        let bbox = result.extent
        guard bbox.width > 0, bbox.height > 0 else { return image }
        let scale = min(canvas.width / bbox.width, canvas.height / bbox.height)
        result = result.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let scaled = result.extent
        result = result.transformed(by: CGAffineTransform(translationX: canvas.width / 2 - scaled.midX,
                                                          y: canvas.height / 2 - scaled.midY))
        return result
    }

    nonisolated private static func targetAspect(for settings: VideoSettings) -> CGFloat? {
        switch settings.aspectRatio {
        case .original, .fillScreen:
            return nil
        case .ratio16x9:
            return 16.0 / 9.0
        case .ratio4x3:
            return 4.0 / 3.0
        case .custom:
            return settings.customAspect > 0 ? CGFloat(settings.customAspect) : nil
        }
    }

    /// Stretches the content into a target-aspect window centred in the canvas
    /// (display-aspect override semantics, matching the classic aspect presets
    /// as far as the fixed composition renderSize allows).
    nonisolated private static func stretch(image: CIImage, canvas: CGSize, targetAspect: CGFloat) -> CIImage {
        let canvasAspect = canvas.width / max(canvas.height, 1)
        let window: CGRect
        if targetAspect >= canvasAspect {
            let width = canvas.height * targetAspect
            window = CGRect(x: (canvas.width - width) / 2, y: 0, width: width, height: canvas.height)
        } else {
            let height = canvas.width / targetAspect
            window = CGRect(x: 0, y: (canvas.height - height) / 2, width: canvas.width, height: height)
        }
        let scaleX = window.width / max(canvas.width, 1)
        let scaleY = window.height / max(canvas.height, 1)
        var result = image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        let extent = result.extent
        result = result.transformed(by: CGAffineTransform(translationX: window.minX - extent.minX,
                                                          y: window.minY - extent.minY))
        return result
    }

    /// Scales the content to fill the canvas (aspect fill) and crops the overflow.
    nonisolated private static func fill(image: CIImage, canvas: CGSize) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scale = max(canvas.width / extent.width, canvas.height / extent.height)
        var result = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let scaled = result.extent
        result = result.transformed(by: CGAffineTransform(translationX: canvas.width / 2 - scaled.midX,
                                                          y: canvas.height / 2 - scaled.midY))
        return result.cropped(to: CGRect(origin: .zero, size: canvas))
    }
}