// 主界面：全屏视频 + 两种输入模式 + 顶部下滑面板
import SwiftUI
import AVFoundation
import UIKit

enum InputMode: String, CaseIterable, Identifiable {
    case touch = "触控"
    case trackpad = "指针"
    case game = "游戏"
    var id: String { rawValue }
}

enum PointerAction: UInt8 {
    case down = 0, move = 1, up = 2, cancel = 3
}

final class StreamModel: ObservableObject {
    @Published var connected = false
    @Published var mode: InputMode = .touch
    @Published var cursor = CGPoint(x: 0.5, y: 0.5)
    @Published var fps: Double = 0
    @Published var message = "输入电脑 IP 后连接"
    @Published var hostIP = ""
    @Published var zoom: CGFloat = 1        // 屏幕缩放倍数（本地放大，不发给电脑）
    @Published var zoomOffset: CGSize = .zero
    @Published var hasVideo = false         // 收到第一帧之前用"连接中"占位，避免黑屏闪烁
    @Published var touchInfo = "—"          // 调试用：最近一次触摸的落点/手势

    let player = H264Player()
    let receiver = StreamReceiver()

    private var frames = 0
    private var lastTick = Date()
    private var cfgWidth = 0
    private var cfgHeight = 0
    private var cfgBytes: [UInt8] = []
    private var heartbeat: Timer?
    private var lastFrameAt = Date()
    private var lastResyncAt = Date.distantPast

    private static let savedIPKey = "ScreenBridge.hostIP"

    init() {
        receiver.delegate = self
        UIApplication.shared.isIdleTimerDisabled = true
        // 记住上次连过的电脑，下次启动直接连
        hostIP = UserDefaults.standard.string(forKey: StreamModel.savedIPKey) ?? ""
    }

    func connect(ip: String) {
        let trimmed = ip.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        hostIP = trimmed
        UserDefaults.standard.set(trimmed, forKey: StreamModel.savedIPKey)
        hasVideo = false
        receiver.configure(host: trimmed, port: 9800)
        do {
            try receiver.start(port: 9800)
            receiver.hello()
            message = "正在连接 \(trimmed)…"
            startHeartbeat()
        } catch {
            message = "本地 9800 端口被占用"
        }
    }

    /// 启动时自动连接上次的电脑
    func autoConnectIfPossible() -> Bool {
        let saved = UserDefaults.standard.string(forKey: StreamModel.savedIPKey) ?? ""
        guard !saved.isEmpty else { return false }
        connect(ip: saved)
        return true
    }

    func disconnect() {
        heartbeat?.invalidate()
        heartbeat = nil
        receiver.stop()
        connected = false
        hasVideo = false
        message = "已断开"
    }

