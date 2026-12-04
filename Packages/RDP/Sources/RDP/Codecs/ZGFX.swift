import Foundation

/// RDP 8.0 bulk data compression ([MS-RDPEGFX] 2.2.5.1 and 3.1.9.1), which
/// wraps server-to-client Graphics Pipeline messages on `Microsoft::Windows::RDS::Graphics`.
struct ZGFXDecoder {

    private static let historySize = 2_500_000
    private static let maxUncompressedSize = 64 * 1024 * 1024

    private static let descriptorSingle: UInt8 = 0xE0
    private static let descriptorMultipart: UInt8 = 0xE1

    private static let flagCompressed: UInt8 = 0x20
    private static let flagAtFront: UInt8 = 0x40
    private static let flagFlushed: UInt8 = 0x80
    private static let compressionTypeRDP8: UInt8 = 0x04

    private var history = [UInt8](repeating: 0, count: historySize)
    private var historyIndex = 0

    mutating func reset() {
        history.withUnsafeMutableBufferPointer { buffer in
            buffer.update(repeating: 0)
        }
        historyIndex = 0
    }

    /// Decompresses an `RDP_SEGMENTED_DATA` message into the concatenated
    /// `RDPGFX_*` PDUs it carries.
    mutating func decompress(_ data: Data) throws -> Data {
        var r = WireReader(data)
        let descriptor = try r.u8("a ZGFX descriptor")
        switch descriptor {
        case Self.descriptorSingle:
            return try decompressSegment(r.rest())

        case Self.descriptorMultipart:
            let segmentCount = Int(try r.u16le("the ZGFX segment count"))
            let uncompressedSize = Int(try r.u32le("the ZGFX uncompressed size"))
            guard uncompressedSize <= Self.maxUncompressedSize else {
                throw RDPError.malformed("a ZGFX message of \(uncompressedSize) bytes")
            }
            var output = Data()
            output.reserveCapacity(uncompressedSize)
            for _ in 0..<segmentCount {
                let segmentSize = Int(try r.u32le("a ZGFX segment size"))
                let segment = try r.bytes(segmentSize, "a ZGFX segment")
                output.append(try decompressSegment(segment))
            }
            return output

        default:
            throw RDPError.malformed(String(format: "an unknown ZGFX descriptor 0x%02x", descriptor))
        }
    }

    private mutating func decompressSegment(_ segment: Data) throws -> Data {
        guard let header = segment.first else {
            throw RDPError.truncated("an empty ZGFX segment")
        }
        let flags = header & 0xF0
        let compressionType = header & 0x0F

        if flags & Self.flagFlushed != 0 {
            reset()
        } else if flags & Self.flagAtFront != 0 {
            historyIndex = 0
        }

        let payload = segment.dropFirst()
        if flags & Self.flagCompressed == 0 {
            let bytes = Array(payload)
            appendHistory(bytes)
            return Data(bytes)
        }

        guard compressionType == Self.compressionTypeRDP8 else {
            throw RDPError.unsupported(String(format: "ZGFX compression type 0x%02x", compressionType))
        }
        guard !payload.isEmpty else { return Data() }

        let unusedBits = Int(payload[payload.index(before: payload.endIndex)] & 0x07)
        let streamBytes = payload.dropLast()
        let totalBits = streamBytes.count * 8 - unusedBits
        guard totalBits > 0 else { return Data() }

        var bits = ZGFXBitReader(streamBytes, totalBits: totalBits)
        var output: [UInt8] = []
        output.reserveCapacity(streamBytes.count * 2)

        while !bits.isAtEnd {
            let token = try nextToken(&bits)
            switch token {
            case .literal(let byte):
                output.append(byte)
                appendHistory(byte)

            case .match(let valueBits, let valueBase):
                let extra = try bits.readBits(valueBits)
                let distance = valueBase + extra
                if distance == 0 {
                    // Unencoded literal run: 15-bit length, byte-aligned raw bytes.
                    let count = try bits.readBits(15)
                    let bytes = try bits.readAlignedBytes(count)
                    output.append(contentsOf: bytes)
                    appendHistory(bytes)
                } else {
                    guard distance <= Self.historySize else {
                        throw RDPError.malformed("a ZGFX match distance of \(distance)")
                    }
                    let length = try readMatchLength(&bits)
                    copyFromHistory(distance: distance, count: length, into: &output)
                }
            }
        }
        return Data(output)
    }

    private enum Token {
        case literal(UInt8)
        case match(valueBits: Int, valueBase: Int)
    }

