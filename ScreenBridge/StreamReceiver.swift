// UDP 接收：解析协议包、重组视频帧、发送输入事件
import Foundation
import Darwin

protocol StreamReceiverDelegate: AnyObject {
    func receiver(_ r: StreamReceiver, didReceiveConfig width: Int, height: Int, spspps: [UInt8])
    func receiver(_ r: StreamReceiver, didReceiveFrame annexB: Data, keyFrame: Bool)
}

final class StreamReceiver {
    weak var delegate: StreamReceiverDelegate?

    private var fd: Int32 = -1
    private let rxQueue = DispatchQueue(label: "sb.udp.rx", qos: .userInteractive)
    private var running = false

    private var peerHost = ""
    private var peerPort: UInt16 = 9800

    // 分片重组状态
    private var curFrameId: UInt32 = 0
    private var curChunks: [UInt16: Data] = [:]
    private var curCount: UInt16 = 0
    private var curKey = false

    static let headerSize = 8
    static let frameHeaderSize = 14

    func configure(host: String, port: UInt16) {
        peerHost = host
        peerPort = port
    }

    func start(port: UInt16 = 9800) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw NSError(domain: "sb", code: 1) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(port)
        addr.sin_addr.s_addr = INADDR_ANY

        let bindResult = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw NSError(domain: "sb", code: 2) }

        var bufSize: Int32 = 4 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        running = true
        rxQueue.async { [weak self] in self?.loop() }
    }

    func stop() {
        running = false
        if fd >= 0 { close(fd); fd = -1 }
    }

    // MARK: - 收包

    private func loop() {
        var buffer = [UInt8](repeating: 0, count: 2048)

        while running {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                recvfrom(fd, raw.baseAddress, raw.count, 0, nil, nil)
            }
            guard n > StreamReceiver.headerSize else { continue }
            handlePacket(buffer, length: n)
        }
    }

    private func handlePacket(_ buf: [UInt8], length: Int) {
        let magic = UInt16(buf[0]) | (UInt16(buf[1]) << 8)
        guard magic == 0x5342 else { return }
        let type = buf[3]

        switch type {
        case 1:  // VideoConfig
            let off = StreamReceiver.headerSize
            guard length >= off + 8 else { return }
            let w = Int(UInt16(buf[off]) | (UInt16(buf[off + 1]) << 8))
            let h = Int(UInt16(buf[off + 2]) | (UInt16(buf[off + 3]) << 8))
            let spsLen = Int(buf[off + 5])
            let ppsLen = Int(buf[off + 6])
            let start = off + 8
            guard length >= start + spsLen + ppsLen else { return }
            let spsPps = Array(buf[start..<(start + spsLen + ppsLen)])
            delegate?.receiver(self, didReceiveConfig: w, height: h, spspps: spsPps)

        case 2:  // VideoFrame
            let off = StreamReceiver.headerSize
            guard length >= off + StreamReceiver.frameHeaderSize else { return }
            let frameId = UInt32(buf[off]) | (UInt32(buf[off + 1]) << 8)
                | (UInt32(buf[off + 2]) << 16) | (UInt32(buf[off + 3]) << 24)
            let pktIndex = UInt16(buf[off + 4]) | (UInt16(buf[off + 5]) << 8)
            let pktCount = UInt16(buf[off + 6]) | (UInt16(buf[off + 7]) << 8)
            let key = buf[off + 8] != 0
            let dataStart = off + StreamReceiver.frameHeaderSize
            let payload = Data(buf[dataStart..<length])

            if frameId != curFrameId || pktIndex == 0 {
                curFrameId = frameId
                curChunks.removeAll(keepingCapacity: true)
                curCount = pktCount
                curKey = key
            }
            curChunks[pktIndex] = payload

            if curChunks.count == Int(curCount) {
                var full = Data()
                full.reserveCapacity(Int(curCount) * 1400)
                for i in 0..<curCount {
                    if let c = curChunks[i] { full.append(c) } else { return }
                }
                let k = curKey
                curChunks.removeAll(keepingCapacity: true)
                delegate?.receiver(self, didReceiveFrame: full, keyFrame: k)
            }

        default:
            break
        }
    }

    // MARK: - 发送输入

    func sendInput(type: UInt8, action: UInt8, pointerId: UInt16,
                   x: Float, y: Float, pressure: Float = 0,
                   tiltX: Float = 0, tiltY: Float = 0,
                   buttons: UInt32 = 0, vk: UInt32 = 0) {
        guard fd >= 0, !peerHost.isEmpty else { return }

        var pkt = Data([0x42, 0x53, 0x01, 0x03, 0x00, 0x00, 0x00, 0x00])  // magic/ver/type/seq
        pkt.reserveCapacity(8 + 25)

        func append<T: BinaryInteger>(_ v: T) { withUnsafeBytes(of: v) { pkt.append(contentsOf: $0) } }
        func appendF(_ v: Float) { withUnsafeBytes(of: v) { pkt.append(contentsOf: $0) } }

        pkt.append(type)
        pkt.append(action)
        append(UInt16(pointerId))
        appendF(x)
        appendF(y)
        appendF(pressure)
        appendF(tiltX)
        appendF(tiltY)
        append(UInt32(buttons))
        append(UInt32(vk))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(peerPort)
        addr.sin_addr.s_addr = inet_addr(peerHost)

        _ = pkt.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// iPad 软键盘打的字：以 type=5 文本包发到电脑端，由电脑端按 Unicode 直接敲进编辑框
    func sendText(_ text: String) {
        guard fd >= 0, !peerHost.isEmpty, !text.isEmpty else { return }
        guard let data = text.data(using: .utf8) else { return }

        var pkt = Data([0x42, 0x53, 0x01, 0x05, 0x00, 0x00, 0x00, 0x00])
        pkt.append(data)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(peerPort)
        addr.sin_addr.s_addr = inet_addr(peerHost)

        _ = pkt.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// 连接握手：发一个空输入包，让电脑端记住本机地址
    func hello() {
        sendInput(type: 1, action: 3, pointerId: 0, x: 0, y: 0)
    }
}
