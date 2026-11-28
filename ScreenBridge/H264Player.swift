// H.264 解码播放：Annex-B 转 AVCC，交给 AVSampleBufferDisplayLayer 硬解
import AVFoundation
import VideoToolbox
import CoreMedia
import CoreFoundation

final class H264Player {
    /// 真正挂到屏幕上的那一层（由 VideoSurface 在创建视图时注入）
    private(set) var displayLayer = AVSampleBufferDisplayLayer()

    private var format: CMVideoFormatDescription?
    private var pts: Int64 = 0
    private(set) var videoSize: CGSize = .zero

    init() {
        displayLayer.videoGravity = .resizeAspect
    }

    /// 视图层创建后调用：把解码输出接到界面上的真实图层
    func attach(layer: AVSampleBufferDisplayLayer) {
        layer.videoGravity = .resizeAspect
        layer.flush()
        displayLayer = layer
        if format != nil {
            layer.flush()
        }
    }

    /// 按 00 00 01 / 00 00 00 01 起始码切分出每个 NAL 的位置与起始码长度
    private static func scanNALs(_ bytes: [UInt8]) -> ([Int], [Int]) {
        var starts: [Int] = []
        var scLens: [Int] = []
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                starts.append(i)
                scLens.append(3)
                i += 3
            } else if i + 4 <= bytes.count && bytes[i] == 0 && bytes[i + 1] == 0
                        && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                starts.append(i)
                scLens.append(4)
                i += 4
            } else {
                i += 1
            }
        }
        return (starts, scLens)
    }

    func configure(width: Int, height: Int, spspps: [UInt8]) {
        var sps: [UInt8] = []
        var pps: [UInt8] = []

        let (starts, scLens) = H264Player.scanNALs(spspps)
        for (idx, start) in starts.enumerated() {
            let begin = start + scLens[idx]
            let end = idx + 1 < starts.count ? starts[idx + 1] : spspps.count
            guard end > begin else { continue }
            let nal = Array(spspps[begin..<end])
            guard let head = nal.first else { continue }
            switch head & 0x1F {
            case 7: sps = nal
            case 8: pps = nal
            default: break
            }
        }
        guard !sps.isEmpty, !pps.isEmpty else { return }

        var desc: CMVideoFormatDescription?
        sps.withUnsafeBufferPointer { sp in
            pps.withUnsafeBufferPointer { pp in
                var pointers: [UnsafePointer<UInt8>] = [sp.baseAddress!, pp.baseAddress!]
                var sizes: [Int] = [sps.count, pps.count]
                let st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc)
                if st != noErr {
                    print("ScreenBridge: 创建 H.264 格式描述失败 \(st)")
                }
            }
        }
        format = desc
        videoSize = CGSize(width: width, height: height)
        displayLayer.flush()
    }

    /// 解码层卡住时清空重来，等下一个 I 帧恢复
    func resync() {
        displayLayer.flush()
        pts = 0
    }

    func push(annexB: Data, keyFrame: Bool) {
        guard let format else { return }

        let bytes = [UInt8](annexB)
        let (starts, scLens) = H264Player.scanNALs(bytes)
        guard !starts.isEmpty else { return }

        var avcc = Data()
        avcc.reserveCapacity(bytes.count)
        for (idx, start) in starts.enumerated() {
            let begin = start + scLens[idx]
            let end = idx + 1 < starts.count ? starts[idx + 1] : bytes.count
            guard end > begin else { continue }
            let head = bytes[begin] & 0x1F
            if head == 7 || head == 8 { continue }   // SPS/PPS 已在 format 里
            var len = UInt32(end - begin).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(contentsOf: bytes[begin..<end])
        }
        guard !avcc.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let bs = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard bs == noErr, let blockBuffer else { return }

        avcc.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: blockBuffer,
                offsetIntoDestination: 0, dataLength: avcc.count)
        }

        pts += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: pts, timescale: 60),
            decodeTimeStamp: .invalid)

        var sampleBuffer: CMSampleBuffer?
        let ss = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer)
        guard ss == noErr, let sampleBuffer else { return }

        // 低延迟关键：要求立刻上屏，不要让显示层按 PTS 排队等待
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
            pts = 0
        }
        displayLayer.enqueue(sampleBuffer)
    }
}
