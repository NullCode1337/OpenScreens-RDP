import Foundation
import Testing
@testable import RDP

@Suite("Graphics pipeline")
struct GraphicsPipelineTests {

    @Test func clientDataAdvertisesGraphicsPipelineSupport() throws {
        #expect(ClientData.earlyCapabilities & 0x0100 != 0)
        let config = RDPConfiguration(host: "pc", username: "u", password: "p")
        let blocks = ClientData.blocks(configuration: config, selectedProtocol: .hybridEx, channels: [.dynamic])
        var r = WireReader(Data(blocks))
        #expect(try r.u16le() == 0xC001)
        _ = try r.u16le()
        try r.skip(140)
        #expect(try r.u16le() == ClientData.earlyCapabilities)
    }

    @Test func dynamicChannelsOpensGraphicsAndSendsCapsAdvertise() throws {
        var channels = DynamicChannels(channel: 1005)
        let create = Data([0x10, 0x07] + Array(GraphicsPipeline.channelName.utf8) + [0])
        var fb: Framebuffer? = Framebuffer(width: 4, height: 4)
        let (replies, actions) = try channels.receive(create, framebuffer: &fb)
        #expect(actions.isEmpty)
        #expect(replies.count == 2)
        #expect(replies[0] == [0x10, 0x07, 0, 0, 0, 0])

        // Second reply is DYNVC DATA wrapping RDPGFX_CAPS_ADVERTISE_PDU.
        #expect(Array(replies[1].prefix(2)) == [0x30, 0x07])
        var r = WireReader(Data(replies[1].dropFirst(2)))
        #expect(try r.u16le() == 0x0012) // CAPS_ADVERTISE
        #expect(try r.u16le() == 0x0000)
        let pduLength = Int(try r.u32le())
        #expect(pduLength == replies[1].count - 2)
        let capCount = Int(try r.u16le())
        #expect(capCount >= 2)
        for _ in 0..<capCount {
            _ = try r.u32le()
            #expect(try r.u32le() == 4)
            _ = try r.u32le()
        }
        #expect(r.isAtEnd)
    }

    @Test func zgfxDecodesUncompressedSingleAndMultipart() throws {
        var decoder = ZGFXDecoder()
        let single = Data([0xE0, 0x04, 1, 2, 3, 4])
        #expect(try decoder.decompress(single) == Data([1, 2, 3, 4]))

        var multi = WireWriter()
        multi.u8(0xE1)
        multi.u16le(2)
        multi.u32le(5)
        multi.u32le(3); multi.bytes([0x04, 10, 20])
        multi.u32le(4); multi.bytes([0x04, 30, 40, 50])
        #expect(try decoder.decompress(multi.data) == Data([10, 20, 30, 40, 50]))
    }

    @Test func zgfxDecodesCompressedLiteralsAndOverlappingMatch() throws {
        // Encode: literal 0x41 ('0' + 01000001), then match distance=1 (10001 + 00001),
        // length=4 (10 + 00) -> "AAAAA" (5 bytes).
        // Bits:
        // 0 01000001  (9 bits)
        // 10001 00001 (10 bits)
        // 10 00       (4 bits)
        // Total = 23 bits -> 3 bytes, unusedBits = 1.
        // Byte 0: 0010_0000 = 0x20
        // Byte 1: 1100_0100 = 0xC4
        // Byte 2: 0011_0000 = 0x30
        var decoder = ZGFXDecoder()
        let segment = Data([0xE0, 0x24, 0x20, 0xC4, 0x30, 0x01])
        #expect(try decoder.decompress(segment) == Data("AAAAA".utf8))
    }

