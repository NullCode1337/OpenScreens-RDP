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
}
