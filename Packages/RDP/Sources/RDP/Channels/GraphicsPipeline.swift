import Foundation

/// The RDP Graphics Pipeline Extension ([MS-RDPEGFX]), carried on the dynamic
/// virtual channel `Microsoft::Windows::RDS::Graphics`.
struct GraphicsPipeline {

    static let channelName = "Microsoft::Windows::RDS::Graphics"

    enum Action: Equatable {
        case resize(width: Int, height: Int)
        case endFrame(frameID: UInt32, totalFramesDecoded: UInt32, hadDamage: Bool)
    }

    private enum CommandID {
        static let wireToSurface1: UInt16 = 0x0001
        static let wireToSurface2: UInt16 = 0x0002
        static let deleteEncodingContext: UInt16 = 0x0003
        static let solidFill: UInt16 = 0x0004
        static let surfaceToSurface: UInt16 = 0x0005
        static let surfaceToCache: UInt16 = 0x0006
        static let cacheToSurface: UInt16 = 0x0007
        static let evictCacheEntry: UInt16 = 0x0008
        static let createSurface: UInt16 = 0x0009
        static let deleteSurface: UInt16 = 0x000A
        static let startFrame: UInt16 = 0x000B
        static let endFrame: UInt16 = 0x000C
        static let frameAcknowledge: UInt16 = 0x000D
        static let resetGraphics: UInt16 = 0x000E
        static let mapSurfaceToOutput: UInt16 = 0x000F
        static let capsAdvertise: UInt16 = 0x0012
        static let capsConfirm: UInt16 = 0x0013
        static let mapSurfaceToWindow: UInt16 = 0x0015
        static let mapSurfaceToScaledOutput: UInt16 = 0x0017
        static let mapSurfaceToScaledWindow: UInt16 = 0x0018
    }

    private enum CodecID {
        static let uncompressed: UInt16 = 0x0000
        static let caVideo: UInt16 = 0x0003
        static let caProgressive: UInt16 = 0x0009
        static let planar: UInt16 = 0x000A
        static let avc420: UInt16 = 0x000B
        static let caProgressiveV2: UInt16 = 0x000D
        static let avc444: UInt16 = 0x000E
        static let avc444v2: UInt16 = 0x000F
    }

    private enum PixelFormat {
        static let xrgb8888: UInt8 = 0x20
        static let argb8888: UInt8 = 0x21
    }

    private struct Surface {
        let id: UInt16
        let width: Int
        let height: Int
        let pixelFormat: UInt8
        var pixels: [UInt8]

        init(id: UInt16, width: Int, height: Int, pixelFormat: UInt8) {
            self.id = id
            self.width = width
            self.height = height
            self.pixelFormat = pixelFormat
            var data = [UInt8](repeating: 0, count: max(0, width * height * 4))
            for i in stride(from: 3, to: data.count, by: 4) { data[i] = 0xFF }
            self.pixels = data
        }

        var bounds: RDPRect { RDPRect(x: 0, y: 0, width: width, height: height) }

        mutating func blit(_ source: [UInt8], sourceWidth: Int, to destination: RDPRect, opaque: Bool) {
            let clipped = destination.intersection(bounds)
            guard !clipped.isEmpty, sourceWidth > 0 else { return }
            let skipX = clipped.x - destination.x
            let skipY = clipped.y - destination.y
            let sourceRows = source.count / (sourceWidth * 4)
            pixels.withUnsafeMutableBufferPointer { dst in
                source.withUnsafeBufferPointer { src in
                    for row in 0..<clipped.height {
                        let sourceRow = skipY + row
                        guard sourceRow < sourceRows else { break }
                        var s = (sourceRow * sourceWidth + skipX) * 4
                        var d = ((clipped.y + row) * width + clipped.x) * 4
                        for _ in 0..<clipped.width {
                            dst[d] = src[s]
                            dst[d + 1] = src[s + 1]
                            dst[d + 2] = src[s + 2]
                            dst[d + 3] = opaque ? 0xFF : src[s + 3]
                            s += 4
                            d += 4
                        }
                    }
                }
            }
        }

        mutating func fill(_ rect: RDPRect, b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
            let clipped = rect.intersection(bounds)
            guard !clipped.isEmpty else { return }
            let alpha = pixelFormat == PixelFormat.xrgb8888 ? 0xFF : a
            pixels.withUnsafeMutableBufferPointer { dst in
                for row in clipped.y..<clipped.maxY {
                    var o = (row * width + clipped.x) * 4
                    for _ in 0..<clipped.width {
                        dst[o] = b; dst[o + 1] = g; dst[o + 2] = r; dst[o + 3] = alpha
                        o += 4
                    }
                }
            }
        }