    /// 每秒补发一次握手：电脑端重启、丢包、切网络都能自动恢复
    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, !self.hostIP.isEmpty else { return }
            self.receiver.hello()
            // 画面卡住自救：2.5 秒没收到帧就清空解码层并重新握手，等电脑端补 I 帧
            if self.connected, Date().timeIntervalSince(self.lastFrameAt) > 2.5,
               Date().timeIntervalSince(self.lastResyncAt) > 3 {
                self.lastResyncAt = Date()
                self.player.resync()
                self.hasVideo = false
                self.message = "画面重连中…"
            }
        }
    }

    func pointer(_ action: PointerAction, at p: CGPoint, pen: Bool = false,
                 pressure: Float = 0, tiltX: Float = 0, tiltY: Float = 0) {
        receiver.sendInput(type: pen ? 2 : 1, action: action.rawValue, pointerId: 0,
                           x: Float(p.x), y: Float(p.y),
                           pressure: pressure, tiltX: tiltX, tiltY: tiltY)
    }

    /// 游戏模式：摇杆产生的相对移动（相当于推鼠标）
    func mouseMoveRelative(dx: CGFloat, dy: CGFloat) {
        receiver.sendInput(type: 5, action: 1, pointerId: 0, x: Float(dx), y: Float(dy))
    }

    /// 游戏模式：按一下鼠标左/右键
    func mouseButton(_ down: Bool, right: Bool = false) {
        receiver.sendInput(type: 1, action: down ? 0 : 2, pointerId: 0,
                           x: Float(cursor.x), y: Float(cursor.y),
                           buttons: right ? 2 : 1)
    }

    /// 游戏模式：按下/抬起某个按键
    func key(_ down: Bool, vk: UInt32) {
        receiver.sendInput(type: 3, action: down ? 0 : 2, pointerId: 0, x: 0, y: 0, vk: vk)
    }

    /// 发一次完整的按键（按下+抬起）
    func keyTap(vk: UInt32) {
        key(true, vk: vk)
        key(false, vk: vk)
    }

    /// 回桌面：Win + D
    func showDesktop() {
        key(true, vk: 0x5B)     // VK_LWIN
        keyTap(vk: 0x44)        // D
        key(false, vk: 0x5B)
    }

    /// iPad 软键盘输入的文本直接送到 Windows 编辑框（支持中文）
    func sendText(_ text: String) {
        receiver.sendText(text)
    }

    /// 双指缩放/平移：只在本地放大画面，不改变电脑分辨率
    func setZoom(_ z: CGFloat, offset: CGSize, bounds: CGSize, video: CGSize) {
        let clamped = min(max(z, 1), 6)
        zoom = clamped
        if clamped <= 1.02 {
            zoom = 1
            zoomOffset = .zero
        } else {
            zoomOffset = clampZoomOffset(offset, bounds: bounds, video: video, zoom: clamped)
        }
    }

    /// 放大到 6 倍时指针贴边：画面自动平推，把光标拉回视野内（照掌屏/向日葵的边缘跟随）
    func followCursorIfZoomed(bounds: CGSize, video: CGSize) {
        guard zoom > 1.02, video.width > 0 else { return }
        let rect = videoRect(for: bounds, video: video, zoom: zoom, offset: zoomOffset)
        let cx = rect.minX + cursor.x * rect.width
        let cy = rect.minY + cursor.y * rect.height
        let mx = min(bounds.width * 0.16, 80)
        let my = min(bounds.height * 0.16, 120)
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        if cx < mx { dx = mx - cx } else if cx > bounds.width - mx { dx = (bounds.width - mx) - cx }
        if cy < my { dy = my - cy } else if cy > bounds.height - my { dy = (bounds.height - my) - cy }
        if dx == 0 && dy == 0 { return }
        zoomOffset = clampZoomOffset(CGSize(width: zoomOffset.width + dx,
                                            height: zoomOffset.height + dy),
                                     bounds: bounds, video: video, zoom: zoom)
    }

    func clampZoomOffset(_ o: CGSize, bounds: CGSize, video: CGSize, zoom z: CGFloat) -> CGSize {
        let base = AVMakeRect(aspectRatio: video, insideRect: CGRect(origin: .zero, size: bounds))
        let maxX = max(0, (base.width * z - bounds.width) / 2)
        let maxY = max(0, (base.height * z - bounds.height) / 2)
        return CGSize(width: min(max(o.width, -maxX), maxX),
                      height: min(max(o.height, -maxY), maxY))
    }

    func scroll(_ dy: Float) {
        receiver.sendInput(type: 4, action: 1, pointerId: 0, x: 0, y: 0, pressure: dy)
    }

    func tick() {
        frames += 1
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        if dt >= 1 {
            fps = Double(frames) / dt
            frames = 0
            lastTick = now
        }
    }
}

extension StreamModel: StreamReceiverDelegate {
    func receiver(_ r: StreamReceiver, didReceiveConfig width: Int, height: Int, spspps: [UInt8]) {
        DispatchQueue.main.async {
            // 电脑端会周期性补发参数包，参数没变就不要重建解码器，避免闪屏
            if self.connected && self.cfgWidth == width && self.cfgHeight == height
                && self.cfgBytes == spspps {
                self.message = "已连接 \(width)×\(height)"
                return
            }
            self.cfgWidth = width
            self.cfgHeight = height
            self.cfgBytes = spspps
            self.hasVideo = false
            self.player.configure(width: width, height: height, spspps: spspps)
            self.connected = true
            self.message = "已连接 \(width)×\(height)"
        }
    }

    func receiver(_ r: StreamReceiver, didReceiveFrame annexB: Data, keyFrame: Bool) {
        DispatchQueue.main.async {
            self.lastFrameAt = Date()
            self.player.push(annexB: annexB, keyFrame: keyFrame)
            if !self.hasVideo {
                self.hasVideo = true
                self.message = "已连接 \(self.cfgWidth)×\(self.cfgHeight)"
            }
            self.tick()
        }
    }
}

// MARK: - 视频层

final class VideoUIView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

struct VideoSurface: UIViewRepresentable {
    let player: H264Player

    func makeUIView(context: Context) -> VideoUIView {
        let v = VideoUIView()
        v.backgroundColor = .black
        v.displayLayer.videoGravity = .resizeAspect
        // 关键：把播放器绑定到界面上真实存在的这一层，
        // 否则解码帧会进入一个从未挂到屏幕上的图形层，画面永远纯黑。
        player.attach(layer: v.displayLayer)
        return v
    }

    func updateUIView(_ uiView: VideoUIView, context: Context) {}
}

// MARK: - 触摸层

func videoRect(for size: CGSize, video: CGSize,
               zoom: CGFloat = 1, offset: CGSize = .zero) -> CGRect {
    guard video.width > 0, video.height > 0 else { return CGRect(origin: .zero, size: size) }
    let base = AVMakeRect(aspectRatio: video, insideRect: CGRect(origin: .zero, size: size))
    guard zoom > 1.0001 else { return base }
    let w = base.width * zoom
    let h = base.height * zoom
    let cx = base.midX + offset.width
    let cy = base.midY + offset.height
    return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
}

