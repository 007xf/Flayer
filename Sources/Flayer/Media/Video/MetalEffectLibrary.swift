//
//  MetalEffectLibrary.swift
//  Flayer
//
//  Runtime Metal shader compilation + CIImage bridge for the classic
//  effect catalog. Every built-in effect is a real MSL fragment shader
//  translated from the HLSL sources of the classic effects.
//
//  Design notes
//  ------------
//  * No third-party dependencies and no prebuilt .metallib: the MSL sources are
//    embedded in MetalEffectCatalog+Generated.swift and mirrored byte-for-byte
//    into Resources/Shaders/*.metal.txt. They are compiled at runtime with
//    MTLDevice.makeLibrary(source:options:) and cached per effect id.
//  * A pipeline caches the vertex/fragment functions; parameters are uniforms
//    (one float4[8] buffer), so a single pipeline serves every configuration.
//  * The CIImage bridge renders the input into a private MTLTexture, runs the
//    effect as a full-screen triangle render pass, and wraps the result texture
//    as a CIImage. This lets AVVideoComposition's Core Image handler (used by
//    VideoEffectPipeline) apply Metal effects without a separate display path.
//    The bridge is synchronous by design (one command buffer, waitUntilCompleted)
//    because Core Image requests an image for a given frame; it is intended for
//    the 8-bit video-composition path, not for high-frame-rate 4K effects where
//    the Core Image native filters in VideoEffectPipeline are preferred.
//  * Pixel-space shaders operate in the AVVideoComposition 8-bit sRGB texture
//    space (gamma encoded), matching the gamma-space assumptions of the original
//    Direct3D 9 HLSL shaders.
//

import Foundation
import Metal
import CoreImage
import CoreVideo
import CoreGraphics

// MARK: - Errors

public enum MetalEffectError: LocalizedError, Equatable {
    case metalUnavailable
    case libraryCompilationFailed(effectID: String, message: String)
    case functionNotFound(effectID: String, name: String)
    case pipelineCreationFailed(effectID: String, message: String)
    case invalidConfiguration(effectID: String, message: String)
    case textureAllocationFailed(effectID: String, width: Int, height: Int)
    case commandBufferFailed(effectID: String, message: String)
    case imageRenderFailed(effectID: String, message: String)
    case resourceMismatch(effectID: String)

    public var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            return "Metal is not available on this Mac"
        case let .libraryCompilationFailed(effectID, message):
            return "Metal shader compilation failed for effect '\(effectID)': \(message)"
        case let .functionNotFound(effectID, name):
            return "Metal function '\(name)' missing in effect '\(effectID)'"
        case let .pipelineCreationFailed(effectID, message):
            return "Metal pipeline creation failed for effect '\(effectID)': \(message)"
        case let .invalidConfiguration(effectID, message):
            return "Invalid configuration for effect '\(effectID)': \(message)"
        case let .textureAllocationFailed(effectID, width, height):
            return "Could not allocate \(width)x\(height) texture for effect '\(effectID)'"
        case let .commandBufferFailed(effectID, message):
            return "Metal command buffer failed for effect '\(effectID)': \(message)"
        case let .imageRenderFailed(effectID, message):
            return "CIImage render failed for effect '\(effectID)': \(message)"
        case let .resourceMismatch(effectID):
            return "Bundled shader resource for '\(effectID)' does not match the compiled-in source"
        }
    }
}

// MARK: - Parameter model

/// One uniform of a Metal effect. Automatic kinds are filled in by the library
/// from the render target geometry or composition time; user adjustable kinds
/// come from a MetalEffectConfiguration.
public struct MetalEffectParameter: Hashable, Identifiable {
    public enum Kind: String, Hashable {
        case float
        case bool
        case texelWidth
        case texelHeight
        case imageWidth
        case imageHeight
        case time

        public var isAutomatic: Bool {
            switch self {
            case .float, .bool: return false
            default: return true
            }
        }
    }

    public let key: String
    public let displayName: String
    public let kind: Kind
    public let defaultValue: Float
    public let minimum: Float
    public let maximum: Float

    public var id: String { key }

