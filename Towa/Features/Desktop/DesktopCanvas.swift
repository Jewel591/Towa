import AVFoundation
import SwiftUI

struct DesktopCanvas: UIViewRepresentable {
    let surface: DesktopSurface
    let trackpad: Bool
    let remoteGestures: Bool
    let motion: PointerMotion
    func makeUIView(context: Context) -> DesktopSurface { surface }
    func updateUIView(_ uiView: DesktopSurface, context: Context) {
        uiView.motion = motion
        uiView.trackpad = trackpad
        uiView.remoteGestures = remoteGestures
    }
}

@MainActor @Observable final class DesktopWindowLayout {
    private(set) var current: DesktopWindowGeometry?
    @ObservationIgnored private(set) var resizeDelay: Duration = .milliseconds(150)
    @ObservationIgnored private var portrait: DesktopWindowGeometry?
    @ObservationIgnored private var landscape: DesktopWindowGeometry?

    func update(_ geometry: DesktopWindowGeometry, phone: Bool) {
        let size = geometry.size
        guard size.width > 0, size.height > 0, size != current?.size else { return }
        // 真实窗口宽高精确对调就能确认旋转，不必等工具栏动画收尾。
        if phone, let old = current?.size, old.width == size.height, old.height == size.width {
            resizeDelay = .zero
        } else {
            resizeDelay = .milliseconds(phone ? 150 : 220)
        }
        if phone {
            let sideways = size.width > size.height
            let saved = sideways ? landscape : portrait
            if let saved, saved.size == size {
                current = saved
                return
            }
            if sideways { landscape = geometry } else { portrait = geometry }
        }
        current = geometry
    }
}

nonisolated enum SingleFingerAction {
    case pointer, pan, scroll

    static func resolve(trackpad: Bool, zoom: CGFloat) -> Self {
        if trackpad { return .pointer }
        return zoom > 1 ? .pan : .scroll
    }
}

final class DesktopSurface: UIView {
    let windowLayout = DesktopWindowLayout()
    private var measuredWindowSize: CGSize = .zero

    private func measureWindow() {
        guard let window, window.bounds.size != measuredWindowSize else { return }
        measuredWindowSize = window.bounds.size
        // 离开本轮 UIKit 布局后再读取安全区，避免旋转过程中记录上一方向的边距。
        Task { @MainActor [weak self] in
            guard let self, let window = self.window else { return }
            let phone = window.traitCollection.userInterfaceIdiom == .phone
            let compact = window.traitCollection.verticalSizeClass == .compact
            windowLayout.update(DesktopWindowGeometry(size: window.bounds.size, insets: window.safeAreaInsets,
                                                      compactHeight: phone ? nil : compact), phone: phone)
        }
    }

    var remoteGestures = false
    private var clicks = ClickSequence()
    private var held = Set<Int>()
    private var mouseButton: Int?
    private var pictureStart: ContinuousClock.Instant?
    private(set) var pictureTiming: PictureTiming?
    var pictureProgress: ((PictureTiming) -> Void)?

    func waitForPicture(_ reason: PictureTiming.Reason, at start: ContinuousClock.Instant) {
        pictureStart = start
        pictureTiming = PictureTiming(reason: reason)
    }

    func markPicture(_ stage: PictureTiming.Stage, at now: ContinuousClock.Instant) {
        guard let pictureStart, pictureTiming?.mark(stage, ms: Int((now - pictureStart) / .milliseconds(1))) == true,
              let timing = pictureTiming else { return }
        if stage == .received || stage == .enqueued { pictureProgress?(timing) }
        if stage == .ready { self.pictureStart = nil }
        #if DEBUG
        LinkTrace.shared.record("picture \(stage.rawValue) \(timing.summary)")
        #endif
    }

    func readyEvent() -> DesktopInput {
        markPicture(.ready, at: .now)
        return DesktopInput(t: "pictureReady", picture: pictureTiming)
    }

    var firstPicture: (() -> Void)?
    var resumePicture: (() -> Void)?
    private var lastPixels: CGSize?
    private var video = AVSampleBufferDisplayLayer()
    private var rendererSampling = RendererSampling()
    private var sampleID = 0
    var rendererReading: RendererSampling.Reading? { rendererSampling.reading }

    private func resetRendererSampling() {
        sampleID &+= 1
        rendererSampling = RendererSampling()
    }

