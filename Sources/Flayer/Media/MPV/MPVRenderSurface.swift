import AppKit
import QuartzCore
import OpenGL
import OpenGL.GL3
import CFlayerMPV

/// Callback contexts are retained by their Swift owner. Unregistration waits for
/// in-flight C callbacks before the owner releases this object.
final class MPVCallbackSignal: @unchecked Sendable {
    let handler: @Sendable () -> Void
    private let lock = NSLock()
    private let coalescing: Bool
    private var scheduled = false
    init(coalescing: Bool = false, _ handler: @escaping @Sendable () -> Void) { self.coalescing = coalescing; self.handler = handler }
    func fire() {
        lock.lock()
        if coalescing && scheduled { lock.unlock(); return }
        scheduled = true; lock.unlock(); handler()
    }
    func allowAnotherSchedule() { lock.lock(); scheduled = false; lock.unlock() }
    static let callback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
        guard let context else { return }
        Unmanaged<MPVCallbackSignal>.fromOpaque(context).takeUnretainedValue().fire()
    }
}

/// Distinguish the native shim's successful skip from a draw without changing its ABI.
/// Offscreen and competing layer calls can also increment the native count; do not attribute
/// those to this display. Never hold a Swift lock across a CGL call (Core Animation may own CGL).
final class MPVDisplayAttribution: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0, active = 0
    func begin() -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        epoch &+= 1; active += 1
        return active == 1 ? epoch : nil
    }
    @discardableResult func end(_ token: UInt64?) -> Bool {
        lock.lock(); defer { active -= 1; lock.unlock() }
        return token == epoch && active == 1
    }
    func isolatedOffscreen<T>(_ body: () -> T) -> T {
        let token = begin(); defer { end(token) }
        return body()
    }
    func display(width: Int, height: Int, revision: () -> Int64, render: () -> Int32) -> Bool {
        let token = begin(), before = revision(), status = render(), after = revision()
        let uncontended = end(token)
        return uncontended && status >= 0 && width > 0 && height > 0 && after != before
    }
}

/// Only render APIs live here. These calls never wait for an actor/client API.
/// C retains its CGL resources until every detached layer releases this reference.
public final class MPVRenderer: @unchecked Sendable {
    private let pointer: OpaquePointer
    private let callbackLock = NSLock()
    private var signal: MPVCallbackSignal?
    private let encodingLock = NSLock()
    private var encoding: MPVLayerOutput = .sdr
    public let mode: MPVRenderMode
    /// How mpv's colour targets encode frames now; GPU readbacks carry it so snapshots and
    /// picture in picture decode PQ/HLG pixels instead of showing them as SDR.
    public var outputEncoding: MPVLayerOutput {
        get { encodingLock.lock(); defer { encodingLock.unlock() }; return encoding }
        set { encodingLock.lock(); encoding = newValue; encodingLock.unlock() }
    }
    init(pointer: OpaquePointer, mode: MPVRenderMode) {
        self.pointer = pointer; self.mode = mode; flayer_mpv_retain(pointer)
    }
    deinit {
        flayer_mpv_set_render_callback(pointer, nil, nil)
        flayer_mpv_release(pointer)
    }
    func setUpdateHandler(_ handler: (@Sendable () -> Void)?) {
        callbackLock.lock(); defer { callbackLock.unlock() }
        flayer_mpv_set_render_callback(pointer, nil, nil)
        signal = handler.map { MPVCallbackSignal($0) }
        if let signal {
            flayer_mpv_set_render_callback(pointer, MPVCallbackSignal.callback, Unmanaged.passUnretained(signal).toOpaque())
        }
    }
    var context: CGLContextObj? { flayer_mpv_gl_context(pointer).map { CGLContextObj(OpaquePointer($0)) } }
    var pixelFormat: CGLPixelFormatObj? { flayer_mpv_gl_pixel_format(pointer).map(OpaquePointer.init) }
    /// True when CGL granted the half-float format requested for EDR output.
    public var isFloatFramebuffer: Bool { mode == .openGL && flayer_mpv_gl_is_float(pointer) != 0 }
    public func frameRevision() -> Int64 { flayer_mpv_frame_revision(pointer) }
    public func metrics() -> MPVRendererMetrics {
        var rendered: Int64 = 0, skipped: Int64 = 0
        var width: Int32 = 0, height: Int32 = 0
        flayer_mpv_render_metrics(pointer, &rendered, &skipped, &width, &height)
        return MPVRendererMetrics(renderedFrames: rendered, intentionallySkippedFrames: skipped,
                                  frameWidth: Int(width), frameHeight: Int(height))
    }
    func needsFrame() -> Bool { flayer_mpv_gl_needs_frame(pointer) != 0 }
    func needsDisplayFrame() -> Bool { flayer_mpv_gl_needs_display(pointer) != 0 }
    private let attribution = MPVDisplayAttribution()
    func render(fbo: Int32, width: Int, height: Int, force: Bool) -> Bool {
        submit(fbo: fbo, width: width, height: height, force: force).attributed
    }
    fileprivate func submit(fbo: Int32, width: Int, height: Int, force: Bool) -> (submitted: Bool, attributed: Bool) {
        noteDrawSize(width: width, height: height)
        var submitted: Int32 = 0
        let attributed = attribution.display(width: width, height: height, revision: frameRevision) {
            flayer_mpv_gl_submit(pointer, fbo, Int32(width), Int32(height), 1, force ? 1 : 0, &submitted)
        }
        return (submitted != 0, attributed)
    }

