// Vicinia — HPSS desktop renderer: CAMetalLayer + CAMetalDisplayLink.
// SPDX-License-Identifier: MIT
//
// Techniques (re-implemented, no code copied): retained render-source
// snapshots and GPU-completion ownership (CocoaSpice CSMetalRenderer.m,
// Apache-2.0, d8d29fc); plane-specific CVMetalTextureCache mapping and texture
// wrapper retention (MetalPetal MTICVMetalTextureCache.m, MIT core, f9b7889).

import CoreVideo
import Metal
import QuartzCore
import UIKit

/// Keeps what one pass reads alive until the GPU has finished with it: the
/// textures it samples (the CVMetalTexture wrappers among them), the decoded
/// pixel buffers those wrappers map, and the texture cache they came from. A
/// pass may outlive the renderer, so this can hold the last reference to any
/// of them: it lets go of them in that order, statement by statement, and a
/// wrapper never outlives its pixel buffer or its cache. Invariant (why
/// @unchecked Sendable is sound): written only by init and deinit and never
/// dereferenced; the command-buffer completion handler merely releases it.
final class GPURetainer: @unchecked Sendable {
    private var textures: [AnyObject]
    private var pixelBuffers: [AnyObject]
    private var cache: AnyObject?

    init(textures: [AnyObject], pixelBuffers: [AnyObject], cache: AnyObject) {
        self.textures = textures
        self.pixelBuffers = pixelBuffers
        self.cache = cache
    }

    deinit {
        textures = []
        pixelBuffers = []
        cache = nil
    }
}

/// The target of one still pass, read once the GPU has finished writing it.
/// Invariant (why @unchecked Sendable is sound): immutable after init;
/// `image()` is called once, from the command buffer's completion handler,
/// after which nothing else touches the texture.
private final class StillReadback: @unchecked Sendable {
    private let target: any MTLTexture
    private let sources: GPURetainer
    private let colorSpace: CGColorSpace?

    init(target: any MTLTexture, sources: GPURetainer, colorSpace: CGColorSpace?) {
        self.target = target
        self.sources = sources
        self.colorSpace = colorSpace
    }