    @Test func graphicsPipelineDrawsAndAcknowledgesFrames() throws {
        var channels = DynamicChannels(channel: 1005)
        var fb: Framebuffer? = Framebuffer(width: 4, height: 4)
        let create = Data([0x10, 0x02] + Array(GraphicsPipeline.channelName.utf8) + [0])
        _ = try channels.receive(create, framebuffer: &fb)

        var pdus = WireWriter()
        func appendPDU(_ cmdID: UInt16, _ body: (inout WireWriter) -> Void) {
            var b = WireWriter()
            body(&b)
            pdus.u16le(cmdID)
            pdus.u16le(0)
            pdus.u32le(UInt32(8 + b.count))
            pdus.bytes(b.data)
        }

        appendPDU(0x0009) { w in // CREATE_SURFACE 1 (4x4 XRGB)
            w.u16le(1); w.u16le(4); w.u16le(4); w.u8(0x20)
        }
        appendPDU(0x000F) { w in // MAP_SURFACE_TO_OUTPUT 1 at (0, 0)
            w.u16le(1); w.u16le(0); w.u32le(0); w.u32le(0)
        }
        appendPDU(0x000B) { w in // START_FRAME 1
            w.u32le(0); w.u32le(1)
        }
        appendPDU(0x0004) { w in // SOLID_FILL (0,0)-(2,2) BGRA(10, 20, 30, 0)
            w.u16le(1); w.bytes([10, 20, 30, 0]); w.u16le(1)
            w.u16le(0); w.u16le(0); w.u16le(2); w.u16le(2)
        }
        appendPDU(0x0001) { w in // WIRE_TO_SURFACE_1 uncompressed (2,0)-(4,2)
            w.u16le(1); w.u16le(0x0000); w.u8(0x20)
            w.u16le(2); w.u16le(0); w.u16le(4); w.u16le(2)
            w.u32le(16)
            for _ in 0..<4 { w.bytes([40, 50, 60, 0]) }
        }
        appendPDU(0x000C) { w in // END_FRAME 1
            w.u32le(1)
        }

        // Wrap in DYNVC_DATA (id=2) + ZGFX single uncompressed (0xE0, 0x04).
        var dyn = WireWriter()
        dyn.u8(0x30)
        dyn.u8(0x02)
        dyn.u8(0xE0)
        dyn.u8(0x04)
        dyn.bytes(pdus.data)

        let (_, actions) = try channels.receive(dyn.data, framebuffer: &fb)
        #expect(actions == [.endFrame(frameID: 1, totalFramesDecoded: 1, hadDamage: true)])
        #expect(!channels.isInsideGraphicsFrame)
        #expect(Array(fb!.pixels[0..<4]) == [10, 20, 30, 0xFF])
        #expect(Array(fb!.pixels[8..<12]) == [40, 50, 60, 0xFF])

        let ack = try #require(channels.frameAcknowledgeMessage(frameID: 1, totalFramesDecoded: 1))
        #expect(ack.count == 22)
        var r = WireReader(Data(ack.dropFirst(2)))
        #expect(try r.u16le() == 0x000D)
        #expect(try r.u16le() == 0)
        #expect(try r.u32le() == 20)
        #expect(try r.u32le() == 0)
        #expect(try r.u32le() == 1)
        #expect(try r.u32le() == 1)
    }

    @Test func graphicsPipelineTracksSplitStartAndEndFrame() throws {
        var channels = DynamicChannels(channel: 1004)
        var fb: Framebuffer? = Framebuffer(width: 4, height: 4)
        let create = Data([0x10, 0x02] + Array(GraphicsPipeline.channelName.utf8) + [0])
        _ = try channels.receive(create, framebuffer: &fb)

        func wrapPDU(_ cmdID: UInt16, _ body: (inout WireWriter) -> Void) -> Data {
            var b = WireWriter()
            body(&b)
            var pdu = WireWriter()
            pdu.u16le(cmdID)
            pdu.u16le(0)
            pdu.u32le(UInt32(8 + b.count))
            pdu.bytes(b.data)
            var dyn = WireWriter()
            dyn.u8(0x30)
            dyn.u8(0x02)
            dyn.u8(0xE0)
            dyn.u8(0x04)
            dyn.bytes(pdu.data)
            return dyn.data
        }

        let (_, startActions) = try channels.receive(wrapPDU(0x000B) { w in w.u32le(0); w.u32le(7) }, framebuffer: &fb)
        #expect(startActions.isEmpty)
        #expect(channels.isInsideGraphicsFrame)

        let (_, endActions) = try channels.receive(wrapPDU(0x000C) { w in w.u32le(7) }, framebuffer: &fb)
        #expect(endActions == [.endFrame(frameID: 7, totalFramesDecoded: 1, hadDamage: false)])
        #expect(!channels.isInsideGraphicsFrame)
    }

