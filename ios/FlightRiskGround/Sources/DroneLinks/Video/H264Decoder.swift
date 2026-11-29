import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// A decoded picture. The pixel format is 32-bit BGRA.
public struct DecodedFrame {
    public let pixelBuffer: CVPixelBuffer
    public let width: Int
    public let height: Int
    /// Decode order, starting at 0.
    public let index: Int
}

public enum H264DecoderError: Error, Equatable {
    case formatDescription(OSStatus)
    case session(OSStatus)
    case decode(OSStatus)
}

/// Decodes H.264 NAL units (no start codes) with VideoToolbox. Feed it SPS, PPS and slices in order. Frames
/// before the first IDR picture are skipped. A changed SPS or PPS starts a new session. Not thread safe: use
/// one queue, and call `flush()` before reading the last frames.
public final class H264Decoder {
    /// Called from a VideoToolbox thread, at the latest by the time `flush()` returns. Guard shared state.
    public var onFrame: ((DecodedFrame) -> Void)?
    public private(set) var framesDecoded = 0
    public private(set) var errors = 0

    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sawIdr = false

    public init() {}

    deinit { invalidate() }

    /// Feeds one NAL unit. Throws only for a failed session setup or decode; the caller may keep feeding.
    public func decode(nal: Data, timestamp: UInt32 = 0) throws {
        guard let first = nal.first else { return }
        switch first & 0x1F {
        case 7:
            if sps != nal { sps = nal; invalidate() }
        case 8:
            if pps != nal { pps = nal; invalidate() }
        case 5:
            sawIdr = true
            try decodeSlice(nal, timestamp: timestamp)
        case 1:
            if sawIdr { try decodeSlice(nal, timestamp: timestamp) }
        default:
            break
        }
    }

    /// Waits for every frame still in flight.
    public func flush() {
        if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
    }

    private func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        sawIdr = false
    }

    private func makeSession() throws {
        guard let sps, let pps else { return }
        var format: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                let pointers = [
                    spsRaw.bindMemory(to: UInt8.self).baseAddress!,
                    ppsRaw.bindMemory(to: UInt8.self).baseAddress!,
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else { throw H264DecoderError.formatDescription(status) }

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        var created: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &created)
        guard sessionStatus == noErr, let created else { throw H264DecoderError.session(sessionStatus) }
        formatDescription = format
        session = created
    }

    private func decodeSlice(_ nal: Data, timestamp: UInt32) throws {
        if session == nil { try makeSession() }
        guard let session, let formatDescription else { return }

        // AVCC framing: a four byte big-endian length in place of the start code.
        var avcc = Data(capacity: nal.count + 4)
        var length = UInt32(nal.count).bigEndian
        withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
        avcc.append(nal)

        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        guard blockStatus == kCMBlockBufferNoErr, let block else {
            errors += 1
            throw H264DecoderError.decode(blockStatus)
        }
        let copyStatus = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            errors += 1
            throw H264DecoderError.decode(copyStatus)
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(timestamp), timescale: 90_000),
            decodeTimeStamp: .invalid)
        var sampleSize = avcc.count
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample)
        guard sampleStatus == noErr, let sample else {
            errors += 1
            throw H264DecoderError.decode(sampleStatus)
        }

        let index = framesDecoded
        framesDecoded += 1
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            guard status == noErr, let imageBuffer else {
                self.errors += 1
                return
            }
            self.onFrame?(DecodedFrame(
                pixelBuffer: imageBuffer, width: CVPixelBufferGetWidth(imageBuffer),
                height: CVPixelBufferGetHeight(imageBuffer), index: index))
        }
        if status != noErr {
            errors += 1
            throw H264DecoderError.decode(status)
        }
    }
}