    func image() -> CGImage? {
        let width = target.width, height = target.height
        var bgra = Data(count: width * height * 4)
        bgra.withUnsafeMutableBytes { p in
            target.getBytes(p.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        guard let colorSpace, let provider = CGDataProvider(data: bgra as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

struct ColorParams {
    var r: SIMD4<Float>
    var g: SIMD4<Float>
    var b: SIMD4<Float>
    var offsets: SIMD4<Float>     // y offset, c offset, y scale, c scale

    static func make(matrix: String?, fullRange: Bool) -> ColorParams {
        // (Kr, Kb) per ITU-R BT.709 / BT.601 / BT.2020; default BT.709
        // when the buffer carries no matrix.
        let (kr, kb): (Float, Float) = switch matrix {
        case String(kCVImageBufferYCbCrMatrix_ITU_R_601_4): (0.299, 0.114)
        case String(kCVImageBufferYCbCrMatrix_ITU_R_2020): (0.2627, 0.0593)
        default: (0.2126, 0.0722)
        }
        let kg = 1 - kr - kb
        let r = SIMD4<Float>(1, 0, 2 * (1 - kr), 0)
        let g = SIMD4<Float>(1, -2 * kb * (1 - kb) / kg, -2 * kr * (1 - kr) / kg, 0)
        let b = SIMD4<Float>(1, 2 * (1 - kb), 0, 0)
        let offsets = fullRange
            ? SIMD4<Float>(0, 128.0 / 255.0, 1, 1)
            : SIMD4<Float>(16.0 / 255.0, 128.0 / 255.0, 255.0 / 219.0, 255.0 / 224.0)
        return ColorParams(r: r, g: g, b: b, offsets: offsets)
    }
}

private struct StripeQuad {
    var dst: SIMD4<Float>
    var src: SIMD4<Float>
}

@MainActor
final class DesktopRenderer: NSObject, @preconcurrency CAMetalDisplayLinkDelegate {
    let layer: CAMetalLayer
    let mailbox: DesktopUpdateMailbox
    let stats: RenderStats
    private(set) var evidence: EvidenceLog
    /// Useful viewport (safe area) inside the drawable, in pixels.
    var viewportPixels: CGRect = .zero { didSet { needsRedraw = true } }
    var displayScale: CGFloat = 1
    var zoom: CGFloat = 1
    var pan: CGPoint = .zero
    var onPresented: (@Sendable (DesktopPresentation) -> Void)?
    var onVideoPresented: (@Sendable (UInt64, UInt64, UInt32, UInt64) -> Void)?

    var viewportTransform: ViewportTransform? { shown.map { transform(for: $0) } }

    private func transform(for snapshot: DesktopSnapshot) -> ViewportTransform {
        let v = viewportPixels
        return ViewportTransform(geometry: snapshot.layout.desktopGeometry,
                                 viewport: CGRect(x: v.minX / displayScale, y: v.minY / displayScale,
                                                  width: v.width / displayScale, height: v.height / displayScale),
                                 zoom: zoom, pan: pan)
    }

    func changeZoom(by factor: CGFloat, from previous: CGPoint? = nil, to current: CGPoint? = nil) {
        guard let shown else { return }
        let visible = transform(for: shown)
        let center = CGPoint(x: visible.viewport.midX, y: visible.viewport.midY)
        let previous = previous ?? center, current = current ?? previous
        zoom = min(4, max(1, visible.zoom * factor))
        let ratio = zoom / visible.zoom
        // Invert the visible centered scale + pan, then place that same remote
        // point at the new centroid. The affine form also covers letterboxing.
        pan = CGPoint(x: current.x - center.x - (previous.x - center.x - visible.pan.x) * ratio,
                      y: current.y - center.y - (previous.y - center.y - visible.pan.y) * ratio)
        // Persist only the visible bounds, as for pan: reversal is immediate.
        pan = transform(for: shown).pan
        needsRedraw = true
    }

    func changePan(by delta: CGPoint) {
        guard let shown else { return }
        // Geometry may have clamped the visible offset since the previous gesture.
        let visible = transform(for: shown).pan
        pan = CGPoint(x: visible.x + delta.x, y: visible.y + delta.y)
        pan = transform(for: shown).pan
        needsRedraw = true
    }

    func fit() {
        zoom = 1; pan = .zero
        needsRedraw = true
    }

    /// The local zoom and pan, with the desktop they were chosen on.
    struct LocalViewport: Equatable {
        let geometry: DesktopGeometry
        let zoom: CGFloat
        let pan: CGPoint
    }

    /// Nil until a desktop is shown.
    var localViewport: LocalViewport? {
        shown.map { LocalViewport(geometry: $0.layout.desktopGeometry, zoom: zoom, pan: pan) }
    }

    /// The zoom and pan an earlier session of the same Mac left: they apply to
    /// the first desktop shown here, before it is drawn, if it is the same
    /// desktop; otherwise they are dropped and the desktop is shown whole.
    var restoring: LocalViewport?

    /// `first`: the first desktop about to be shown. The pan is kept within
    /// what the view, as it is now, can show.
    func restoreViewport(for first: DesktopSnapshot) {
        guard let viewport = restoring else { return }
        restoring = nil
        guard first.layout.desktopGeometry == viewport.geometry else { return }
        zoom = min(4, max(1, viewport.zoom))
        pan = viewport.pan
        pan = transform(for: first).pan
    }

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState
    private let cursorPipeline: any MTLRenderPipelineState
    // Read outside by tests only.
    private(set) var cursorTexture: (any MTLTexture)?
    private var cursorImage: CursorImage?
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Cursor movements not yet drawn: the UIKit timestamp of the OLDEST one is
    /// the start of local cursor latency (conservative when several share a frame).
    private(set) var cursorPending: (event: TimeInterval, handled: UInt64, moves: Int)?
    #endif
    private(set) var cursorPoint: CGPoint?
    /// `eventTime`: timestamp of the UIKit event that caused the movement; 0
    /// when no input did (the cursor placed at the first desktop), which is
    /// drawn like any other but is not a sample of input latency.
    /// Only a real movement requests a redraw: the controller calls this after
    /// every input, most of which leave the cursor where it is.
    func moveCursor(to point: CGPoint, eventTime: TimeInterval = 0) {
        guard point != cursorPoint else { return }
        needsRedraw = true
        cursorPoint = point
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        guard eventTime > 0 else { return }
        if cursorPending == nil { cursorPending = (eventTime, DispatchTime.now().uptimeNanoseconds, 1) }
        else { cursorPending?.moves += 1 }
        #endif
    }
    /// While a touch drag is armed or holds the primary button, a soft white disc
    /// with a thin dark-and-white rim lies under the cursor hotspot. It is drawn with the cursor, so it needs no
    /// desktop update and moves with the cursor in every frame.
    var showsPressIndicator = false { didSet { if showsPressIndicator != oldValue { needsRedraw = true } } }
    /// View points: neither the remote resolution nor local zoom changes it.
    static let pressIndicatorDiameter: CGFloat = 28
    private let pressTexture: (any MTLTexture)?
    /// The indicator's square in backing pixels, centred on the cursor hotspot.
    func pressIndicatorRect(cursorAt point: CGPoint, in transform: ViewportTransform) -> CGRect {
        let centre = transform.viewPoint(fromDesktop: point)
        let side = Self.pressIndicatorDiameter * displayScale
        return CGRect(x: centre.x * displayScale - side / 2, y: centre.y * displayScale - side / 2, width: side, height: side)
    }
    /// Texels across the indicator: enough for its 1-point contours at every display scale.
    static let pressTextureSide = 128
    /// The indicator as straight BGRA texels, for the cursor pipeline's blending.
    /// - The fill: white, at most 45 % opaque in the middle, fading smoothly to
    ///   nothing over the outer half of the radius.
    /// - Just inside the rim, a white contour 1 view point wide.
    /// - Outside it, a dark, half-transparent contour 1 view point wide, so the
    ///   disc stands out on white pages and dark content alike.
    static func pressIndicatorTexels() -> [UInt8] {
        let side = pressTextureSide
        let line = 2 / Double(pressIndicatorDiameter)              // one view point, in radii
        let edge = 2 / Double(side)                                // one texel, in radii: antialiasing
        func band(_ r: Double, _ inner: Double, _ outer: Double) -> Double {
            min(1, max(0, (r - inner) / edge + 0.5)) * min(1, max(0, (outer - r) / edge + 0.5))
        }
        var bgra = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let dx = (Double(x) + 0.5) / Double(side) * 2 - 1, dy = (Double(y) + 0.5) / Double(side) * 2 - 1
                let r = (dx * dx + dy * dy).squareRoot()
                let t = min(1, max(0, (1 - r) * 2))
                // Layers composed front over back, premultiplied, then made straight.
                var colour = 0.45 * t * t * (3 - 2 * t), alpha = colour
                let white = 0.9 * band(r, 1 - 2 * line, 1 - line)
                colour = white + colour * (1 - white); alpha = white + alpha * (1 - white)
                let dark = 0.45 * band(r, 1 - line, 1)
                colour *= 1 - dark; alpha = dark + alpha * (1 - dark)
                let grey = UInt8((alpha > 0 ? colour / alpha * 255 : 255).rounded())
                let i = (y * side + x) * 4
                bgra[i] = grey; bgra[i + 1] = grey; bgra[i + 2] = grey; bgra[i + 3] = UInt8((alpha * 255).rounded())
            }
        }
        return bgra
    }
    private static func makePressTexture(on device: any MTLDevice) -> (any MTLTexture)? {
        let side = pressTextureSide
        let bgra = pressIndicatorTexels()
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: side, height: side, mipmapped: false)
        d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        bgra.withUnsafeBytes { p in
            texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: p.baseAddress!, bytesPerRow: side * 4)
        }
        return texture
    }
    private var cursorVisible = true
    func setCursor(_ image: CursorImage?, visible: Bool) {
        let image = image ?? (visible ? CursorImage.arrow : nil)
        let visibilityChanged = cursorVisible != visible
        cursorVisible = visible
        // The same image again redraws only if it was shown or hidden.
        guard cursorImage != image else { if visibilityChanged { needsRedraw = true }; return }
        cursorImage = image
        cursorTexture = isHeld ? nil : image.flatMap(makeCursorTexture)      // held: made when drawing is taken up again
        needsRedraw = true
    }
    private func makeCursorTexture(_ image: CursorImage) -> (any MTLTexture)? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: image.width, height: image.height, mipmapped: false)
        d.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        image.bgra.withUnsafeBytes { p in
            t.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                      withBytes: p.baseAddress!, bytesPerRow: image.width * 4)
        }
        return t
    }
    private let cache: CVMetalTextureCache
    private var link: CAMetalDisplayLink?
    // Internal for deterministic viewport tests without running the display link.
    var shown: DesktopSnapshot?
    private var waiting: DesktopSnapshot?
    private var mapped: [ObjectIdentifier: (luma: CVMetalTexture, chroma: CVMetalTexture)] = [:]
    private var color = ColorParams.make(matrix: nil, fullRange: true)
    private var describedGeneration: UInt64?
    private var unsupportedFormat = false
    // Internal for deterministic redraw tests without running the display link.
    var needsRedraw = true { didSet { if needsRedraw { wake() } } }
    /// Refreshes in a row that had nothing to draw, and how many of them let
    /// the display link rest: more than pass between the frames of a moving
    /// desktop or cursor, so only a still desktop stops the refresh callbacks.
    private var idleRefreshes = 0
    static let idleRefreshesBeforeRest = 30
    /// The display link is paused; `wake()` resumes it. Internal for tests.
    private(set) var isResting = false
    /// Nothing of the desktop can be shown (its scene is in the background,
    /// where the system allows no GPU work): see `setHeld`.
    private(set) var isHeld = false
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    private var lastTarget: CFTimeInterval = 0
    #endif
    /// Display-link target of the frame that carried the newest desktop (pacing).
    private var lastNewTarget: CFTimeInterval = 0
    /// Measured: UIKit delivers the touches of a refresh just AFTER the
    /// display-link callback of that refresh, so a frame drawn inside the
    /// callback shows the cursor one refresh late. The frame is therefore
    /// drawn `lateDrawNanos` after the callback, once that input has been
    /// handled; it still targets the same presentation. Measured on an iPad
    /// with a 120 Hz display: the touches arrive between 2.2 and 3.0 ms
    /// after the callback, so 2 ms drew just before them.
    static let lateDrawNanos: UInt64 = 3_000_000
    /// Time kept for rendering before the display link's deadline for the
    /// frame: a callback that runs late draws sooner, down to at once.
    static let renderReserveNanos: UInt64 = 3_000_000

    /// How long after the display-link callback the frame is drawn:
    /// `lateDrawNanos`, shortened so that at least `renderReserveNanos`
    /// remain before `deadline` (the link's `targetTimestamp`, on the clock
    /// of `now`). Without a deadline the whole delay applies.
    static func lateDrawDelay(now: CFTimeInterval, deadline: CFTimeInterval?) -> UInt64 {
        guard let deadline else { return lateDrawNanos }
        let spare = (deadline - now) * 1e9 - Double(renderReserveNanos)
        return UInt64(min(Double(lateDrawNanos), max(0, spare)))
    }
    private var pendingFrame: (drawable: any CAMetalDrawable, target: CFTimeInterval)?
    private var lateTimer: (any DispatchSourceTimer)?
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Scripted physical checks only. `-probe "x,y"` (desktop backing pixels):
    /// the luma there is recorded with every drawn update, so a deterministic
    /// host response to an input can be identified in the trace.
    /// `-stall-presentation "start,seconds"` (after `start()`): nothing is
    /// drawn in that window, as if the presentation pipeline had stalled.
    private let probePoint: (x: Int, y: Int)? = {
        let v = (UserDefaults.standard.string(forKey: "probe") ?? "").split(separator: ",").compactMap { Int($0) }
        return v.count == 2 ? (v[0], v[1]) : nil
    }()
    private let stallWindow: ClosedRange<Double>? = {
        let v = (UserDefaults.standard.string(forKey: "stall-presentation") ?? "").split(separator: ",").compactMap { Double($0) }
        return v.count == 2 ? v[0]...(v[0] + v[1]) : nil
    }()
    private var startedAt: CFTimeInterval = 0
    #endif

    init(layer: CAMetalLayer, mailbox: DesktopUpdateMailbox, stats: RenderStats, evidence: EvidenceLog) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw RendererError.metalUnavailable }
        let options = MTLCompileOptions()
        options.mathMode = .fast
        let library = try device.makeLibrary(source: ShaderSource.metal, options: options)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "stripe_vertex")
        d.fragmentFunction = library.makeFunction(name: "ycbcr_fragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: d)
        d.fragmentFunction = library.makeFunction(name: "cursor_fragment")
        d.colorAttachments[0].isBlendingEnabled = true
        d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        d.colorAttachments[0].sourceAlphaBlendFactor = .one
        d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        cursorPipeline = try device.makeRenderPipelineState(descriptor: d)
        var c: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &c) == kCVReturnSuccess,
              let c else { throw RendererError.textureCache }
        self.device = device
        self.queue = queue
        self.pressTexture = Self.makePressTexture(on: device)
        self.cache = c
        self.layer = layer
        self.mailbox = mailbox
        self.stats = stats
        self.evidence = evidence
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        super.init()
        setCursor(.arrow, visible: true)
        evidence.set("metal.device", device.name)
    }

    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    func rebind(evidence: EvidenceLog) {
        self.evidence = evidence
        describedGeneration = nil
    }
    #endif

    func start() {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = self
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.preferredFrameLatency = 1     // measured: default 2.0 added a refresh of latency
        link.add(to: .main, forMode: .common)
        self.link = link
        idleRefreshes = 0
        isResting = false
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        startedAt = CACurrentMediaTime()
        if let w = stallWindow { evidence.set("fault.stallPresentation", "\(w.lowerBound)-\(w.upperBound) s after start") }
        if let p = probePoint { evidence.set("probe.pixel", "\(p.x),\(p.y)") }
        #endif
        evidence.set("presentation.draw", "\(Self.lateDrawNanos / 1_000) µs after the display-link callback (pending input handled first), "
            + "keeping \(Self.renderReserveNanos / 1_000) µs before the link's deadline")
        evidence.set("presentation.path", "CAMetalLayer+CAMetalDisplayLink (main run loop), preferredFrameLatency=\(link.preferredFrameLatency)")
        evidence.set("presentation.pacing", "commit < \(PresentationPacing.holdNanos / 1_000) µs before a tick waits one refresh "
            + "when the previous new desktop targeted the adjacent refresh")
    }

    func stop() {
        link?.invalidate()
        link = nil
        lateTimer?.cancel()
        lateTimer = nil
        pendingFrame = nil
        idleRefreshes = 0
        isResting = false
        releaseSources()
        lastNewTarget = 0
        onPresented = nil
        onVideoPresented = nil
        CVMetalTextureCacheFlush(cache, 0)
    }

    /// Holds all drawing while nothing of the desktop can be shown, and takes
    /// it up again. Held, from this call on: the display link is paused and
    /// nothing wakes it, a frame waiting for its late draw is dropped, no
    /// command buffer is committed (the display path and the still picture
    /// alike) and no texture is made. The desktop shown, the zoom and the pan
    /// are kept, and whatever changes meanwhile (the cursor, the view's size,
    /// a desktop committed late) is only noted. Taken up again, the display
    /// link runs and the next refresh draws what is current.
    func setHeld(_ held: Bool) {
        guard held != isHeld else { return }
        isHeld = held
        if held {
            link?.isPaused = true
            pendingFrame = nil
        } else {
            if cursorTexture == nil, let cursorImage { cursorTexture = makeCursorTexture(cursorImage) }
            idleRefreshes = 0
            isResting = false
            needsRedraw = true
            link?.isPaused = false
        }
    }

    /// Lets go of the textures mapped for the GPU and then of the decoded
    /// pictures they map. The cache they came from stays for as long as the
    /// renderer does, so it outlives both.
    private func releaseSources() {
        mapped.removeAll()
        shown = nil
        waiting = nil
    }

    /// A renderer released without `stop()` lets go in the same order, not in
    /// whatever order its storage is torn down.
    isolated deinit { releaseSources() }

    // MARK: CAMetalDisplayLinkDelegate (main run loop)

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let target = update.targetPresentationTimestamp
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        // The tick count and the refresh intervals are read by instrumented builds only.
        let last = lastTarget
        lastTarget = target
        stats.update { v in
            v.displayTicks += 1
            if last > 0, v.fresh.refreshIntervals.count < RenderStats.maxFresh { v.fresh.refreshIntervals.append(target - last) }
        }
        if let w = stallWindow, w.contains(CACurrentMediaTime() - startedAt) { return }
        #endif
        scheduleDraw(into: update.drawable, target: target, deadline: update.targetTimestamp)
    }

    /// The frame of one refresh, drawn `lateDrawDelay` from now; nothing is
    /// scheduled while drawing is held (a refresh delivered just before the
    /// link was paused). Internal for deterministic tests without running the
    /// display link.
    func scheduleDraw(into drawable: any CAMetalDrawable, target: CFTimeInterval, deadline: CFTimeInterval? = nil) {
        guard !isHeld else { return }
        if pendingFrame != nil { stats.update { $0.lateDrawsMissed += 1 } }    // its deadline has passed: dropped
        pendingFrame = (drawable, target)
        if lateTimer == nil {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
            t.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let frame = self.pendingFrame else { return }
                    self.pendingFrame = nil
                    self.render(into: frame.drawable, target: frame.target)
                }
            }
            t.schedule(deadline: .distantFuture)
            t.resume()
            lateTimer = t
        }
        let delay = Self.lateDrawDelay(now: CACurrentMediaTime(), deadline: deadline)
        if delay < Self.lateDrawNanos { stats.update { $0.lateDrawsShortened += 1 } }
        lateTimer?.schedule(deadline: .now() + .nanoseconds(Int(delay)), leeway: .microseconds(100))
    }

    private func render(into drawable: any CAMetalDrawable, target: CFTimeInterval) {
        let limit = waiting == nil
            ? PresentationPacing.commitLimit(now: DispatchTime.now().uptimeNanoseconds, target: target, lastNewTarget: lastNewTarget)
            : .max
        if let fresh = mailbox.take(committedBy: limit) {
            if let replaced = waiting {              // taken, never drawn: a lost update, counted as such
                mailbox.note(replaced.timing, .replacedWaiting)
                stats.update { $0.replacedWhileWaiting += 1 }
            }
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            var timed = fresh
            timed.timing.take = DispatchTime.now().uptimeNanoseconds
            waiting = timed
            #else
            waiting = fresh
            #endif
        }
        if let w = waiting, !mailbox.isCurrent(w) {   // reset/disconnect/loss: never new output
            waiting = nil
            mailbox.note(w.timing, .obsolete)
            stats.update { $0.obsoleteSnapshotsDropped += 1 }
        }
        let isNew = waiting != nil
        guard let snapshot = waiting ?? (needsRedraw ? shown : nil) else { return refreshWasIdle() }
        guard stats.inFlight.load(ordering: .acquiring) < 2 else {     // never block: try next refresh
            stats.update { $0.skippedGPUBusy += 1 }
            return
        }
        if shown == nil { restoreViewport(for: snapshot) }
        if draw(snapshot, into: drawable, isNew: isNew, target: target) {
            if isNew { lastNewTarget = target }
            waiting = nil
            shown = snapshot
            needsRedraw = false
            idleRefreshes = 0
        }
    }

    // MARK: Rest while nothing changes

    /// A refresh had nothing to draw. After enough of them in a row the display
    /// link is paused until a desktop is committed or something local needs a
    /// redraw. Internal for deterministic tests without running the display link.
    func refreshWasIdle() {
        idleRefreshes += 1
        guard !isResting, idleRefreshes >= Self.idleRefreshesBeforeRest else { return }
        // A desktop committed but not yet taken (held for pacing) keeps the link
        // running; any later commit wakes it. The mailbox decides both at once.
        guard mailbox.wakeOnCommit({ [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.wake() } }
        }) else { return }
        isResting = true
        link?.isPaused = true
        // Housekeeping the cache does only when asked: the textures of earlier
        // frames are unused by now, and no later frame would ask for it.
        CVMetalTextureCacheFlush(cache, 0)
    }

    /// Something may need drawing: the display link runs again.
    private func wake() {
        guard !isHeld else { return }       // held: what needs drawing is drawn when it is taken up again
        idleRefreshes = 0
        guard isResting else { return }
        isResting = false
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        lastTarget = 0                      // the rest is not a refresh interval
        #endif
        link?.isPaused = false
    }

    // MARK: Drawing

    private func draw(_ s: DesktopSnapshot, into drawable: any CAMetalDrawable, isNew: Bool, target: CFTimeInterval) -> Bool {
        if describedGeneration != s.generation, let first = s.stripes.compactMap({ $0 }).first {
            describe(first.pixelBuffer, layout: s.layout, generation: s.generation)
        }
        guard !unsupportedFormat else { return false }
        // Never switch to a partial desktop because one texture mapping failed.
        // Pre-map every visible stripe before submitting any work.
        var nextMapped: [ObjectIdentifier: (luma: CVMetalTexture, chroma: CVMetalTexture)] = [:]
        for i in 0..<s.layout.stripeCount where s.layout.placement(stripe: i).rows > 0 {
            guard let stripe = s.stripes[i], let textures = textures(for: stripe.pixelBuffer),
                  CVMetalTextureGetTexture(textures.luma) != nil, CVMetalTextureGetTexture(textures.chroma) != nil,
                  CVPixelBufferGetWidth(stripe.pixelBuffer) >= s.layout.canvasWidth,
                  CVPixelBufferGetHeight(stripe.pixelBuffer) >= s.layout.placement(stripe: i).rows else { return false }
            nextMapped[ObjectIdentifier(stripe.pixelBuffer)] = textures
        }
        guard let cb = queue.makeCommandBuffer() else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setRenderPipelineState(pipeline)
        var params = color
        enc.setFragmentBytes(&params, length: MemoryLayout<ColorParams>.stride, index: 0)

        let L = s.layout
        let dw = Double(drawable.texture.width), dh = Double(drawable.texture.height)
        let vp = viewportPixels.isEmpty ? CGRect(x: 0, y: 0, width: dw, height: dh) : viewportPixels
        let transform = transform(for: s)
        let scale = transform.backingScale * displayScale
        let ox = transform.desktopRect.minX * displayScale
        let oy = transform.desktopRect.minY * displayScale
        let clip = vp.intersection(CGRect(x: 0, y: 0, width: dw, height: dh))
        enc.setScissorRect(MTLScissorRect(x: Int(clip.minX), y: Int(clip.minY), width: Int(clip.width), height: Int(clip.height)))

        var heldTextures: [AnyObject] = [], heldPixelBuffers: [AnyObject] = []
        for (i, stripe) in s.stripes.enumerated() {
            guard let stripe, let tex = nextMapped[ObjectIdentifier(stripe.pixelBuffer)],
                  let lumaTex = CVMetalTextureGetTexture(tex.luma),
                  let chromaTex = CVMetalTextureGetTexture(tex.chroma) else { continue }
            heldTextures.append(tex.luma)
            heldTextures.append(tex.chroma)
            heldPixelBuffers.append(stripe.pixelBuffer)
            var p = L.placement(stripe: i)
            let bufferH = lumaTex.height, bufferW = lumaTex.width
            if bufferH == L.visibleHeight && L.pictureHeight != L.visibleHeight { p.srcTop = 0 }  // VT already cropped
            guard p.rows > 0, p.srcTop + p.rows <= bufferH else { continue }
            let w = min(L.canvasWidth, bufferW)
            let x0 = ox, x1 = ox + Double(w) * scale
            let y0 = oy + Double(p.dstY) * scale, y1 = oy + Double(p.dstY + p.rows) * scale
            var quad = StripeQuad(
                dst: SIMD4(Float(x0 / dw * 2 - 1), Float(1 - y0 / dh * 2), Float(x1 / dw * 2 - 1), Float(1 - y1 / dh * 2)),
                src: SIMD4(0, Float(Double(p.srcTop) / Double(bufferH)),
                           Float(Double(w) / Double(bufferW)), Float(Double(p.srcTop + p.rows) / Double(bufferH))))
            enc.setVertexBytes(&quad, length: MemoryLayout<StripeQuad>.stride, index: 0)
            enc.setFragmentTexture(lumaTex, index: 0)
            enc.setFragmentTexture(chromaTex, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if showsPressIndicator, let point = cursorPoint, let texture = pressTexture {
            let r = pressIndicatorRect(cursorAt: point, in: transform)
            var quad = StripeQuad(dst: SIMD4(Float(r.minX / dw * 2 - 1), Float(1 - r.minY / dh * 2),
                                             Float(r.maxX / dw * 2 - 1), Float(1 - r.maxY / dh * 2)), src: SIMD4(0, 0, 1, 1))
            enc.setRenderPipelineState(cursorPipeline)
            enc.setVertexBytes(&quad, length: MemoryLayout<StripeQuad>.stride, index: 0)
            enc.setFragmentTexture(texture, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            heldTextures.append(texture)
        }
        if cursorVisible, let point = cursorPoint, let image = cursorImage, let texture = cursorTexture {
            let anchor = transform.viewPoint(fromDesktop: point)
            // Sprite/hotspot are backing pixels, exactly like the video planes.
            let x = anchor.x * displayScale - image.hotspot.x * scale
            let y = anchor.y * displayScale - image.hotspot.y * scale
            var quad = StripeQuad(dst: SIMD4(Float(x / dw * 2 - 1), Float(1 - y / dh * 2),
                Float((x + CGFloat(image.width) * scale) / dw * 2 - 1),
                Float(1 - (y + CGFloat(image.height) * scale) / dh * 2)), src: SIMD4(0, 0, 1, 1))
            enc.setRenderPipelineState(cursorPipeline)
            enc.setVertexBytes(&quad, length: MemoryLayout<StripeQuad>.stride, index: 0)
            enc.setFragmentTexture(texture, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            heldTextures.append(texture)
        }
        enc.endEncoding()
        mapped = nextMapped

        let retainer = GPURetainer(textures: heldTextures, pixelBuffers: heldPixelBuffers, cache: cache)
        let stats = self.stats
        stats.inFlight.add(1, ordering: .releasing)
        cb.addCompletedHandler { _ in
            withExtendedLifetime(retainer) {}
            stats.inFlight.subtract(1, ordering: .releasing)
        }
        if isNew {
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            var timing = s.timing
            timing.draw = DispatchTime.now().uptimeNanoseconds
            timing.target = UInt64(max(0, target) * 1e9)
            timing.probe = probeLuma(s)
            #endif
            let id = RenderStats.UpdateID(generation: s.generation, rtpTimestamp: s.rtpTimestamp)
            let mailbox = self.mailbox, onPresented = self.onPresented
            let onVideoPresented = self.onVideoPresented
            let geometry = s.layout.desktopGeometry, offerID = s.layout.offerID
            // The handler runs at scan-out: it keeps what identifies the
            // snapshot, not the snapshot and its decoded pictures.
            let generation = s.generation, stripeTimestamps = s.stripeTimestamps
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            let record = timing
            #else
            let record = s.timing
            #endif
            Self.whenPresented(drawable) { t in
                #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                var timing = record
                #else
                let timing = record
                #endif
                guard mailbox.isCurrent(generation: generation, stripeTimestamps: stripeTimestamps) else {
                    mailbox.note(timing, .obsolete)
                    stats.update { $0.obsoleteSnapshotsDropped += 1 }
                    return
                }
                #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                timing.presented = t > 0 ? UInt64(t * 1e9) : 0
                #endif
                var presentation = RenderStats.Presentation(outcome: .presented, firstInGeneration: false)
                stats.update { v in
                    presentation = v.notePresented(id, timed: t > 0)
                    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                    if presentation.outcome == .presented, v.fresh.presentedTimes.count < RenderStats.maxFresh {
                        v.fresh.presentedTimes.append(t)
                        v.fresh.submitToPresentMs.append((t * 1e9 - Double(timing.lastSubmit)) / 1e6)
                        if timing.arrival > 0 { v.fresh.arrivalToPresentMs.append((t * 1e9 - Double(timing.arrival)) / 1e6) }
                    }
                    #endif
                }
                mailbox.note(timing, presentation.outcome)
                if presentation.outcome == .presented { onVideoPresented?(offerID, id.generation, id.rtpTimestamp, UInt64(t * 1e9)) }
                if presentation.firstInGeneration {
                    // Without a reported time, the desktop is on screen by the time this handler runs.
                    onPresented?(DesktopPresentation(generation: id.generation, offerID: offerID, geometry: geometry,
                                                      nanos: t > 0 ? UInt64(t * 1e9) : DispatchTime.now().uptimeNanoseconds))
                }
            }
        }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        if let pending = cursorPending {             // every drawn cursor movement is sampled
            cursorPending = nil
            let drawn = DispatchTime.now().uptimeNanoseconds
            Self.whenPresented(drawable) { t in
                stats.update { v in
                    if t <= 0 { v.cursorDrawsWithoutTime += 1 } else if v.fresh.cursor.count < RenderStats.maxFresh {
                        v.fresh.cursor.append(CursorSample(event: pending.event, handled: pending.handled, draw: drawn,
                                                           presented: t, moves: pending.moves, late: true))
                    }
                }
            }
        }
        #endif
        cb.present(drawable)
        cb.commit()
        return true
    }

    /// Actual presentation time of `drawable` (0 when the system reports none).
    /// The simulator SDK has no drawable presentation callbacks: nothing is
    /// reported there, so a simulator run can never yield presentation evidence.
    private static func whenPresented(_ drawable: any CAMetalDrawable,
                                      _ body: @escaping @Sendable (CFTimeInterval) -> Void) {
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { body($0.presentedTime) }
        #endif
    }

    // MARK: Still picture

    /// Longest side of a still, in pixels: bounds its one transient copy.
    static let stillMaximumSide = 1920

    /// The remote desktop as last drawn, whole and alone: every visible stripe
    /// of one complete update, without the local cursor, the press indicator,
    /// zoom or pan. Nil unless that update is current and a desktop of its
    /// generation was presented, and nil while drawing is held. The pass is
    /// committed before this first suspends and keeps what it reads until the
    /// GPU has finished, so a renderer stopped meanwhile does not matter. One
    /// extra pass off the display path: the drawable, the frame pacing and
    /// the in-flight count are not involved.
    func still() async -> CGImage? {
        guard !isHeld, let s = shown, !unsupportedFormat, mailbox.isCurrent(s),
              stats.counters.lastPresented?.generation == s.generation else { return nil }
        let L = s.layout
        let side = max(L.canvasWidth, L.canvasHeight)
        guard side > 0 else { return nil }
        let ratio = min(1, Double(Self.stillMaximumSide) / Double(side))
        let width = max(1, Int((Double(L.canvasWidth) * ratio).rounded()))
        let height = max(1, Int((Double(L.canvasHeight) * ratio).rounded()))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        guard let target = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        enc.setRenderPipelineState(pipeline)
        var params = color
        enc.setFragmentBytes(&params, length: MemoryLayout<ColorParams>.stride, index: 0)
        var heldTextures: [AnyObject] = [], heldPixelBuffers: [AnyObject] = []
        // As in `draw`: never a partial desktop.
        for i in 0..<L.stripeCount where L.placement(stripe: i).rows > 0 {
            var p = L.placement(stripe: i)
            guard let stripe = s.stripes[i], let tex = textures(for: stripe.pixelBuffer),
                  let lumaTex = CVMetalTextureGetTexture(tex.luma), let chromaTex = CVMetalTextureGetTexture(tex.chroma),
                  lumaTex.width >= L.canvasWidth else { enc.endEncoding(); return nil }
            if lumaTex.height == L.visibleHeight && L.pictureHeight != L.visibleHeight { p.srcTop = 0 }  // VT already cropped
            guard p.srcTop + p.rows <= lumaTex.height else { enc.endEncoding(); return nil }
            heldTextures.append(tex.luma)
            heldTextures.append(tex.chroma)
            heldPixelBuffers.append(stripe.pixelBuffer)
            let y0 = Double(p.dstY) / Double(L.canvasHeight), y1 = Double(p.dstY + p.rows) / Double(L.canvasHeight)
            var quad = StripeQuad(
                dst: SIMD4(-1, Float(1 - y0 * 2), 1, Float(1 - y1 * 2)),
                src: SIMD4(0, Float(Double(p.srcTop) / Double(lumaTex.height)),
                           Float(Double(L.canvasWidth) / Double(lumaTex.width)), Float(Double(p.srcTop + p.rows) / Double(lumaTex.height))))
            enc.setVertexBytes(&quad, length: MemoryLayout<StripeQuad>.stride, index: 0)
            enc.setFragmentTexture(lumaTex, index: 0)
            enc.setFragmentTexture(chromaTex, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
        let sources = GPURetainer(textures: heldTextures, pixelBuffers: heldPixelBuffers, cache: cache)
        let readback = StillReadback(target: target, sources: sources,
                                     colorSpace: layer.colorspace ?? CGColorSpace(name: CGColorSpace.sRGB))
        return await withCheckedContinuation { continuation in
            cb.addCompletedHandler { cb in continuation.resume(returning: cb.status == .completed ? readback.image() : nil) }
            cb.commit()
        }
    }

    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Luma of the scripted probe pixel in this desktop (-1 without a probe).
    private func probeLuma(_ s: DesktopSnapshot) -> Int {
        guard let p = probePoint else { return -1 }
        let L = s.layout
        for i in 0..<L.stripeCount {
            var place = L.placement(stripe: i)
            guard p.y >= place.dstY, p.y < place.dstY + place.rows, let pb = s.stripes[i]?.pixelBuffer else { continue }
            if CVPixelBufferGetHeight(pb) == L.visibleHeight && L.pictureHeight != L.visibleHeight { place.srcTop = 0 }
            let row = place.srcTop + p.y - place.dstY
            guard p.x >= 0, p.x < CVPixelBufferGetWidthOfPlane(pb, 0), row < CVPixelBufferGetHeightOfPlane(pb, 0),
                  CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return -1 }
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return -1 }
            return Int(base.load(fromByteOffset: row * CVPixelBufferGetBytesPerRowOfPlane(pb, 0) + p.x, as: UInt8.self))
        }
        return -1
    }
    #endif

    private func textures(for pb: CVPixelBuffer) -> (luma: CVMetalTexture, chroma: CVMetalTexture)? {
        if let t = mapped[ObjectIdentifier(pb)] { return t }
        var luma: CVMetalTexture?, chroma: CVMetalTexture?
        let s0 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, nil, .r8Unorm,
            CVPixelBufferGetWidthOfPlane(pb, 0), CVPixelBufferGetHeightOfPlane(pb, 0), 0, &luma)
        let s1 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, nil, .rg8Unorm,
            CVPixelBufferGetWidthOfPlane(pb, 1), CVPixelBufferGetHeightOfPlane(pb, 1), 1, &chroma)
        guard s0 == kCVReturnSuccess, s1 == kCVReturnSuccess, let luma, let chroma else {
            evidence.set("texture.mapFailure", "plane0=\(s0) plane1=\(s1)")
            return nil
        }
        return (luma, chroma)
    }

    enum SampleRange { case full, video }

    /// The sample range of a decoder output format this renderer presents, nil
    /// for any other format: 8-bit Y'CbCr in a luma and a CbCr plane, with
    /// full (4:4:4) or halved (4:2:0) chroma resolution.
    nonisolated static func presentableRange(_ format: OSType) -> SampleRange? {
        switch format {
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: .full
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: .video
        default: nil
        }
    }

    /// Records the actual decoder output contract once per generation.
    private func describe(_ pb: CVPixelBuffer, layout: StripeLayout, generation: UInt64) {
        describedGeneration = generation
        let format = CVPixelBufferGetPixelFormatType(pb)
        let planes = CVPixelBufferGetPlaneCount(pb)
        var planeText: [String] = []
        for p in 0..<planes {
            planeText.append("\(CVPixelBufferGetWidthOfPlane(pb, p))x\(CVPixelBufferGetHeightOfPlane(pb, p))"
                + "/stride \(CVPixelBufferGetBytesPerRowOfPlane(pb, p))")
        }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        func attachment(_ key: CFString) -> String {
            CVBufferCopyAttachment(pb, key, nil).map { "\($0)" } ?? "absent"
        }
        #endif
        let matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let is444 = planes == 2 && CVPixelBufferGetWidthOfPlane(pb, 1) == w && CVPixelBufferGetHeightOfPlane(pb, 1) == h
        let range = Self.presentableRange(format)
        unsupportedFormat = range == nil || planes != 2
        color = ColorParams.make(matrix: matrix, fullRange: range == .full)
        if let attachments = CVBufferCopyAttachments(pb, .shouldPropagate),
           let space = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue() {
            layer.colorspace = space
            evidence.set("output.layerColorSpace", "\(space.name.map { String($0) } ?? "\(space)")")
        }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let facts: [(String, String)] = [
            ("output.pixelFormat", fourCC(format)),
            ("output.size", "\(w)x\(h)"),
            ("output.planes", planeText.joined(separator: "; ")),
            ("output.chroma444FullResolution", String(is444)),
            ("output.ioSurfaceBacked", String(CVPixelBufferGetIOSurface(pb) != nil)),
            ("output.matrix", attachment(kCVImageBufferYCbCrMatrixKey)),
            ("output.primaries", attachment(kCVImageBufferColorPrimariesKey)),
            ("output.transfer", attachment(kCVImageBufferTransferFunctionKey)),
            ("output.cleanAperture", attachment(kCVImageBufferCleanApertureKey)),
            ("output.chromaLocation", attachment(kCVImageBufferChromaLocationTopFieldKey)),
            ("output.metalMapping", "plane0 r8Unorm, plane1 rg8Unorm via CVMetalTextureCache (no CPU copy)"),
            ("output.supportedForPresentation", String(!unsupportedFormat)),
            ("layout", layout.summary),
        ]
        for (k, v) in facts { evidence.set(k, v) }
        #endif
        print("[vicinia] output \(fourCC(format)) \(w)x\(h) planes=\(planeText) 444=\(is444) matrix=\(matrix ?? "absent") layout: \(layout.summary)")
    }
}

enum RendererError: Error {
    case metalUnavailable
    case textureCache
}
