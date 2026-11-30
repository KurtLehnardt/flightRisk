import Foundation

/// Reassembles H.264 NAL units from the raw Annex B byte stream that a Tello sends on UDP port 11111.
/// One NAL unit can span several datagrams, and a start code (00 00 00 01) can itself be split across two.
/// It matches the Kotlin `NalAssembler`.
///
/// Bytes before the first start code are a partial NAL unit and are dropped. A NAL unit is emitted, with its
/// start code, only once the next start code shows that it is complete. Not thread safe: feed it from one
/// receive loop.
public struct NalAssembler {
    public static let defaultMaxBytes = 512 * 1024
    private static let startCode: [UInt8] = [0, 0, 0, 1]

    private let maxBytes: Int
    private var buffer: [UInt8] = []
    private var scanFrom = 0
    private var starts: [Int] = []

    /// How many times the accumulator grew past `maxBytes` and was reset.
    public private(set) var overflowResets = 0

    public init(maxBytes: Int = NalAssembler.defaultMaxBytes) {
        self.maxBytes = maxBytes
        buffer.reserveCapacity(8 * 1024)
    }

    /// Feeds the bytes and returns the NAL units they complete, each with its start code.
    public mutating func push(_ data: Data) -> [Data] {
        push([UInt8](data))
    }

    /// Feeds the bytes and returns the NAL units they complete, each with its start code.
    public mutating func push(_ bytes: [UInt8]) -> [Data] {
        if buffer.count > maxBytes { reset(overflow: true) }
        buffer.append(contentsOf: bytes)
        scan()
        if starts.isEmpty { return [] }

        var out: [Data] = []
        out.reserveCapacity(starts.count - 1)
        for i in 0..<(starts.count - 1) {
            out.append(Data(buffer[starts[i]..<starts[i + 1]]))
        }
        // Keep the last, possibly incomplete, NAL unit; it starts at index 0 afterwards.
        let last = starts[starts.count - 1]
        buffer.removeSubrange(0..<last)
        starts = [0]
        scanFrom = Self.startCode.count
        return out
    }

    /// Drops everything buffered.
    public mutating func reset() { reset(overflow: false) }

    private mutating func reset(overflow: Bool) {
        if overflow { overflowResets += 1 }
        buffer.removeAll(keepingCapacity: true)
        scanFrom = 0
        starts.removeAll()
    }

    private mutating func scan() {
        let size = buffer.count
        var i = scanFrom
        while i <= size - Self.startCode.count {
            if buffer[i] == 0, buffer[i + 1] == 0, buffer[i + 2] == 0, buffer[i + 3] == 1 {
                starts.append(i)
                i += Self.startCode.count
            } else {
                i += 1
            }
        }
        // A start code may begin in the last three bytes and finish in the next datagram.
        scanFrom = max(0, max(i, size - (Self.startCode.count - 1)))
    }
}