    func sampleRenderer() {
        guard incoming == nil, video.isReadyForDisplay else { resetRendererSampling(); return }
        sampleID &+= 1
        let request = sampleID
        video.sampleBufferRenderer.loadVideoPerformanceMetrics { [weak self] metrics in
            let total = metrics?.totalNumberOfFrames
            let dropped = metrics?.numberOfDroppedFrames
            let now = ContinuousClock.now
            Task { @MainActor [weak self] in
                guard let self, self.sampleID == request else { return }
                self.rendererSampling.sample(total: total, dropped: dropped, at: now)
            }
        }
    }

    private var incoming: (layer: AVSampleBufferDisplayLayer, size: CGSize, scale: Int)?
    private var fading: AVSampleBufferDisplayLayer?
    var viewport = DesktopViewport() {
        didSet {
            setNeedsLayout()
            viewportChanged?(viewport)
        }
    }
    /// 画面缩放或平移后回调，界面据此决定「适应桌面」是否可用。
    var viewportChanged: ((DesktopViewport) -> Void)?
    private var aspect: CGFloat = 1.6
    private var previousPinch = CGPoint.zero
    private var scrollTarget: CGPoint?
    private var glide: Task<Void, Never>?
    private var singleAction: SingleFingerAction?
    var send: ([DesktopInput]) -> Void = { _ in }
    var motion = PointerMotion()
    var trackpad = false {
        didSet {
            guard trackpad != oldValue else { return }
            stopScrolling()
            send([DesktopInput(t: "cursorSync", down: trackpad)])
            if trackpad, let location { moveCursor(to: location) }
        }
    }
    private var dragLocation = CGPoint.zero
    private var dragging = false
    private let cursor = UIImageView()
    private(set) var location: CGPoint?
    private var hotspot = CGPoint.zero
    private var desktopWidth: CGFloat = 1280

