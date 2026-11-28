import Foundation

// MAVLinkLite: a table-driven MAVLink 2 codec for the 20 message subset in MAVLinkLayouts.swift.
// It frames, checksums, truncates and parses unsigned MAVLink 2 frames only. MAVLink 1 frames,
// signed frames, frames with unknown incompat flags and unknown message ids are skipped.

/// The wire type of one message field.
public enum MAVLinkFieldKind: Sendable {
    case u8, i8, u16, i16, u32, i32, u64, f32, char

    var size: Int {
        switch self {
        case .u8, .i8, .char: return 1
        case .u16, .i16: return 2
        case .u32, .i32, .f32: return 4
        case .u64: return 8
        }
    }
}

/// One field of a message layout. `count` is 0 for a scalar and the array length otherwise.
public struct MAVLinkField: Sendable {
    public let name: String
    public let kind: MAVLinkFieldKind
    public let count: Int
    public let offset: Int
    public let isExtension: Bool

    init(_ name: String, _ kind: MAVLinkFieldKind, count: Int, offset: Int, extension isExtension: Bool) {
        self.name = name
        self.kind = kind
        self.count = count
        self.offset = offset
        self.isExtension = isExtension
    }
}

/// The wire layout of one message: id, CRC_EXTRA and fields in wire order.
public struct MAVLinkLayout: Sendable {
    public let name: String
    public let id: UInt32
    public let crcExtra: UInt8
    /// Payload length without extension fields.
    public let minLength: Int
    /// Payload length with every extension field.
    public let maxLength: Int
    public let fields: [MAVLinkField]
}

/// A decoded or to-be-encoded field value. Floats keep their exact bits, so NaN payloads survive.
public enum MAVLinkValue: Equatable, Sendable {
    case int(Int64)
    case float(Float)
    case string(String)
    case ints([Int64])
    case floats([Float])

    public static func == (lhs: MAVLinkValue, rhs: MAVLinkValue) -> Bool {
        switch (lhs, rhs) {
        case let (.int(a), .int(b)): return a == b
        case let (.float(a), .float(b)): return a.bitPattern == b.bitPattern
        case let (.string(a), .string(b)): return a == b
        case let (.ints(a), .ints(b)): return a == b
        case let (.floats(a), .floats(b)): return a.map(\.bitPattern) == b.map(\.bitPattern)
        default: return false
        }
    }
}

/// One message of the subset by name, with its field values. Missing fields encode as zero.
public struct MAVLinkMessage: Equatable, Sendable {
    public let name: String
    public var fields: [String: MAVLinkValue]

    public init(_ name: String, _ fields: [String: MAVLinkValue] = [:]) {
        self.name = name
        self.fields = fields
    }

    public func int(_ field: String) -> Int64? {
        if case let .int(v)? = fields[field] { return v }
        return nil
    }

    public func float(_ field: String) -> Float? {
        if case let .float(v)? = fields[field] { return v }
        return nil
    }

    public func string(_ field: String) -> String? {
        if case let .string(v)? = fields[field] { return v }
        return nil
    }

    public func ints(_ field: String) -> [Int64]? {
        if case let .ints(v)? = fields[field] { return v }
        return nil
    }

    public func floats(_ field: String) -> [Float]? {
        if case let .floats(v)? = fields[field] { return v }
        return nil
    }

    /// The numeric value of a PARAM_VALUE message. ArduPilot casts the number into the float, so the
    /// float is the value. PX4 copies integer parameters into the float's bits ("byte-wise"), so for an
    /// integer parameter type the bits are the value. A real32 or real64 type is always the float.
    public func paramValueNumber(byteWise: Bool) -> Double? {
        guard name == "PARAM_VALUE", let raw = float("param_value") else { return nil }
        let type = int("param_type") ?? 9
        guard byteWise, (1...8).contains(type) else { return Double(raw) }
        switch type {
        case 1: return Double(UInt8(truncatingIfNeeded: raw.bitPattern))
        case 2: return Double(Int8(truncatingIfNeeded: raw.bitPattern))
        case 3: return Double(UInt16(truncatingIfNeeded: raw.bitPattern))
        case 4: return Double(Int16(truncatingIfNeeded: raw.bitPattern))
        case 5: return Double(raw.bitPattern)
        default: return Double(Int32(bitPattern: raw.bitPattern))
        }
    }
}

/// A message with its MAVLink 2 header identity.
public struct MAVLinkFrame: Equatable, Sendable {
    public let systemID: UInt8
    public let componentID: UInt8
    public let sequence: UInt8
    public let message: MAVLinkMessage

    public init(systemID: UInt8, componentID: UInt8, sequence: UInt8, message: MAVLinkMessage) {
        self.systemID = systemID
        self.componentID = componentID
        self.sequence = sequence
        self.message = message
    }
}

