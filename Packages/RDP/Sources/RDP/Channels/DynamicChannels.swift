import Foundation

/// Dynamic virtual channels ([MS-RDPEDYC]), carried on the static channel
/// `drdynvc`, and the ones this client opens on them: display control
/// ([MS-RDPEDISP]) and the graphics pipeline ([MS-RDPEGFX]).
struct DynamicChannels {
    let channel: UInt16

    static let displayControlName = "Microsoft::Windows::RDS::DisplayControl"
    static let graphicsPipelineName = GraphicsPipeline.channelName

    private var displayControl: UInt32?
    private var displayCapsReceived = false
    private var graphicsChannel: UInt32?
    private var graphics: GraphicsPipeline?
    private var maximumArea = 8192 * 8192
    private var fragments: [UInt32: (total: Int, data: Data)] = [:]

    private struct Layout: Equatable {
        var width: Int
        var height: Int
        var scale: Int
        var deviceScale: Int
    }
    private var wanted: Layout?
    private var sent: Layout?

    init(channel: UInt16) { self.channel = channel }

    var displayControlIsOpen: Bool { displayControl != nil && displayCapsReceived }
    var isInsideGraphicsFrame: Bool { graphics?.isInsideFrame == true }

    /// A message from the server, and the replies to it.
    mutating func receive(_ message: Data) throws -> [[UInt8]] {
        var unused: Framebuffer?
        return try receive(message, framebuffer: &unused).replies
    }

    /// A message from the server, the replies to it, and any graphics pipeline
    /// actions produced while updating `framebuffer`.
    mutating func receive(
        _ message: Data,
        framebuffer: inout Framebuffer?
    ) throws -> (replies: [[UInt8]], graphicsActions: [GraphicsPipeline.Action]) {
        var r = WireReader(message)
        let header = try r.u8("a dynamic channel header")
        let command = header >> 4
        let idSize = Int(header & 0x03)
        let lengthSize = Int((header >> 2) & 0x03)
        switch command {
        case 0x05:  // capabilities
            _ = try r.u8()
            let version = try r.u16le("the dynamic channel version")
            // Version 3 would let the server compress; 2 keeps it plain.
            var w = WireWriter(capacity: 4)
            w.u8(0x50)
            w.u8(0)
            w.u16le(min(version, 2))
            return ([Array(w.data)], [])

        case 0x01:  // create
            let id = try Self.readID(&r, size: idSize)
            let name = String(decoding: r.rest().prefix { $0 != 0 }, as: UTF8.self)
            let isDisplayControl = name == Self.displayControlName
            let isGraphics = name == Self.graphicsPipelineName
            let accepted = isDisplayControl || isGraphics
            if isDisplayControl { displayControl = id }
            if isGraphics {
                graphicsChannel = id
                graphics = GraphicsPipeline()
            }
            var w = WireWriter(capacity: 12)
            w.u8(0x10 | UInt8(Self.idSizeCode(id)))
            Self.writeID(&w, id)
            w.i32le(accepted ? 0 : Int32(bitPattern: 0xC000_0001))
            var replies = [Array(w.data)]
            if isGraphics {
                replies.append(Self.wrapData(channelID: id, GraphicsPipeline.capsAdvertisePDU()))
            }
            return (replies, [])

        case 0x02:  // data, first of several
            let id = try Self.readID(&r, size: idSize)
            let total: Int
            switch lengthSize {
            case 0: total = Int(try r.u8())
            case 1: total = Int(try r.u16le())
            default: total = Int(try r.u32le())
            }
            fragments[id] = (total, r.rest())
            return try complete(id, framebuffer: &framebuffer)

        case 0x03:  // data
            let id = try Self.readID(&r, size: idSize)
            let data = r.rest()
            if fragments[id] != nil {
                fragments[id]!.data.append(data)
                return try complete(id, framebuffer: &framebuffer)
            }
            return try deliver(id, data, framebuffer: &framebuffer)

        case 0x04:  // close
            let id = try Self.readID(&r, size: idSize)
            if id == displayControl {
                displayControl = nil
                displayCapsReceived = false
            }
            if id == graphicsChannel {
                graphicsChannel = nil
                graphics = nil
            }
            fragments[id] = nil
            var w = WireWriter(capacity: 5)
            w.u8(0x40 | UInt8(Self.idSizeCode(id)))
            Self.writeID(&w, id)
            return ([Array(w.data)], [])

        default:
            return ([], [])
        }
    }