    func updateCursor(_ update: DesktopUpdate) {
        if let data = update.img, let image = UIImage(data: data, scale: 2) {
            cursor.image = image
            hotspot = CGPoint(x: update.hx ?? 0, y: update.hy ?? 0)
        }
        guard !dragging, mouseButton == nil else { return }
        if update.visible == false {
            location = nil
            clicks = ClickSequence()
        } else if let x = update.x, let y = update.y, (0...1).contains(x), (0...1).contains(y) {
            let point = CGPoint(x: x, y: y)
            if trackpad { moveCursor(to: point) } else { location = point }
        }
        if let visible = update.visible { cursor.isHidden = !visible }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        measureWindow()
        let rect = viewport.frame(in: bounds, aspect: aspect)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if video.frame != rect { video.frame = rect }
        if let incoming {
            let next = viewport.frame(in: bounds, aspect: incoming.size.width / incoming.size.height)
            if incoming.layer.frame != next { incoming.layer.frame = next }
        }
        CATransaction.commit()
        guard let location, let image = cursor.image else { return }
        let scale = rect.width / desktopWidth
        cursor.frame = CGRect(x: rect.minX + location.x * rect.width - hotspot.x * scale,
                              y: rect.minY + location.y * rect.height - hotspot.y * scale,
                              width: image.size.width * scale, height: image.size.height * scale)
    }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        layer.addSublayer(video)
        addSubview(cursor)
        video.videoGravity = .resizeAspect
        let tap = UITapGestureRecognizer(target: self, action: #selector(click))
        let right = UITapGestureRecognizer(target: self, action: #selector(click))
        right.numberOfTouchesRequired = 2
        let move = UIPanGestureRecognizer(target: self, action: #selector(singlePan))
        move.maximumNumberOfTouches = 1
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(dragPointer))
        drag.minimumPressDuration = 0.35
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrollDesktop))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(zoomDesktop))
        pinch.delegate = self
        let rotation = UIRotationGestureRecognizer(target: self, action: #selector(rotateApp))
        rotation.delegate = self
        for recognizer in [tap, right, move, drag, scroll, pinch, rotation] as [UIGestureRecognizer] {
            recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            addGestureRecognizer(recognizer)
        }
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrollDesktop))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        isMultipleTouchEnabled = true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        !(gestureRecognizer is UIRotationGestureRecognizer) || remoteGestures
    }

    required init?(coder: NSCoder) { nil }

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        measureWindow()
        if window != nil { becomeFirstResponder() }
    }

    override func resignFirstResponder() -> Bool {
        releaseKeys()
        return super.resignFirstResponder()
    }

    private func releaseKeys() {
        for code in held.sorted() { send([DesktopInput(t: "key", code: code, down: false, mods: 0)]) }
        held.removeAll()
    }

    private func forward(_ key: UIKey, down: Bool) {
        let flags = key.modifierFlags
        var mods = 0
        if flags.contains(.shift) { mods |= 1 }
        if flags.contains(.control) { mods |= 2 }
        if flags.contains(.alternate) { mods |= 4 }
        if flags.contains(.command) { mods |= 8 }
        send([DesktopInput(t: "key", code: key.keyCode.rawValue, down: down, mods: mods)])
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            guard let key = press.key else { super.pressesBegan([press], with: event); continue }
            held.insert(key.keyCode.rawValue)
            forward(key, down: true)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            guard let key = press.key, held.remove(key.keyCode.rawValue) != nil else {
                super.pressesEnded([press], with: event)
                continue
            }
            forward(key, down: false)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseKeys()
        super.pressesCancelled(presses, with: event)
    }

    @objc private func hover(_ gesture: UIHoverGestureRecognizer) {
        guard mouseButton == nil, gesture.state == .changed,
              let p = viewport.remote(gesture.location(in: self), in: bounds, aspect: aspect, clamp: false) else { return }
        hardwarePointer("move", at: p)
    }

    func hardwarePointer(_ kind: String, at p: CGPoint, button: Int = 0) {
        location = p
        setNeedsLayout()
        send([.pointer(kind, p, button: button)])
    }

    private func mouse(_ touches: Set<UITouch>, _ event: UIEvent?, kind: String) {
        guard let touch = touches.first(where: { $0.type == .indirectPointer }),
              let p = viewport.remote(touch.location(in: self), in: bounds, aspect: aspect, clamp: kind != "down") else { return }
        if kind == "down" {
            becomeFirstResponder()
            mouseButton = event?.buttonMask.contains(.secondary) == true ? 1 : 0
        }
        guard let button = mouseButton else { return }
        hardwarePointer(kind, at: p, button: button)
        if kind == "up" { mouseButton = nil }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        glide?.cancel()
        mouse(touches, event, kind: "down")
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { mouse(touches, event, kind: "drag") }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { mouse(touches, event, kind: "up") }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { mouse(touches, event, kind: "up") }

    @objc private func rotateApp(_ gesture: UIRotationGestureRecognizer) {
        forward(gesture, type: "rotate", delta: -gesture.rotation * 180 / .pi)
        gesture.rotation = 0
    }

    private func forward(_ gesture: UIGestureRecognizer, type: String, delta: CGFloat) {
        guard remoteGestures, let p = point(gesture, clamp: true) else { return }
        scrollTarget = nil
        let phase: String
        switch gesture.state {
        case .began: phase = "begin"
        case .changed: phase = "change"
        case .ended, .failed, .cancelled: phase = "end"
        default: return
        }
        send([DesktopInput(t: type, kind: phase, x: p.x, y: p.y, dx: delta)])
    }

    private func setGeometry(_ size: CGSize, scale: Int) {
        let ratio = size.width / size.height
        let width = size.width / CGFloat(scale)
        guard aspect != ratio || desktopWidth != width else { return }
        stopScrolling()
        aspect = ratio
        desktopWidth = width
        setNeedsLayout()
    }

    // 旧画面继续响应本地缩放。新 HEVC 尺寸从关键帧开始，在背后独立解码，
    // 直到系统确认首帧可见才交接画面、光标和触控坐标。
    func show(_ frame: VideoFrame, scale: Int) -> Bool {
        if let incoming, incoming.size != frame.size { discardIncoming() }
        let ratio = frame.size.width / frame.size.height
        if incoming == nil, firstPicture != nil || resumePicture != nil || (lastPixels != frame.size && video.isReadyForDisplay) {
            let next = AVSampleBufferDisplayLayer()
            next.videoGravity = .resizeAspect
            next.frame = viewport.frame(in: bounds, aspect: ratio)
            layer.insertSublayer(next, below: video)
            incoming = (next, frame.size, scale)
            NotificationCenter.default.addObserver(self, selector: #selector(displayReady(_:)),
                name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: next)
        }
        let renderer = (incoming?.layer ?? video).sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding || !renderer.isReadyForMoreMediaData {
            resetRendererSampling()
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
            return false
        }
        if incoming == nil {
            lastPixels = frame.size
            setGeometry(frame.size, scale: scale)
        }
        renderer.enqueue(frame.sample)
        if incoming != nil {
            if pictureTiming?.enqueued == nil { markPicture(.enqueued, at: .now) }
            revealIfReady()
        }
        return true
    }

    @objc nonisolated private func displayReady(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.revealIfReady() }
    }

    private func discardIncoming() {
        guard let incoming else { return }
        NotificationCenter.default.removeObserver(self, name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                                                  object: incoming.layer)
        incoming.layer.removeFromSuperlayer()
        self.incoming = nil
    }

    private func revealIfReady() {
        guard let next = incoming, next.layer.isReadyForDisplay else { return }
        NotificationCenter.default.removeObserver(self, name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                                                  object: next.layer)
        incoming = nil
        fading?.removeFromSuperlayer()
        fading = nil
        let old = video
        resetRendererSampling()
        video = next.layer
        lastPixels = next.size
        setGeometry(next.size, scale: next.scale)
        layoutIfNeeded()
        markPicture(.renderer, at: .now)
        #if DEBUG
        LinkTrace.shared.record("canvas rendererReady \(Int(next.size.width))x\(Int(next.size.height))")
        #endif
        let resumed = resumePicture
        resumePicture = nil
        let ready = firstPicture
        firstPicture = nil
        resumed?()
        ready?()
        guard ready == nil, resumed == nil, !UIAccessibility.isReduceMotionEnabled else {
            old.removeFromSuperlayer()
            return
        }
        fading = old
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.16
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak old] in
            Task { @MainActor in
                guard let self, let old, self.fading === old else { return }
                old.removeFromSuperlayer()
                self.fading = nil
            }
        }
        old.add(fade, forKey: "resize")
        CATransaction.commit()
    }

    func suspendInput() {
        pictureStart = nil
        pictureTiming = nil
        resumePicture = nil
        firstPicture = nil
        discardIncoming()
        fading?.removeFromSuperlayer()
        fading = nil
        held.removeAll()
        dragging = false
        mouseButton = nil
        stopScrolling()
        clicks = ClickSequence()
        video.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
    }

    func prepareDisplayChange() {
        let resume = resumePicture
        suspendInput()
        resumePicture = resume
        singleAction = nil
        location = nil
        cursor.isHidden = true
        fitDesktop()
    }

    func fitDesktop() { viewport = DesktopViewport() }

    private func point(_ gesture: UIGestureRecognizer, clamp: Bool = false) -> CGPoint? {
        if trackpad { return location }
        return viewport.remote(gesture.location(in: self), in: bounds, aspect: aspect, clamp: clamp)
    }

    @objc private func zoomDesktop(_ gesture: UIPinchGestureRecognizer) {
        if remoteGestures {
            forward(gesture, type: "magnify", delta: gesture.scale - 1)
            gesture.scale = 1
            return
        }
        let p = gesture.location(in: self)
        switch gesture.state {
        case .began:
            previousPinch = p
            scrollTarget = nil
        case .changed:
            viewport.transform(from: previousPinch, to: p, factor: gesture.scale, in: bounds, aspect: aspect)
            previousPinch = p
            gesture.scale = 1
        default: break
        }
    }

    private func moveCursor(to point: CGPoint) {
        location = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        if let location { viewport.reveal(location, in: bounds, aspect: aspect) }
        setNeedsLayout()
    }

    private func advance(_ delta: CGPoint) -> CGPoint {
        let p = viewport.pointer(from: location ?? viewport.center, delta: motion.pointer(delta), in: bounds, aspect: aspect)
        moveCursor(to: p)
        return p
    }

    @objc private func click(_ gesture: UITapGestureRecognizer) {
        becomeFirstResponder()
        guard let p = point(gesture) else { return }
        send(clicks.click(at: p, time: ProcessInfo.processInfo.systemUptime,
                          size: viewport.frame(in: bounds, aspect: aspect).size, button: gesture.numberOfTouchesRequired - 1))
    }

    private func stopScrolling() {
        glide?.cancel()
        scrollTarget = nil
        singleAction = nil
    }

    @objc private func singlePan(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began {
            singleAction = .resolve(trackpad: trackpad, zoom: viewport.zoom)
        }
        switch singleAction {
        case .scroll:
            scrollDesktop(gesture)
        case .pointer, .pan:
            guard gesture.state == .changed else { return }
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            if singleAction == .pointer {
                send([.pointer("move", advance(delta))])
            } else {
                let center = CGPoint(x: bounds.midX, y: bounds.midY)
                viewport.transform(from: center, to: CGPoint(x: center.x + delta.x, y: center.y + delta.y),
                                   factor: 1, in: bounds, aspect: aspect)
            }
        case nil: break
        }
    }

    @objc private func dragPointer(_ gesture: UILongPressGestureRecognizer) {
        guard let p = point(gesture, clamp: dragging) else { return }
        switch gesture.state {
        case .began:
            dragging = true
            dragLocation = gesture.location(in: self)
            send([.pointer("down", p)])
        case .changed where dragging:
            let next = gesture.location(in: self)
            let delta = CGPoint(x: next.x - dragLocation.x, y: next.y - dragLocation.y)
            dragLocation = next
            send([.pointer("drag", trackpad ? advance(delta) : p)])
        case .ended, .cancelled, .failed:
            if dragging { send([.pointer("up", p)]) }
            dragging = false
        default: break
        }
    }

    func scrollOrigin(at here: CGPoint, delta: CGPoint, hardware: Bool) -> CGPoint? {
        // 外设的 translation 是滚动量，无法用它反推指针位置。模拟触控板只接管手指手势。
        if hardware { return viewport.remote(here, in: bounds, aspect: aspect) }
        if trackpad { return location }
        let start = CGPoint(x: here.x - delta.x, y: here.y - delta.y)
        return viewport.remote(start, in: bounds, aspect: aspect)
    }

    @objc private func scrollDesktop(_ gesture: UIPanGestureRecognizer) {
        let delta = gesture.translation(in: self)
        let hardware = !gesture.allowedScrollTypesMask.isEmpty
        if gesture.state == .began {
            glide?.cancel()
            let transforming = gestureRecognizers?.contains {
                ($0 is UIPinchGestureRecognizer || $0 is UIRotationGestureRecognizer) &&
                    ($0.state == .began || $0.state == .changed)
            } == true
            // 从按下位置定位滚动区域，避免识别阈值或手指越过分栏时换到相邻列表。
            let here = gesture.location(in: self)
            scrollTarget = transforming ? nil : scrollOrigin(at: here, delta: delta, hardware: hardware)
        }
        guard let target = scrollTarget else { return }
        switch gesture.state {
        case .began, .changed, .ended:
            gesture.setTranslation(.zero, in: self)
            if delta != .zero { scroll(at: target, by: delta) }
            if gesture.state == .ended {
                scrollTarget = nil
                if !hardware {
                    coast(at: target, velocity: gesture.velocity(in: self))
                }
            }
        default: scrollTarget = nil
        }
    }

    private func scroll(at target: CGPoint, by delta: CGPoint) {
        let step = motion.scroll(delta)
        send([DesktopInput(t: "scroll", x: target.x, y: target.y, dx: step.x, dy: step.y)])
    }

    private func coast(at target: CGPoint, velocity: CGPoint) {
        guard hypot(velocity.x, velocity.y) > 180 else { return }
        glide = Task { [weak self] in
            var speed = velocity
            var last = ContinuousClock.now
            while hypot(speed.x, speed.y) > 24 {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                let now = ContinuousClock.now
                let dt = CGFloat((now - last) / .seconds(1))
                guard dt < 0.08, !Task.isCancelled else { return }
                last = now
                let decay = exp(-6 * dt)
                let step = (1 - decay) / 6
                self?.scroll(at: target, by: CGPoint(x: speed.x * step, y: speed.y * step))
                speed = CGPoint(x: speed.x * decay, y: speed.y * decay)
            }
        }
    }
}

extension DesktopSurface: UIGestureRecognizerDelegate {

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer.view === self && (otherGestureRecognizer is UIPanGestureRecognizer ||
            otherGestureRecognizer is UIPinchGestureRecognizer || otherGestureRecognizer is UIRotationGestureRecognizer)
    }
}
