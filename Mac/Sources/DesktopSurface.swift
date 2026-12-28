import AppKit
import AVFoundation
import Metal
import CoreImage
import VideoToolbox

/// 保持解码顺序。参数变化或切屏后只接受新的独立图像。
final class MacDecoder {
    private var packets = DesktopVideo()
    private var format: CMFormatDescription?
    private var session: VTDecompressionSession?

    func consume(_ data: Data) throws -> CVPixelBuffer? {
        guard let frame = try packets.consume(data), let description = frame.sample.formatDescription else { return nil }
        if description != format {
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil
            let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                              kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session) == noErr
                else { throw LinkError.missingVideo }
            format = description
        }
        guard let session else { throw LinkError.missingVideo }
        // 不启用异步解码，返回前回调完成。解码在连接工作任务内运行。
        final class Output: @unchecked Sendable { var buffer: CVPixelBuffer? }
        let output = Output()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: frame.sample, flags: [], infoFlagsOut: nil) {
            status, _, image, _, _ in
            if status == noErr { output.buffer = image }
        }
        guard status == noErr else { throw LinkError.missingVideo }
        return output.buffer
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }
}

struct DesktopPixels: @unchecked Sendable {
    let buffer: CVPixelBuffer
    var exact = false
    var size: CGSize { CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) }
}

@MainActor final class DesktopSpeaker {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private var scheduled = 0
    private var revision = 0

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }
    func stop() {
        revision += 1
        player.stop()
        engine.stop()
        scheduled = 0
    }
    func play(_ block: DesktopSound) throws {
        guard scheduled < 6, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block.count)),
              let output = buffer.floatChannelData else { return }
        buffer.frameLength = buffer.frameCapacity
        block.decode(into: output[0])
        if !engine.isRunning { try engine.start() }
        scheduled += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, revision] _ in
            Task { @MainActor in
                guard let self, revision == self.revision else { return }
                self.scheduled -= 1
            }
        }
        if !player.isPlaying { player.play() }
    }
}

/// 已提交的画面直到 Metal 返回呈现结果才释放名额。等待期间的新请求合并为一次。
struct DesktopPresentation {
    private var acquiring = false
    private var inFlight = 0
    private(set) var updated = false
    private var delayed = false
    private var paceUntil = 0.0
    private(set) var serial = 0
    private var awaited: Int?

    /// 收到一张新画面。`confirm` 要求这张或更新的画面真正显示后回报一次。
    mutating func receive(confirm: Bool) {
        serial += 1
        if confirm { awaited = serial }
    }

    var awaitsConfirmation: Bool { awaited != nil }
    mutating func cancelConfirmation() { awaited = nil }

    /// 重画保留的旧画面不算首帧。
    mutating func confirm(_ shown: Int) -> Bool {
        guard let awaited, shown >= awaited else { return false }
        self.awaited = nil
        return true
    }

    /// 提交的画面没有真正显示，之后也没有更新的画面等待提交。远端静止时不会再有新画面，需要重画。
    func missed(_ shown: Int) -> Bool { shown == serial && !updated }

    func followsDisplay(at now: Double) -> Bool { now < paceUntil }

    mutating func request() { updated = true }

    // 原生 5K 关闭显示同步时，允许新画面替换尚未呈现的旧画面。
    mutating func begin(native5K: Bool = false) -> Bool {
        let limit = native5K || delayed ? 3 : 2
        guard updated, !acquiring, inFlight < limit else { return false }
        acquiring = true
        return true
    }

    mutating func acquired(valid: Bool) {
        acquiring = false
        if valid { updated = false }
    }

    mutating func submitted() { inFlight += 1 }
    // 其他尺寸只在通知滞后时多允许一次申请。
    mutating func finished(callbackDelay: Double, now: Double = CACurrentMediaTime()) {
        inFlight -= 1
        delayed = callbackDelay > 0.002
        // 系统合成变慢时，80 Hz 输入会反复替换还没显示的帧。
        // 用短暂的显示同步跨过抖动，不让未呈现帧的回调立即撤销同步。
        if delayed { paceUntil = now + 0.25 }
    }
}

