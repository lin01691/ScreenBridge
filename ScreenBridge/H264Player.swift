// H.264 解码播放：Annex-B 转 AVCC，交给 AVSampleBufferDisplayLayer 硬解
import AVFoundation
import VideoToolbox
import CoreMedia

final class H264Player {
    let displayLayer = AVSampleBufferDisplayLayer()

    private var format: CMVideoFormatDescription?
    private var pts: Int64 = 0
    private(set) var videoSize: CGSize = .zero

    init() {
        displayLayer.videoGravity = .resizeAspect
    }

    func configure(width: Int, height: Int, spspps: [UInt8]) {
        var sps: [UInt8] = []
        var pps: [UInt8] = []

        var i = 0
        let bytes = spspps
        while i + 3 < bytes.count {
            if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                let type = bytes[i + 3] & 0x1F
                var j = i + 3
                while j + 3 < bytes.count && !(bytes[j] == 0 && bytes[j + 1] == 0 && bytes[j + 2] == 1) {
                    j += 1
                }
                let nal = Array(bytes[(i + 3)..<j])
                if type == 7 { sps = nal }
                if type == 8 { pps = nal }
                i = j
            } else {
                i += 1
            }
        }
        guard !sps.isEmpty, !pps.isEmpty else { return }

        var desc: CMVideoFormatDescription?
        sps.withUnsafeBufferPointer { sp in
            pps.withUnsafeBufferPointer { pp in
                var pointers: [UnsafePointer<UInt8>] = [sp.baseAddress!, pp.baseAddress!]
                var sizes: [Int] = [sps.count, pps.count]
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc)
            }
        }
        format = desc
        videoSize = CGSize(width: width, height: height)
        displayLayer.flush()
    }

    func push(annexB: Data, keyFrame: Bool) {
        guard let format else { return }

        var avcc = Data()
        avcc.reserveCapacity(annexB.count)
        let bytes = [UInt8](annexB)

        var i = 0
        while i + 4 < bytes.count {
            if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                var j = i + 3
                while j + 3 < bytes.count {
                    if bytes[j] == 0 && bytes[j + 1] == 0 {
                        if bytes[j + 2] == 1 { break }
                        if bytes[j + 2] == 0 && bytes[j + 3] == 1 { break }
                    }
                    j += 1
                }
                let end = min(j, bytes.count)
                let type = bytes[i + 3] & 0x1F
                if type != 7 && type != 8 {
                    let body = bytes[(i + 3)..<end]
                    var len = UInt32(body.count).bigEndian
                    withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
                    avcc.append(contentsOf: body)
                }
                i = end
            } else {
                i += 1
            }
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

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }
}
