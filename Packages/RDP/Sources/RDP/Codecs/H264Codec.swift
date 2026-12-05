import Foundation
#if canImport(VideoToolbox)
import CoreMedia
import CoreVideo
import VideoToolbox
#endif

/// Decodes MPEG-4 AVC/H.264 streams carried by `[MS-RDPEGFX]`
/// (`AVC420`, `AVC444`, and `AVC444v2`) using `VideoToolbox` on Apple platforms.
enum H264Codec {

    #if canImport(VideoToolbox)
    static let isSupported = true
    #else
    static let isSupported = false
    #endif

    enum Mode: Sendable {
        case avc420
        case avc444
        case avc444v2
    }

    struct AVC420Stream: Equatable {
        var regionRects: [RDPRect]
        var bitstream: Data
    }

    enum AVC444Stream: Equatable {
        case both(main: AVC420Stream, auxiliary: AVC420Stream)
        case mainOnly(AVC420Stream)
        case auxiliaryOnly(AVC420Stream)
    }

    static func parseAVC420(_ data: Data) throws -> AVC420Stream {
        var r = WireReader(data)
        let count = Int(try r.u32le("the AVC420 region count"))
        guard count <= 4096 else {
            throw RDPError.malformed("an AVC420 metablock with \(count) regions")
        }
        var rects: [RDPRect] = []
        rects.reserveCapacity(count)
        for _ in 0..<count {
            let left = Int(try r.u16le("an AVC420 region rect"))
            let top = Int(try r.u16le())
            let right = Int(try r.u16le())
            let bottom = Int(try r.u16le())
            rects.append(RDPRect(
                x: left, y: top,
                width: max(0, right - left),
                height: max(0, bottom - top)))
        }
        try r.skip(count * 5, "the AVC420 quantization metadata")
        return AVC420Stream(regionRects: rects, bitstream: r.rest())
    }

    static func parseAVC444(_ data: Data) throws -> AVC444Stream {
        var r = WireReader(data)
        let info = try r.u32le("the AVC444 stream header")
        let lc = Int(info >> 30)
        let firstLength = Int(info & 0x3FFF_FFFF)
        switch lc {
        case 0:
            let mainData = try r.bytes(firstLength, "the AVC444 main stream")
            if r.remaining < 4 {
                return .mainOnly(try parseAVC420(mainData))
            }
            return .both(main: try parseAVC420(mainData), auxiliary: try parseAVC420(r.rest()))
        case 1:
            let mainData = (firstLength > 0 && firstLength <= r.remaining)
                ? try r.bytes(firstLength, "the AVC444 main stream")
                : r.rest()
            return .mainOnly(try parseAVC420(mainData))
        case 2:
            let auxData = (firstLength > 0 && firstLength <= r.remaining)
                ? try r.bytes(firstLength, "the AVC444 auxiliary stream")
                : r.rest()
            return .auxiliaryOnly(try parseAVC420(auxData))
        default:
            throw RDPError.malformed("an invalid AVC444 LC value \(lc)")
        }
    }

    struct YUV420Frame {
        var width: Int
        var height: Int
        var y: [UInt8]
        var u: [UInt8]
        var v: [UInt8]
        var chromaWidth: Int { (width + 1) / 2 }
        var chromaHeight: Int { (height + 1) / 2 }
    }