@MainActor final class DesktopSurface: NSView {
    private struct TextureLifetime: @unchecked Sendable {
        let surface: CVMetalTexture
        let frame: DesktopPixels
    }
    // nextDrawable 可能等一个刷新周期。后台只申请绘制目标，不持有、排队或读取桌面像素。
    private final class DrawableSource: @unchecked Sendable {
        let layer = CAMetalLayer()
        let queue = DispatchQueue(label: "Towa.drawable", qos: .userInteractive)
        struct Result: @unchecked Sendable {
            let drawable: CAMetalDrawable?
        }
        func acquire(_ ready: @escaping @MainActor @Sendable (Result) -> Void) {
            queue.async { [self] in
                let result = Result(drawable: layer.nextDrawable())
                DispatchQueue.main.async { ready(result) }
            }
        }
    }

    private let source = DrawableSource()
    private var metal: CAMetalLayer { source.layer }
    private var displayClock: CADisplayLink?

    private func startClock() {
        guard displayClock == nil, window != nil else { return }
        let link = displayLink(target: self, selector: #selector(displayTick(_:)))
        displayClock = link
        link.add(to: .main, forMode: .common)
    }

    private func stopClock() {
        displayClock?.invalidate()
        displayClock = nil
    }

    @objc private func displayTick(_ sender: CADisplayLink) {
        if !presentation.updated || !presentation.followsDisplay(at: CACurrentMediaTime()) {
            sender.invalidate()
            displayClock = nil
        }
        pump(onTick: true)
    }

    private var presentation = DesktopPresentation()
    private let queue: MTLCommandQueue
    private let context: CIContext
    private var textureCache: CVMetalTextureCache?
    private var currentFrame: DesktopPixels?
    private var pending: (@MainActor () -> Void)?
    private var epoch = 0
    private var tracking: NSTrackingArea?
    private var cursorHidden = false
    private var forwarded = Set<UInt16>()
    private var buttons = [Int: CGPoint]()
    var transmit: (DesktopInput) -> Void = { _ in }
    /// 窗口没有露出时停止绘制，保留已显示的画面。露出后立即画出最新一帧，不等远端内容变化。
    var visible = true {
        didSet {
            guard visible != oldValue else { return }
            if visible { drawFrame() } else { stopClock() }
        }
    }
    var hasPicture: Bool { currentFrame != nil && !metal.isHidden }
    var interactive = false { didSet { if oldValue && !interactive { releaseInput() } } }
    var nativeKeys = false
    /// 指针移动或离开时回报位置，供窗口决定何时显示工具栏。拖动期间不回报。
    var hover: (CGPoint) -> Void = { _ in }
    /// 用户在不能控制时尝试点按或输入。
    var blocked: () -> Void = {}
    /// 工具栏占用的区域。其中的指针属于本机，不发送给对方。
    var reserved = CGRect.zero { didSet { if !reserved.isEmpty { hideCursor(false) } } }
    override var acceptsFirstResponder: Bool { true }

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue() else { return nil }
        self.queue = queue
        context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
        super.init(frame: .zero)
        metal.device = device
        metal.isOpaque = true
        metal.pixelFormat = .bgra8Unorm
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metal.framebufferOnly = false
        metal.maximumDrawableCount = 2
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        layer = metal
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        resize()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resize()
    }
    private func resize() {
        let size = convertToBacking(bounds).size
        guard size.width > 0, size.height > 0, size != metal.drawableSize else { return }
        metal.drawableSize = size
        let native = size == CGSize(width: DesktopTiles.width, height: DesktopTiles.height)
        metal.maximumDrawableCount = native ? 3 : 2
        metal.displaySyncEnabled = !native
        drawFrame()
    }

    /// 视频已暂停。画面留在原处，但不再作为首帧确认。
    func hold() {
        pending = nil
        presentation.cancelConfirmation()
    }

    /// 会话或显示器已改变，旧画面不能继续显示。
    func clear() {
        stopClock()
        epoch += 1
        hold()
        currentFrame = nil
        interactive = false
        metal.isHidden = true
    }
    func show(_ pixels: DesktopPixels, presented: (@MainActor () -> Void)?) {
        currentFrame = pixels
        presentation.receive(confirm: presented != nil)
        if let presented { pending = presented }
        metal.isHidden = false
        drawFrame()
    }
    private func drawFrame() {
        presentation.request()
        pump()
    }