        func extract(_ rect: RDPRect) -> (rect: RDPRect, pixels: [UInt8])? {
            let clipped = rect.intersection(bounds)
            guard !clipped.isEmpty else { return nil }
            var out = [UInt8](repeating: 0, count: clipped.width * clipped.height * 4)
            let rowBytes = clipped.width * 4
            out.withUnsafeMutableBytes { dst in
                pixels.withUnsafeBytes { src in
                    for row in 0..<clipped.height {
                        let from = ((clipped.y + row) * width + clipped.x) * 4
                        dst.baseAddress!.advanced(by: row * rowBytes)
                            .copyMemory(from: src.baseAddress!.advanced(by: from), byteCount: rowBytes)
                    }
                }
            }
            return (clipped, out)
        }
    }

    private struct OutputMapping {
        var originX: Int
        var originY: Int
        var targetWidth: Int?
        var targetHeight: Int?
    }

    private struct CachedBitmap {
        var width: Int
        var height: Int
        var pixels: [UInt8]
    }

    private struct ProgressiveContextKey: Hashable {
        var surfaceID: UInt16
        var contextID: UInt32
    }

    private var zgfx = ZGFXDecoder()
    private var surfaces: [UInt16: Surface] = [:]
    private var mappings: [UInt16: OutputMapping] = [:]
    private var bitmapCache: [UInt16: CachedBitmap] = [:]
    private var h264Decoders: [UInt16: H264Codec.SurfaceDecoder] = [:]
    private var progressiveContexts: [ProgressiveContextKey: RemoteFX.ContextState] = [:]
    private var totalFramesDecoded: UInt32 = 0
    private var frameHadDamage = false
    private(set) var isInsideFrame = false
    private(set) var confirmedVersion: UInt32?

    // MARK: Outgoing PDUs

    static func capsAdvertisePDU(avcSupported: Bool = H264Codec.isSupported) -> [UInt8] {
        // Versions ordered newest first; v10.1 is omitted as superseded by v10.2–v10.7
        // (and its spec quirk of a 16-byte capability body).
        let smallCache: UInt32 = 0x0000_0002
        let avc420Enabled: UInt32 = 0x0000_0010
        let avcDisabled: UInt32 = 0x0000_0020
        let thinClient: UInt32 = 0x0000_0001

        let v10Flags: UInt32 = avcSupported ? smallCache : (smallCache | avcDisabled)
        let v81Flags: UInt32 = avcSupported ? (smallCache | avc420Enabled) : smallCache

        let caps: [(version: UInt32, flags: UInt32)] = [
            (0x000A_0701, v10Flags),   // 10.7
            (0x000A_0600, v10Flags),   // 10.6
            (0x000A_0502, v10Flags),   // 10.5
            (0x000A_0400, v10Flags),   // 10.4
            (0x000A_0301, v10Flags),   // 10.3
            (0x000A_0200, v10Flags),   // 10.2
            (0x000A_0002, v10Flags),   // 10.0
            (0x0008_0105, v81Flags),   // 8.1
            (0x0008_0004, thinClient), // 8.0
        ]

        let totalLength = 8 + 2 + caps.count * 12
        var w = WireWriter(capacity: totalLength)
        w.u16le(CommandID.capsAdvertise)
        w.u16le(0)
        w.u32le(UInt32(totalLength))
        w.u16le(UInt16(caps.count))
        for cap in caps {
            w.u32le(cap.version)
            w.u32le(4)
            w.u32le(cap.flags)
        }
        return Array(w.data)
    }

    static func frameAcknowledgePDU(frameID: UInt32, totalFramesDecoded: UInt32, queueDepth: UInt32 = 0) -> [UInt8] {
        var w = WireWriter(capacity: 20)
        w.u16le(CommandID.frameAcknowledge)
        w.u16le(0)
        w.u32le(20)
        w.u32le(queueDepth)
        w.u32le(frameID)
        w.u32le(totalFramesDecoded)
        return Array(w.data)
    }

    // MARK: Incoming PDUs