    private mutating func complete(
        _ id: UInt32,
        framebuffer: inout Framebuffer?
    ) throws -> (replies: [[UInt8]], graphicsActions: [GraphicsPipeline.Action]) {
        guard let fragment = fragments[id], fragment.data.count >= fragment.total else { return ([], []) }
        fragments[id] = nil
        return try deliver(id, fragment.data.prefix(fragment.total), framebuffer: &framebuffer)
    }

    private mutating func deliver(
        _ id: UInt32,
        _ data: Data,
        framebuffer: inout Framebuffer?
    ) throws -> (replies: [[UInt8]], graphicsActions: [GraphicsPipeline.Action]) {
        if id == displayControl {
            var r = WireReader(data)
            let type = try r.u32le("a display control message")
            _ = try r.u32le()
            if type == 0x0000_0005 {
                let monitors = Int(try r.u32le())
                let factorA = Int(try r.u32le())
                let factorB = Int(try r.u32le())
                maximumArea = max(200 * 200, factorA * factorB * max(1, monitors))
                displayCapsReceived = true
            }
            return ([], [])
        }
        if id == graphicsChannel, var pipeline = graphics {
            let actions = try pipeline.receive(data, framebuffer: &framebuffer)
            graphics = pipeline
            return ([], actions)
        }
        return ([], [])
    }

    func frameAcknowledgeMessage(frameID: UInt32, totalFramesDecoded: UInt32) -> [UInt8]? {
        guard let id = graphicsChannel else { return nil }
        return Self.wrapData(
            channelID: id,
            GraphicsPipeline.frameAcknowledgePDU(frameID: frameID, totalFramesDecoded: totalFramesDecoded))
    }

    // MARK: Display layout

    mutating func wantLayout(width: Int, height: Int, scalePercent: Int, deviceScale: Int) {
        var width = width, height = height
        // Keep within the area the server allows, in proportion.
        if width * height > maximumArea {
            let factor = (Double(maximumArea) / Double(width * height)).squareRoot()
            width = Int(Double(width) * factor) & ~1
            height = Int(Double(height) * factor)
        }
        wanted = Layout(
            width: min(8192, max(200, width)) & ~1, height: min(8192, max(200, height)),
            scale: min(500, max(100, scalePercent)), deviceScale: deviceScale)
    }

    /// Accepts the size the session has now, so it is not asked for again.
    mutating func noteCurrentSize(width: Int, height: Int, scalePercent: Int, deviceScale: Int) {
        if sent == nil {
            sent = Layout(width: width, height: height, scale: scalePercent, deviceScale: deviceScale)
        }
    }

    /// The monitor layout PDU for the size wanted, once the channel is open
    /// and when it differs from what was sent last.
    mutating func takeLayoutMessages() -> [[UInt8]] {
        guard displayControlIsOpen, let displayControl, let wanted, wanted != sent else { return [] }
        sent = wanted
        var layout = WireWriter(capacity: 56)
        layout.u32le(0x0000_0002)
        layout.u32le(16 + 40)
        layout.u32le(40)
        layout.u32le(1)
        layout.u32le(0x0000_0001)            // primary
        layout.i32le(0)
        layout.i32le(0)
        layout.u32le(UInt32(wanted.width))
        layout.u32le(UInt32(wanted.height))
        // Millimetres at 96 pixels to the inch, before scaling.
        layout.u32le(UInt32(Double(wanted.width) * 25.4 / 96 * 100 / Double(wanted.scale)))
        layout.u32le(UInt32(Double(wanted.height) * 25.4 / 96 * 100 / Double(wanted.scale)))
        layout.u32le(0)
        layout.u32le(UInt32(wanted.scale))
        layout.u32le(UInt32(wanted.deviceScale))

        return [Self.wrapData(channelID: displayControl, Array(layout.data))]
    }

    // MARK: Channel ids

    private static func wrapData(channelID: UInt32, _ payload: [UInt8]) -> [UInt8] {
        var w = WireWriter(capacity: 5 + payload.count)
        w.u8(0x30 | UInt8(idSizeCode(channelID)))
        writeID(&w, channelID)
        w.bytes(payload)
        return Array(w.data)
    }

    private static func readID(_ r: inout WireReader, size: Int) throws -> UInt32 {
        switch size {
        case 0: return UInt32(try r.u8("a channel id"))
        case 1: return UInt32(try r.u16le("a channel id"))
        default: return try r.u32le("a channel id")
        }
    }

    private static func idSizeCode(_ id: UInt32) -> Int {
        id <= 0xFF ? 0 : (id <= 0xFFFF ? 1 : 2)
    }

    private static func writeID(_ w: inout WireWriter, _ id: UInt32) {
        switch idSizeCode(id) {
        case 0: w.u8(UInt8(id))
        case 1: w.u16le(UInt16(id))
        default: w.u32le(id)
        }
    }
}