    public init(key: String, displayName: String, kind: Kind,
                defaultValue: Float, minimum: Float, maximum: Float) {
        self.key = key
        self.displayName = displayName
        self.kind = kind
        self.defaultValue = defaultValue
        self.minimum = minimum
        self.maximum = maximum
    }

    public func clamped(_ value: Float) -> Float {
        let bounded = min(max(value, minimum), maximum)
        return kind == .bool ? (bounded >= 0.5 ? 1 : 0) : bounded
    }
}

// MARK: - Effect

/// A single runtime-compiled Metal effect: real MSL translated from a classic
/// effect file (see originalShaderFile).
public struct MetalEffect: Identifiable, Hashable {
    public let id: String
    public let displayName: String
    public let purpose: String
    /// File name of the original HLSL shader.
    public let originalShaderFile: String
    public let shaderProfile: String
    public let portNotes: String
    /// Complete, self-contained MSL (vertex + fragment + helpers).
    public let source: String
    public let parameters: [MetalEffectParameter]

    public var adjustableParameters: [MetalEffectParameter] {
        parameters.filter { !$0.kind.isAutomatic }
    }

    public var automaticParameters: [MetalEffectParameter] {
        parameters.filter { $0.kind.isAutomatic }
    }

    public var uniformFloat4Count: Int {
        max(1, (parameters.count + 3) / 4)
    }

    public init(id: String, displayName: String, purpose: String,
                originalShaderFile: String, shaderProfile: String,
                portNotes: String, source: String,
                parameters: [MetalEffectParameter]) {
        self.id = id
        self.displayName = displayName
        self.purpose = purpose
        self.originalShaderFile = originalShaderFile
        self.shaderProfile = shaderProfile
        self.portNotes = portNotes
        self.source = source
        self.parameters = parameters
    }

    public func parameter(forKey key: String) -> MetalEffectParameter? {
        parameters.first { $0.key == key }
    }