    mutating func receive(_ segmentedMessage: Data, framebuffer: inout Framebuffer?) throws -> [Action] {
        let stream = try zgfx.decompress(segmentedMessage)
        var r = WireReader(stream)
        var actions: [Action] = []

        while r.remaining >= 8 {
            let cmdID = try r.u16le("an RDPGFX command id")
            _ = try r.u16le("RDPGFX flags")
            let pduLength = Int(try r.u32le("an RDPGFX PDU length"))
            guard pduLength >= 8 else {
                throw RDPError.malformed("an RDPGFX PDU of \(pduLength) bytes")
            }
            var body = try r.sub(pduLength - 8, "an RDPGFX PDU body")
            if let action = try handlePDU(cmdID: cmdID, body: &body, framebuffer: &framebuffer) {
                actions.append(action)
            }
        }
        return actions
    }

    private mutating func handlePDU(
        cmdID: UInt16,
        body: inout WireReader,
        framebuffer: inout Framebuffer?
    ) throws -> Action? {
        switch cmdID {
        case CommandID.capsConfirm:
            let version = try body.u32le("the confirmed RDPGFX version")
            confirmedVersion = version
            return nil

        case CommandID.resetGraphics:
            let width = max(1, Int(try body.u32le("the RDPGFX desktop width")))
            let height = max(1, Int(try body.u32le("the RDPGFX desktop height")))
            _ = try body.u32le("the monitor count")
            if framebuffer?.width != width || framebuffer?.height != height {
                framebuffer = Framebuffer(width: width, height: height)
                return .resize(width: width, height: height)
            }
            return nil

        case CommandID.createSurface:
            let surfaceID = try body.u16le("the surface id")
            let width = Int(try body.u16le("the surface width"))
            let height = Int(try body.u16le("the surface height"))
            let pixelFormat = try body.u8("the surface pixel format")
            guard width > 0, height > 0, width <= 16384, height <= 16384 else {
                throw RDPError.malformed("an RDPGFX surface of \(width)x\(height)")
            }
            surfaces[surfaceID] = Surface(id: surfaceID, width: width, height: height, pixelFormat: pixelFormat)
            mappings[surfaceID] = nil
            h264Decoders[surfaceID] = nil
            progressiveContexts = progressiveContexts.filter { $0.key.surfaceID != surfaceID }
            return nil

        case CommandID.deleteSurface:
            let surfaceID = try body.u16le("the deleted surface id")
            surfaces[surfaceID] = nil
            mappings[surfaceID] = nil
            h264Decoders[surfaceID] = nil
            progressiveContexts = progressiveContexts.filter { $0.key.surfaceID != surfaceID }
            return nil

        case CommandID.mapSurfaceToOutput:
            let surfaceID = try body.u16le("the mapped surface id")
            _ = try body.u16le()
            let originX = Int(try body.u32le("the output origin x"))
            let originY = Int(try body.u32le("the output origin y"))
            mappings[surfaceID] = OutputMapping(originX: originX, originY: originY, targetWidth: nil, targetHeight: nil)
            if let surface = surfaces[surfaceID] {
                blitToOutput(surface: surface, rect: surface.bounds, framebuffer: &framebuffer)
            }
            return nil

        case CommandID.mapSurfaceToScaledOutput:
            let surfaceID = try body.u16le("the mapped surface id")
            _ = try body.u16le()
            let originX = Int(try body.u32le("the output origin x"))
            let originY = Int(try body.u32le("the output origin y"))
            let targetWidth = Int(try body.u32le("the target output width"))
            let targetHeight = Int(try body.u32le("the target output height"))
            mappings[surfaceID] = OutputMapping(
                originX: originX, originY: originY,
                targetWidth: targetWidth > 0 ? targetWidth : nil,
                targetHeight: targetHeight > 0 ? targetHeight : nil)
            if let surface = surfaces[surfaceID] {
                blitToOutput(surface: surface, rect: surface.bounds, framebuffer: &framebuffer)
            }
            return nil

        case CommandID.mapSurfaceToWindow, CommandID.mapSurfaceToScaledWindow:
            return nil

        case CommandID.deleteEncodingContext:
            let surfaceID = try body.u16le("the encoding context surface id")
            let contextID = try body.u32le("the deleted codec context id")
            progressiveContexts[ProgressiveContextKey(surfaceID: surfaceID, contextID: contextID)] = nil
            return nil

        case CommandID.startFrame:
            _ = try body.u32le("the frame timestamp")
            _ = try body.u32le("the frame id")
            isInsideFrame = true
            frameHadDamage = false
            return nil

        case CommandID.endFrame:
            let frameID = try body.u32le("the frame id")
            totalFramesDecoded &+= 1
            let hadDamage = frameHadDamage
            frameHadDamage = false
            isInsideFrame = false
            return .endFrame(frameID: frameID, totalFramesDecoded: totalFramesDecoded, hadDamage: hadDamage)

        case CommandID.wireToSurface1:
            try handleWireToSurface1(&body, framebuffer: &framebuffer)
            return nil

        case CommandID.wireToSurface2:
            try handleWireToSurface2(&body, framebuffer: &framebuffer)
            return nil

        case CommandID.solidFill:
            try handleSolidFill(&body, framebuffer: &framebuffer)
            return nil

        case CommandID.surfaceToSurface:
            try handleSurfaceToSurface(&body, framebuffer: &framebuffer)
            return nil

        case CommandID.surfaceToCache:
            let surfaceID = try body.u16le("the source surface id")
            let cacheSlot = try body.u16le("the cache slot")
            _ = try body.u64le("the cache key")
            let rect = try readRect16(&body)
            if let extracted = surfaces[surfaceID]?.extract(rect) {
                bitmapCache[cacheSlot] = CachedBitmap(
                    width: extracted.rect.width,
                    height: extracted.rect.height,
                    pixels: extracted.pixels)
            }
            return nil

        case CommandID.cacheToSurface:
            let cacheSlot = try body.u16le("the cache slot")
            let surfaceID = try body.u16le("the destination surface id")
            let count = Int(try body.u16le("the destination point count"))
            guard let cached = bitmapCache[cacheSlot] else { return nil }
            for _ in 0..<count {
                let x = Int(try body.u16le("a destination x"))
                let y = Int(try body.u16le("a destination y"))
                let dest = RDPRect(x: x, y: y, width: cached.width, height: cached.height)
                blitPixels(
                    cached.pixels, sourceWidth: cached.width, to: dest,
                    on: surfaceID, opaque: false, framebuffer: &framebuffer)
            }
            return nil

        case CommandID.evictCacheEntry:
            let cacheSlot = try body.u16le("the cache slot")
            bitmapCache[cacheSlot] = nil
            return nil

        default:
            return nil
        }
    }