final class TouchCatcher: UIView, UIGestureRecognizerDelegate {
    weak var model: StreamModel?
    var onTogglePanel: (() -> Void)?

    private var lastPoint = CGPoint.zero
    private var startTime: TimeInterval = 0
    private var traveled: CGFloat = 0
    private var scrollRefY: CGFloat = 0
    private var scrolling = false
    private var dragging = false

    // 双指缩放/平移状态
    private var pinchActive = false
    private var pinchStartDist: CGFloat = 0
    private var pinchStartZoom: CGFloat = 1
    private var pinchStartOffset: CGSize = .zero
    private var pinchStartMid: CGPoint = .zero
    private var lastMid: CGPoint = .zero
    private var pinchBeganAt: TimeInterval = 0

    // 三指下滑唤出/收起工具栏
    private var threeFinger = false
    private var threeStartY: CGFloat = 0

    // Apple Pencil 书写状态
    private var penActive = false

    // 触控模式的"点一下"判定：按下点 + 抖动闸门 + 长按右键
    private var touchDownPoint = CGPoint.zero
    private var touchMovedEnough = false
    private var touchLongPressTimer: Timer?
    private var touchRightClicked = false

    // 延迟按下：单指点按要等 80ms，确认不是双指捏合才真正发 down。
    // 否则两指捏合时第一根手指会被电脑当成一次点击，连续捏合就会在任务栏上点出一堆窗口。
    private var pendingDownTimer: Timer?
    private var downSent = false
    private var multiTouch = false

    // 指针模式（触控板）的长按拖动 / 长按右键
    private var longPressTimer: Timer?
    private var rightClickTimer: Timer?
    private var dragArmed = false
    private var draggingNow = false
    private var didRightClick = false
    private var pinchMoved = false
    private var pinchStartAt: TimeInterval = 0

