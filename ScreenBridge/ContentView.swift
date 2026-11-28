// 主界面：全屏视频 + 两种输入模式 + 顶部下滑面板
import SwiftUI
import AVFoundation
import UIKit

enum InputMode: String, CaseIterable, Identifiable {
    case touch = "触控"
    case trackpad = "鼠标"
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

    let player = H264Player()
    let receiver = StreamReceiver()

    private var frames = 0
    private var lastTick = Date()
    private var cfgWidth = 0
    private var cfgHeight = 0
    private var cfgBytes: [UInt8] = []

    init() {
        receiver.delegate = self
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func connect(ip: String) {
        let trimmed = ip.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        hostIP = trimmed
        receiver.configure(host: trimmed, port: 9800)
        do {
            try receiver.start(port: 9800)
            receiver.hello()
            message = "等待电脑推流…"
        } catch {
            message = "本地 9800 端口被占用"
        }
    }

    func disconnect() {
        receiver.stop()
        connected = false
        message = "已断开"
    }

    func pointer(_ action: PointerAction, at p: CGPoint, pen: Bool = false) {
        receiver.sendInput(type: pen ? 2 : 1, action: action.rawValue, pointerId: 0,
                           x: Float(p.x), y: Float(p.y))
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
            self.player.configure(width: width, height: height, spspps: spspps)
            self.connected = true
            self.message = "已连接 \(width)×\(height)"
        }
    }

    func receiver(_ r: StreamReceiver, didReceiveFrame annexB: Data, keyFrame: Bool) {
        DispatchQueue.main.async {
            self.player.push(annexB: annexB, keyFrame: keyFrame)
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

func videoRect(for size: CGSize, video: CGSize) -> CGRect {
    guard video.width > 0, video.height > 0 else { return CGRect(origin: .zero, size: size) }
    return AVMakeRect(aspectRatio: video, insideRect: CGRect(origin: .zero, size: size))
}

final class TouchCatcher: UIView {
    weak var model: StreamModel?

    private var lastPoint = CGPoint.zero
    private var startTime: TimeInterval = 0
    private var traveled: CGFloat = 0
    private var scrollRefY: CGFloat = 0
    private var scrolling = false
    private var dragging = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError() }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        let all = event?.allTouches ?? touches

        if all.count >= 2 {
            scrolling = true
            scrollRefY = touches.first?.location(in: self).y ?? 0
            return
        }

        let p = touches.first!.location(in: self)
        lastPoint = p
        startTime = CACurrentMediaTime()
        traveled = 0
        dragging = false

        if model.mode == .touch {
            let n = normalize(p)
            model.cursor = n
            model.pointer(.down, at: n)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }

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
        case .touch:
            let n = normalize(p)
            model.cursor = n
            model.pointer(.move, at: n)

        case .trackpad:
            let r = videoArea
            let gain: CGFloat = 1.8
            var c = model.cursor
            c.x += d.x / max(r.width, 1) * gain
            c.y += d.y / max(r.height, 1) * gain
            c.x = min(max(c.x, 0.002), 0.998)
            c.y = min(max(c.y, 0.002), 0.998)
            model.cursor = c
            model.pointer(.move, at: c)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        let remaining = (event?.allTouches ?? touches).filter { $0.phase != .ended && $0.phase != .cancelled }
        if scrolling {
            if remaining.isEmpty { scrolling = false }
            return
        }

        switch model.mode {
        case .touch:
            model.pointer(.up, at: model.cursor)

        case .trackpad:
            let dt = CACurrentMediaTime() - startTime
            if traveled < 8 && dt < 0.35 {
                model.pointer(.down, at: model.cursor)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                    model.pointer(.up, at: model.cursor)
                }
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        model?.pointer(.cancel, at: model?.cursor ?? .zero)
        scrolling = false
    }

    private var videoArea: CGRect {
        guard let model else { return bounds }
        return videoRect(for: bounds.size, video: model.player.videoSize)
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

    func makeUIView(context: Context) -> TouchCatcher {
        let v = TouchCatcher()
        v.model = model
        return v
    }

    func updateUIView(_ uiView: TouchCatcher, context: Context) {
        uiView.model = model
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
                .fill(Color.white.opacity(0.16))
                .frame(width: 26, height: 26)
            Circle()
                .stroke(Color.white.opacity(0.92), lineWidth: 1.6)
                .frame(width: 26, height: 26)
            Circle()
                .fill(Color.white)
                .frame(width: 4, height: 4)
        }
        .position(x: x, y: y)
        .allowsHitTesting(false)
    }
}

// MARK: - 主界面

struct ContentView: View {
    @StateObject private var model = StreamModel()
    @State private var panelOpen = false
    @State private var dragY: CGFloat = 0
    @State private var setupVisible = true
    @State private var ipInput = ""

    var body: some View {
        GeometryReader { geo in
            let vRect = videoRect(for: geo.size, video: model.player.videoSize)

            ZStack {
                Color.black

                VideoSurface(player: model.player)
                TouchOverlay(model: model)

                if model.mode == .trackpad {
                    CursorLayer(cursor: model.cursor, rect: vRect)
                }

                VStack(spacing: 0) {
                    hotZone
                    Spacer(minLength: 0)
                }

                if panelOpen {
                    VStack(spacing: 0) {
                        controlPanel
                            .offset(y: dragY)
                        Spacer(minLength: 0)
                    }
                }

                if setupVisible {
                    setupCard
                }

                statusBadge
            }
            .ignoresSafeArea()
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    // 顶部手势热区：避开系统通知中心识别带
    private var hotZone: some View {
        Color.white.opacity(0.001)
            .frame(height: 24)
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
                panelButton(icon: "bolt.slash", title: "断开") {
                    model.disconnect()
                    withAnimation { panelOpen = false }
                }
                panelButton(icon: "keyboard", title: "键盘") {}
                panelButton(icon: "wand.and.stars", title: "画质") {}
                panelButton(icon: "gear", title: "设置") {
                    withAnimation { setupVisible = true }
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

    private func panelButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                Text(title)
                    .font(.system(size: 11))
            }
            .foregroundColor(.white.opacity(0.86))
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
    }

    private var setupCard: some View {
        VStack(spacing: 18) {
            Text("连接电脑")
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.white)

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