    private let drawSizeLock = NSLock()
    private var drawSize = (width: 0, height: 0)
    private var drawSizeObserver: (@Sendable () -> Void)?
    /// The pixel size of the last frame the display layer asked mpv to draw (window backing size).
    public var lastDrawSize: (width: Int, height: Int) {
        drawSizeLock.lock(); defer { drawSizeLock.unlock() }
        return drawSize
    }
    /// Called on the display thread whenever the draw size changes; the handler must hop to its own queue.
    public func setDrawSizeObserver(_ handler: (@Sendable () -> Void)?) {
        drawSizeLock.lock(); drawSizeObserver = handler; drawSizeLock.unlock()
    }
    private var lastDrawUptime: TimeInterval = 0
    /// Seconds since the layer last reported an attributable onscreen draw; not proof of a frame PTS.
    public var secondsSinceLastDraw: TimeInterval {
        drawSizeLock.lock(); defer { drawSizeLock.unlock() }
        return lastDrawUptime == 0 ? .infinity : ProcessInfo.processInfo.systemUptime - lastDrawUptime
    }
    private func noteDrawSize(width: Int, height: Int) {
        drawSizeLock.lock()
        guard drawSize.width != width || drawSize.height != height else { drawSizeLock.unlock(); return }
        drawSize = (width, height)
        let observer = drawSizeObserver
        drawSizeLock.unlock()
        observer?()
    }
    func skip() { _ = flayer_mpv_gl_skip(pointer) }
    func reportSwap(attributed: Bool = true) {
        flayer_mpv_gl_report_swap(pointer)
        guard attributed else { return }
        drawSizeLock.lock(); lastDrawUptime = ProcessInfo.processInfo.systemUptime; drawSizeLock.unlock()
    }

