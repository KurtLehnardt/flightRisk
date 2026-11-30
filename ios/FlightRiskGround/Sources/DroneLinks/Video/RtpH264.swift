import Foundation

/// One NAL unit rebuilt from RTP packets. `nal` has no start code.
public struct RtpNal: Equatable {
    public let nal: Data
    /// The RTP timestamp (90 kHz clock) shared by every packet of the NAL unit.
    public let timestamp: UInt32
    /// True when the packet that completed the NAL unit carried the marker bit, the end of an access unit.
    public let auEnd: Bool

    public init(nal: Data, timestamp: UInt32, auEnd: Bool) {
        self.nal = nal
        self.timestamp = timestamp
        self.auEnd = auEnd
    }
}

/// Counts of packets the depacketizer dropped, pinned by rtp_vectors.json.
public struct RtpDropCounters: Equatable {
    /// STAP-A packets (aggregation is not supported).
    public var stapADropped = 0
    /// FU-A packets that ended up in no output NAL unit.
    public var fuADropped = 0
    /// Packets of NAL types 0, 25, 26, 27, 29, 30 and 31.
    public var unsupportedDropped = 0
    /// Datagrams that are not valid RTP.
    public var invalidDropped = 0

    public init() {}
}

/// RFC 6184 depacketizer for H.264 over RTP. It handles single NAL unit packets and FU-A fragments. It
/// ignores the RTP payload type, skips CSRCs, a header extension and padding, and never throws. Not
/// thread safe: feed it from one queue.
public struct RtpH264Depacketizer {
    public private(set) var counters = RtpDropCounters()

    private var fuBuffer = Data()
    private var fuFragments = 0
    private var fuTimestamp: UInt32 = 0
    private var fuNextSequence: UInt16 = 0

    public init() {}

    /// Feeds one UDP datagram. Returns the NAL unit it completed, if any.
    public mutating func push(_ datagram: Data) -> RtpNal? {
        let bytes = [UInt8](datagram)
        guard let packet = Self.parse(bytes) else {
            counters.invalidDropped += 1
            return nil
        }
        let payload = packet.payload
        let nalType = payload[0] & 0x1F

        if nalType == 28 {
            return pushFragment(packet)
        }

        // Any other packet inside a fragmented NAL unit abandons the unfinished NAL unit.
        abandonFragments()

        switch nalType {
        case 1...23:
            return RtpNal(nal: Data(payload), timestamp: packet.timestamp, auEnd: packet.marker)
        case 24:
            counters.stapADropped += 1
        default:
            counters.unsupportedDropped += 1
        }
        return nil
    }

    private mutating func pushFragment(_ packet: Packet) -> RtpNal? {
        let payload = packet.payload
        guard payload.count >= 2 else {
            counters.invalidDropped += 1
            return nil
        }
        let indicator = payload[0]
        let header = payload[1]
        let isStart = header & 0x80 != 0
        let isEnd = header & 0x40 != 0
        let body = payload[2...]

        if isStart {
            abandonFragments()
            if isEnd {
                // A start and an end in one packet is a complete NAL unit.
                return RtpNal(
                    nal: Data([(indicator & 0xE0) | (header & 0x1F)]) + body,
                    timestamp: packet.timestamp, auEnd: packet.marker)
            }
            fuBuffer = Data([(indicator & 0xE0) | (header & 0x1F)]) + body
            fuFragments = 1
            fuTimestamp = packet.timestamp
            fuNextSequence = packet.sequence &+ 1
            return nil
        }

        guard fuFragments > 0 else {
            counters.fuADropped += 1
            return nil
        }
        if packet.sequence != fuNextSequence || packet.timestamp != fuTimestamp {
            counters.fuADropped += fuFragments + 1
            resetFragments()
            return nil
        }
        fuBuffer.append(contentsOf: body)
        fuFragments += 1
        fuNextSequence = packet.sequence &+ 1
        if isEnd {
            let nal = RtpNal(nal: fuBuffer, timestamp: fuTimestamp, auEnd: packet.marker)
            resetFragments()
            return nal
        }
        return nil
    }

    private mutating func abandonFragments() {
        counters.fuADropped += fuFragments
        resetFragments()
    }

    private mutating func resetFragments() {
        fuBuffer = Data()
        fuFragments = 0
    }

    private struct Packet {
        let marker: Bool
        let sequence: UInt16
        let timestamp: UInt32
        let payload: [UInt8]
    }

    private static func parse(_ b: [UInt8]) -> Packet? {
        guard b.count >= 12, b[0] >> 6 == 2 else { return nil }
        let hasPadding = b[0] & 0x20 != 0
        let hasExtension = b[0] & 0x10 != 0
        var offset = 12 + Int(b[0] & 0x0F) * 4
        if hasExtension {
            guard b.count >= offset + 4 else { return nil }
            offset += 4 + (Int(b[offset + 2]) << 8 | Int(b[offset + 3])) * 4
        }
        var end = b.count
        if hasPadding {
            let pad = Int(b[b.count - 1])
            guard pad > 0 else { return nil }
            end -= pad
        }
        guard offset < end else { return nil }
        return Packet(
            marker: b[1] & 0x80 != 0,
            sequence: UInt16(b[2]) << 8 | UInt16(b[3]),
            timestamp: UInt32(b[4]) << 24 | UInt32(b[5]) << 16 | UInt32(b[6]) << 8 | UInt32(b[7]),
            payload: Array(b[offset..<end]))
    }
}