    private func nextToken(_ bits: inout ZGFXBitReader) throws -> Token {
        var code = 0
        var length = 0
        while length < 9 {
            code = (code << 1) | (try bits.readBit())
            length += 1
            switch (length, code) {
            case (1, 0):
                return .literal(UInt8(try bits.readBits(8)))
            case (5, 17):
                return .match(valueBits: 5, valueBase: 0)
            case (5, 18):
                return .match(valueBits: 7, valueBase: 32)
            case (5, 19):
                return .match(valueBits: 9, valueBase: 160)
            case (5, 20):
                return .match(valueBits: 10, valueBase: 672)
            case (5, 21):
                return .match(valueBits: 12, valueBase: 1696)
            case (5, 24):
                return .literal(0x00)
            case (5, 25):
                return .literal(0x01)
            case (6, 44):
                return .match(valueBits: 14, valueBase: 5792)
            case (6, 45):
                return .match(valueBits: 15, valueBase: 22176)
            case (6, 52):
                return .literal(0x02)
            case (6, 53):
                return .literal(0x03)
            case (6, 54):
                return .literal(0xFF)
            case (7, 92):
                return .match(valueBits: 18, valueBase: 54944)
            case (7, 93):
                return .match(valueBits: 20, valueBase: 317088)
            case (7, 110):
                return .literal(0x04)
            case (7, 111):
                return .literal(0x05)
            case (7, 112):
                return .literal(0x06)
            case (7, 113):
                return .literal(0x07)
            case (7, 114):
                return .literal(0x08)
            case (7, 115):
                return .literal(0x09)
            case (7, 116):
                return .literal(0x0A)
            case (7, 117):
                return .literal(0x0B)
            case (7, 118):
                return .literal(0x3A)
            case (7, 119):
                return .literal(0x3B)
            case (7, 120):
                return .literal(0x3C)
            case (7, 121):
                return .literal(0x3D)
            case (7, 122):
                return .literal(0x3E)
            case (7, 123):
                return .literal(0x3F)
            case (7, 124):
                return .literal(0x40)
            case (8, 188):
                return .match(valueBits: 20, valueBase: 1_365_664)
            case (8, 189):
                return .match(valueBits: 21, valueBase: 2_414_240)
            case (8, 252):
                return .literal(0x0C)
            case (8, 253):
                return .literal(0x38)
            case (8, 254):
                return .literal(0x39)
            case (8, 255):
                return .literal(0x66)
            case (9, 380):
                return .match(valueBits: 22, valueBase: 4_511_392)
            case (9, 381):
                return .match(valueBits: 23, valueBase: 8_705_696)
            case (9, 382):
                return .match(valueBits: 24, valueBase: 17_094_304)
            default:
                continue
            }
        }
        throw RDPError.malformed("an unknown ZGFX prefix token")
    }

    private func readMatchLength(_ bits: inout ZGFXBitReader) throws -> Int {
        if try bits.readBit() == 0 {
            return 3
        }
        var count = 4
        var extra = 2
        while try bits.readBit() == 1 {
            guard extra < 24 else { throw RDPError.malformed("a ZGFX match length overflow") }
            count *= 2
            extra += 1
        }
        return count + (try bits.readBits(extra))
    }

    private mutating func appendHistory(_ byte: UInt8) {
        history[historyIndex] = byte
        historyIndex += 1
        if historyIndex == Self.historySize { historyIndex = 0 }
    }

    private mutating func appendHistory<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        for byte in bytes {
            appendHistory(byte)
        }
    }

    private mutating func copyFromHistory(distance: Int, count: Int, into output: inout [UInt8]) {
        var readIndex = historyIndex - distance
        if readIndex < 0 { readIndex += Self.historySize }
        output.reserveCapacity(output.count + count)
        for _ in 0..<count {
            let byte = history[readIndex]
            readIndex += 1
            if readIndex == Self.historySize { readIndex = 0 }
            output.append(byte)
            appendHistory(byte)
        }
    }
}

private struct ZGFXBitReader {
    private let bytes: [UInt8]
    private let totalBits: Int
    private var bitPosition = 0

    init(_ data: Data.SubSequence, totalBits: Int) {
        self.bytes = Array(data)
        self.totalBits = min(totalBits, bytes.count * 8)
    }

    var isAtEnd: Bool { bitPosition >= totalBits }

    mutating func readBit() throws -> Int {
        guard bitPosition < totalBits else {
            throw RDPError.truncated("a ZGFX bitstream")
        }
        let byte = bytes[bitPosition >> 3]
        let shift = 7 - (bitPosition & 7)
        bitPosition += 1
        return Int((byte >> shift) & 1)
    }

    mutating func readBits(_ count: Int) throws -> Int {
        guard count >= 0, bitPosition + count <= totalBits else {
            throw RDPError.truncated("a ZGFX bitstream")
        }
        var value = 0
        for _ in 0..<count {
            let byte = bytes[bitPosition >> 3]
            let shift = 7 - (bitPosition & 7)
            bitPosition += 1
            value = (value << 1) | Int((byte >> shift) & 1)
        }
        return value
    }

    mutating func readAlignedBytes(_ count: Int) throws -> ArraySlice<UInt8> {
        let remainder = bitPosition & 7
        if remainder != 0 {
            bitPosition += 8 - remainder
        }
        let start = bitPosition >> 3
        let end = start + count
        guard count >= 0, end <= bytes.count, end * 8 <= totalBits + 7 else {
            throw RDPError.truncated("an unencoded ZGFX run")
        }
        bitPosition = end * 8
        return bytes[start..<end]
    }
}