    /// Splits an H.264 Annex B byte stream into individual NAL units (without start codes).
    static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = Array(data)
        let count = bytes.count
        var ranges: [Range<Int>] = []
        var naluStart: Int?
        var i = 0
        while i + 2 < count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    if let start = naluStart, start < i {
                        ranges.append(start..<i)
                    }
                    naluStart = i + 3
                    i += 3
                    continue
                } else if i + 3 < count, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                    if let start = naluStart, start < i {
                        ranges.append(start..<i)
                    }
                    naluStart = i + 4
                    i += 4
                    continue
                }
            }
            i += 1
        }
        if let start = naluStart, start < count {
            ranges.append(start..<count)
        }
        return ranges.map { Data(bytes[$0]) }
    }

    /// One surface's H.264 decoding state (main and optional auxiliary stream).
    final class SurfaceDecoder {
        private var main = StreamDecoder()
        private var auxiliary = StreamDecoder()

        func decode(
            mode: Mode,
            payload: Data,
            destinationWidth: Int,
            destinationHeight: Int
        ) throws -> (bgra: [UInt8], regions: [RDPRect])? {
            #if canImport(VideoToolbox)
            switch mode {
            case .avc420:
                let stream = try H264Codec.parseAVC420(payload)
                guard let frame = try main.decode(stream.bitstream) else { return nil }
                let regions = normalizedRegions(stream.regionRects, width: destinationWidth, height: destinationHeight)
                let bgra = H264Codec.convertAVC420(frame, width: destinationWidth, height: destinationHeight, regions: regions)
                return (bgra, regions)

            case .avc444, .avc444v2:
                let parsed = try H264Codec.parseAVC444(payload)
                let v2 = mode == .avc444v2
                let regionsSource: [RDPRect]
                let mainFrame: YUV420Frame?
                let auxFrame: YUV420Frame?

                switch parsed {
                case .both(let mainStream, let auxStream):
                    mainFrame = try main.decode(mainStream.bitstream)
                    auxFrame = try auxiliary.decode(auxStream.bitstream)
                    regionsSource = mainStream.regionRects.isEmpty ? auxStream.regionRects : mainStream.regionRects
                case .mainOnly(let mainStream):
                    mainFrame = try main.decode(mainStream.bitstream)
                    auxFrame = nil
                    regionsSource = mainStream.regionRects
                case .auxiliaryOnly(let auxStream):
                    mainFrame = main.lastFrame
                    auxFrame = try auxiliary.decode(auxStream.bitstream)
                    regionsSource = auxStream.regionRects
                }

                guard let mainFrame else { return nil }
                let regions = normalizedRegions(regionsSource, width: destinationWidth, height: destinationHeight)
                if let auxFrame {
                    let bgra = H264Codec.convertAVC444(
                        main: mainFrame, auxiliary: auxFrame, v2: v2,
                        width: destinationWidth, height: destinationHeight, regions: regions)
                    return (bgra, regions)
                } else {
                    let bgra = H264Codec.convertAVC420(mainFrame, width: destinationWidth, height: destinationHeight, regions: regions)
                    return (bgra, regions)
                }
            }
            #else
            throw RDPError.unsupported("H.264 / AVC graphics decoding on this platform")
            #endif
        }

        private func normalizedRegions(_ rects: [RDPRect], width: Int, height: Int) -> [RDPRect] {
            let bounds = RDPRect(x: 0, y: 0, width: width, height: height)
            if rects.isEmpty { return [bounds] }
            let clipped = rects.map { $0.intersection(bounds) }.filter { !$0.isEmpty }
            return clipped.isEmpty ? [bounds] : clipped
        }
    }

    #if canImport(VideoToolbox)
    private final class DecodedFrameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pixelBuffer: CVPixelBuffer?
        private var status: OSStatus = noErr

        func store(status: OSStatus, imageBuffer: CVImageBuffer?) {
            lock.lock()
            self.status = status
            self.pixelBuffer = imageBuffer
            lock.unlock()
        }

        func take() -> (OSStatus, CVPixelBuffer?) {
            lock.lock()
            defer { lock.unlock() }
            return (status, pixelBuffer)
        }
    }

    private final class StreamDecoder {
        private var sps: Data?
        private var pps: Data?
        private var formatDescription: CMVideoFormatDescription?
        private var session: VTDecompressionSession?
        private(set) var lastFrame: YUV420Frame?

        deinit {
            if let session {
                VTDecompressionSessionInvalidate(session)
            }
        }

        func decode(_ annexB: Data) throws -> YUV420Frame? {
            let nalus = H264Codec.splitAnnexBNALUs(annexB)
            var newSPS: Data?
            var newPPS: Data?
            var slices: [Data] = []

            for nalu in nalus {
                guard let header = nalu.first else { continue }
                switch header & 0x1F {
                case 7: newSPS = nalu
                case 8: newPPS = nalu
                case 1...5: slices.append(nalu)
                default: break
                }
            }

            if let newSPS, let newPPS, (newSPS != sps || newPPS != pps || formatDescription == nil) {
                try configure(sps: newSPS, pps: newPPS)
            } else if let newSPS, newSPS != sps, let existingPPS = pps {
                try configure(sps: newSPS, pps: existingPPS)
            } else if let newPPS, newPPS != pps, let existingSPS = sps {
                try configure(sps: existingSPS, pps: newPPS)
            }

            guard !slices.isEmpty else { return lastFrame }
            guard let formatDescription, let session else {
                throw RDPError.malformed("an H.264 frame without SPS/PPS parameter sets")
            }

            var avcc = Data()
            for slice in slices {
                var length = UInt32(slice.count).bigEndian
                withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
                avcc.append(slice)
            }

            var blockBuffer: CMBlockBuffer?
            let blockStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avcc.count,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &blockBuffer)
            guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
                throw RDPError.malformed("failed to allocate H.264 block buffer (\(blockStatus))")
            }

            let replaceStatus = avcc.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                return CMBlockBufferReplaceDataBytes(
                    with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: avcc.count)
            }
            guard replaceStatus == kCMBlockBufferNoErr else {
                throw RDPError.malformed("failed to copy H.264 block buffer (\(replaceStatus))")
            }

            var sampleBuffer: CMSampleBuffer?
            var sampleSize = avcc.count
            let sampleStatus = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: formatDescription,
                sampleCount: 1,
                sampleTimingEntryCount: 0,
                sampleTimingArray: nil,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer)
            guard sampleStatus == noErr, let sampleBuffer else {
                throw RDPError.malformed("failed to create H.264 sample buffer (\(sampleStatus))")
            }

            let box = DecodedFrameBox()
            var infoFlags = VTDecodeInfoFlags()
            let decodeStatus = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sampleBuffer,
                flags: [],
                infoFlagsOut: &infoFlags
            ) { status, _, imageBuffer, _, _ in
                box.store(status: status, imageBuffer: imageBuffer)
            }
            guard decodeStatus == noErr else {
                throw RDPError.malformed("H.264 VideoToolbox decode failed (\(decodeStatus))")
            }
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            let (callbackStatus, pixelBuffer) = box.take()
            guard callbackStatus == noErr, let pixelBuffer else {
                throw RDPError.malformed("H.264 VideoToolbox output failed (\(callbackStatus))")
            }

            let frame = try extractYUV420(from: pixelBuffer)
            lastFrame = frame
            return frame
        }

        private func configure(sps: Data, pps: Data) throws {
            var description: CMVideoFormatDescription?
            let status = sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw -> OSStatus in
                    guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return kCMFormatDescriptionError_InvalidParameter
                    }
                    let pointers = [spsPtr, ppsPtr]
                    let sizes = [sps.count, pps.count]
                    return pointers.withUnsafeBufferPointer { ptrBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 2,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                formatDescriptionOut: &description)
                        }
                    }
                }
            }
            guard status == noErr, let description else {
                throw RDPError.malformed("invalid H.264 SPS/PPS (\(status))")
            }

            if let existing = session, VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: description) {
                self.sps = sps
                self.pps = pps
                self.formatDescription = description
                return
            }

            if let existing = session {
                VTDecompressionSessionInvalidate(existing)
                session = nil
            }

            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ]
            var newSession: VTDecompressionSession?
            let sessionStatus = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: description,
                decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &newSession)
            guard sessionStatus == noErr, let newSession else {
                throw RDPError.malformed("failed to create H.264 decompression session (\(sessionStatus))")
            }
            self.sps = sps
            self.pps = pps
            self.formatDescription = description
            self.session = newSession
        }

        private func extractYUV420(from pixelBuffer: CVPixelBuffer) throws -> YUV420Frame {
            let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            guard lockStatus == kCVReturnSuccess else {
                throw RDPError.malformed("failed to lock decoded H.264 pixel buffer (\(lockStatus))")
            }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let chromaWidth = (width + 1) / 2
            let chromaHeight = (height + 1) / 2

            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
                throw RDPError.malformed("missing YUV planes in decoded H.264 buffer")
            }
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

            var yPlane = [UInt8](repeating: 0, count: width * height)
            let ySrc = yBase.assumingMemoryBound(to: UInt8.self)
            for row in 0..<height {
                let srcRow = ySrc.advanced(by: row * yStride)
                let dstStart = row * width
                for col in 0..<width {
                    yPlane[dstStart + col] = srcRow[col]
                }
            }

            var uPlane = [UInt8](repeating: 128, count: chromaWidth * chromaHeight)
            var vPlane = [UInt8](repeating: 128, count: chromaWidth * chromaHeight)
            let uvSrc = uvBase.assumingMemoryBound(to: UInt8.self)
            for row in 0..<chromaHeight {
                let srcRow = uvSrc.advanced(by: row * uvStride)
                let dstStart = row * chromaWidth
                for col in 0..<chromaWidth {
                    uPlane[dstStart + col] = srcRow[col * 2]
                    vPlane[dstStart + col] = srcRow[col * 2 + 1]
                }
            }

            return YUV420Frame(width: width, height: height, y: yPlane, u: uPlane, v: vPlane)
        }
    }
    #endif

    // MARK: - Color conversion & AVC444 reconstruction

    static func convertAVC420(
        _ frame: YUV420Frame,
        width: Int,
        height: Int,
        regions: [RDPRect]
    ) -> [UInt8] {
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        let chromaWidth = frame.chromaWidth
        let chromaHeight = frame.chromaHeight

        bgra.withUnsafeMutableBufferPointer { out in
            for rect in regions {
                let maxX = min(rect.maxX, min(width, frame.width))
                let maxY = min(rect.maxY, min(height, frame.height))
                guard rect.x < maxX, rect.y < maxY else { continue }
                for py in rect.y..<maxY {
                    let cy = min(chromaHeight - 1, py >> 1)
                    let yRow = py * frame.width
                    let cRow = cy * chromaWidth
                    var o = (py * width + rect.x) * 4
                    for px in rect.x..<maxX {
                        let cx = min(chromaWidth - 1, px >> 1)
                        let (b, g, r) = yuvToBGRA(
                            y: Int32(frame.y[yRow + px]),
                            u: Int32(frame.u[cRow + cx]),
                            v: Int32(frame.v[cRow + cx]))
                        out[o] = b
                        out[o + 1] = g
                        out[o + 2] = r
                        out[o + 3] = 0xFF
                        o += 4
                    }
                }
            }
        }
        return bgra
    }

    static func convertAVC444(
        main: YUV420Frame,
        auxiliary aux: YUV420Frame,
        v2: Bool,
        width: Int,
        height: Int,
        regions: [RDPRect]
    ) -> [UInt8] {
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        let mainCW = main.chromaWidth
        let mainCH = main.chromaHeight
        let auxCW = aux.chromaWidth
        let auxCH = aux.chromaHeight
        let halfAuxW = aux.width >> 1
        let quarterAuxW = aux.width >> 2

        bgra.withUnsafeMutableBufferPointer { out in
            for rect in regions {
                let maxX = min(rect.maxX, min(width, main.width))
                let maxY = min(rect.maxY, min(height, main.height))
                guard rect.x < maxX, rect.y < maxY else { continue }

                if v2 {
                    for py in rect.y..<maxY {
                        let yRow = py * main.width
                        let by = py & ~1
                        let cy = min(mainCH - 1, by >> 1)
                        let auxRowEven = min(aux.height - 1, by) * aux.width
                        let auxRowOdd = min(aux.height - 1, by + 1) * aux.width
                        let auxCRow = min(auxCH - 1, by >> 1) * auxCW
                        var o = (py * width + rect.x) * 4

                        for px in rect.x..<maxX {
                            let bx = px & ~1
                            let cx = min(mainCW - 1, bx >> 1)
                            let uFiltered = Int32(main.u[cy * mainCW + cx])
                            let vFiltered = Int32(main.v[cy * mainCW + cx])

                            let halfX = bx >> 1
                            let u1: Int32 = halfX < halfAuxW ? Int32(aux.y[auxRowEven + halfX]) : uFiltered
                            let v1: Int32 = (halfAuxW + halfX) < aux.width ? Int32(aux.y[auxRowEven + halfAuxW + halfX]) : vFiltered
                            let u3: Int32 = halfX < halfAuxW ? Int32(aux.y[auxRowOdd + halfX]) : u1
                            let v3: Int32 = (halfAuxW + halfX) < aux.width ? Int32(aux.y[auxRowOdd + halfAuxW + halfX]) : v1

                            let col4 = min(max(0, quarterAuxW - 1), bx >> 2)
                            let u2: Int32
                            let v2Sample: Int32
                            if bx & 2 == 0 {
                                u2 = col4 < auxCW ? Int32(aux.u[auxCRow + col4]) : uFiltered
                                v2Sample = (quarterAuxW + col4) < auxCW ? Int32(aux.u[auxCRow + quarterAuxW + col4]) : vFiltered
                            } else {
                                u2 = col4 < auxCW ? Int32(aux.v[auxCRow + col4]) : uFiltered
                                v2Sample = (quarterAuxW + col4) < auxCW ? Int32(aux.v[auxCRow + quarterAuxW + col4]) : vFiltered
                            }

                            let u: Int32
                            let v: Int32
                            switch (px & 1, py & 1) {
                            case (0, 0):
                                let u0Raw = 4 * uFiltered - u1 - u2 - u3
                                let v0Raw = 4 * vFiltered - v1 - v2Sample - v3
                                u = abs(u0Raw - uFiltered) < 30 ? max(0, min(255, u0Raw)) : uFiltered
                                v = abs(v0Raw - vFiltered) < 30 ? max(0, min(255, v0Raw)) : vFiltered
                            case (1, 0):
                                u = u1; v = v1
                            case (0, 1):
                                u = u2; v = v2Sample
                            default:
                                u = u3; v = v3
                            }

                            let (b, g, r) = yuvToBGRA(y: Int32(main.y[yRow + px]), u: u, v: v)
                            out[o] = b; out[o + 1] = g; out[o + 2] = r; out[o + 3] = 0xFF
                            o += 4
                        }
                    }
                } else {
                    for py in rect.y..<maxY {
                        let yRow = py * main.width
                        var o = (py * width + rect.x) * 4
                        let oddY = (py & 1) != 0
                        let cy = py >> 1
                        let blockRow = (cy >> 3) * 16 + (cy & 7)
                        for px in rect.x..<maxX {
                            let u: Int32
                            let v: Int32
                            if oddY, blockRow + 8 < aux.height, px < aux.width {
                                u = Int32(aux.y[blockRow * aux.width + px])
                                v = Int32(aux.y[(blockRow + 8) * aux.width + px])
                            } else {
                                let cx = px >> 1
                                if (px & 1) == 0 {
                                    let idx = min(mainCH - 1, cy) * mainCW + min(mainCW - 1, cx)
                                    u = Int32(main.u[idx])
                                    v = Int32(main.v[idx])
                                } else {
                                    let idx = min(auxCH - 1, cy) * auxCW + min(auxCW - 1, cx)
                                    u = Int32(aux.u[idx])
                                    v = Int32(aux.v[idx])
                                }
                            }
                            let (b, g, r) = yuvToBGRA(y: Int32(main.y[yRow + px]), u: u, v: v)
                            out[o] = b; out[o + 1] = g; out[o + 2] = r; out[o + 3] = 0xFF
                            o += 4
                        }
                    }
                }
            }
        }
        return bgra
    }

    @inline(__always)
    private static func yuvToBGRA(y: Int32, u: Int32, v: Int32) -> (UInt8, UInt8, UInt8) {
        let uOff = u - 128
        let vOff = v - 128
        let r = y + ((103_206 * vOff + 32_768) >> 16)
        let g = y - ((12_275 * uOff + 30_677 * vOff + 32_768) >> 16)
        let b = y + ((121_609 * uOff + 32_768) >> 16)
        return (UInt8(clamping: b), UInt8(clamping: g), UInt8(clamping: r))
    }
}
