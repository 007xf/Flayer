import Foundation
import CoreImage
import Metal

/// Equirectangular (360) / 180 projection implemented as a Core Image processor
/// kernel backed by a Metal compute shader.
///
/// It backs the "Equirectangular" and "Dual FishEye" projection options, the 3D/VR
/// options and the 360/180 menu entries. The shader
/// maps a rectilinear viewport (FOV + yaw/pitch) into the equirectangular source.
final class SphericalProjectionProcessor: CIImageProcessorKernel {
    struct Parameters {
        var fovTan: Float = 0.5
        var aspect: Float = 16.0 / 9.0
        var yaw: Float = 0
        var pitch: Float = 0
        var mode: Int32 = 0
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    override class var outputFormat: CIFormat { .BGRA8 }

    override class func roi(forInput inputIndex: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        // The projection samples arbitrary input pixels for any output pixel.
        return CGRect.infinite
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let input = inputs?.first,
              let sourceTexture = input.metalTexture,
              let destinationTexture = output.metalTexture,
              let commandBuffer = output.metalCommandBuffer else {
            return
        }
        var parameters = (arguments?["parameters"] as? Parameters) ?? Parameters()
        guard let pipeline = pipeline(for: sourceTexture.device) else { return }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setTexture(destinationTexture, index: 1)
        encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
        let width = destinationTexture.width
        let height = destinationTexture.height
        let threadsPerGroup = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()
    }

    /// Applies the spherical projection to an image; returns nil on unsupported GPU.
    static func project(image: CIImage,
                        mode: SphericalProjection,
                        fovDegrees: Double,
                        yawDegrees: Double,
                        pitchDegrees: Double,
                        canvas: CGSize) -> CIImage? {
        guard mode != .off, canvas.width > 1, canvas.height > 1 else { return nil }
        var parameters = Parameters()
        let fov = max(20.0, min(fovDegrees, 160.0)) * .pi / 180.0
        parameters.fovTan = Float(tan(fov / 2.0))
        parameters.aspect = Float(canvas.width / max(canvas.height, 1))
        parameters.yaw = Float(yawDegrees * .pi / 180.0)
        parameters.pitch = Float(pitchDegrees * .pi / 180.0)
        parameters.mode = mode == .equirect180 ? 1 : 0
        let rect = CGRect(origin: .zero, size: canvas)
        do {
            return try apply(withExtent: rect, inputs: [image], arguments: ["parameters": parameters])
        } catch {
            Log.media.error("Spherical projection failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Metal pipeline cache

    private static let lock = NSLock()
    nonisolated(unsafe) private static var pipelines: [ObjectIdentifier: MTLComputePipelineState] = [:]

    private static func pipeline(for device: MTLDevice) -> MTLComputePipelineState? {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(device)
        if let existing = pipelines[key] { return existing }
        guard let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let function = library.makeFunction(name: "equirect_project"),
              let pipeline = try? device.makeComputePipelineState(function: function) else {
            Log.media.error("Spherical projection shader failed to compile")
            return nil
        }
        pipelines[key] = pipeline
        return pipeline
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ProjectionParameters {
        float fovTan;
        float aspect;
        float yaw;
        float pitch;
        int mode;
        float pad0;
        float pad1;
        float pad2;
    };

    static float3x3 rotationMatrix(float yaw, float pitch) {
        float cy = cos(yaw), sy = sin(yaw);
        float cp = cos(pitch), sp = sin(pitch);
        float3x3 yawM = float3x3(float3(cy, 0, -sy), float3(0, 1, 0), float3(sy, 0, cy));
        float3x3 pitchM = float3x3(float3(1, 0, 0), float3(0, cp, sp), float3(0, -sp, cp));
        return yawM * pitchM;
    }

    kernel void equirect_project(texture2d<float, access::read>  source [[texture(0)]],
                                 texture2d<float, access::write> destination [[texture(1)]],
                                 constant ProjectionParameters& params [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        uint width = destination.get_width();
        uint height = destination.get_height();
        if (gid.x >= width || gid.y >= height) { return; }

        float aspect = params.aspect;
        float ndcX = ((float(gid.x) + 0.5) / float(width)) * 2.0 - 1.0;
        float ndcY = 1.0 - ((float(gid.y) + 0.5) / float(height)) * 2.0;
        float3 direction = normalize(float3(ndcX * params.fovTan * aspect,
                                            ndcY * params.fovTan,
                                            1.0));
        direction = rotationMatrix(params.yaw, params.pitch) * direction;

        float longitude = atan2(direction.x, direction.z);
        float latitude = asin(clamp(direction.y, -1.0, 1.0));
        float u = longitude / (2.0 * M_PI_F) + 0.5;
        float v = 0.5 - latitude / M_PI_F;

        if (params.mode == 1) {
            // 180-degree fisheye/equirect half sphere: map only the front hemisphere.
            u = clamp(longitude / M_PI_F + 0.5, 0.0, 1.0);
            v = clamp(0.5 - latitude / M_PI_F, 0.0, 1.0);
        }

        uint sourceWidth = source.get_width();
        uint sourceHeight = source.get_height();
        float2 pixel = float2(u * float(sourceWidth) - 0.5,
                              v * float(sourceHeight) - 0.5);
        int2 base = int2(floor(pixel));
        float2 frac = pixel - float2(base);
        float4 top = mix(source.read(uint2(clamp(base.x, 0, int(sourceWidth) - 1),
                                           clamp(base.y, 0, int(sourceHeight) - 1))),
                         source.read(uint2(clamp(base.x + 1, 0, int(sourceWidth) - 1),
                                           clamp(base.y, 0, int(sourceHeight) - 1))),
                         frac.x);
        float4 bottom = mix(source.read(uint2(clamp(base.x, 0, int(sourceWidth) - 1),
                                              clamp(base.y + 1, 0, int(sourceHeight) - 1))),
                            source.read(uint2(clamp(base.x + 1, 0, int(sourceWidth) - 1),
                                              clamp(base.y + 1, 0, int(sourceHeight) - 1))),
                            frac.x);
        destination.write(mix(top, bottom, frac.y), gid);
    }
    """
}