    private mutating func handleWireToSurface1(
        _ body: inout WireReader,
        framebuffer: inout Framebuffer?
    ) throws {
        let surfaceID = try body.u16le("the surface id")
        let codecID = try body.u16le("the codec id")
        let pixelFormat = try body.u8("the pixel format")
        let destRect = try readRect16(&body)
        let dataLength = Int(try body.u32le("the bitmap data length"))
        let bitmapData = try body.bytes(dataLength, "the bitmap data")

        guard destRect.width > 0, destRect.height > 0 else { return }
        let opaque = pixelFormat == PixelFormat.xrgb8888

        switch codecID {
        case CodecID.uncompressed:
            let needed = destRect.width * destRect.height * 4
            guard bitmapData.count >= needed else {
                throw RDPError.truncated("an uncompressed RDPGFX bitmap")
            }
            blitPixels(
                Array(bitmapData.prefix(needed)),
                sourceWidth: destRect.width, to: destRect,
                on: surfaceID, opaque: opaque, framebuffer: &framebuffer)

        case CodecID.planar:
            let pixels = try PlanarCodec.decode(
                bitmapData, width: destRect.width, height: destRect.height, bottomUp: false)
            blitPixels(
                pixels, sourceWidth: destRect.width, to: destRect,
                on: surfaceID, opaque: opaque, framebuffer: &framebuffer)

        case CodecID.caVideo:
            let tiles = try RemoteFX.decodeClassic(bitmapData)
            blitRemoteFXTiles(
                tiles, originX: destRect.x, originY: destRect.y, maxRect: destRect,
                on: surfaceID, opaque: opaque, framebuffer: &framebuffer)

        case CodecID.avc420, CodecID.avc444, CodecID.avc444v2:
            let mode: H264Codec.Mode
            switch codecID {
            case CodecID.avc420: mode = .avc420
            case CodecID.avc444: mode = .avc444
            default: mode = .avc444v2
            }
            let decoder = h264Decoders[surfaceID] ?? {
                let created = H264Codec.SurfaceDecoder()
                h264Decoders[surfaceID] = created
                return created
            }()
            guard let (decodedBGRA, regions) = try decoder.decode(
                mode: mode, payload: bitmapData,
                destinationWidth: destRect.width, destinationHeight: destRect.height) else {
                return
            }
            guard var surface = surfaces[surfaceID] else { return }
            for region in regions {
                let patch = extractPatch(from: decodedBGRA, sourceWidth: destRect.width, region: region)
                let surfaceRect = RDPRect(
                    x: destRect.x + region.x, y: destRect.y + region.y,
                    width: region.width, height: region.height)
                surface.blit(patch, sourceWidth: region.width, to: surfaceRect, opaque: true)
                blitToOutput(surface: surface, rect: surfaceRect, framebuffer: &framebuffer)
            }
            surfaces[surfaceID] = surface

        default:
            throw RDPError.unsupported(String(format: "RDPGFX codec 0x%04x", codecID))
        }
    }