    private func pump(onTick: Bool = false) {
        guard visible, presentation.updated, let frame = currentFrame else { return }
        let native = !metal.displaySyncEnabled && frame.exact && frame.size == metal.drawableSize
        if native, pending == nil, presentation.followsDisplay(at: CACurrentMediaTime()), !onTick {
            startClock()
            if displayClock != nil { return }
        }
        guard presentation.begin(native5K: native) else { return }
        source.acquire { [weak self, epoch] result in
            guard let self else { return }
            guard let drawable = result.drawable else {
                // 系统暂时给不出绘制目标。留住现有画面，下一次刷新再试。
                self.presentation.acquired(valid: false)
                self.retry()
                return
            }
            guard self.visible, self.currentFrame != nil, self.epoch == epoch,
                  CGSize(width: drawable.texture.width, height: drawable.texture.height) == self.metal.drawableSize else {
                self.presentation.acquired(valid: false)
                self.pump()
                return
            }
            self.presentation.acquired(valid: true)
            self.render(drawable)
        }
    }

    private func retry() {
        guard visible, currentFrame != nil else { return }
        presentation.request()
        startClock()
    }

    // 取得目标后才读取最新帧。等待期间收到多张画面也只提交一次。
    private func render(_ drawable: CAMetalDrawable) {
        guard let frame = currentFrame, let command = queue.makeCommandBuffer() else { return }
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let ratio = min(size.width / frame.size.width, size.height / frame.size.height)
        let dx = (size.width - frame.size.width * ratio) / 2
        let dy = (size.height - frame.size.height * ratio) / 2
        // 原生尺寸的 sRGB BGRA 不需要缩放、色彩转换或合成黑边。
        var surface: CVMetalTexture?
        if frame.exact, frame.size == size, let textureCache,
           CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, frame.buffer, nil, .bgra8Unorm,
               drawable.texture.width, drawable.texture.height, 0, &surface) == 0,
           let surface, let texture = CVMetalTextureGetTexture(surface), let blit = command.makeBlitCommandEncoder() {
            blit.copy(from: texture, to: drawable.texture)
            blit.endEncoding()
            let hold = TextureLifetime(surface: surface, frame: frame)
            command.addCompletedHandler { _ in withExtendedLifetime(hold) {} }
        } else {
            let image = CIImage(cvPixelBuffer: frame.buffer).transformed(by: CGAffineTransform(a: ratio, b: 0, c: 0, d: ratio, tx: dx, ty: dy))
            let area = CGRect(origin: .zero, size: size)
            context.render(image.composited(over: CIImage(color: .black).cropped(to: area)),
                to: drawable.texture, commandBuffer: command, bounds: area, colorSpace: metal.colorspace!)
        }
        presentation.submitted()
        let serial = presentation.serial
        drawable.addPresentedHandler { [weak self, epoch] item in
            let visible = item.presentedTime > 0
            let delay = visible ? CACurrentMediaTime() - item.presentedTime : 0
            Task { @MainActor in
                guard let self else { return }
                self.presentation.finished(callbackDelay: delay)
                if epoch == self.epoch {
                    if visible, self.presentation.confirm(serial) {
                        let callback = self.pending
                        self.pending = nil
                        callback?()
                    } else if !visible, self.presentation.missed(serial) {
                        // 切回途中窗口还没露出时，系统会丢弃提交的画面。
                        self.retry()
                        return
                    }
                }
                self.pump()
            }
        }
        command.present(drawable)
        command.commit()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        super.updateTrackingAreas()
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    private func hideCursor(_ hidden: Bool) {
        guard cursorHidden != hidden else { return }
        cursorHidden = hidden
        if hidden { NSCursor.hide() } else { NSCursor.unhide() }
    }

    func releaseInput() {
        hideCursor(false)
        if nativeKeys {
            transmit(DesktopInput(t: "releaseInput"))
        } else {
            for code in forwarded {
                if let usage = Self.usages[code] { transmit(DesktopInput(t: "key", code: usage, down: false, mods: 0)) }
            }
            for (button, point) in buttons { transmit(.pointer("up", point, button: button)) }
        }
        buttons.removeAll()
        forwarded.removeAll()
    }
    private func location(_ event: NSEvent, clamp: Bool = false) -> CGPoint? {
        guard interactive, window?.isKeyWindow == true, let frame = currentFrame else { return nil }
        return MacDesktop.point(convert(event.locationInWindow, from: nil), view: bounds.size, image: frame.size, clamp: clamp)
    }
    private func pointer(_ event: NSEvent, _ phase: String, _ button: Int = 0) {
        if buttons.isEmpty, reserved.contains(convert(event.locationInWindow, from: nil)) {
            hideCursor(false)
            return
        }
        let point = location(event, clamp: phase == "drag" || phase == "up")
        hideCursor(point != nil)
        guard let point else { return }
        if phase == "drag" || phase == "up" { guard buttons[button] != nil else { return } }
        if phase == "down" || phase == "drag" { buttons[button] = point }
        if phase == "up" { buttons[button] = nil }
        transmitPointer(.pointer(phase, point, button: button), flags: event.modifierFlags)
    }