public enum MAVLinkCodec {
    public static let startByte: UInt8 = 0xFD
    static let headerLength = 10
    static let checksumLength = 2

    static let layoutsByID: [UInt32: MAVLinkLayout] = Dictionary(uniqueKeysWithValues: MAVLinkLayouts.all.map { ($0.id, $0) })
    static let layoutsByName: [String: MAVLinkLayout] = Dictionary(uniqueKeysWithValues: MAVLinkLayouts.all.map { ($0.name, $0) })

    /// The names of the supported messages.
    public static var supportedMessageNames: [String] { MAVLinkLayouts.all.map(\.name) }

    // MARK: CRC

    /// MCRF4XX (X.25) accumulate, as MAVLink defines it.
    static func accumulate(_ byte: UInt8, _ crc: UInt16) -> UInt16 {
        var tmp = byte ^ UInt8(truncatingIfNeeded: crc)
        tmp ^= tmp << 4
        let t = UInt16(tmp)
        return (crc >> 8) ^ (t << 8) ^ (t << 3) ^ (t >> 4)
    }

    /// The frame checksum over the header after the start byte, the payload and CRC_EXTRA.
    static func checksum(_ bytes: ArraySlice<UInt8>, crcExtra: UInt8) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for b in bytes { crc = accumulate(b, crc) }
        return accumulate(crcExtra, crc)
    }

    // MARK: Encoding

    /// Encodes one unsigned MAVLink 2 frame. Trailing zero payload bytes are truncated, never below one byte.
    /// Returns nil for a message that is not in the subset.
    public static func encode(_ message: MAVLinkMessage, systemID: UInt8, componentID: UInt8, sequence: UInt8) -> Data? {
        guard let layout = layoutsByName[message.name] else { return nil }
        var payload = [UInt8](repeating: 0, count: layout.maxLength)
        for field in layout.fields {
            guard let value = message.fields[field.name] else { continue }
            write(value, field, into: &payload)
        }
        var length = payload.count
        while length > 1 && payload[length - 1] == 0 { length -= 1 }
        payload.removeLast(payload.count - length)

        var frame: [UInt8] = [
            startByte, UInt8(length), 0, 0, sequence, systemID, componentID,
            UInt8(truncatingIfNeeded: layout.id), UInt8(truncatingIfNeeded: layout.id >> 8), UInt8(truncatingIfNeeded: layout.id >> 16),
        ]
        frame += payload
        let crc = checksum(frame[1...], crcExtra: layout.crcExtra)
        frame.append(UInt8(truncatingIfNeeded: crc))
        frame.append(UInt8(truncatingIfNeeded: crc >> 8))
        return Data(frame)
    }

    public static func encode(_ frame: MAVLinkFrame) -> Data? {
        encode(frame.message, systemID: frame.systemID, componentID: frame.componentID, sequence: frame.sequence)
    }

    private static func putInt(_ v: Int64, size: Int, at offset: Int, into payload: inout [UInt8]) {
        let bits = UInt64(bitPattern: v)
        for i in 0..<size { payload[offset + i] = UInt8(truncatingIfNeeded: bits >> UInt64(8 * i)) }
    }

    private static func write(_ value: MAVLinkValue, _ field: MAVLinkField, into payload: inout [UInt8]) {
        let size = field.kind.size
        switch value {
        case let .int(v):
            guard field.count == 0, field.kind != .f32 else { return }
            putInt(v, size: size, at: field.offset, into: &payload)
        case let .float(v):
            guard field.count == 0, field.kind == .f32 else { return }
            putInt(Int64(v.bitPattern), size: 4, at: field.offset, into: &payload)
        case let .string(s):
            guard field.kind == .char, field.count > 0 else { return }
            for (i, b) in s.utf8.prefix(field.count).enumerated() { payload[field.offset + i] = b }
        case let .ints(values):
            guard field.count > 0, field.kind != .f32, field.kind != .char else { return }
            for (i, v) in values.prefix(field.count).enumerated() {
                putInt(v, size: size, at: field.offset + i * size, into: &payload)
            }
        case let .floats(values):
            guard field.count > 0, field.kind == .f32 else { return }
            for (i, v) in values.prefix(field.count).enumerated() {
                putInt(Int64(v.bitPattern), size: 4, at: field.offset + i * 4, into: &payload)
            }
        }
    }

    // MARK: Decoding

    private static func getInt(_ payload: [UInt8], size: Int, at offset: Int) -> UInt64 {
        var bits: UInt64 = 0
        for i in 0..<size { bits |= UInt64(payload[offset + i]) << UInt64(8 * i) }
        return bits
    }

    private static func signed(_ bits: UInt64, _ kind: MAVLinkFieldKind) -> Int64 {
        switch kind {
        case .i8: return Int64(Int8(truncatingIfNeeded: bits))
        case .i16: return Int64(Int16(truncatingIfNeeded: bits))
        case .i32: return Int64(Int32(truncatingIfNeeded: bits))
        default: return Int64(bitPattern: bits)
        }
    }

    private static func scalar(_ payload: [UInt8], _ kind: MAVLinkFieldKind, at offset: Int) -> Int64 {
        signed(getInt(payload, size: kind.size, at: offset), kind)
    }

    /// The payload is already zero extended to the layout's maximum length.
    private static func decodeMessage(_ layout: MAVLinkLayout, payload: [UInt8]) -> MAVLinkMessage {
        var fields: [String: MAVLinkValue] = [:]
        for f in layout.fields {
            let size = f.kind.size
            if f.count == 0 {
                if f.kind == .f32 {
                    fields[f.name] = .float(Float(bitPattern: UInt32(getInt(payload, size: 4, at: f.offset))))
                } else {
                    fields[f.name] = .int(scalar(payload, f.kind, at: f.offset))
                }
            } else if f.kind == .char {
                let bytes = payload[f.offset..<(f.offset + f.count)]
                let text = bytes.prefix { $0 != 0 }
                fields[f.name] = .string(String(decoding: text, as: UTF8.self))
            } else if f.kind == .f32 {
                fields[f.name] = .floats((0..<f.count).map { Float(bitPattern: UInt32(getInt(payload, size: 4, at: f.offset + $0 * 4))) })
            } else {
                fields[f.name] = .ints((0..<f.count).map { scalar(payload, f.kind, at: f.offset + $0 * size) })
            }
        }
        return MAVLinkMessage(layout.name, fields)
    }

    /// What the parser found at the start of a buffer.
    enum Step {
        case frame(MAVLinkFrame, consumed: Int)
        /// The buffer ends inside a frame that could still be valid; wait for more bytes.
        case needMore
        /// Nothing usable starts here; resume the search at the next byte.
        case skip
    }

    static func step(_ buffer: [UInt8], at start: Int) -> Step {
        let available = buffer.count - start
        guard available >= headerLength else { return .needMore }
        let length = Int(buffer[start + 1])
        let incompat = buffer[start + 2]
        if incompat != 0 { return .skip }
        let id = UInt32(buffer[start + 7]) | UInt32(buffer[start + 8]) << 8 | UInt32(buffer[start + 9]) << 16
        guard let layout = layoutsByID[id] else { return .skip }
        let total = headerLength + length + checksumLength
        guard available >= total else { return .needMore }
        let body = buffer[(start + 1)..<(start + headerLength + length)]
        let expected = checksum(body, crcExtra: layout.crcExtra)
        let got = UInt16(buffer[start + total - 2]) | UInt16(buffer[start + total - 1]) << 8
        guard expected == got else { return .skip }
        // Missing trailing bytes read as zero; extra bytes (newer extension fields) are ignored.
        var payload = Array(buffer[(start + headerLength)..<(start + headerLength + length)])
        if payload.count < layout.maxLength { payload += [UInt8](repeating: 0, count: layout.maxLength - payload.count) }
        let frame = MAVLinkFrame(
            systemID: buffer[start + 5], componentID: buffer[start + 6], sequence: buffer[start + 4],
            message: decodeMessage(layout, payload: payload)
        )
        return .frame(frame, consumed: total)
    }

    /// Decodes every good frame in one buffer, skipping garbage, bad checksums and unsupported frames.
    /// A frame cut off at the end of the buffer is dropped.
    public static func decodeAll(_ data: Data) -> [MAVLinkFrame] {
        var parser = MAVLinkParser()
        return parser.feed(data)
    }
}

/// An incremental parser for a byte stream. Feed it datagram or socket reads in any chunking.
public struct MAVLinkParser: Sendable {
    private var buffer: [UInt8] = []
    /// Cap on retained bytes so a stalled partial frame cannot grow without bound.
    private static let maxBuffered = 4096

    public init() {}

    /// Appends bytes and returns every frame that is now complete, in order.
    public mutating func feed(_ data: Data) -> [MAVLinkFrame] {
        buffer.append(contentsOf: data)
        var frames: [MAVLinkFrame] = []
        var i = 0
        scan: while i < buffer.count {
            if buffer[i] != MAVLinkCodec.startByte { i += 1; continue }
            switch MAVLinkCodec.step(buffer, at: i) {
            case let .frame(frame, consumed):
                frames.append(frame)
                i += consumed
            case .skip:
                i += 1
            case .needMore:
                break scan
            }
        }
        buffer.removeFirst(i)
        if buffer.count > Self.maxBuffered { buffer.removeFirst(buffer.count - Self.maxBuffered) }
        return frames
    }

    /// Drops any partial frame, for example after a reconnect.
    public mutating func reset() { buffer.removeAll() }
}