    private mutating func handleWireToSurface2(
        _ body: inout WireReader,
        framebuffer: inout Framebuffer?
    ) throws {
        let surfaceID = try body.u16le("the surface id")
        let codecID = try body.u16le("the codec id")
        let codecContextID = try body.u32le("the codec context id")
        let pixelFormat = try body.u8("the pixel format")
        let dataLength = Int(try body.u32le("the progressive bitmap data length"))
        let bitmapData = try body.bytes(dataLength, "the progressive bitmap data")

        guard codecID == CodecID.caProgressive || codecID == CodecID.caProgressiveV2 else {
            throw RDPError.unsupported(String(format: "RDPGFX progressive codec 0x%04x", codecID))
        }

        let key = ProgressiveContextKey(surfaceID: surfaceID, contextID: codecContextID)
        var context = progressiveContexts[key] ?? RemoteFX.ContextState()
        let tiles = try RemoteFX.decodeProgressive(bitmapData, context: &context)
        progressiveContexts[key] = context

        let opaque = pixelFormat == PixelFormat.xrgb8888
        blitRemoteFXTiles(
            tiles, originX: 0, originY: 0, maxRect: nil,
            on: surfaceID, opaque: opaque, framebuffer: &framebuffer)
    }

    private mutating func blitRemoteFXTiles(
        _ tiles: [RemoteFX.DecodedTile],
        originX: Int,
        originY: Int,
        maxRect: RDPRect?,
        on surfaceID: UInt16,
        opaque: Bool,
        framebuffer: inout Framebuffer?
    ) {
        guard var surface = surfaces[surfaceID] else { return }
        for tile in tiles {
            let tileRect = RDPRect(
                x: originX + tile.x, y: originY + tile.y,
                width: RemoteFX.tileSize, height: RemoteFX.tileSize)
            let clips: [RDPRect] = tile.clipRects.isEmpty
                ? [tileRect]
                : tile.clipRects.map { RDPRect(x: originX + $0.x, y: originY + $0.y, width: $0.width, height: $0.height) }

            for clip in clips {
                var target = tileRect.intersection(clip)
                if let maxRect {
                    target = target.intersection(maxRect)
                }
                guard !target.isEmpty else { continue }
                let local = RDPRect(
                    x: target.x - tileRect.x,
                    y: target.y - tileRect.y,
                    width: target.width,
                    height: target.height)
                let patch = extractPatch(from: tile.pixels, sourceWidth: RemoteFX.tileSize, region: local)
                surface.blit(patch, sourceWidth: target.width, to: target, opaque: opaque)
                blitToOutput(surface: surface, rect: target, framebuffer: &framebuffer)
            }
        }
        surfaces[surfaceID] = surface
    }

    private func extractPatch(from pixels: [UInt8], sourceWidth: Int, region: RDPRect) -> [UInt8] {
        let rowBytes = region.width * 4
        var patch = [UInt8](repeating: 0, count: rowBytes * region.height)
        patch.withUnsafeMutableBytes { dst in
            pixels.withUnsafeBytes { src in
                for row in 0..<region.height {
                    let from = ((region.y + row) * sourceWidth + region.x) * 4
                    dst.baseAddress!.advanced(by: row * rowBytes)
                        .copyMemory(from: src.baseAddress!.advanced(by: from), byteCount: rowBytes)
                }
            }
        }
        return patch
    }