    // 缩放/平移交给系统手势识别器（比手写 touches 判定稳，阈值不会吃掉小幅度捏合）
    private var gPinchStartZoom: CGFloat = 1
    private var gPinchStartOffset: CGSize = .zero
    private var gPanStartOffset: CGSize = .zero
    private var gPanLastTranslation: CGPoint = .zero
    private var gPinchActive = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        pinch.cancelsTouchesInView = false
        addGestureRecognizer(pinch)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        pan.cancelsTouchesInView = false
        addGestureRecognizer(pan)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard let model else { return }
        switch g.state {
        case .began:
            gPinchStartZoom = model.zoom
            gPinchStartOffset = model.zoomOffset
            pinchMoved = true
            gPinchActive = true
        case .changed:
            // scale 放大 1.3 倍指数，手指捏合幅度小也能明显看出缩放
            let ratio = pow(max(g.scale, 0.02), 1.3)
            model.setZoom(gPinchStartZoom * ratio,
                          offset: gPinchStartOffset,
                          bounds: bounds.size, video: model.player.videoSize)
            model.touchInfo = String(format: "捏合 %.2fx → 缩放 %.2fx", g.scale, model.zoom)
        default:
            gPinchActive = false
            break
        }
    }

    @objc private func handleTwoFingerPan(_ g: UIPanGestureRecognizer) {
        guard let model else { return }
        switch g.state {
        case .began:
            gPanStartOffset = model.zoomOffset
            gPanLastTranslation = .zero
        case .changed:
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - gPanLastTranslation.x, y: t.y - gPanLastTranslation.y)
            if model.zoom > 1.02 {
                // 增量平移：不依赖手势开始的基准，捏合结束后接着拖也不会跳
                if !gPinchActive && (abs(d.x) > 0.4 || abs(d.y) > 0.4) {
                    model.setZoom(model.zoom,
                                  offset: CGSize(width: model.zoomOffset.width + d.x,
                                                 height: model.zoomOffset.height + d.y),
                                  bounds: bounds.size, video: model.player.videoSize)
                    model.touchInfo = String(format: "双指平移 偏移 %.0f,%.0f", model.zoomOffset.width, model.zoomOffset.height)
                }
            } else {
                // 没放大时，两指上下滑 = 滚轮（捏合过程中不要误发滚轮）
                if !gPinchActive && abs(d.y) > 2 { model.scroll(Float(-d.y / 3)) }
            }
            gPanLastTranslation = t
        default:
            break
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        let all = event?.allTouches ?? touches

        // Apple Pencil：始终当作数位笔，不做缩放/滚轮等其他手势
        if let t = touches.first, t.type == .pencil {
            penActive = true
            threeFinger = false
            pinchActive = false
            scrolling = false
            let n = normalize(t.location(in: self))
            model.cursor = n
            model.pointer(.down, at: n, pen: true,
                          pressure: pencilPressure(t), tiltX: pencilTiltX(t), tiltY: pencilTiltY(t))
            return
        }

        if all.count >= 3 {
            threeFinger = true
            pinchActive = false
            scrolling = false
            dragging = false
            multiTouch = true
            pendingDownTimer?.invalidate()
            pendingDownTimer = nil
            if downSent { model.pointer(.cancel, at: model.cursor); downSent = false }
            threeStartY = touches.first!.location(in: self).y
            return
        }

        if all.count >= 2 {
            // 双指：开始记录缩放/平移基准
            let pts = all.map { $0.location(in: self) }
            let mid = CGPoint(x: (pts[0].x + pts[1].x) / 2, y: (pts[0].y + pts[1].y) / 2)
            // 双指手势期间绝不产生点击：取消还没生效的按下；已经按下的则松键（cancel）
            multiTouch = true
            pendingDownTimer?.invalidate()
            pendingDownTimer = nil
            touchLongPressTimer?.invalidate()
            if downSent {
                model.pointer(.cancel, at: normalize(pts[0]))
                downSent = false
            }
            touchMovedEnough = false
            pinchActive = true
            scrolling = false
            pinchStartDist = max(hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y), 1)
            pinchStartZoom = model.zoom
            pinchStartOffset = model.zoomOffset
            pinchStartMid = mid
            lastMid = mid
            pinchBeganAt = CACurrentMediaTime()
            pinchMoved = false
            pinchStartAt = CACurrentMediaTime()
            return
        }

        let p = touches.first!.location(in: self)
        lastPoint = p
        startTime = CACurrentMediaTime()
        traveled = 0
        dragging = false

        // 游戏模式：单指交给摇杆/按键，这里只负责双指缩放
        if model.mode == .game { return }

        if model.mode == .touch {
            touchDownPoint = p
            touchMovedEnough = false
            touchRightClicked = false
            multiTouch = false
            downSent = false
            touchLongPressTimer?.invalidate()
            // 按住不动 0.7 秒 = 右键菜单（跟 iPad 上长按呼出菜单一致）
            touchLongPressTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
                guard let self, let m = self.model else { return }
                if self.touchMovedEnough || self.touchRightClicked || self.multiTouch { return }
                self.touchRightClicked = true
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                self.pendingDownTimer?.invalidate()
                if self.downSent {
                    m.pointer(.up, at: self.normalize(self.touchDownPoint))
                    self.downSent = false
                }
                m.mouseButton(true, right: true)
                m.mouseButton(false, right: true)
            }
            let n = normalize(p)
            model.cursor = n
            // 先等 80ms：确认不是"双指捏合的第一根手指"再按下，避免捏合被当成点击
            pendingDownTimer?.invalidate()
            let pt = p
            pendingDownTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: false) { [weak self] _ in
                guard let self, let m = self.model, !self.multiTouch, !self.downSent else { return }
                self.downSent = true
                m.pointer(.down, at: self.normalize(pt))
            }
        }

        if model.mode == .trackpad {
            // 指针模式：原地按住 0.9s 变"按住拖动"，按住 2.4s 出右键（跟掌屏/向日葵一致）
            dragArmed = false
            draggingNow = false
            didRightClick = false
            longPressTimer?.invalidate()
            rightClickTimer?.invalidate()
            longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
                guard let self, let m = self.model else { return }
                if self.traveled > 8 || self.draggingNow || self.pinchActive { return }
                self.dragArmed = true
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                m.mouseButton(true)
            }
            rightClickTimer = Timer.scheduledTimer(withTimeInterval: 2.4, repeats: false) { [weak self] _ in
                guard let self, let m = self.model else { return }
                if self.traveled > 8 || self.draggingNow || self.pinchActive { return }
                self.didRightClick = true
                if self.dragArmed { m.mouseButton(false) }
                m.mouseButton(true, right: true)
                m.mouseButton(false, right: true)
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        if threeFinger { return }

        // Pencil 笔迹：用合并触摸点（coalesced）把系统采样全部发出去，线条才顺滑
        if let t = touches.first, t.type == .pencil {
            let samples = event?.coalescedTouches(for: t) ?? [t]
            for s in samples {
                let n = normalize(s.location(in: self))
                model.cursor = n
                model.pointer(.move, at: n, pen: true,
                              pressure: pencilPressure(s), tiltX: pencilTiltX(s), tiltY: pencilTiltY(s))
            }
            return
        }

        if pinchActive {
            // 缩放/平移全部交给 UIPinchGestureRecognizer 和双指 UIPanGestureRecognizer，
            // 这里只负责"手势期间不要往电脑发单击/拖动"，避免两套逻辑互相打架
            return
        }

        if scrolling {
            if let t = touches.first {
                let y = t.location(in: self).y
                let dy = scrollRefY - y
                scrollRefY = y
                if abs(dy) > 0.5 { model.scroll(Float(dy / 3)) }
            }
            return
        }

        guard let touch = touches.first else { return }
        let p = touch.location(in: self)
        let d = CGPoint(x: p.x - lastPoint.x, y: p.y - lastPoint.y)
        traveled += hypot(d.x, d.y)
        lastPoint = p

        switch model.mode {
        case .game:
            return

        case .touch:
            if multiTouch { return }   // 双指手势进行中，不当作拖动
            // 手指抖动不该被当成拖动：走出 8pt 死区之前一律不发移动，
            // 这样"点一下"和"双击"落点完全一致，Windows 才会认成双击。
            if !touchMovedEnough {
                let dist = hypot(p.x - touchDownPoint.x, p.y - touchDownPoint.y)
                if dist < 8 { return }
                touchMovedEnough = true
                touchLongPressTimer?.invalidate()
                // 按下还没真正发出去（80ms 等待期内就开始拖了）→ 立刻补按下，直接进入拖动
                pendingDownTimer?.invalidate()
                pendingDownTimer = nil
                if !downSent {
                    downSent = true
                    model.pointer(.down, at: normalize(touchDownPoint))
                }
            }
            let n = normalize(p)
            model.cursor = n
            model.pointer(.move, at: n)

        case .trackpad:
            // 长按进入"按住"态后开始移动 = 拖动窗口/选中文字
            if dragArmed && !didRightClick && !draggingNow {
                draggingNow = true
            }
            let r = videoArea
            let gain: CGFloat = 2.6     // 手滑一屏宽 ≈ 桌面走 2.6 屏，贴近掌屏/向日葵手感
            var c = model.cursor
            c.x += d.x / max(r.width, 1) * gain
            c.y += d.y / max(r.height, 1) * gain
            c.x = min(max(c.x, 0.002), 0.998)
            c.y = min(max(c.y, 0.002), 0.998)
            model.cursor = c
            model.pointer(.move, at: c)
            model.followCursorIfZoomed(bounds: bounds.size, video: model.player.videoSize)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        if penActive {
            model.pointer(.up, at: model.cursor, pen: true)
            penActive = false
            return
        }
        if threeFinger {
            let y = touches.first?.location(in: self).y ?? threeStartY
            if y - threeStartY > 60 { onTogglePanel?() }
            threeFinger = false
            return
        }
        let remaining = (event?.allTouches ?? touches).filter { $0.phase != .ended && $0.phase != .cancelled }

        if pinchActive {
            if remaining.isEmpty {
                pinchActive = false
                multiTouch = false
                downSent = false
                // 双指轻点 = 右键（跟掌屏一致）
                if !pinchMoved && CACurrentMediaTime() - pinchStartAt < 0.35 {
                    model.mouseButton(true, right: true)
                    model.mouseButton(false, right: true)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                // 只有几乎没放大（<1.02）才回到原始大小，避免手一松就弹回去
                if model.zoom < 1.02 {
                    withAnimation(.easeOut(duration: 0.2)) { model.setZoom(1, offset: .zero, bounds: bounds.size, video: model.player.videoSize) }
                }
            }
            return
        }
        if scrolling {
            if remaining.isEmpty { scrolling = false }
            return
        }

        switch model.mode {
        case .game:
            return

        case .touch:
            touchLongPressTimer?.invalidate()
            pendingDownTimer?.invalidate()
            pendingDownTimer = nil
            if touchRightClicked {
                touchRightClicked = false
                downSent = false
                multiTouch = false
                touchMovedEnough = false
                return
            }
            if multiTouch {
                // 双指手势收尾：全程不产生任何点击，绝不能在这里补一次 down/up
                multiTouch = false
                downSent = false
                touchMovedEnough = false
                return
            }
            if !downSent {
                // 80ms 内就抬手 = 快速点一下：补一次完整点击（按下点与抬起点同一像素）
                let n = normalize(touchDownPoint)
                model.pointer(.down, at: n)
                model.pointer(.up, at: n)
                touchMovedEnough = false
                return
            }
            // 抬手时用"按下点"的坐标，保证按下/抬起是同一像素（双击才能命中）
            model.pointer(.up, at: touchMovedEnough ? model.cursor : normalize(touchDownPoint))
            downSent = false
            touchMovedEnough = false

        case .trackpad:
            longPressTimer?.invalidate()
            rightClickTimer?.invalidate()
            let dt = CACurrentMediaTime() - startTime
            if didRightClick {
                didRightClick = false
                dragArmed = false
                draggingNow = false
                return
            }
            if dragArmed {
                // 长按松开：若没拖过就是一次左键单击，拖过则结束拖动
                model.mouseButton(false)
                dragArmed = false
                draggingNow = false
                return
            }
            if traveled < 8 && dt < 0.35 && !multiTouch {
                model.pointer(.down, at: model.cursor)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                    model.pointer(.up, at: model.cursor)
                }
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        pendingDownTimer?.invalidate()
        pendingDownTimer = nil
        downSent = false
        multiTouch = false
        model?.pointer(.cancel, at: model?.cursor ?? .zero)
        penActive = false
        scrolling = false
        pinchActive = false
        longPressTimer?.invalidate()
        rightClickTimer?.invalidate()
        touchLongPressTimer?.invalidate()
        touchMovedEnough = false
        touchRightClicked = false
        if dragArmed { model?.mouseButton(false) }
        dragArmed = false
        draggingNow = false
        didRightClick = false
    }

    private func pencilPressure(_ t: UITouch) -> Float {
        let maxForce = max(t.maximumPossibleForce, 1)
        return Float(min(max(t.force / maxForce, 0), 1))
    }

    private func pencilTiltX(_ t: UITouch) -> Float {
        Float(t.azimuthAngle(in: self)) * 57.2958
    }

    private func pencilTiltY(_ t: UITouch) -> Float {
        Float(1 - t.altitudeAngle) * 57.2958
    }

    private var videoArea: CGRect {
        guard let model else { return bounds }
        return videoRect(for: bounds.size, video: model.player.videoSize,
                         zoom: model.zoom, offset: model.zoomOffset)
    }

    private func normalize(_ p: CGPoint) -> CGPoint {
        let r = videoArea
        let x = (p.x - r.minX) / max(r.width, 1)
        let y = (p.y - r.minY) / max(r.height, 1)
        return CGPoint(x: min(max(x, 0.002), 0.998), y: min(max(y, 0.002), 0.998))
    }
}

struct TouchOverlay: UIViewRepresentable {
    let model: StreamModel
    let onTogglePanel: () -> Void

    func makeUIView(context: Context) -> TouchCatcher {
        let v = TouchCatcher()
        v.model = model
        v.onTogglePanel = onTogglePanel
        return v
    }

    func updateUIView(_ uiView: TouchCatcher, context: Context) {
        uiView.model = model
        uiView.onTogglePanel = onTogglePanel
    }
}

// MARK: - 光标

struct CursorLayer: View {
    let cursor: CGPoint
    let rect: CGRect

    var body: some View {
        let x = rect.minX + cursor.x * rect.width
        let y = rect.minY + cursor.y * rect.height
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.10))
                .frame(width: 54, height: 54)
            Circle()
                .fill(Color.black.opacity(0.55))
                .frame(width: 44, height: 44)
            Circle()
                .stroke(Color.white.opacity(0.95), lineWidth: 2.4)
                .frame(width: 44, height: 44)
            Circle()
                .fill(Color.white)
                .frame(width: 8, height: 8)
        }
        .position(x: x, y: y)
        .allowsHitTesting(false)
    }
}