    /// GPU readback for verification/thumbnail generation, never the display path.
    public func readFrame(width: Int, height: Int) throws -> MPVSoftwareFrame {
        guard mode == .openGL, (1...8192).contains(width), (1...8192).contains(height) else {
            throw MPVBackendError.invalidInput(FL("GPU 截图尺寸或渲染模式无效"))
        }
        var data = Data(count: width * height * 4)
        let encoding = outputEncoding
        let status = data.withUnsafeMutableBytes {
            bytes in attribution.isolatedOffscreen {
                flayer_mpv_gl_read_frame(pointer, Int32(width), Int32(height), bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
        }
        guard status >= 0 else { throw MPVBackendError.operation(FL("GPU 帧读取失败")) }
        return MPVSoftwareFrame(width: width, height: height, revision: frameRevision(), rgba: data, encoding: encoding)
    }
    /// Harness only (`backend shade`): one persistent RGBA8 render target reused by every `renderToTarget` call, so
    /// timing does not include per-frame texture and framebuffer allocation. The player path does not use it.
    public func prepareShadeTarget(width: Int, height: Int) throws {
        guard mode == .openGL, (1...8192).contains(width), (1...8192).contains(height) else {
            throw MPVBackendError.invalidInput(FL("GPU 截图尺寸或渲染模式无效"))
        }
        guard flayer_mpv_gl_shade_target(pointer, Int32(width), Int32(height)) >= 0 else { throw MPVBackendError.operation(FL("GPU 渲染目标创建失败")) }
    }
    /// Renders the next frame into the persistent target and waits for the GPU; no readback.
    public func renderToShadeTarget() throws {
        guard attribution.isolatedOffscreen({ flayer_mpv_gl_shade_render(pointer, nil, 0) }) >= 0 else { throw MPVBackendError.operation(FL("GPU 帧渲染失败")) }
    }
    /// Renders into the persistent target and reads the pixels back.
    public func readShadeTarget(width: Int, height: Int) throws -> MPVSoftwareFrame {
        var data = Data(count: width * height * 4)
        let status = data.withUnsafeMutableBytes { bytes in attribution.isolatedOffscreen { flayer_mpv_gl_shade_render(pointer, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count) } }
        guard status >= 0 else { throw MPVBackendError.operation(FL("GPU 帧读取失败")) }
        return MPVSoftwareFrame(width: width, height: height, revision: frameRevision(), rgba: data, encoding: outputEncoding)
    }
    public func releaseShadeTarget() { flayer_mpv_gl_shade_free(pointer) }
    /// Headless performance sampling: renders the next frame offscreen and waits for the GPU, without a readback.
    public func renderOffscreen(width: Int, height: Int) throws {
        guard mode == .openGL, (1...8192).contains(width), (1...8192).contains(height) else {
            throw MPVBackendError.invalidInput(FL("GPU 截图尺寸或渲染模式无效"))
        }
        guard attribution.isolatedOffscreen({ flayer_mpv_gl_read_frame(pointer, Int32(width), Int32(height), nil, 0) }) >= 0 else { throw MPVBackendError.operation(FL("GPU 帧渲染失败")) }
    }
}

public struct MPVRendererMetrics: Sendable {
    public let renderedFrames: Int64
    public let intentionallySkippedFrames: Int64
    public let frameWidth: Int
    public let frameHeight: Int
}

/// How the layer's pixels are encoded. `.sdr` leaves the layer untagged (no
/// colour matching), exactly as before; `.pq`/`.hlg` tag it ITU-R BT.2100 so
/// Core Animation decodes what mpv wrote, with EDR when the framebuffer is float.
public enum MPVLayerOutput: String, Sendable {
    case sdr, pq, hlg
    /// The BT.2100 colour space of PQ/HLG pixels; nil for untagged SDR.
    public var colorSpace: CGColorSpace? {
        switch self {
        case .sdr: return nil
        case .pq: return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        case .hlg: return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        }
    }
    /// Tags a CoreVideo buffer holding pixels in this encoding (BT.2020 primaries, PQ or HLG); SDR stays untagged.
    public func tag(_ buffer: CVBuffer) {
        guard self != .sdr else { return }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              self == .hlg ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                              .shouldPropagate)
    }
}

/// A native OpenGL display surface. Its framebuffer follows the layer's Retina
/// backing size; no fixed-size software image is enlarged to fill the window.
public final class MPVVideoLayer: CAOpenGLLayer {
    public let renderer: MPVRenderer
    private let displayQueue = DispatchQueue(label: "app.flayer.mpv.render", qos: .userInteractive)
    private let displayLock = NSRecursiveLock()
    private let requestLock = NSLock()
    private var displayScheduled = false
    private var pendingDisplay = false
    private var pendingForce = false
    private var forceDraw = true
    private var submissions = 0
    private var didDraw = false