    func transmitPointer(_ input: DesktopInput, flags: NSEvent.ModifierFlags) {
        var input = input
        let mask = InputMapping.modifierMask(flags)
        // 漏收松键后同步修正本地记录，否则下一次按下会被 flagsChanged 当成抬起。
        for code in InputMapping.releasedModifiers(in: forwarded, matching: InputMapping.modifiers(mask)) {
            transmitKey(code, down: false, mask: mask)
        }
        input.mods = mask
        transmit(input)
    }
    override func mouseMoved(with event: NSEvent) {
        hover(convert(event.locationInWindow, from: nil))
        pointer(event, "move")
    }
    override func mouseExited(with event: NSEvent) {
        hover(convert(event.locationInWindow, from: nil))
        hideCursor(false)
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if !interactive { blocked() }
        pointer(event, "down")
    }
    override func mouseUp(with event: NSEvent) { pointer(event, "up") }
    override func mouseDragged(with event: NSEvent) { pointer(event, "drag") }
    override func rightMouseDown(with event: NSEvent) { pointer(event, "down", 1) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, "up", 1) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event, "drag", 1) }
    override func scrollWheel(with event: NSEvent) {
        guard let point = location(event) else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
        var input = DesktopInput(t: "scroll", x: point.x, y: point.y, dx: event.scrollingDeltaX * scale, dy: event.scrollingDeltaY * scale)
        if nativeKeys {
            input.scrollPhase = Int(event.cgEvent?.getIntegerValueField(.scrollWheelEventScrollPhase) ?? 0)
            input.momentumPhase = Int(event.cgEvent?.getIntegerValueField(.scrollWheelEventMomentumPhase) ?? 0)
        }
        transmitPointer(input, flags: event.modifierFlags)
    }
    private static let usages = (4...231).reduce(into: [UInt16: Int]()) { result, usage in
        if let code = InputMapping.key(usage), result[code] == nil { result[code] = usage }
    }
    private func key(_ event: NSEvent, down: Bool) {
        guard interactive, window?.isKeyWindow == true else { return }
        transmitKey(event.keyCode, down: down, mask: InputMapping.modifierMask(event.modifierFlags))
    }
    private func transmitKey(_ code: UInt16, down: Bool, mask: Int) {
        guard nativeKeys || Self.usages[code] != nil else { return }
        if down { forwarded.insert(code) } else if forwarded.remove(code) == nil { return }
        var input = DesktopInput(t: "key", code: Self.usages[code] ?? 0, down: down, mods: mask)
        if nativeKeys { input.virtualKey = Int(code) }
        transmit(input)
    }
    override func flagsChanged(with event: NSEvent) {
        guard let modifier = InputMapping.modifier(event.keyCode) else {
            if event.keyCode == 57 || event.keyCode == 63 { key(event, down: true); key(event, down: false) }
            return
        }
        key(event, down: event.cgEvent?.flags.contains(modifier) == true && !forwarded.contains(event.keyCode))
    }
    override func keyDown(with event: NSEvent) {
        if !interactive { blocked() }
        key(event, down: true)
    }
    override func keyUp(with event: NSEvent) { key(event, down: false) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 退出全屏与关闭窗口在仅查看时同样有效。
        guard event.type == .keyDown, event.modifierFlags.contains(.command) else { return false }
        if event.modifierFlags.contains(.control), event.keyCode == 3 {
            if !event.isARepeat { window?.toggleFullScreen(nil) }
            return true
        }
        if event.modifierFlags.contains([.control, .option]), event.keyCode == 13 {
            window?.performClose(nil)
            return true
        }
        guard interactive else { return false }
        key(event, down: true)
        key(event, down: false)
        return true
    }
}