// MARK: - 游戏模式控制层

struct GameButton: View {
    let label: String
    let onDown: () -> Void
    let onUp: () -> Void
    @State private var pressed = false

    var body: some View {
        Text(label)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.white.opacity(0.9))
            .frame(width: 64, height: 64)
            .background(Circle().fill(Color.white.opacity(pressed ? 0.32 : 0.12)))
            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressed { pressed = true; onDown() }
                    }
                    .onEnded { _ in
                        if pressed { pressed = false; onUp() }
                    }
            )
    }
}

struct GamePad: View {
    let model: StreamModel
    @State private var stick: CGSize = .zero
    @State private var stickActive = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 左摇杆：推鼠标（转视角 / 移动准星）
                ZStack {
                    Circle().fill(Color.white.opacity(0.05))
                    Circle().stroke(Color.white.opacity(0.2), lineWidth: 1)
                    Circle()
                        .fill(Color.white.opacity(stickActive ? 0.34 : 0.16))
                        .frame(width: 54, height: 54)
                        .offset(x: stick.width, y: stick.height)
                }
                .frame(width: 148, height: 148)
                .position(x: 118, y: geo.size.height - 150)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            stickActive = true
                            let limit: CGFloat = 44
                            var d = v.translation
                            let len = hypot(d.width, d.height)
                            if len > limit {
                                d = CGSize(width: d.width / len * limit, height: d.height / len * limit)
                            }
                            let delta = CGSize(width: d.width - stick.width, height: d.height - stick.height)
                            stick = d
                            model.mouseMoveRelative(dx: delta.width * 0.55, dy: delta.height * 0.55)
                        }
                        .onEnded { _ in
                            stickActive = false
                            stick = .zero
                        }
                )

                // 右侧动作键
                VStack(spacing: 16) {
                    HStack(spacing: 16) {
                        GameButton(label: "左键",
                                   onDown: { model.mouseButton(true) },
                                   onUp: { model.mouseButton(false) })
                        GameButton(label: "右键",
                                   onDown: { model.mouseButton(true, right: true) },
                                   onUp: { model.mouseButton(false, right: true) })
                    }
                    HStack(spacing: 16) {
                        GameButton(label: "跳",
                                   onDown: { model.key(true, vk: 0x20) },
                                   onUp: { model.key(false, vk: 0x20) })
                        GameButton(label: "蹲",
                                   onDown: { model.key(true, vk: 0x10) },
                                   onUp: { model.key(false, vk: 0x10) })
                    }
                }
                .position(x: geo.size.width - 120, y: geo.size.height - 170)
            }
        }
    }
}