    public static func == (lhs: MetalEffect, rhs: MetalEffect) -> Bool {
        lhs.id == rhs.id && lhs.source.utf8.count == rhs.source.utf8.count
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

// MARK: - Configuration

/// Parameter values for a Metal effect. Only adjustable parameters are stored;
/// automatic parameters (texel size, image size, time) are supplied by the
/// library at bind time.
public struct MetalEffectConfiguration: Hashable {
    public private(set) var values: [String: Float]

    public init(_ values: [String: Float] = [:]) {
        self.values = values
    }

    /// Configuration populated with every adjustable parameter's default value.
    public init(defaultsFor effect: MetalEffect) {
        var values: [String: Float] = [:]
        for parameter in effect.adjustableParameters {
            values[parameter.key] = parameter.defaultValue
        }
        self.values = values
    }

    public subscript(key: String) -> Float? {
        get { values[key] }
        set { values[key] = newValue }
    }

    public mutating func set(_ key: String, _ value: Float) {
        values[key] = value
    }

    public var isEmpty: Bool { values.isEmpty }

    /// Validates keys against the effect and clamps values into their declared
    /// range. Throws for unknown keys or attempts to set automatic uniforms.
    @discardableResult
    public func validated(for effect: MetalEffect) throws -> MetalEffectConfiguration {
        var validated = MetalEffectConfiguration()
        for (key, raw) in values {
            guard let parameter = effect.parameter(forKey: key) else {
                throw MetalEffectError.invalidConfiguration(
                    effectID: effect.id, message: "unknown parameter '\(key)'")
            }
            if parameter.kind.isAutomatic {
                throw MetalEffectError.invalidConfiguration(
                    effectID: effect.id, message: "'\(key)' is an automatic parameter")
            }
            validated.values[key] = parameter.clamped(raw)
        }
        return validated
    }

    /// Resolves every parameter of the effect, substituting defaults and the
    /// automatic geometry/time uniforms, then packs them into float4 slots.
    public func packedUniforms(for effect: MetalEffect, imageSize: CGSize, time: Float) throws -> [SIMD4<Float>] {
        let validated = try validated(for: effect)
        var scalars = [Float](repeating: 0, count: effect.uniformFloat4Count * 4)
        for (index, parameter) in effect.parameters.enumerated() {
            let value: Float
            switch parameter.kind {
            case .float, .bool:
                value = validated.values[parameter.key] ?? parameter.defaultValue
            case .texelWidth:
                value = imageSize.width > 0 ? Float(1.0 / Double(imageSize.width)) : 0
            case .texelHeight:
                value = imageSize.height > 0 ? Float(1.0 / Double(imageSize.height)) : 0
            case .imageWidth:
                value = Float(imageSize.width)
            case .imageHeight:
                value = Float(imageSize.height)
            case .time:
                value = time
            }
            scalars[index] = value
        }
        var packed: [SIMD4<Float>] = []
        packed.reserveCapacity(effect.uniformFloat4Count)
        var index = 0
        while index < scalars.count {
            packed.append(SIMD4<Float>(scalars[index], scalars[index + 1], scalars[index + 2], scalars[index + 3]))
            index += 4
        }
        return packed.isEmpty ? [SIMD4<Float>(repeating: 0)] : packed
    }
}

// MARK: - Verification models

public struct MetalEffectCompilationResult: Sendable {
    public let effectID: String
    public let displayName: String
    public let succeeded: Bool
    public let message: String?
}

public struct MetalResourceSyncReport: Sendable {
    public let checked: Int
    public let mismatched: [String]
    public let missingResources: [String]
    public var isSynchronized: Bool { mismatched.isEmpty && missingResources.isEmpty }
    public var summary: String {
        if isSynchronized { return "All \(checked) Metal shader resources match the compiled-in sources" }
        return "Shader resource drift: mismatched=\(mismatched) missing=\(missingResources)"
    }
}

// MARK: - Library

/// Owns the Metal device, command queue, compiled libraries, pipeline cache and
/// the CIImage bridge used by VideoEffectPipeline.
public final class MetalEffectLibrary: @unchecked Sendable {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    /// Render-target pixel format of the CIImage bridge (BGRA8, sRGB).
    public let pixelFormat: MTLPixelFormat
    public let colorSpace: CGColorSpace

    private let ciContext: CIContext
    private let lock = NSLock()
    private let renderLock = NSLock()
    private var libraries: [String: MTLLibrary] = [:]
    private var pipelines: [String: MTLRenderPipelineState] = [:]

    /// All classic effect ports: 34 in the full edition, 20 in the public edition.
    public static let builtins: [MetalEffect] = MetalEffectCatalog.makeBuiltins()

    private static let builtinLookup: [String: MetalEffect] = {
        var lookup: [String: MetalEffect] = [:]
        for effect in MetalEffectLibrary.builtins { lookup[effect.id] = effect }
        return lookup
    }()

    /// Shared library instance. Nil when Metal is unavailable (headless CI).
    public static let shared: MetalEffectLibrary? = try? MetalEffectLibrary()

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice(),
                pixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        guard let device else { throw MetalEffectError.metalUnavailable }
        guard let queue = device.makeCommandQueue() else { throw MetalEffectError.metalUnavailable }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        self.device = device
        self.commandQueue = queue
        self.pixelFormat = pixelFormat
        self.colorSpace = space
        self.ciContext = CIContext(mtlDevice: device, options: [
            .workingColorSpace: space,
            .outputColorSpace: space,
            .cacheIntermediates: false,
            .name: "Flayer.MetalEffectLibrary",
        ])
    }

    // MARK: Catalog

    public static func builtin(id: String) -> MetalEffect? {
        builtinLookup[id]
    }

    public static func builtins(matching query: String) -> [MetalEffect] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return builtins }
        return builtins.filter {
            $0.id.lowercased().contains(trimmed)
                || $0.displayName.lowercased().contains(trimmed)
                || $0.purpose.lowercased().contains(trimmed)
                || $0.originalShaderFile.lowercased().contains(trimmed)
        }
    }

    // MARK: Compilation

    /// Compiles (and caches) the effect's MSL source.
    public func makeLibrary(for effect: MetalEffect) throws -> MTLLibrary {
        lock.lock()
        if let cached = libraries[effect.id] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let options = MTLCompileOptions()
        if #available(macOS 15.0, *) {
            options.mathMode = .fast
        } else {
            options.fastMathEnabled = true
        }
        options.languageVersion = .version2_4
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: effect.source, options: options)
        } catch {
            throw MetalEffectError.libraryCompilationFailed(
                effectID: effect.id, message: error.localizedDescription)
        }
        lock.lock()
        libraries[effect.id] = library
        lock.unlock()
        return library
    }

    /// Builds a full-screen render pipeline for the effect. Parameters are
    /// uniforms, so one pipeline per (effect, pixelFormat) serves all settings;
    /// configuration is validated here to fail fast on bad UI bindings.
    public func makePipeline(effect: MetalEffect,
                             configuration: MetalEffectConfiguration = MetalEffectConfiguration()) throws -> MTLRenderPipelineState {
        try makePipeline(effect: effect, configuration: configuration, pixelFormat: pixelFormat)
    }

    public func makePipeline(effect: MetalEffect,
                             configuration: MetalEffectConfiguration = MetalEffectConfiguration(),
                             pixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
        try configuration.validated(for: effect)
        let cacheKey = effect.id + "|" + String(pixelFormat.rawValue)
        lock.lock()
        if let cached = pipelines[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let library = try makeLibrary(for: effect)
        guard let vertexFunction = library.makeFunction(name: "vs_passthrough") else {
            throw MetalEffectError.functionNotFound(effectID: effect.id, name: "vs_passthrough")
        }
        guard let fragmentFunction = library.makeFunction(name: "fs_main") else {
            throw MetalEffectError.functionNotFound(effectID: effect.id, name: "fs_main")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Flayer.MetalEffect." + effect.id
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        let pipeline: MTLRenderPipelineState
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw MetalEffectError.pipelineCreationFailed(
                effectID: effect.id, message: error.localizedDescription)
        }
        lock.lock()
        pipelines[cacheKey] = pipeline
        lock.unlock()
        return pipeline
    }

    // MARK: CIImage bridge

    /// Direct GPU render of the input image through the effect.
    /// - Parameter time: composition time in seconds for animated classic effect ports.
    /// - Returns: a CIImage backed by the freshly rendered MTLTexture.
    public func render(effect: MetalEffect,
                       configuration: MetalEffectConfiguration = MetalEffectConfiguration(),
                       time: Float = 0,
                       input: CIImage) throws -> CIImage {
        let extent = input.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return input }
        guard let inputTexture = Self.makeTexture(device: device, width: width, height: height, format: pixelFormat),
              let outputTexture = Self.makeTexture(device: device, width: width, height: height, format: pixelFormat) else {
            throw MetalEffectError.textureAllocationFailed(effectID: effect.id, width: width, height: height)
        }
        let pipeline = try makePipeline(effect: effect, configuration: configuration)

        renderLock.lock()
        defer { renderLock.unlock() }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw MetalEffectError.commandBufferFailed(effectID: effect.id, message: "makeCommandBuffer returned nil")
        }
        commandBuffer.label = "Flayer.MetalEffect." + effect.id
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ciContext.render(input, to: inputTexture, commandBuffer: commandBuffer, bounds: bounds, colorSpace: colorSpace)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outputTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw MetalEffectError.commandBufferFailed(effectID: effect.id, message: "makeRenderCommandEncoder returned nil")
        }
        encoder.label = "Flayer.MetalEffect." + effect.id
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(inputTexture, index: 0)
        let uniforms = try configuration.packedUniforms(for: effect,
                                                        imageSize: CGSize(width: width, height: height),
                                                        time: time)
        let uniformsLength = MemoryLayout<SIMD4<Float>>.stride * uniforms.count
        uniforms.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                encoder.setFragmentBytes(base, length: uniformsLength, index: 0)
            }
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error {
            throw MetalEffectError.commandBufferFailed(effectID: effect.id, message: error.localizedDescription)
        }
        guard let image = CIImage(mtlTexture: outputTexture, options: [.colorSpace: colorSpace]) else {
            throw MetalEffectError.imageRenderFailed(effectID: effect.id, message: "CIImage(mtlTexture:) returned nil")
        }
        // CIImage(mtlTexture:) is anchored at the texture origin; restore the
        // source image's coordinate origin so the effect can be chained.
        return image.transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
    }

    /// Builds the CIFilter bridge for an effect so it can be used inside
    /// AVVideoComposition(asset:applyingCIFiltersWithHandler:).
    public func makeCIImageFilter(effect: MetalEffect,
                                  configuration: MetalEffectConfiguration = MetalEffectConfiguration(),
                                  time: Float = 0) throws -> CIFilter {
        try configuration.validated(for: effect)
        let filter = MetalEffectFilter()
        filter.library = self
        filter.effect = effect
        filter.configuration = configuration
        filter.time = time
        return filter
    }

    public func makeCIImageFilter(effectID: String,
                                  configuration: MetalEffectConfiguration = MetalEffectConfiguration(),
                                  time: Float = 0) throws -> CIFilter {
        guard let effect = Self.builtin(id: effectID) else {
            throw MetalEffectError.invalidConfiguration(effectID: effectID, message: "unknown effect id")
        }
        return try makeCIImageFilter(effect: effect, configuration: configuration, time: time)
    }

    // MARK: Verification

    /// Compiles every effect (or a subset) and reports per-effect status. Used by
    /// the diagnostics window and by unit tests; does not throw.
    public func verifyCompilation(effects: [MetalEffect]? = nil) -> [MetalEffectCompilationResult] {
        let targets = effects ?? Self.builtins
        return targets.map { effect in
            do {
                _ = try makePipeline(effect: effect, configuration: MetalEffectConfiguration())
                return MetalEffectCompilationResult(effectID: effect.id, displayName: effect.displayName,
                                                    succeeded: true, message: nil)
            } catch {
                return MetalEffectCompilationResult(effectID: effect.id, displayName: effect.displayName,
                                                    succeeded: false, message: error.localizedDescription)
            }
        }
    }

    /// Compares Resources/Shaders/*.metal.txt with the sources embedded in
    /// MetalEffectCatalog+Generated.swift. They are generated together, so any
    /// difference indicates a stale resource copy.
    public func verifyBundledResources() -> MetalResourceSyncReport {
        var checked = 0
        var mismatched: [String] = []
        var missing: [String] = []
        for effect in Self.builtins {
            guard let url = Self.bundledShaderURL(for: effect.id) else {
                missing.append(effect.id)
                continue
            }
            checked += 1
            let data = (try? Data(contentsOf: url)) ?? Data()
            if data != Data(effect.source.utf8) { mismatched.append(effect.id) }
        }
        return MetalResourceSyncReport(checked: checked, mismatched: mismatched, missingResources: missing)
    }

    private static func bundledShaderURL(for effectID: String) -> URL? {
        FlayerResources.bundle.url(forResource: effectID, withExtension: "metal.txt", subdirectory: "Resources/Shaders")
            ?? FlayerResources.bundle.url(forResource: effectID, withExtension: "txt", subdirectory: "Resources/Shaders")
    }

    // MARK: Helpers

    public static func makeTexture(device: MTLDevice, width: Int, height: Int,
                                   format: MTLPixelFormat) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: max(1, width), height: max(1, height), mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }
}

// MARK: - CIFilter bridge

/// CIFilter wrapper around a MetalEffect. Used when an effect must participate
/// in a Core Image filter chain or an AVVideoComposition handler.
public final class MetalEffectFilter: CIFilter {
    public var library: MetalEffectLibrary?
    public var effect: MetalEffect?
    public var configuration: MetalEffectConfiguration = MetalEffectConfiguration()
    public var time: Float = 0
    public var inputImage: CIImage?

    public override var outputImage: CIImage? {
        guard let library, let effect, let inputImage else { return inputImage }
        do {
            return try library.render(effect: effect, configuration: configuration, time: time, input: inputImage)
        } catch {
            Log.media.error("Metal effect failed: \(error.localizedDescription, privacy: .public)")
            return inputImage
        }
    }
}