    @Test func h264HelpersSplitNALUsAndParseStreams() throws {
        let annexB = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xCE, 0, 0, 0, 1, 0x65, 0x88])
        let nalus = H264Codec.splitAnnexBNALUs(annexB)
        #expect(nalus == [Data([0x67, 0x42]), Data([0x68, 0xCE]), Data([0x65, 0x88])])

        var avc420 = WireWriter()
        avc420.u32le(1)
        avc420.u16le(10); avc420.u16le(20); avc420.u16le(50); avc420.u16le(60)
        avc420.zeros(5)
        avc420.bytes([1, 2, 3])
        let parsed420 = try H264Codec.parseAVC420(avc420.data)
        #expect(parsed420.regionRects == [RDPRect(x: 10, y: 20, width: 40, height: 40)])
        #expect(parsed420.bitstream == Data([1, 2, 3]))

        var avc444 = WireWriter()
        avc444.u32le(UInt32(avc420.count)) // LC = 0
        avc444.bytes(avc420.data)
        avc444.bytes(avc420.data)
        let parsed444 = try H264Codec.parseAVC444(avc444.data)
        #expect(parsed444 == .both(main: parsed420, auxiliary: parsed420))
    }

    @Test func avc420ConvertsNeutralYUVToGrayscaleBGRA() {
        let frame = H264Codec.YUV420Frame(
            width: 2, height: 2,
            y: [200, 200, 200, 200],
            u: [128],
            v: [128])
        let bgra = H264Codec.convertAVC420(frame, width: 2, height: 2, regions: [RDPRect(x: 0, y: 0, width: 2, height: 2)])
        #expect(bgra == [
            200, 200, 200, 0xFF, 200, 200, 200, 0xFF,
            200, 200, 200, 0xFF, 200, 200, 200, 0xFF,
        ])
    }

    @Test func remoteFXConstantIDWTAndColorMatchStandardAndExtrapolate() {
        for extrapolate in [false, true] {
            var y = [Int16](repeating: 0, count: RemoteFX.tileSampleCount)
            let cb = [Int16](repeating: 0, count: RemoteFX.tileSampleCount)
            let cr = [Int16](repeating: 0, count: RemoteFX.tileSampleCount)
            let ll3Count = extrapolate ? 81 : 64
            let ll3Start = RemoteFX.tileSampleCount - ll3Count
            for i in ll3Start..<RemoteFX.tileSampleCount {
                y[i] = 32 // +1 in 11.5 fixed point
            }
            RemoteFX.idwt2D(&y, extrapolate: extrapolate)
            let bgra = RemoteFX.ycbcrToBGRA(y: y, cb: cb, cr: cr)
            #expect(Array(bgra.prefix(4)) == [129, 129, 129, 0xFF])
            #expect(Array(bgra.suffix(4)) == [129, 129, 129, 0xFF])
        }
    }

    @Test func graphicsPipelineDecodesProgressiveTileFirstAndUpgrade() throws {
        var channels = DynamicChannels(channel: 1005)
        var fb: Framebuffer? = Framebuffer(width: 64, height: 64)
        let create = Data([0x10, 0x02] + Array(GraphicsPipeline.channelName.utf8) + [0])
        _ = try channels.receive(create, framebuffer: &fb)

        func buildTileFirst(flags: UInt8) -> Data {
            var tile = WireWriter()
            tile.u16le(0xCCC6) // WBT_TILE_FIRST
            var body = WireWriter()
            body.u8(0); body.u8(0); body.u8(0) // quantIdxY, Cb, Cr
            body.u16le(0); body.u16le(0)       // xIdx, yIdx
            body.u8(0)                         // flags
            body.u8(0)                         // quality index 0
            body.u16le(0); body.u16le(0); body.u16le(0); body.u16le(0)
            tile.u32le(UInt32(6 + body.count))
            tile.bytes(body.data)

            var regionBody = WireWriter()
            regionBody.u8(64)       // tileSize
            regionBody.u16le(1)     // numRects
            regionBody.u8(1)        // numQuant
            regionBody.u8(1)        // numProgQuant
            regionBody.u8(flags)    // region flags (0 or REDUCE_EXTRAPOLATE)
            regionBody.u16le(1)     // numTiles
            regionBody.u32le(UInt32(tile.count))
            // TS_RFX_RECT (0, 0, 64, 64)
            regionBody.u16le(0); regionBody.u16le(0); regionBody.u16le(64); regionBody.u16le(64)
            // RFX_COMPONENT_CODEC_QUANT: all 6 (0x66)
            regionBody.bytes([0x66, 0x66, 0x66, 0x66, 0x66])
            // RFX_PROGRESSIVE_CODEC_QUANT: quality 50, shift +1 on all bands
            regionBody.u8(50)
            for _ in 0..<3 { regionBody.bytes([0x11, 0x11, 0x11, 0x11, 0x11]) }
            regionBody.bytes(tile.data)

            var stream = WireWriter()
            stream.u16le(0xCCC4) // WBT_REGION
            stream.u32le(UInt32(6 + regionBody.count))
            stream.bytes(regionBody.data)
            return stream.data
        }

        func buildTileUpgrade() -> Data {
            var tile = WireWriter()
            tile.u16le(0xCCC7) // WBT_TILE_UPGRADE
            var body = WireWriter()
            body.u8(0); body.u8(0); body.u8(0)
            body.u16le(0); body.u16le(0)
            body.u8(0xFF) // full quality
            body.u16le(0); body.u16le(0)
            body.u16le(0); body.u16le(0)
            body.u16le(0); body.u16le(0)
            tile.u32le(UInt32(6 + body.count))
            tile.bytes(body.data)

            var regionBody = WireWriter()
            regionBody.u8(64)
            regionBody.u16le(1)
            regionBody.u8(1)
            regionBody.u8(0)
            regionBody.u8(0x01)
            regionBody.u16le(1)
            regionBody.u32le(UInt32(tile.count))
            regionBody.u16le(0); regionBody.u16le(0); regionBody.u16le(64); regionBody.u16le(64)
            regionBody.bytes([0x66, 0x66, 0x66, 0x66, 0x66])
            regionBody.bytes(tile.data)

            var stream = WireWriter()
            stream.u16le(0xCCC4)
            stream.u32le(UInt32(6 + regionBody.count))
            stream.bytes(regionBody.data)
            return stream.data
        }

        func sendWireToSurface2(frameID: UInt32, payload: Data) throws -> [GraphicsPipeline.Action] {
            var pdus = WireWriter()
            func appendPDU(_ cmdID: UInt16, _ body: (inout WireWriter) -> Void) {
                var b = WireWriter()
                body(&b)
                pdus.u16le(cmdID)
                pdus.u16le(0)
                pdus.u32le(UInt32(8 + b.count))
                pdus.bytes(b.data)
            }
            if frameID == 1 {
                appendPDU(0x0009) { w in w.u16le(1); w.u16le(64); w.u16le(64); w.u8(0x20) }
                appendPDU(0x000F) { w in w.u16le(1); w.u16le(0); w.u32le(0); w.u32le(0) }
            }
            appendPDU(0x000B) { w in w.u32le(0); w.u32le(frameID) }
            appendPDU(0x0002) { w in // WIRE_TO_SURFACE_2 (CAPROGRESSIVE)
                w.u16le(1); w.u16le(0x0009); w.u32le(7); w.u8(0x20)
                w.u32le(UInt32(payload.count))
                w.bytes(payload)
            }
            appendPDU(0x000C) { w in w.u32le(frameID) }

            var dyn = WireWriter()
            dyn.u8(0x30); dyn.u8(0x02); dyn.u8(0xE0); dyn.u8(0x04); dyn.bytes(pdus.data)
            let (_, actions) = try channels.receive(dyn.data, framebuffer: &fb)
            return actions
        }

        let actions1 = try sendWireToSurface2(frameID: 1, payload: buildTileFirst(flags: 0x01))
        #expect(actions1 == [.endFrame(frameID: 1, totalFramesDecoded: 1, hadDamage: true)])
        #expect(Array(fb!.pixels[0..<4]) == [128, 128, 128, 0xFF])

        let actions2 = try sendWireToSurface2(frameID: 2, payload: buildTileUpgrade())
        #expect(actions2 == [.endFrame(frameID: 2, totalFramesDecoded: 2, hadDamage: true)])
        #expect(Array(fb!.pixels[0..<4]) == [128, 128, 128, 0xFF])
    }

    @Test func remoteFXRLGR1DecodesRunAndValues() {
        // k = 1, kr = 1: bit 0 = 1 (end RL run), bit 1 = 1 (run of 1 zero),
        // bit 2 = 0 (+), bit 3 = 0 (vk=0), bit 4 = 0 (mag_rem=0 -> +1),
        // remaining bits 0 -> k=0 GR zeros at indices 2 and 3.
        let decoded = RemoteFX.decodeRLGR(mode: .rlgr1, data: Data([0xC0]), count: 4)
        #expect(decoded == [0, 1, 0, 0])
    }

    @Test func remoteFXRLGRDecodesGRModeAndLargeUnaryCodes() {
        // RLGR1 GR mode: +1 drops to GR (kp=2), -1 lowers kp->0, zeroes raise kp->3->6->9 (RL k=1),
        // then 0 run emits [0, 0] and +1.
        let rlgr1 = RemoteFX.decodeRLGR(
            mode: .rlgr1,
            data: Data([0x84, 0x10]),
            count: 8
        )
        #expect(rlgr1 == [1, -1, 0, 0, 0, 0, 0, 1])

        // RLGR3 GR mode: +1 drops to GR (kp=2), (+1,-1) lowers kp->0, two (0,0) pairs raise kp->6->12 (RL k=1),
        // then 0 run emits [0, 0] and +1.
        let rlgr3 = RemoteFX.decodeRLGR(
            mode: .rlgr3,
            data: Data([0x87, 0x41, 0x00]),
            count: 10
        )
        #expect(rlgr3 == [1, 1, -1, 0, 0, 0, 0, 0, 0, 1])

        // Regression test for unary quotient >= 32 (e.g. LL3[0] = -66 when kr = 0 -> vk = 65).
        let large = RemoteFX.decodeRLGR(
            mode: .rlgr1,
            data: Data([0x80, 0x00, 0x00, 0x3D, 0x87, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]),
            count: 4096
        )
        #expect(large[0] == 1)
        #expect(large[4015] == -66)
        #expect(large[4016] == 0)
    }

    @Test func remoteFXUpgradeReadsLL3RawFirstAndDiffPreservesScale() throws {
        func buildFirst(tileFlags: UInt8) -> Data {
            var tile = WireWriter()
            tile.u16le(0xCCC6)
            var body = WireWriter()
            body.u8(0); body.u8(0); body.u8(0)
            body.u16le(0); body.u16le(0)
            body.u8(tileFlags)
            body.u8(0)
            body.u16le(0); body.u16le(0); body.u16le(0); body.u16le(0)
            tile.u32le(UInt32(6 + body.count))
            tile.bytes(body.data)

            var regionBody = WireWriter()
            regionBody.u8(64)
            regionBody.u16le(1)
            regionBody.u8(1)
            regionBody.u8(1)
            regionBody.u8(0x00) // standard 8x8 LL3
            regionBody.u16le(1)
            regionBody.u32le(UInt32(tile.count))
            regionBody.u16le(0); regionBody.u16le(0); regionBody.u16le(64); regionBody.u16le(64)
            regionBody.bytes([0x66, 0x66, 0x66, 0x66, 0x66])
            regionBody.u8(50)
            for _ in 0..<3 { regionBody.bytes([0x11, 0x11, 0x11, 0x11, 0x11]) }
            regionBody.bytes(tile.data)

            var stream = WireWriter()
            stream.u16le(0xCCC4)
            stream.u32le(UInt32(6 + regionBody.count))
            stream.bytes(regionBody.data)
            return stream.data
        }

        func buildLL3Upgrade() -> Data {
            // 64 raw 1-bits -> +1 on all 64 LL3 coefficients when LL3 comes first.
            let yRaw = [UInt8](repeating: 0xFF, count: 8)
            var tile = WireWriter()
            tile.u16le(0xCCC7)
            var body = WireWriter()
            body.u8(0); body.u8(0); body.u8(0)
            body.u16le(0); body.u16le(0)
            body.u8(0xFF) // bitPos -> 0 (numBits = 1)
            body.u16le(0); body.u16le(UInt16(yRaw.count))
            body.u16le(0); body.u16le(0)
            body.u16le(0); body.u16le(0)
            body.bytes(yRaw)
            tile.u32le(UInt32(6 + body.count))
            tile.bytes(body.data)

            var regionBody = WireWriter()
            regionBody.u8(64)
            regionBody.u16le(1)
            regionBody.u8(1)
            regionBody.u8(0)
            regionBody.u8(0x00)
            regionBody.u16le(1)
            regionBody.u32le(UInt32(tile.count))
            regionBody.u16le(0); regionBody.u16le(0); regionBody.u16le(64); regionBody.u16le(64)
            regionBody.bytes([0x66, 0x66, 0x66, 0x66, 0x66])
            regionBody.bytes(tile.data)

            var stream = WireWriter()
            stream.u16le(0xCCC4)
            stream.u32le(UInt32(6 + regionBody.count))
            stream.bytes(regionBody.data)
            return stream.data
        }

        var ctx = RemoteFX.ContextState()
        let firstTiles = try RemoteFX.decodeProgressive(buildFirst(tileFlags: 0x00), context: &ctx)
        #expect(firstTiles.count == 1)
        #expect(Array(firstTiles[0].pixels.prefix(4)) == [128, 128, 128, 0xFF])

        let upgradeTiles = try RemoteFX.decodeProgressive(buildLL3Upgrade(), context: &ctx)
        #expect(upgradeTiles.count == 1)
        #expect(Array(upgradeTiles[0].pixels.prefix(4)) == [129, 129, 129, 0xFF])

        // Diff frame with new bitPos=1 and zero delta must preserve prior +1 reference at bitPos=0.
        let diffTiles = try RemoteFX.decodeProgressive(buildFirst(tileFlags: 0x01), context: &ctx)
        #expect(diffTiles.count == 1)
        #expect(Array(diffTiles[0].pixels.prefix(4)) == [129, 129, 129, 0xFF])
    }

    @Test func graphicsPipelineClearsMappingWhenSurfaceIDReused() throws {
        var channels = DynamicChannels(channel: 1005)
        var fb: Framebuffer? = Framebuffer(width: 64, height: 64)
        let createDyn = Data([0x10, 0x02] + Array(GraphicsPipeline.channelName.utf8) + [0])
        _ = try channels.receive(createDyn, framebuffer: &fb)

        func makeSegment(_ build: (inout WireWriter) -> Void) -> Data {
            var pdus = WireWriter()
            build(&pdus)
            var seg = Data([0xE0, 0x04]) // single, uncompressed
            seg.append(pdus.data)
            return Data([0x30, 0x02]) + seg
        }

        func appendPDU(_ pdus: inout WireWriter, _ cmdID: UInt16, _ body: (inout WireWriter) -> Void) {
            var b = WireWriter()
            body(&b)
            pdus.u16le(cmdID); pdus.u16le(0); pdus.u32le(UInt32(8 + b.count)); pdus.bytes(b.data)
        }

        // Create surface 1 and map it at (10, 10), then recreate surface 1 and solid-fill before remapping.
        let first = makeSegment { pdus in
            appendPDU(&pdus, 0x0009) { w in w.u16le(1); w.u16le(16); w.u16le(16); w.u8(0x20) }
            appendPDU(&pdus, 0x000F) { w in w.u16le(1); w.u16le(0); w.u32le(10); w.u32le(10) }
        }
        _ = try channels.receive(first, framebuffer: &fb)
        _ = fb?.takeDamage()

        let recreated = makeSegment { pdus in
            appendPDU(&pdus, 0x0009) { w in w.u16le(1); w.u16le(32); w.u16le(32); w.u8(0x20) }
            appendPDU(&pdus, 0x0004) { w in
                w.u16le(1); w.u8(0x11); w.u8(0x22); w.u8(0x33); w.u8(0xFF)
                w.u16le(1); w.u16le(0); w.u16le(0); w.u16le(4); w.u16le(4)
            }
        }
        _ = try channels.receive(recreated, framebuffer: &fb)
        #expect(fb?.hasDamage == false)
    }

    @Test func avc444SingleStreamIgnoresOversizedUnusedLength() throws {
        var avc420 = WireWriter()
        avc420.u32le(1) // 1 region
        avc420.u16le(0); avc420.u16le(0); avc420.u16le(64); avc420.u16le(64)
        avc420.bytes([0, 0, 0, 0, 0]) // quant metadata
        avc420.bytes([0x00, 0x00, 0x00, 0x01, 0x65]) // dummy IDR NALU

        var mainOnlyPayload = WireWriter()
        mainOnlyPayload.u32le(0x4000_FFFF) // LC=1 with non-matching unused length
        mainOnlyPayload.bytes(avc420.data)
        guard case .mainOnly(let mainStream) = try H264Codec.parseAVC444(mainOnlyPayload.data) else {
            Issue.record("expected mainOnly AVC444 stream")
            return
        }
        #expect(mainStream.regionRects == [RDPRect(x: 0, y: 0, width: 64, height: 64)])
        #expect(mainStream.bitstream == Data([0x00, 0x00, 0x00, 0x01, 0x65]))

        var auxOnlyPayload = WireWriter()
        auxOnlyPayload.u32le(0x8000_FFFF) // LC=2 with non-matching unused length
        auxOnlyPayload.bytes(avc420.data)
        guard case .auxiliaryOnly(let auxStream) = try H264Codec.parseAVC444(auxOnlyPayload.data) else {
            Issue.record("expected auxiliaryOnly AVC444 stream")
            return
        }
        #expect(auxStream.regionRects == [RDPRect(x: 0, y: 0, width: 64, height: 64)])
    }
}