// MARK: - 软键盘

final class KeyField: UITextField {
    var onText: ((String) -> Void)?
    var onDelete: (() -> Void)?

    override var canBecomeFirstResponder: Bool { true }

    // 键盘打的字不留在输入框里，而是立刻发到电脑端
    override func insertText(_ text: String) {
        onText?(text)
    }

    override func deleteBackward() {
        onDelete?()
    }

    override func caretRect(for position: UITextPosition) -> CGRect { .zero }
}

struct HiddenKeyboard: UIViewRepresentable {
    @Binding var active: Bool
    let onText: (String) -> Void
    let onDelete: () -> Void

    func makeUIView(context: Context) -> KeyField {
        let f = KeyField(frame: .zero)
        f.onText = onText
        f.onDelete = onDelete
        f.textColor = .clear
        f.tintColor = .clear
        f.backgroundColor = .clear
        f.autocorrectionType = .no
        f.autocapitalizationType = .none
        f.smartQuotesType = .no
        f.smartDashesType = .no
        f.spellCheckingType = .no
        f.keyboardAppearance = .dark
        f.returnKeyType = .default
        f.inputAssistantItem.leadingBarButtonGroups = []
        f.inputAssistantItem.trailingBarButtonGroups = []
        return f
    }

    func updateUIView(_ v: KeyField, context: Context) {
        v.onText = onText
        v.onDelete = onDelete
        if active {
            if !v.isFirstResponder {
                DispatchQueue.main.async { v.becomeFirstResponder() }
            }
        } else if v.isFirstResponder {
            v.resignFirstResponder()
        }
    }
}