    public init(renderer: MPVRenderer) {
        self.renderer = renderer
        super.init()
        isAsynchronous = false
        isOpaque = true
        backgroundColor = NSColor.black.cgColor
        needsDisplayOnBoundsChange = true
        renderer.setUpdateHandler { [weak self] in self?.requestDisplay() }
    }
    public override init(layer: Any) {
        guard let previous = layer as? MPVVideoLayer else { fatalError("Invalid MPV layer copy") }
        renderer = previous.renderer
        super.init(layer: layer)
    }
    public required init?(coder: NSCoder) { nil }
    public private(set) var output: MPVLayerOutput = .sdr
    /// Tags the layer for what mpv now encodes. Main thread only.
    @MainActor public func apply(_ output: MPVLayerOutput) {
        guard output != self.output else { return }
        self.output = output
        let float = renderer.isFloatFramebuffer
        CATransaction.begin(); CATransaction.setDisableActions(true)
        colorspace = output.colorSpace
        // EDR needs the float framebuffer; an 8-bit layer is only colour matched.
        if float {
            wantsExtendedDynamicRangeContent = output != .sdr
            contentsFormat = output != .sdr ? .RGBA16Float : .RGBA8Uint
            if #available(macOS 26.0, *) { preferredDynamicRange = output != .sdr ? .high : .standard }
        }
        CATransaction.commit()
        requestDisplay(force: true)
    }
    public func requestDisplay(force: Bool = false) {
        requestLock.lock()
        pendingDisplay = true; pendingForce = pendingForce || force
        guard !displayScheduled else { requestLock.unlock(); return }
        displayScheduled = true; requestLock.unlock()
        // Coalesce arbitrary native wakeups into at most one queued display job.
        // A slow resize/transaction cannot accumulate hundreds of stale jobs.
        displayQueue.async { [weak self] in self?.drainDisplayRequests() }
    }
    private func drainDisplayRequests() {
        while true {
            requestLock.lock()
            guard pendingDisplay else { displayScheduled = false; requestLock.unlock(); return }
            pendingDisplay = false
            let force = pendingForce; pendingForce = false
            requestLock.unlock()
            displayLock.lock(); if force { forceDraw = true }; displayLock.unlock()
            display()
        }
    }
    public override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        guard let format = renderer.pixelFormat else { return super.copyCGLPixelFormat(forDisplayMask: mask) }
        return CGLRetainPixelFormat(format)
    }
    public override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        guard let context = renderer.context else { return super.copyCGLContext(forPixelFormat: pf) }
        return CGLRetainContext(context)
    }
    public override func canDraw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                                 forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
        forceDraw || renderer.needsDisplayFrame()
    }
    public override func draw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                              forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) {
        var framebuffer: GLint = 0
        var viewport = [GLint](repeating: 0, count: 4)
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &framebuffer)
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
        let width = viewport[2] > 0 ? Int(viewport[2]) : Int(bounds.width * contentsScale)
        let height = viewport[3] > 0 ? Int(viewport[3]) : Int(bounds.height * contentsScale)
        submitDisplayFrame(framebuffer: framebuffer, width: width, height: height)
        glFlush()
        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    }
    public override func display() {
        displayLock.lock(); defer { displayLock.unlock() }
        submissions = 0; didDraw = false
        CATransaction.begin(); CATransaction.setDisableActions(true)
        super.display()
        CATransaction.commit(); CATransaction.flush()
        finishDisplayPass()
    }

    // Also exercised with a real off-window FBO, with no CA display transaction in flight.
    func submitDisplayFrame(framebuffer: GLint, width: Int, height: Int) {
        let result = renderer.submit(fbo: framebuffer, width: width, height: height, force: forceDraw)
        guard result.submitted else { return }
        forceDraw = false; submissions += 1
        didDraw = didDraw || result.attributed
    }

    @discardableResult
    func finishDisplayPass() -> Bool {
        if submissions > 0 {
            for i in 0..<submissions { renderer.reportSwap(attributed: i == 0 && didDraw) }
            submissions = 0; didDraw = false
            return true
        }
        // Drain a new mpv update at most once. Outstanding display debt alone
        // never schedules work while the window has no drawable.
        if renderer.needsFrame() { renderer.skip() }
        return false
    }
}

@MainActor
public final class MPVVideoView: NSView {
    public let videoLayer: MPVVideoLayer
    public init(backend: MPVBackend) {
        videoLayer = MPVVideoLayer(renderer: backend.renderer)
        super.init(frame: .zero)
        wantsLayer = true; layer = videoLayer
        updateScale()
    }
    public required init?(coder: NSCoder) { nil }
    public override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
        updateScale(); videoLayer.requestDisplay(force: true)
    }
    public override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateScale(); videoLayer.requestDisplay(force: true) }
    public override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateScale(); videoLayer.requestDisplay(force: true) }
    private func updateScale() {
        videoLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    }
}