    private mutating func handleSolidFill(
        _ body: inout WireReader,
        framebuffer: inout Framebuffer?
    ) throws {
        let surfaceID = try body.u16le("the surface id")
        let b = try body.u8("solid fill blue")
        let g = try body.u8("solid fill green")
        let r = try body.u8("solid fill red")
        let a = try body.u8("solid fill alpha")
        let rectCount = Int(try body.u16le("solid fill rect count"))
        guard var surface = surfaces[surfaceID] else { return }
        for _ in 0..<rectCount {
            let rect = try readRect16(&body)
            surface.fill(rect, b: b, g: g, r: r, a: a)
            blitToOutput(surface: surface, rect: rect, framebuffer: &framebuffer)
        }
        surfaces[surfaceID] = surface
    }

    private mutating func handleSurfaceToSurface(
        _ body: inout WireReader,
        framebuffer: inout Framebuffer?
    ) throws {
        let srcID = try body.u16le("the source surface id")
        let dstID = try body.u16le("the destination surface id")
        let srcRect = try readRect16(&body)
        let count = Int(try body.u16le("the destination point count"))
        guard let extracted = surfaces[srcID]?.extract(srcRect) else { return }
        for _ in 0..<count {
            let x = Int(try body.u16le("a destination x"))
            let y = Int(try body.u16le("a destination y"))
            let dest = RDPRect(x: x, y: y, width: extracted.rect.width, height: extracted.rect.height)
            blitPixels(
                extracted.pixels, sourceWidth: extracted.rect.width, to: dest,
                on: dstID, opaque: false, framebuffer: &framebuffer)
        }
    }

    private mutating func blitPixels(
        _ pixels: [UInt8],
        sourceWidth: Int,
        to rect: RDPRect,
        on surfaceID: UInt16,
        opaque: Bool,
        framebuffer: inout Framebuffer?
    ) {
        guard var surface = surfaces[surfaceID] else { return }
        surface.blit(pixels, sourceWidth: sourceWidth, to: rect, opaque: opaque)
        surfaces[surfaceID] = surface
        blitToOutput(surface: surface, rect: rect, framebuffer: &framebuffer)
    }

    private mutating func blitToOutput(
        surface: Surface,
        rect: RDPRect,
        framebuffer: inout Framebuffer?
    ) {
        guard let mapping = mappings[surface.id], framebuffer != nil else { return }
        if let targetW = mapping.targetWidth, let targetH = mapping.targetHeight,
           (targetW != surface.width || targetH != surface.height) {
            let scaled = scaleSurface(surface, targetWidth: targetW, targetHeight: targetH)
            framebuffer!.blit(
                scaled, sourceWidth: targetW,
                to: RDPRect(x: mapping.originX, y: mapping.originY, width: targetW, height: targetH))
            frameHadDamage = true
            return
        }
        guard let extracted = surface.extract(rect) else { return }
        framebuffer!.blit(
            extracted.pixels, sourceWidth: extracted.rect.width,
            to: RDPRect(
                x: mapping.originX + extracted.rect.x,
                y: mapping.originY + extracted.rect.y,
                width: extracted.rect.width,
                height: extracted.rect.height))
        frameHadDamage = true
    }

    private func scaleSurface(_ surface: Surface, targetWidth: Int, targetHeight: Int) -> [UInt8] {
        guard targetWidth > 0, targetHeight > 0, surface.width > 0, surface.height > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight * 4)
        out.withUnsafeMutableBufferPointer { dst in
            surface.pixels.withUnsafeBufferPointer { src in
                for y in 0..<targetHeight {
                    let sy = min(surface.height - 1, (y * surface.height) / targetHeight)
                    let srcRow = sy * surface.width * 4
                    var d = y * targetWidth * 4
                    for x in 0..<targetWidth {
                        let sx = min(surface.width - 1, (x * surface.width) / targetWidth)
                        let s = srcRow + sx * 4
                        dst[d] = src[s]
                        dst[d + 1] = src[s + 1]
                        dst[d + 2] = src[s + 2]
                        dst[d + 3] = src[s + 3]
                        d += 4
                    }
                }
            }
        }
        return out
    }

    private func readRect16(_ r: inout WireReader) throws -> RDPRect {
        let left = Int(try r.u16le("a rectangle left"))
        let top = Int(try r.u16le("a rectangle top"))
        let right = Int(try r.u16le("a rectangle right"))
        let bottom = Int(try r.u16le("a rectangle bottom"))
        return RDPRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }
}