// MARK: - 主界面

struct ContentView: View {
    @StateObject private var model = StreamModel()
    @State private var panelOpen = false
    @State private var dragY: CGFloat = 0
    @State private var setupVisible = false
    @State private var ipInput = ""
    @State private var panelDragY: CGFloat = 0
    @State private var keyboardOn = false
    @State private var kbHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            // 键盘弹出时画面区收缩到键盘上方，画面/触控都按这块区域算坐标
            let usableH = max(120, geo.size.height - (keyboardOn ? kbHeight : 0))
            let usableSize = CGSize(width: geo.size.width, height: usableH)
            let vRect = videoRect(for: usableSize, video: model.player.videoSize,
                                  zoom: model.zoom, offset: model.zoomOffset)

            ZStack {
                Color.black

                VideoSurface(player: model.player)
                    .frame(width: vRect.width, height: vRect.height)
                    .position(x: vRect.midX, y: vRect.midY)
                TouchOverlay(model: model) {
                    withAnimation(.easeOut(duration: 0.22)) { panelOpen.toggle() }
                }
                .frame(width: usableSize.width, height: usableSize.height)
                .position(x: usableSize.width / 2, y: usableSize.height / 2)

                if model.mode == .game {
                    GamePad(model: model)
                }

                if model.mode == .trackpad {
                    CursorLayer(cursor: model.cursor, rect: vRect)
                }

                if !model.hasVideo {
                    connectingPlaceholder
                }

                VStack(spacing: 0) {
                    hotZone
                    Spacer(minLength: 0)
                }

                // 工具栏展开时，点画面任意位置直接收起（这一下不往电脑发点击）
                if panelOpen {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            closePanel()
                        }
                }

                if panelOpen {
                    VStack(spacing: 0) {
                        controlPanel
                            .offset(y: panelDragY)
                            .gesture(
                                DragGesture(minimumDistance: 6)
                                    .onChanged { v in
                                        if v.translation.height < 0 {
                                            panelDragY = max(v.translation.height, -120)
                                        }
                                    }
                                    .onEnded { v in
                                        if v.translation.height < -28 {
                                            closePanel()
                                        } else {
                                            withAnimation(.easeOut(duration: 0.18)) { panelDragY = 0 }
                                        }
                                    }
                            )
                        Spacer(minLength: 0)
                    }
                }

                if setupVisible {
                    setupCard
                        .offset(y: kbHeight > 0 ? -180 : 0)
                }

                // 隐藏的输入框：点了"键盘"就让它成为第一响应者，叫出 iPad 自己的键盘
                HiddenKeyboard(active: $keyboardOn,
                               onText: { text in
                                   if text == "\n" { model.keyTap(vk: 0x0D) }
                                   else { model.sendText(text) }
                               },
                               onDelete: { model.keyTap(vk: 0x08) })
                    .frame(width: 1, height: 1)
                    .opacity(0.02)
                    .allowsHitTesting(false)

