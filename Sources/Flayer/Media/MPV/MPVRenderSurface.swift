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
    private var stopLayer: (@Sendable () -> Void)?
    private var displayStopped = false
    private var forceLayer: (@Sendable () -> Void)?
    let idleVideoRelease = MPVIdleVideoRelease()
    // Display queue → CGL → mpv. A layer's request lock is a leaf: release it
    // before CA, CGL, dispatch, or any other lock. The main thread only publishes
    // requests; no thread holds one of these locks while waiting for a target.
    let displayQueue = DispatchQueue(label: "app.flayer.mpv.render", qos: .userInteractive)
    let drawingRest = MPVDrawingRest()
    private let displayKey = DispatchSpecificKey<UInt8>()
    fileprivate var onDisplayQueue: Bool { DispatchQueue.getSpecific(key: displayKey) != nil }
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
        displayQueue.setSpecific(key: displayKey, value: 1)
    }
    deinit {
        stopDisplayUpdates()
        flayer_mpv_release(pointer)
    }

    // The backend calls this before destroying the native context. A barrier
    // drains only work already executing, never a scheduled presentation time.
    func stopDisplayUpdates() {
        idleVideoRelease.invalidate(closing: true)
        callbackLock.lock()
        displayStopped = true
        installUpdateHandler(nil)
        let stop = stopLayer
        stopLayer = nil; forceLayer = nil
        stop?()
        callbackLock.unlock()
        // Open any geometry gate before the existing synchronous queue drain.
        drawingRest.stop()
        // Retire the first-picture observer in the same existing drain, after
        // every in-flight drawing and before the native render context is freed.
        if onDisplayQueue { retireSwapObservation() }
        else { displayQueue.sync { retireSwapObservation() } }
    }

    fileprivate func installLayer(update: @escaping @Sendable () -> Void, force: @escaping @Sendable () -> Void,
                                  stop: @escaping @Sendable () -> Void) {
        callbackLock.lock()
        guard !displayStopped else { callbackLock.unlock(); stop(); return }
        let previous = stopLayer
        previous?()
        stopLayer = stop; forceLayer = force
        installUpdateHandler(update)
        callbackLock.unlock()
    }

    /// Forward the native teardown once. Opening a new file invalidates the ticket
    /// without waiting for CGL. If it overlaps the skip, force a real layer turn:
    /// libmpv may already have moved the paused first picture into cur_frame.
    func releaseIdleVideo() {
        guard mode == .openGL, let ticket = idleVideoRelease.ticket() else { return }
        ticket.observe?(.queued)
        displayQueue.async { [weak self] in
            guard let self, let ctx = context else { return }
            ticket.observe?(.beforeLock)
            guard CGLLockContext(ctx) == kCGLNoError else { return }
            guard idleVideoRelease.claim(ticket) else {
                CGLUnlockContext(ctx); ticket.observe?(.discarded); return
            }
            ticket.observe?(.insideLock)
            // Forced with zero geometry explicitly requests maintenance, without a drawable.
            // The native shim uses the same recursive CGL lock and restores the caller's context.
            let status = flayer_mpv_gl_render(pointer, 0, 0, 0, 0, 1)
            CGLUnlockContext(ctx)
            ticket.observe?(status >= 0 ? .skipped : .nativeFailure)
            if idleVideoRelease.replaced(ticket) {
                callbackLock.lock(); let force = displayStopped ? nil : forceLayer; callbackLock.unlock()
                if let force { force(); ticket.observe?(.forced) }
            }
        }
    }

    func setUpdateHandler(_ handler: (@Sendable () -> Void)?) {
        callbackLock.lock(); defer { callbackLock.unlock() }
        if !displayStopped { installUpdateHandler(handler) }
    }

    // Only the registration lock surrounds unregistration; the native callback
    // just publishes a request and never takes this lock.
    private func installUpdateHandler(_ handler: (@Sendable () -> Void)?) {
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
    func displayTiming() -> (needsDisplay: Bool, wait: Int64) {
        var info = flayer_mpv_display_timing()
        guard flayer_mpv_gl_peek_display(pointer, &info) >= 0 else { return (false, 0) }
        return (info.needs_display != 0, info.wait_ns)
    }
    func clockNowNanoseconds() -> Int64 { flayer_mpv_time_ns(pointer) }

    private let attribution = MPVDisplayAttribution()
    func render(fbo: Int32, width: Int, height: Int, force: Bool) -> Bool {
        submit(fbo: fbo, width: width, height: height, force: force).attributed
    }
    func submit(fbo: Int32, width: Int, height: Int, force: Bool) -> (submitted: Bool, attributed: Bool) {
        var submitted: Int32 = 0
        let attributed = attribution.display(width: width, height: height, revision: frameRevision) {
            flayer_mpv_gl_submit(pointer, fbo, Int32(width), Int32(height), 1, force ? 1 : 0, &submitted)
        }
        if submitted != 0 { noteDrawSize(width: width, height: height) }
        return (submitted != 0, attributed)
    }

    func submitDue(fbo: Int32, width: Int, height: Int, force: Bool, lead: Int64)
        -> (submitted: Bool, attributed: Bool, retry: Int64) {
        var submitted: Int32 = 0, retry: Int64 = 0
        let attributed = attribution.display(width: width, height: height, revision: frameRevision) {
            flayer_mpv_gl_submit_due(pointer, fbo, Int32(width), Int32(height), 1, force ? 1 : 0,
                                     lead, &submitted, &retry)
        }
        if submitted != 0 { noteDrawSize(width: width, height: height) }
        return (submitted != 0, attributed, retry)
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
    // A separate one-shot observer, owned solely by displayQueue. Registration
    // acknowledges the queued turn (never a synchronous hop from the main actor),
    // so a display that was already in progress cannot satisfy a new watcher.
    private var nextAttributedSwap: (id: UUID, handler: @Sendable () -> Void)?
    private var swapObservationsRetired = false

    // Enter from the same actor as the watcher so its enqueue is ordered with
    // replacement's cancellation. The handler only publishes a notification.
    @MainActor
    func observeNextAttributedSwap(id: UUID, handler: @escaping @Sendable () -> Void) async {
        guard !Task.isCancelled else { return }
        await withCheckedContinuation { (registered: CheckedContinuation<Void, Never>) in
            displayQueue.async { [weak self] in
                defer { registered.resume() }
                guard let self, !self.swapObservationsRetired else { return }
                self.nextAttributedSwap = (id, handler)
            }
        }
    }

    func cancelSwapObservation(id: UUID) {
        displayQueue.async { [weak self] in
            guard let self, self.nextAttributedSwap?.id == id else { return }
            self.nextAttributedSwap = nil
        }
    }

    private func retireSwapObservation() {
        swapObservationsRetired = true
        nextAttributedSwap = nil
    }

    func skip() { _ = flayer_mpv_gl_skip(pointer) }
    func reportSwap(attributed: Bool = true) {
        flayer_mpv_gl_report_swap(pointer)
        guard attributed else { return }
        drawSizeLock.lock(); lastDrawUptime = ProcessInfo.processInfo.systemUptime; drawSizeLock.unlock()
        // Offscreen/direct harness reports never count toward onscreen readiness.
        guard onDisplayQueue, let observer = nextAttributedSwap else { return }
        nextAttributedSwap = nil
        observer.handler()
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

/// A one-shot alarm is activated before it can escape. A cancelled source is
/// never suspended, and its handler captures the surface weakly.
protocol MPVDisplayAlarm: AnyObject {
    func cancel()
}

private final class MPVPresentationAlarm: MPVDisplayAlarm {
    private let source: DispatchSourceTimer
    init(on queue: DispatchQueue, delay: Int64, fire: @escaping @Sendable () -> Void) {
        source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        source.setEventHandler(handler: fire)
        source.schedule(deadline: .now() + .nanoseconds(Int(delay)), leeway: .microseconds(500))
        source.activate()
    }
    func cancel() { source.cancel() }
}

/// A one-shot post-commit observer on the main run loop. Cancelled on fire or layer retirement.
protocol MPVCommitObserver: AnyObject {
    func cancel()
}

private final class MPVMainRunLoopCommitObserver: MPVCommitObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var observer: CFRunLoopObserver?

    init(fire: @escaping @Sendable () -> Void) {
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        // Core Animation commits the implicit transaction at order 2_000_000 on the
        // main run loop; running above it guarantees the new size is committed.
        let created = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, activities, false, 2_000_001
        ) { [weak self] _, _ in
            guard let self, self.consume() else { return }
            fire()
        }
        if let created {
            lock.lock(); observer = created; lock.unlock()
            let mainLoop = CFRunLoopGetMain()
            CFRunLoopAddObserver(mainLoop, created, .commonModes)
            // Always wake the main run loop, on the main thread too: AppKit and Core
            // Animation run layout inside the order-2_000_000 beforeWaiting commit callout,
            // where CFRunLoop has already collected its observers and would otherwise sleep
            // until an unrelated wake-up.
            CFRunLoopWakeUp(mainLoop)
        }
    }

    private func consume() -> Bool {
        lock.lock()
        let current = observer
        observer = nil
        lock.unlock()
        if let current { CFRunLoopObserverInvalidate(current) }
        return current != nil
    }

    func cancel() { _ = consume() }
    deinit { cancel() }
}

/// Only the drawable and the presentation clock are replaceable: the headless
/// FBO harness uses the same request, geometry, close and swap machinery as CA.
struct MPVDisplayEnvironment: Sendable {
    var uptime: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    var timing: @Sendable (MPVRenderer) -> (needsDisplay: Bool, wait: Int64) = { $0.displayTiming() }
    var alarm: @Sendable (DispatchQueue, Int64, @escaping @Sendable () -> Void) -> MPVDisplayAlarm =
        { MPVPresentationAlarm(on: $0, delay: $1, fire: $2) }
    var afterCommit: @Sendable (@escaping @Sendable () -> Void) -> MPVCommitObserver =
        { MPVMainRunLoopCommitObserver(fire: $0) }
    var drawable: (@Sendable (MPVVideoLayer, Int, Int) -> Void)?
}

/// A native OpenGL display surface. Its framebuffer follows the layer's Retina
/// backing size; no fixed-size software image is enlarged to fill the window.
public final class MPVVideoLayer: CAOpenGLLayer {
    public let renderer: MPVRenderer
    private let environment: MPVDisplayEnvironment
    private let drawingRestLimit: DispatchTimeInterval
    private let drawingRestDispatch: MPVDrawingRest.MainDispatch
    private let drawingRestWaitEnded: (@Sendable (Bool) -> Void)?
    private let isCopy: Bool
    private struct Geometry {
        var width = 0, height = 0
        var generation: UInt64 = 0
    }

    // Publication only. Never hold this lock in Core Animation, dispatch, CFRunLoop or CGL.
    private let requestLock = NSLock()
    private var geometry = Geometry(), pendingForce = false, turnScheduled = false, closed = false
    private var installed = false
    private var commitArmed = false, commitToken: UInt64 = 0, committedGeneration: UInt64 = 0
    private var commitObserver: MPVCommitObserver?
    private var alarmArmed = false
    private var alarmObserver: (@Sendable (Bool) -> Void)?
    // Below: touched only on renderer.displayQueue, apart from the isolated
    // headless submit/finish harness (no CA requests or concurrent callers).
    private var activeGeometry = Geometry(), inPass = false, forceDraw = true, retainedForce = false
    private var submissions = 0, didDraw = false, retry: Int64 = 0
    private var lastDrawnViewport: (Int, Int)?, correctedGeneration: UInt64?
    private var timer: MPVDisplayAlarm?, alarmDeadline: UInt64?, alarmGeneration: UInt64 = 0
    private var lead: Int64 = 0, completedDraws = 0

    public convenience init(renderer: MPVRenderer) {
        self.init(renderer: renderer, environment: MPVDisplayEnvironment())
    }

    init(renderer: MPVRenderer, environment: MPVDisplayEnvironment,
         drawingRestLimit: DispatchTimeInterval = .milliseconds(100),
         drawingRestDispatch: @escaping MPVDrawingRest.MainDispatch = MPVDrawingRest.dispatchOnMain,
         drawingRestWaitEnded: (@Sendable (Bool) -> Void)? = nil) {
        self.renderer = renderer; self.environment = environment; isCopy = false
        self.drawingRestLimit = drawingRestLimit
        self.drawingRestDispatch = drawingRestDispatch
        self.drawingRestWaitEnded = drawingRestWaitEnded
        super.init()
        isAsynchronous = false
        isOpaque = true
        contentsGravity = .resizeAspect
        backgroundColor = NSColor.black.cgColor
        needsDisplayOnBoundsChange = false
        requestLock.lock(); installed = true; requestLock.unlock()
        renderer.installLayer(update: { [weak self] in self?.requestDisplay() },
                              force: { [weak self] in self?.requestDisplay(force: true) },
                              stop: { [weak self] in self?.invalidateDisplay() })
    }
    public override init(layer: Any) {
        guard let previous = layer as? MPVVideoLayer else { fatalError("Invalid MPV layer copy") }
        renderer = previous.renderer; environment = previous.environment; isCopy = true
        drawingRestLimit = previous.drawingRestLimit
        drawingRestDispatch = previous.drawingRestDispatch
        drawingRestWaitEnded = previous.drawingRestWaitEnded
        super.init(layer: layer)
    }
    public required init?(coder: NSCoder) { nil }
    deinit {
        commitObserver?.cancel()
        timer?.cancel()
    }
    public private(set) var output: MPVLayerOutput = .sdr
    /// Tags the layer for what mpv now encodes. Main thread only. The float
    /// flag is fixed at CGL creation and its getter does not acquire CGL.
    @MainActor public func apply(_ output: MPVLayerOutput) {
        guard !isCopy, output != self.output else { return }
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
    public override var bounds: CGRect { didSet { publishGeometry() } }
    public override var contentsScale: CGFloat { didSet { publishGeometry() } }

    /// layout(), bounds and backing-scale changes all publish the same pixels.
    /// Read CA before taking the leaf lock; rendering never reads main-thread geometry.
    fileprivate func publishGeometry() {
        guard !isCopy else { return }
        let size = bounds.size, scale = contentsScale
        func pixels(_ n: CGFloat) -> Int {
            let value = (n * scale).rounded()
            return value.isFinite ? Int(min(CGFloat(Int32.max), max(0, value))) : 0
        }
        enqueue(force: true, size: (pixels(size.width), pixels(size.height)))
    }

    public func requestDisplay(force: Bool = false) { enqueue(force: force, size: nil) }

    @MainActor
    func whileDrawingRests(_ work: @escaping MPVDrawingRest.Work) {
        requestLock.lock()
        let draws = !isCopy && installed && !closed && renderer.mode == .openGL
        requestLock.unlock()
        // The queue's existing turn/force/geometry coalescer still publishes
        // normally throughout the rest, so the next turn sees the last size.
        renderer.drawingRest.enqueue(on: renderer.displayQueue, canDraw: draws, limit: drawingRestLimit,
                                     dispatch: drawingRestDispatch, waitEnded: drawingRestWaitEnded, work: work)
    }

    private func enqueue(force: Bool, size: (Int, Int)?) {
        guard !isCopy else { return }
        var needCommitObserver = false
        var token: UInt64 = 0
        var shouldScheduleTurn = false
        requestLock.lock()
        guard installed, !closed else { requestLock.unlock(); return }
        if let (w, h) = size {
            guard w != geometry.width || h != geometry.height else { requestLock.unlock(); return }
            geometry.width = w; geometry.height = h; geometry.generation &+= 1
            if w > 0, h > 0, !commitArmed {
                commitArmed = true
                commitToken &+= 1
                token = commitToken
                needCommitObserver = true
            }
        }
        pendingForce = pendingForce || force
        if !turnScheduled {
            turnScheduled = true
            shouldScheduleTurn = true
        }
        requestLock.unlock()
        if needCommitObserver {
            let observer = environment.afterCommit { [weak self] in
                self?.handlePostCommit(token: token)
            }
            var cancelNow = false
            requestLock.lock()
            if closed || !commitArmed || commitToken != token {
                cancelNow = true
            } else {
                commitObserver = observer
            }
            requestLock.unlock()
            if cancelNow { observer.cancel() }
        }
        if shouldScheduleTurn {
            renderer.displayQueue.async { [weak self] in self?.serviceDisplayRequest() }
        }
    }

    private func handlePostCommit(token: UInt64) {
        var shouldScheduleTurn = false
        var finishedObserver: MPVCommitObserver?
        requestLock.lock()
        guard installed, !closed, commitArmed, commitToken == token else {
            requestLock.unlock(); return
        }
        commitArmed = false
        finishedObserver = commitObserver
        commitObserver = nil
        committedGeneration = geometry.generation
        if !turnScheduled {
            turnScheduled = true
            shouldScheduleTurn = true
        }
        requestLock.unlock()
        finishedObserver?.cancel()
        if shouldScheduleTurn {
            renderer.displayQueue.async { [weak self] in self?.serviceDisplayRequest() }
        }
    }

    // No synchronous hop to the display queue from main or a CA callback.
    public override func display() { requestDisplay(force: true) }

    private func invalidateDisplay() {
        guard !isCopy else { return }
        requestLock.lock()
        closed = true
        commitArmed = false
        commitToken &+= 1
        let pendingCommit = commitObserver
        commitObserver = nil
        requestLock.unlock()
        pendingCommit?.cancel()
        if renderer.onDisplayQueue { disarm() }
        else { renderer.displayQueue.async { [weak self] in self?.disarm() } }
    }

    var isAlarmArmed: Bool {
        requestLock.lock(); defer { requestLock.unlock() }
        return alarmArmed
    }

    func setAlarmStateObserver(_ observer: (@Sendable (Bool) -> Void)?) {
        requestLock.lock(); alarmObserver = observer; requestLock.unlock()
    }

    private func disarm() {
        alarmGeneration &+= 1
        timer?.cancel(); timer = nil; alarmDeadline = nil
        var observer: (@Sendable (Bool) -> Void)?
        requestLock.lock()
        let changed = alarmArmed
        alarmArmed = false
        if changed { observer = alarmObserver }
        requestLock.unlock()
        if changed { observer?(false) }
    }

    private func arm(after delay: Int64) {
        let bounded = min(150_000_000, max(1, delay))
        let deadline = environment.uptime() &+ UInt64(bounded)
        // An earlier alarm will re-inspect the frame. Do not push it farther
        // away for a resize or a train of otherwise identical native wakeups.
        if let previous = alarmDeadline, previous <= deadline { return }
        disarm()
        let generation = alarmGeneration
        alarmDeadline = deadline
        timer = environment.alarm(renderer.displayQueue, bounded) { [weak self] in
            guard let self, self.alarmGeneration == generation else { return }
            self.disarm()
            self.requestDisplay()
        }
        var observer: (@Sendable (Bool) -> Void)?
        requestLock.lock()
        alarmArmed = true
        observer = alarmObserver
        requestLock.unlock()
        observer?(true)
    }

    private func serviceDisplayRequest() {
        dispatchPrecondition(condition: .onQueue(renderer.displayQueue))
        requestLock.lock()
        let current = geometry, force = pendingForce, retired = closed
        let committed = committedGeneration
        pendingForce = false; turnScheduled = false
        requestLock.unlock()
        guard !retired else { disarm(); return }
        retainedForce = retainedForce || force
        let needsPostCommitFollowUp = current.width > 0 && current.height > 0 &&
            committed == current.generation &&
            correctedGeneration != current.generation &&
            (lastDrawnViewport.map { $0.0 != current.width || $0.1 != current.height } ?? true)
        let timing = environment.timing(renderer)
        if timing.wait > lead { arm(after: timing.wait - lead); return }
        disarm()
        guard retainedForce || needsPostCommitFollowUp || timing.needsDisplay else { return }
        activeGeometry = current; forceDraw = retainedForce || needsPostCommitFollowUp
        // Clear a one-shot force before presenting. A deferred canDraw
        // restores it; any layout that arrives during the pass already has a turn.
        retainedForce = false
        let start = environment.uptime()
        retry = 0; submissions = 0; didDraw = false; inPass = true
        if let drawable = environment.drawable {
            drawable(self, current.width, current.height)
        } else {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            super.display()
            CATransaction.commit(); CATransaction.flush()
        }
        inPass = false
        let drew = finishDisplayPass()
        if retry > 0 {
            retainedForce = retainedForce || forceDraw
            arm(after: retry)
            return
        }
        if committed == current.generation {
            correctedGeneration = current.generation
        }
        guard drew else { return }
        completedDraws += 1
        // The first pass compiles shaders and allocates buffers; take the first lead sample from the second drawing.
        guard completedDraws >= 2 else { return }
        let end = environment.uptime()
        let elapsed = Int64(min(25_000_000, end >= start ? end - start : 0))
        lead = completedDraws == 2 ? elapsed : (3 * lead + elapsed) / 4
    }

    public override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        guard !isCopy, let format = renderer.pixelFormat else { return super.copyCGLPixelFormat(forDisplayMask: mask) }
        return CGLRetainPixelFormat(format)
    }
    public override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        guard !isCopy, let context = renderer.context else { return super.copyCGLContext(forPixelFormat: pf) }
        return CGLRetainContext(context)
    }
    /// Shared due decision for Core Animation's canDraw and the headless seam:
    /// a not-yet-due frame defers even a forced turn so CA keeps the old picture.
    func canDrawDisplayFrame() -> Bool {
        guard !isCopy else { return false }
        let timing = environment.timing(renderer)
        let clampedLead = min(25_000_000, max(0, lead))
        if timing.wait > clampedLead {
            retry = timing.wait - clampedLead
            return false
        }
        return forceDraw || timing.needsDisplay
    }

    public override func canDraw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                                 forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
        guard !isCopy, renderer.onDisplayQueue, inPass else { return false }
        return canDrawDisplayFrame()
    }
    public override func draw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                              forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) {
        guard !isCopy, renderer.onDisplayQueue, inPass else { return }
        var framebuffer: GLint = 0
        var viewport = [GLint](repeating: 0, count: 4)
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &framebuffer)
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
        let width = viewport[2] > 0 ? Int(viewport[2]) : activeGeometry.width
        let height = viewport[3] > 0 ? Int(viewport[3]) : activeGeometry.height
        guard submitDisplayFrame(framebuffer: framebuffer, width: width, height: height) else { return }
        glFlush()
        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    }

    // Once canDraw has said yes, draw always renders so Core Animation never
    // commits an untouched buffer. Also exercised directly with an off-window FBO.
    @discardableResult
    func submitDisplayFrame(framebuffer: GLint, width: Int, height: Int) -> Bool {
        guard !isCopy else { return false }
        let result = renderer.submit(fbo: framebuffer, width: width, height: height, force: true)
        guard result.submitted else { return false }
        lastDrawnViewport = (width, height)
        forceDraw = false; submissions += 1
        didDraw = didDraw || result.attributed
        return true
    }

    @discardableResult
    func finishDisplayPass() -> Bool {
        guard !isCopy else { return false }
        if submissions > 0 {
            for i in 0..<submissions { renderer.reportSwap(attributed: i == 0 && didDraw) }
            submissions = 0; didDraw = false
            return true
        }
        // A newer, not-yet-due frame at submission must not become a hidden
        // skip; that would consume it before the alarm. An actually hidden
        // layer still drains a fresh mpv update once, without reporting a swap.
        if retry == 0, renderer.needsFrame() { renderer.skip() }
        return false
    }
}

@MainActor
public final class MPVVideoView: NSView {
    public let videoLayer: MPVVideoLayer
    public convenience init(backend: MPVBackend) {
        self.init(videoLayer: MPVVideoLayer(renderer: backend.renderer))
    }
    init(videoLayer: MPVVideoLayer) {
        self.videoLayer = videoLayer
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
        updateScale(); videoLayer.publishGeometry()
    }
    public override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateScale(); videoLayer.requestDisplay(force: true) }
    public override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateScale(); videoLayer.requestDisplay(force: true) }
    private func updateScale() {
        videoLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    }
}