                // 键盘右上角的关闭按钮：只有点它才会收起键盘
                if keyboardOn && kbHeight > 0 {
                    Button {
                        keyboardOn = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.black.opacity(0.62))
                            .clipShape(Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 1))
                    }
                    .position(x: usableSize.width - 32,
                              y: max(46, usableSize.height - 26))
                    .zIndex(3)
                }

                if model.zoom > 1.02 {
                    Text(String(format: "×%.1f", model.zoom))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Capsule())
                        .position(x: 46, y: max(56, usableSize.height - 34))
                        .allowsHitTesting(false)
                        .zIndex(2)
                }

                statusBadge
            }
            .ignoresSafeArea()
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        // 外层固定拿整屏尺寸（键盘不改变 geo.size），画面实际可视区由 usableH 手动收缩到键盘上方
        .ignoresSafeArea(.keyboard)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let screenH = UIScreen.main.bounds.height
            kbHeight = end.minY >= screenH - 1 ? 0 : end.height
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            kbHeight = 0
        }
        .onChange(of: panelOpen) { newValue in
            // 工具栏自动隐藏：展开后 20 秒没人动就收起来（键盘开着时不动它）
            guard newValue else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                if panelOpen && !keyboardOn { closePanel() }
            }
        }
        .onAppear {
            guard !model.connected, !model.hasVideo else { return }
            ipInput = model.hostIP
            if !model.autoConnectIfPossible() {
                withAnimation(.easeOut(duration: 0.2)) { setupVisible = true }
            }
        }
    }

    /// 首帧到达之前的占位：深色底 + 转圈 + 状态文字，替代黑屏
    private var connectingPlaceholder: some View {
        VStack(spacing: 16) {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white.opacity(0.8))
                .scaleEffect(1.2)
            Text(model.message)
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(.white.opacity(0.62))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(colors: [Color(white: 0.09), Color(white: 0.05)],
                           startPoint: .top, endPoint: .bottom)
        )
        .allowsHitTesting(false)
    }

    private func closePanel() {
        withAnimation(.easeOut(duration: 0.2)) {
            panelOpen = false
            panelDragY = 0
        }
    }

    // 顶部手势热区：下移到系统通知中心识别带之外，并在顶部显示一条细提示条
    private var hotZone: some View {
        ZStack(alignment: .top) {
            Color.white.opacity(0.001)
            if !panelOpen {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 56, height: 4)
                    .padding(.top, 6)
            }
        }
        .frame(height: 46)
        .padding(.top, 26)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { v in
                    if v.translation.height > 0 {
                        dragY = min(v.translation.height, 96)
                    }
                }
                .onEnded { v in
                    withAnimation(.easeOut(duration: 0.22)) {
                        panelOpen = v.translation.height > 26
                        dragY = 0
                    }
                }
        )
    }

    private var controlPanel: some View {
        VStack(spacing: 14) {
            HStack {
                Text("ScreenBridge")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                Spacer()
                if model.connected {
                    Text(String(format: "%.0f fps", model.fps))
                        .font(.system(size: 12))
                        .foregroundColor(.green.opacity(0.9))
                }
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { panelOpen = false }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))
                }
            }

            Picker("", selection: $model.mode) {
                ForEach(InputMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 10) {
                panelButton(icon: "bolt.slash", title: "断开", active: false) {
                    model.disconnect()
                    keyboardOn = false
                    closePanel()
                }
                panelButton(icon: "keyboard", title: "键盘", active: keyboardOn) {
                    keyboardOn.toggle()
                }
                panelButton(icon: "rectangle.on.rectangle", title: "回桌面", active: false) {
                    model.showDesktop()
                    keyboardOn = false
                    closePanel()
                }
                panelButton(icon: "gear", title: "设置", active: false) {
                    ipInput = model.hostIP
                    keyboardOn = false
                    withAnimation { setupVisible = true }
                    closePanel()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.top, 6)
        .padding(.horizontal, 40)
    }

    private func panelButton(icon: String, title: String, active: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                Text(title)
                    .font(.system(size: 11))
            }
            .foregroundColor(active ? .white : .white.opacity(0.86))
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(active ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
    }

    private var setupCard: some View {
        VStack(spacing: 18) {
            ZStack {
                Text("连接电脑")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.white)
                HStack {
                    Spacer()
                    Button {
                        keyboardOn = false
                        withAnimation { setupVisible = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .padding(.top, -4)
                }
            }

            TextField("电脑局域网 IP，如 192.168.1.20", text: $ipInput)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(Color.white.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .foregroundColor(.white)

            Button {
                model.connect(ip: ipInput)
                withAnimation { setupVisible = false }
            } label: {
                Text("连接")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            Text(model.message)
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.6))
        }
        .padding(24)
        .frame(width: 380)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var statusBadge: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if !model.connected {
                    Text(model.message)
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.45))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .padding(18)
                }
            }
        }
        .allowsHitTesting(false)
    }
}
