import Foundation

/// Decodes Microsoft RemoteFX (`CAVIDEO` `[MS-RDPRFX]`) and RemoteFX
/// Progressive (`CAPROGRESSIVE` `[MS-RDPEGFX]`) bitmap streams into BGRA tiles.
enum RemoteFX {

    static let tileSize = 64
    static let tileSampleCount = tileSize * tileSize

    struct DecodedTile: Equatable {
        var x: Int
        var y: Int
        var pixels: [UInt8]
        var clipRects: [RDPRect]
    }

    enum EntropyMode: Sendable {
        case rlgr1
        case rlgr3
    }

    /// Persistent tile state across `WBT_TILE_FIRST` and `WBT_TILE_UPGRADE` passes.
    struct TileState {
        /// Reference DWT coefficients from committed prior frames (`bitPos = 0` scale).
        var yRef: [Int32]
        var cbRef: [Int32]
        var crRef: [Int32]
        /// Current progressive pass coefficients at `bitPos` scale.
        var yPass: [Int16]
        var cbPass: [Int16]
        var crPass: [Int16]
        var ySign: [Int8]
        var cbSign: [Int8]
        var crSign: [Int8]
        var yBitPos: [Int]
        var cbBitPos: [Int]
        var crBitPos: [Int]
        var yDiff: Bool
        var cbDiff: Bool
        var crDiff: Bool
        var extrapolate: Bool

        init(extrapolate: Bool) {
            self.yRef = [Int32](repeating: 0, count: tileSampleCount)
            self.cbRef = [Int32](repeating: 0, count: tileSampleCount)
            self.crRef = [Int32](repeating: 0, count: tileSampleCount)
            self.yPass = [Int16](repeating: 0, count: tileSampleCount)
            self.cbPass = [Int16](repeating: 0, count: tileSampleCount)
            self.crPass = [Int16](repeating: 0, count: tileSampleCount)
            self.ySign = [Int8](repeating: 0, count: tileSampleCount)
            self.cbSign = [Int8](repeating: 0, count: tileSampleCount)
            self.crSign = [Int8](repeating: 0, count: tileSampleCount)
            self.yBitPos = [Int](repeating: 0, count: 10)
            self.cbBitPos = [Int](repeating: 0, count: 10)
            self.crBitPos = [Int](repeating: 0, count: 10)
            self.yDiff = false
            self.cbDiff = false
            self.crDiff = false
            self.extrapolate = extrapolate
        }
    }

    struct TileKey: Hashable {
        var xIdx: UInt16
        var yIdx: UInt16
    }

    struct ContextState {
        var tiles: [TileKey: TileState] = [:]
    }

    private struct QuantTable {
        /// Stored in `[HL1, LH1, HH1, HL2, LH2, HH2, HL3, LH3, HH3, LL3]` order.
        var bands: [Int]
    }

    private struct ProgQuantEntry {
        var quality: UInt8
        var y: QuantTable
        var cb: QuantTable
        var cr: QuantTable
    }

    // MARK: - Block Types

    private enum ProgressiveBlockType {
        static let sync: UInt16 = 0xCCC0
        static let frameBegin: UInt16 = 0xCCC1
        static let frameEnd: UInt16 = 0xCCC2
        static let context: UInt16 = 0xCCC3
        static let region: UInt16 = 0xCCC4
        static let tileSimple: UInt16 = 0xCCC5
        static let tileFirst: UInt16 = 0xCCC6
        static let tileUpgrade: UInt16 = 0xCCC7
    }

    private enum ClassicBlockType {
        static let sync: UInt16 = 0xCCC0
        static let codecVersions: UInt16 = 0xCCC1
        static let channels: UInt16 = 0xCCC2
        static let context: UInt16 = 0xCCC3
        static let frameBegin: UInt16 = 0xCCC4
        static let frameEnd: UInt16 = 0xCCC5
        static let region: UInt16 = 0xCCC6
        static let extensionBlock: UInt16 = 0xCCC7
        static let tileSetSubtype: UInt16 = 0xCAC2
        static let tile: UInt16 = 0xCAC3
    }

    /// Coefficient slice lengths for `[HL1, LH1, HH1, HL2, LH2, HH2, HL3, LH3, HH3, LL3]`.
    private static let standardBandCounts = [1024, 1024, 1024, 256, 256, 256, 64, 64, 64, 64]
    private static let extrapolateBandCounts = [1023, 1023, 961, 272, 272, 256, 72, 72, 64, 81]
    /// `[MS-RDPEGFX]` upgrade pass iterates `[LL3, HL3, LH3, HH3, HL2, LH2, HH2, HL1, LH1, HH1]`.
    private static let upgradeBandOrder = [9, 6, 7, 8, 3, 4, 5, 0, 1, 2]

    // MARK: - Progressive Decoder ([MS-RDPEGFX] CAPROGRESSIVE)

    static func decodeProgressive(
        _ data: Data,
        context: inout ContextState
    ) throws -> [DecodedTile] {
        var r = WireReader(data)
        var decodedTiles: [DecodedTile] = []

        while r.remaining >= 6 {
            let blockType = try r.u16le("an RFX_PROGRESSIVE block type")
            let blockLen = Int(try r.u32le("an RFX_PROGRESSIVE block length"))
            guard blockLen >= 6 else {
                throw RDPError.malformed("an RFX_PROGRESSIVE block of \(blockLen) bytes")
            }
            var body = try r.sub(blockLen - 6, "an RFX_PROGRESSIVE block body")
            if blockType == ProgressiveBlockType.region {
                let tiles = try decodeProgressiveRegion(&body, context: &context)
                decodedTiles.append(contentsOf: tiles)
            }
        }
        return decodedTiles
    }

    private static func decodeProgressiveRegion(
        _ r: inout WireReader,
        context: inout ContextState
    ) throws -> [DecodedTile] {
        let _ = try r.u8("the RFX_PROGRESSIVE tile size")
        let numRects = Int(try r.u16le("the RFX_PROGRESSIVE rect count"))
        let numQuant = Int(try r.u8("the RFX_PROGRESSIVE quant count"))
        let numProgQuant = Int(try r.u8("the RFX_PROGRESSIVE progQuant count"))
        let flags = try r.u8("the RFX_PROGRESSIVE region flags")
        let numTiles = Int(try r.u16le("the RFX_PROGRESSIVE tile count"))
        let tileDataSize = Int(try r.u32le("the RFX_PROGRESSIVE tile data size"))

        let extrapolate = (flags & 0x01) != 0

        var rects: [RDPRect] = []
        rects.reserveCapacity(numRects)
        for _ in 0..<numRects {
            let x = Int(try r.u16le("an RFX rect x"))
            let y = Int(try r.u16le("an RFX rect y"))
            let w = Int(try r.u16le("an RFX rect width"))
            let h = Int(try r.u16le("an RFX rect height"))
            if w > 0, h > 0 {
                rects.append(RDPRect(x: x, y: y, width: w, height: h))
            }
        }

        var quantVals: [QuantTable] = []
        quantVals.reserveCapacity(numQuant)
        for _ in 0..<numQuant {
            let raw = try r.bytes(5, "an RFX_COMPONENT_CODEC_QUANT")
            quantVals.append(unpackProgressiveQuant(raw))
        }

        var progQuantVals: [ProgQuantEntry] = []
        progQuantVals.reserveCapacity(numProgQuant)
        for _ in 0..<numProgQuant {
            let quality = try r.u8("a progQuant quality")
            let yQ = unpackProgressiveQuant(try r.bytes(5, "a progQuant Y table"))
            let cbQ = unpackProgressiveQuant(try r.bytes(5, "a progQuant Cb table"))
            let crQ = unpackProgressiveQuant(try r.bytes(5, "a progQuant Cr table"))
            progQuantVals.append(ProgQuantEntry(quality: quality, y: yQ, cb: cbQ, cr: crQ))
        }

        var tilesReader = try r.sub(tileDataSize, "the RFX_PROGRESSIVE tiles stream")
        var output: [DecodedTile] = []
        output.reserveCapacity(numTiles)

        for _ in 0..<numTiles {
            guard tilesReader.remaining >= 6 else { break }
            let tileType = try tilesReader.u16le("a tile block type")
            let tileLen = Int(try tilesReader.u32le("a tile block length"))
            guard tileLen >= 6 else {
                throw RDPError.malformed("an RFX_PROGRESSIVE tile of \(tileLen) bytes")
            }
            var tileBody = try tilesReader.sub(tileLen - 6, "an RFX_PROGRESSIVE tile body")

            switch tileType {
            case ProgressiveBlockType.tileSimple:
                if let tile = try decodeTileSimple(
                    &tileBody,
                    extrapolate: extrapolate,
                    quantVals: quantVals,
                    rects: rects,
                    context: &context
                ) {
                    output.append(tile)
                }

            case ProgressiveBlockType.tileFirst:
                if let tile = try decodeTileFirst(
                    &tileBody,
                    extrapolate: extrapolate,
                    quantVals: quantVals,
                    progQuantVals: progQuantVals,
                    rects: rects,
                    context: &context
                ) {
                    output.append(tile)
                }

            case ProgressiveBlockType.tileUpgrade:
                if let tile = try decodeTileUpgrade(
                    &tileBody,
                    extrapolate: extrapolate,
                    quantVals: quantVals,
                    progQuantVals: progQuantVals,
                    rects: rects,
                    context: &context
                ) {
                    output.append(tile)
                }

            default:
                continue
            }
        }
        return output
    }

    private static func decodeTileSimple(
        _ r: inout WireReader,
        extrapolate: Bool,
        quantVals: [QuantTable],
        rects: [RDPRect],
        context: inout ContextState
    ) throws -> DecodedTile? {
        let qYIdx = Int(try r.u8("tile quantIdxY"))
        let qCbIdx = Int(try r.u8("tile quantIdxCb"))
        let qCrIdx = Int(try r.u8("tile quantIdxCr"))
        let xIdx = try r.u16le("tile xIdx")
        let yIdx = try r.u16le("tile yIdx")
        let flags = try r.u8("tile flags")
        let yLen = Int(try r.u16le("tile yLen"))
        let cbLen = Int(try r.u16le("tile cbLen"))
        let crLen = Int(try r.u16le("tile crLen"))
        let tailLen = Int(try r.u16le("tile tailLen"))

        let yData = try r.bytes(yLen, "tile yData")
        let cbData = try r.bytes(cbLen, "tile cbData")
        let crData = try r.bytes(crLen, "tile crData")
        _ = try r.bytes(tailLen, "tile tailData")

        guard let qY = quantVals[safe: qYIdx],
              let qCb = quantVals[safe: qCbIdx],
              let qCr = quantVals[safe: qCrIdx] else {
            return nil
        }

        let key = TileKey(xIdx: xIdx, yIdx: yIdx)
        let isDiff = (flags & 0x01) != 0
        var state = (isDiff ? context.tiles[key] : nil) ?? TileState(extrapolate: extrapolate)

        decodeFirstComponent(
            yData, quant: qY, prog: nil, extrapolate: extrapolate, diff: isDiff, prevExtrapolate: state.extrapolate,
            ref: &state.yRef, pass: &state.yPass, sign: &state.ySign, bitPos: &state.yBitPos, isDiff: &state.yDiff)
        decodeFirstComponent(
            cbData, quant: qCb, prog: nil, extrapolate: extrapolate, diff: isDiff, prevExtrapolate: state.extrapolate,
            ref: &state.cbRef, pass: &state.cbPass, sign: &state.cbSign, bitPos: &state.cbBitPos, isDiff: &state.cbDiff)
        decodeFirstComponent(
            crData, quant: qCr, prog: nil, extrapolate: extrapolate, diff: isDiff, prevExtrapolate: state.extrapolate,
            ref: &state.crRef, pass: &state.crPass, sign: &state.crSign, bitPos: &state.crBitPos, isDiff: &state.crDiff)
        state.extrapolate = extrapolate

        context.tiles[key] = state
        return renderTile(xIdx: xIdx, yIdx: yIdx, state: state, rects: rects)
    }

    private static func decodeTileFirst(
        _ r: inout WireReader,
        extrapolate: Bool,
        quantVals: [QuantTable],
        progQuantVals: [ProgQuantEntry],
        rects: [RDPRect],
        context: inout ContextState
    ) throws -> DecodedTile? {
        let qYIdx = Int(try r.u8("tileFirst quantIdxY"))
        let qCbIdx = Int(try r.u8("tileFirst quantIdxCb"))
        let qCrIdx = Int(try r.u8("tileFirst quantIdxCr"))
        let xIdx = try r.u16le("tileFirst xIdx")
        let yIdx = try r.u16le("tileFirst yIdx")
        let flags = try r.u8("tileFirst flags")
        let quality = try r.u8("tileFirst progressiveQuality")
        let yLen = Int(try r.u16le("tileFirst yLen"))
        let cbLen = Int(try r.u16le("tileFirst cbLen"))
        let crLen = Int(try r.u16le("tileFirst crLen"))
        let tailLen = Int(try r.u16le("tileFirst tailLen"))

        let yData = try r.bytes(yLen, "tileFirst yData")
        let cbData = try r.bytes(cbLen, "tileFirst cbData")
        let crData = try r.bytes(crLen, "tileFirst crData")
        _ = try r.bytes(tailLen, "tileFirst tailData")

        guard let qY = quantVals[safe: qYIdx],
              let qCb = quantVals[safe: qCbIdx],
              let qCr = quantVals[safe: qCrIdx] else {
            return nil
        }
        let progEntry: ProgQuantEntry? = quality == 0xFF ? nil : progQuantVals[safe: Int(quality)]

        let key = TileKey(xIdx: xIdx, yIdx: yIdx)
        let isDiff = (flags & 0x01) != 0
        var state = (isDiff ? context.tiles[key] : nil) ?? TileState(extrapolate: extrapolate)

        decodeFirstComponent(
            yData, quant: qY, prog: progEntry?.y, extrapolate: extrapolate, diff: isDiff, prevExtrapolate: state.extrapolate,
            ref: &state.yRef, pass: &state.yPass, sign: &state.ySign, bitPos: &state.yBitPos, isDiff: &state.yDiff)
        decodeFirstComponent(
            cbData, quant: qCb, prog: progEntry?.cb, extrapolate: extrapolate, diff: isDiff, prevExtrapolate: state.extrapolate,
            ref: &state.cbRef, pass: &state.cbPass, sign: &state.cbSign, bitPos: &state.cbBitPos, isDiff: &state.cbDiff)
        decodeFirstComponent(
            crData, quant: qCr, prog: progEntry?.cr, extrapolate: extrapolate, diff: isDiff, prevExtrapolate: state.extrapolate,
            ref: &state.crRef, pass: &state.crPass, sign: &state.crSign, bitPos: &state.crBitPos, isDiff: &state.crDiff)
        state.extrapolate = extrapolate

        context.tiles[key] = state
        return renderTile(xIdx: xIdx, yIdx: yIdx, state: state, rects: rects)
    }

    private static func decodeTileUpgrade(
        _ r: inout WireReader,
        extrapolate: Bool,
        quantVals: [QuantTable],
        progQuantVals: [ProgQuantEntry],
        rects: [RDPRect],
        context: inout ContextState
    ) throws -> DecodedTile? {
        let qYIdx = Int(try r.u8("tileUpgrade quantIdxY"))
        let qCbIdx = Int(try r.u8("tileUpgrade quantIdxCb"))
        let qCrIdx = Int(try r.u8("tileUpgrade quantIdxCr"))
        let xIdx = try r.u16le("tileUpgrade xIdx")
        let yIdx = try r.u16le("tileUpgrade yIdx")
        let quality = try r.u8("tileUpgrade progressiveQuality")
        let ySrlLen = Int(try r.u16le("tileUpgrade ySrlLen"))
        let yRawLen = Int(try r.u16le("tileUpgrade yRawLen"))
        let cbSrlLen = Int(try r.u16le("tileUpgrade cbSrlLen"))
        let cbRawLen = Int(try r.u16le("tileUpgrade cbRawLen"))
        let crSrlLen = Int(try r.u16le("tileUpgrade crSrlLen"))
        let crRawLen = Int(try r.u16le("tileUpgrade crRawLen"))

        let ySrl = try r.bytes(ySrlLen, "tileUpgrade ySrlData")
        let yRaw = try r.bytes(yRawLen, "tileUpgrade yRawData")
        let cbSrl = try r.bytes(cbSrlLen, "tileUpgrade cbSrlData")
        let cbRaw = try r.bytes(cbRawLen, "tileUpgrade cbRawData")
        let crSrl = try r.bytes(crSrlLen, "tileUpgrade crSrlData")
        let crRaw = try r.bytes(crRawLen, "tileUpgrade crRawData")

        let key = TileKey(xIdx: xIdx, yIdx: yIdx)
        guard var state = context.tiles[key],
              let qY = quantVals[safe: qYIdx],
              let qCb = quantVals[safe: qCbIdx],
              let qCr = quantVals[safe: qCrIdx] else {
            return nil
        }
        let progEntry: ProgQuantEntry? = quality == 0xFF ? nil : progQuantVals[safe: Int(quality)]

        upgradeComponent(
            srl: ySrl, raw: yRaw, quant: qY, prog: progEntry?.y, extrapolate: state.extrapolate,
            isDiff: state.yDiff, pass: &state.yPass, sign: &state.ySign, bitPos: &state.yBitPos)
        upgradeComponent(
            srl: cbSrl, raw: cbRaw, quant: qCb, prog: progEntry?.cb, extrapolate: state.extrapolate,
            isDiff: state.cbDiff, pass: &state.cbPass, sign: &state.cbSign, bitPos: &state.cbBitPos)
        upgradeComponent(
            srl: crSrl, raw: crRaw, quant: qCr, prog: progEntry?.cr, extrapolate: state.extrapolate,
            isDiff: state.crDiff, pass: &state.crPass, sign: &state.crSign, bitPos: &state.crBitPos)

        context.tiles[key] = state
        return renderTile(xIdx: xIdx, yIdx: yIdx, state: state, rects: rects)
    }

    // MARK: - Classic Decoder ([MS-RDPRFX] CAVIDEO 0x0003)

    static func decodeClassic(_ data: Data) throws -> [DecodedTile] {
        var r = WireReader(data)
        var rects: [RDPRect] = []
        var output: [DecodedTile] = []

        while r.remaining >= 6 {
            let blockType = try r.u16le("an RFX block type")
            let blockLen = Int(try r.u32le("an RFX block length"))
            guard blockLen >= 6 else {
                throw RDPError.malformed("an RFX block of \(blockLen) bytes")
            }
            var body = try r.sub(blockLen - 6, "an RFX block body")

            switch blockType {
            case ClassicBlockType.region:
                _ = try body.u8("region flags")
                let numRects = Int(try body.u16le("region rect count"))
                rects = []
                rects.reserveCapacity(numRects)
                for _ in 0..<numRects {
                    let x = Int(try body.u16le("rfx rect x"))
                    let y = Int(try body.u16le("rfx rect y"))
                    let w = Int(try body.u16le("rfx rect width"))
                    let h = Int(try body.u16le("rfx rect height"))
                    if w > 0, h > 0 {
                        rects.append(RDPRect(x: x, y: y, width: w, height: h))
                    }
                }

            case ClassicBlockType.extensionBlock:
                guard body.remaining >= 4 else { continue }
                _ = try body.u8("codec id")
                _ = try body.u8("channel id")
                let subtype = try body.u16le("codec subtype")
                guard subtype == ClassicBlockType.tileSetSubtype else { continue }
                _ = try body.u16le("tileset id")
                let properties = try body.u16le("tileset properties")
                let entropyFlag = (properties >> 9) & 0x0F
                let mode: EntropyMode = entropyFlag == 0x04 ? .rlgr3 : .rlgr1
                let numQuant = Int(try body.u8("tileset numQuant"))
                _ = try body.u8("tileset tileSize")
                let numTiles = Int(try body.u16le("tileset numTiles"))
                let tilesDataSize = Int(try body.u32le("tileset tilesDataSize"))

                var quantVals: [QuantTable] = []
                quantVals.reserveCapacity(numQuant)
                for _ in 0..<numQuant {
                    quantVals.append(unpackClassicQuant(try rfxQuantBytes(&body)))
                }

                var tilesReader = try body.sub(tilesDataSize, "tileset tiles")
                for _ in 0..<numTiles {
                    guard tilesReader.remaining >= 6 else { break }
                    let tileType = try tilesReader.u16le("tile block type")
                    let tileLen = Int(try tilesReader.u32le("tile block length"))
                    guard tileLen >= 6 else {
                        throw RDPError.malformed("an RFX tile of \(tileLen) bytes")
                    }
                    var tileBody = try tilesReader.sub(tileLen - 6, "tile body")
                    guard tileType == ClassicBlockType.tile else { continue }

                    let qYIdx = Int(try tileBody.u8("tile quantIdxY"))
                    let qCbIdx = Int(try tileBody.u8("tile quantIdxCb"))
                    let qCrIdx = Int(try tileBody.u8("tile quantIdxCr"))
                    let xIdx = try tileBody.u16le("tile xIdx")
                    let yIdx = try tileBody.u16le("tile yIdx")
                    let yLen = Int(try tileBody.u16le("tile yLen"))
                    let cbLen = Int(try tileBody.u16le("tile cbLen"))
                    let crLen = Int(try tileBody.u16le("tile crLen"))

                    let yData = try tileBody.bytes(yLen, "tile yData")
                    let cbData = try tileBody.bytes(cbLen, "tile cbData")
                    let crData = try tileBody.bytes(crLen, "tile crData")

                    guard let qY = quantVals[safe: qYIdx],
                          let qCb = quantVals[safe: qCbIdx],
                          let qCr = quantVals[safe: qCrIdx] else {
                        continue
                    }

                    var y = decodeRLGR(mode: mode, data: yData, count: tileSampleCount)
                    var cb = decodeRLGR(mode: mode, data: cbData, count: tileSampleCount)
                    var cr = decodeRLGR(mode: mode, data: crData, count: tileSampleCount)
                    differentialDecodeLL3(&y, count: 64)
                    differentialDecodeLL3(&cb, count: 64)
                    differentialDecodeLL3(&cr, count: 64)

                    dequantize(&y, quant: qY, extrapolate: false)
                    dequantize(&cb, quant: qCb, extrapolate: false)
                    dequantize(&cr, quant: qCr, extrapolate: false)

                    idwt2D(&y, extrapolate: false)
                    idwt2D(&cb, extrapolate: false)
                    idwt2D(&cr, extrapolate: false)

                    let pixels = ycbcrToBGRA(y: y, cb: cb, cr: cr)
                    output.append(DecodedTile(
                        x: Int(xIdx) * tileSize,
                        y: Int(yIdx) * tileSize,
                        pixels: pixels,
                        clipRects: rects))
                }

            default:
                continue
            }
        }
        return output
    }

    private static func rfxQuantBytes(_ r: inout WireReader) throws -> Data {
        try r.bytes(5, "a TS_RFX_CODEC_QUANT")
    }

    // MARK: - Component Decode / Upgrade / Render

    private static func bandOffsets(extrapolate: Bool) -> [Int] {
        let counts = extrapolate ? extrapolateBandCounts : standardBandCounts
        var offsets = [Int](repeating: 0, count: 10)
        var running = 0
        for b in 0..<10 {
            offsets[b] = running
            running += counts[b]
        }
        return offsets
    }

    private static func decodeFirstComponent(
        _ data: Data,
        quant: QuantTable,
        prog: QuantTable?,
        extrapolate: Bool,
        diff: Bool,
        prevExtrapolate: Bool,
        ref: inout [Int32],
        pass: inout [Int16],
        sign: inout [Int8],
        bitPos: inout [Int],
        isDiff: inout Bool
    ) {
        if diff {
            let prevCounts = prevExtrapolate ? extrapolateBandCounts : standardBandCounts
            let prevOffsets = bandOffsets(extrapolate: prevExtrapolate)
            for b in 0..<10 {
                let shift = bitPos[b]
                let start = prevOffsets[b]
                for i in start..<(start + prevCounts[b]) {
                    ref[i] += Int32(pass[i]) << shift
                }
            }
        } else {
            ref.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        }

        let counts = extrapolate ? extrapolateBandCounts : standardBandCounts
        var decoded = decodeRLGR(mode: .rlgr1, data: data, count: tileSampleCount)
        differentialDecodeLL3(&decoded, count: counts[9])

        pass = decoded
        isDiff = diff
        for i in 0..<tileSampleCount {
            let v = decoded[i]
            sign[i] = v == 0 ? 0 : (v > 0 ? 1 : -1)
        }
        for b in 0..<10 {
            let p = prog?.bands[b] ?? 0
            bitPos[b] = max(0, quant.bands[b] - 6) + p
        }
    }

    private static func upgradeComponent(
        srl: Data,
        raw: Data,
        quant: QuantTable,
        prog: QuantTable?,
        extrapolate: Bool,
        isDiff: Bool,
        pass: inout [Int16],
        sign: inout [Int8],
        bitPos: inout [Int]
    ) {
        let counts = extrapolate ? extrapolateBandCounts : standardBandCounts
        let offsets = bandOffsets(extrapolate: extrapolate)
        var srlDecoder = SRLDecoder(data: srl)
        var rawReader = MSBFirstBitReader(raw)

        for b in upgradeBandOrder {
            let bandOffset = offsets[b]
            let bandCount = counts[b]
            let p = prog?.bands[b] ?? 0
            let targetBitPos = max(0, quant.bands[b] - 6) + p
            let prevBitPos = bitPos[b]
            let numBits = prevBitPos - targetBitPos
            guard numBits > 0 else { continue }

            // In original tiles (`!isDiff`), LL3 upgrade bits are always unsigned raw values.
            if !isDiff && b == 9 {
                for i in bandOffset..<(bandOffset + bandCount) {
                    let mag = rawReader.readBits(numBits)
                    let shifted = Int32(pass[i]) << numBits
                    pass[i] = Int16(clamping: shifted + Int32(mag))
                }
            } else {
                for i in bandOffset..<(bandOffset + bandCount) {
                    let s = sign[i]
                    if s == 0 {
                        let val = srlDecoder.readNext(numBits: numBits)
                        let shifted = Int32(pass[i]) << numBits
                        pass[i] = Int16(clamping: shifted + Int32(val))
                        if val != 0 {
                            sign[i] = val > 0 ? 1 : -1
                        }
                    } else {
                        let mag = rawReader.readBits(numBits)
                        let shifted = Int32(pass[i]) << numBits
                        let delta = Int32(mag)
                        pass[i] = Int16(clamping: s > 0 ? (shifted + delta) : (shifted - delta))
                    }
                }
            }
            bitPos[b] = targetBitPos
        }
    }

    private static func renderTile(
        xIdx: UInt16,
        yIdx: UInt16,
        state: TileState,
        rects: [RDPRect]
    ) -> DecodedTile {
        let counts = state.extrapolate ? extrapolateBandCounts : standardBandCounts
        var yWork = composeForIDWT(ref: state.yRef, pass: state.yPass, bitPos: state.yBitPos, bandCounts: counts)
        var cbWork = composeForIDWT(ref: state.cbRef, pass: state.cbPass, bitPos: state.cbBitPos, bandCounts: counts)
        var crWork = composeForIDWT(ref: state.crRef, pass: state.crPass, bitPos: state.crBitPos, bandCounts: counts)

        idwt2D(&yWork, extrapolate: state.extrapolate)
        idwt2D(&cbWork, extrapolate: state.extrapolate)
        idwt2D(&crWork, extrapolate: state.extrapolate)

        let pixels = ycbcrToBGRA(y: yWork, cb: cbWork, cr: crWork)
        return DecodedTile(
            x: Int(xIdx) * tileSize,
            y: Int(yIdx) * tileSize,
            pixels: pixels,
            clipRects: rects)
    }

    private static func composeForIDWT(
        ref: [Int32],
        pass: [Int16],
        bitPos: [Int],
        bandCounts: [Int]
    ) -> [Int16] {
        var work = [Int16](repeating: 0, count: tileSampleCount)
        var offset = 0
        for b in 0..<10 {
            let count = bandCounts[b]
            let shift = max(0, bitPos[b])
            for i in offset..<(offset + count) {
                let total = ref[i] + (Int32(pass[i]) << shift)
                work[i] = Int16(clamping: total << 5)
            }
            offset += count
        }
        return work
    }

    // MARK: - Quantization Unpacking & Scaling

    /// `[MS-RDPEGFX]` `RFX_COMPONENT_CODEC_QUANT` (5 bytes -> `HL, LH` order).
    private static func unpackProgressiveQuant(_ bytes: Data) -> QuantTable {
        let b = Array(bytes)
        let q0 = Int(b[0] & 0x0F) // LL3
        let q1 = Int(b[0] >> 4)   // HL3
        let q2 = Int(b[1] & 0x0F) // LH3
        let q3 = Int(b[1] >> 4)   // HH3
        let q4 = Int(b[2] & 0x0F) // HL2
        let q5 = Int(b[2] >> 4)   // LH2
        let q6 = Int(b[3] & 0x0F) // HH2
        let q7 = Int(b[3] >> 4)   // HL1
        let q8 = Int(b[4] & 0x0F) // LH1
        let q9 = Int(b[4] >> 4)   // HH1
        return QuantTable(bands: [q7, q8, q9, q4, q5, q6, q1, q2, q3, q0])
    }

    /// `[MS-RDPRFX]` `TS_RFX_CODEC_QUANT` (5 bytes -> `LH, HL` order).
    private static func unpackClassicQuant(_ bytes: Data) -> QuantTable {
        let b = Array(bytes)
        let q0 = Int(b[0] & 0x0F) // LL3
        let q1 = Int(b[0] >> 4)   // LH3
        let q2 = Int(b[1] & 0x0F) // HL3
        let q3 = Int(b[1] >> 4)   // HH3
        let q4 = Int(b[2] & 0x0F) // LH2
        let q5 = Int(b[2] >> 4)   // HL2
        let q6 = Int(b[3] & 0x0F) // HH2
        let q7 = Int(b[3] >> 4)   // LH1
        let q8 = Int(b[4] & 0x0F) // HL1
        let q9 = Int(b[4] >> 4)   // HH1
        return QuantTable(bands: [q8, q7, q9, q5, q4, q6, q2, q1, q3, q0])
    }

    private static func dequantize(_ coeffs: inout [Int16], quant: QuantTable, extrapolate: Bool) {
        let counts = extrapolate ? extrapolateBandCounts : standardBandCounts
        var offset = 0
        for b in 0..<10 {
            let count = counts[b]
            let shift = max(0, quant.bands[b] - 1)
            if shift > 0 {
                for i in offset..<(offset + count) {
                    coeffs[i] = Int16(clamping: Int32(coeffs[i]) << shift)
                }
            }
            offset += count
        }
    }

    private static func differentialDecodeLL3(_ coeffs: inout [Int16], count: Int) {
        let start = coeffs.count - count
        guard start >= 0, count > 1 else { return }
        for i in (start + 1)..<coeffs.count {
            coeffs[i] = Int16(clamping: Int32(coeffs[i]) + Int32(coeffs[i - 1]))
        }
    }

    // MARK: - RLGR1 / RLGR3 Entropy Decoder ([MS-RDPRFX] 3.1.8.1.7.3.1)

    static func decodeRLGR(mode: EntropyMode, data: Data, count: Int) -> [Int16] {
        var out = [Int16](repeating: 0, count: count)
        guard !data.isEmpty else { return out }

        var bits = MSBFirstBitReader(data)
        var k = 1
        var kp = k << 3
        var kr = 1
        var krp = kr << 3
        var index = 0

        @inline(__always)
        func updateParam(_ param: inout Int, _ delta: Int) -> Int {
            param = min(80, max(0, param + delta))
            return param >> 3
        }

        @inline(__always)
        func readGRCode() -> Int {
            var vk = 0
            while !bits.isAtEnd && vk < 32 && bits.readBit() == 1 {
                vk += 1
            }
            let mag = (vk << kr) | bits.readBits(kr)
            if vk == 0 {
                kr = updateParam(&krp, -2)
            } else if vk != 1 {
                kr = updateParam(&krp, vk)
            }
            return mag
        }

        @inline(__always)
        func from2MagSign(_ twoMs: Int) -> Int16 {
            if (twoMs & 1) == 0 {
                return Int16(clamping: twoMs >> 1)
            } else {
                return Int16(clamping: -((twoMs + 1) >> 1))
            }
        }

        while index < count {
            if bits.isAtEnd { break }
            if k > 0 {
                while index < count {
                    if bits.isAtEnd {
                        index = count
                        break
                    }
                    if bits.readBit() != 0 { break }
                    index += min(1 << k, count - index)
                    k = updateParam(&kp, 4)
                }
                if index < count {
                    let run = min(bits.readBits(k), count - index)
                    index += run
                }
                if index < count {
                    let sign = bits.readBit()
                    let mag = readGRCode() + 1
                    out[index] = Int16(clamping: sign != 0 ? -mag : mag)
                    index += 1
                    k = updateParam(&kp, -6)
                }
            } else {
                let mag = readGRCode()
                if mode == .rlgr1 {
                    if mag == 0 {
                        out[index] = 0
                        index += 1
                        k = updateParam(&kp, -3)
                    } else {
                        out[index] = from2MagSign(mag)
                        index += 1
                        k = updateParam(&kp, 3)
                    }
                } else {
                    let minBits = mag > 0 ? (Int.bitWidth - mag.leadingZeroBitCount) : 0
                    let val1 = minBits > 0 ? bits.readBits(minBits) : 0
                    let val2 = max(0, mag - val1)
                    if val1 != 0 && val2 != 0 {
                        k = updateParam(&kp, 6)
                    } else if val1 == 0 && val2 == 0 {
                        k = updateParam(&kp, -6)
                    }
                    out[index] = from2MagSign(val1)
                    index += 1
                    if index < count {
                        out[index] = from2MagSign(val2)
                        index += 1
                    }
                }
            }
        }
        return out
    }

    // MARK: - SRL Decoder ([MS-RDPEGFX] 3.1.8.1.5)

    private struct SRLDecoder {
        private var bits: MSBFirstBitReader
        private var kp = 8
        private var nz = 0
        private var pendingValue = false

        init(data: Data) {
            self.bits = MSBFirstBitReader(data)
        }

        mutating func readNext(numBits: Int) -> Int16 {
            if nz > 0 {
                nz -= 1
                return 0
            }

            if !pendingValue {
                var zeroRun = 0
                while zeroRun < tileSampleCount {
                    if bits.isAtEnd {
                        nz = tileSampleCount
                        return 0
                    }
                    let k = kp >> 3
                    if bits.readBit() == 0 {
                        zeroRun += 1 << k
                        kp = min(80, kp + 4)
                    } else {
                        if k > 0 {
                            zeroRun += bits.readBits(k)
                        }
                        kp = max(0, kp - 6)
                        break
                    }
                }
                if zeroRun > 0 {
                    nz = zeroRun - 1
                    pendingValue = true
                    return 0
                }
            }

            pendingValue = false
            let signBit = bits.readBit()
            let maxMagnitude = (1 << numBits) - 1
            var mag = 1
            while mag < maxMagnitude && !bits.isAtEnd {
                if bits.readBit() == 1 {
                    break
                }
                mag += 1
            }
            return Int16(clamping: signBit != 0 ? -mag : mag)
        }
    }

    // MARK: - 2D Inverse Discrete Wavelet Transform (5/3 Lifting)

    static func idwt2D(_ buffer: inout [Int16], extrapolate: Bool) {
        if extrapolate {
            // Level 3: HL3(8x9) + LH3(9x8) + HH3(8x8) + LL3(9x9) -> 17x17 at buffer[3807..<4096]
            idwt2DExtrapolateBlock(&buffer, startOffset: 3807, lWidth: 9, hWidth: 8, lHeight: 9, hHeight: 8, padLast: false)
            // Level 2: HL2(16x17) + LH2(17x16) + HH2(16x16) + LL2(17x17) -> 33x33 at buffer[3007..<4096]
            idwt2DExtrapolateBlock(&buffer, startOffset: 3007, lWidth: 17, hWidth: 16, lHeight: 17, hHeight: 16, padLast: false)
            // Level 1: HL1(31x33) + LH1(33x31) + HH1(31x31) + LL1(33x33) -> 64x64 at buffer[0..<4096]
            idwt2DExtrapolateBlock(&buffer, startOffset: 0, lWidth: 33, hWidth: 31, lHeight: 33, hHeight: 31, padLast: true)
        } else {
            idwt2DStandardBlock(&buffer, startOffset: 3840, subbandWidth: 8)
            idwt2DStandardBlock(&buffer, startOffset: 3072, subbandWidth: 16)
            idwt2DStandardBlock(&buffer, startOffset: 0, subbandWidth: 32)
        }
    }

    private static func idwt2DStandardBlock(
        _ buffer: inout [Int16],
        startOffset: Int,
        subbandWidth w: Int
    ) {
        let bandCount = w * w
        let total = w * 2
        let hlOff = startOffset
        let lhOff = startOffset + bandCount
        let hhOff = startOffset + bandCount * 2
        let llOff = startOffset + bandCount * 3

        // Horizontal IDWT: produces interleaved L (w x 2w) and H (w x 2w).
        var horizL = [Int16](repeating: 0, count: w * total)
        var horizH = [Int16](repeating: 0, count: w * total)

        for y in 0..<w {
            let inRow = y * w
            let outRow = y * total

            horizL[outRow] = Int16(clamping: Int(buffer[llOff + inRow]) - ((Int(buffer[hlOff + inRow]) * 2 + 1) >> 1))
            horizH[outRow] = Int16(clamping: Int(buffer[lhOff + inRow]) - ((Int(buffer[hhOff + inRow]) * 2 + 1) >> 1))

            for n in 1..<w {
                let x = n * 2
                let hlPrev = Int(buffer[hlOff + inRow + n - 1])
                let hlCurr = Int(buffer[hlOff + inRow + n])
                horizL[outRow + x] = Int16(clamping: Int(buffer[llOff + inRow + n]) - ((hlPrev + hlCurr + 1) >> 1))

                let hhPrev = Int(buffer[hhOff + inRow + n - 1])
                let hhCurr = Int(buffer[hhOff + inRow + n])
                horizH[outRow + x] = Int16(clamping: Int(buffer[lhOff + inRow + n]) - ((hhPrev + hhCurr + 1) >> 1))
            }

            for n in 0..<(w - 1) {
                let x = n * 2 + 1
                let lAvg = (Int(horizL[outRow + x - 1]) + Int(horizL[outRow + x + 1])) >> 1
                horizL[outRow + x] = Int16(clamping: (Int(buffer[hlOff + inRow + n]) << 1) + lAvg)

                let hAvg = (Int(horizH[outRow + x - 1]) + Int(horizH[outRow + x + 1])) >> 1
                horizH[outRow + x] = Int16(clamping: (Int(buffer[hhOff + inRow + n]) << 1) + hAvg)
            }

            let lastX = (w - 1) * 2 + 1
            horizL[outRow + lastX] = Int16(clamping: (Int(buffer[hlOff + inRow + w - 1]) << 1) + Int(horizL[outRow + lastX - 1]))
            horizH[outRow + lastX] = Int16(clamping: (Int(buffer[hhOff + inRow + w - 1]) << 1) + Int(horizH[outRow + lastX - 1]))
        }

        // Vertical IDWT into buffer[startOffset ..< startOffset + 4 * bandCount].
        for x in 0..<total {
            buffer[startOffset + x] = Int16(clamping: Int(horizL[x]) - ((Int(horizH[x]) * 2 + 1) >> 1))
        }
        for n in 1..<w {
            let yRow = (n * 2) * total
            let prevRow = (n - 1) * total
            let currRow = n * total
            for x in 0..<total {
                let hSum = Int(horizH[prevRow + x]) + Int(horizH[currRow + x])
                buffer[startOffset + yRow + x] = Int16(clamping: Int(horizL[currRow + x]) - ((hSum + 1) >> 1))
            }
        }
        for n in 0..<(w - 1) {
            let oddRow = (n * 2 + 1) * total
            let evenPrev = (n * 2) * total
            let evenNext = (n * 2 + 2) * total
            let hRow = n * total
            for x in 0..<total {
                let avg = (Int(buffer[startOffset + evenPrev + x]) + Int(buffer[startOffset + evenNext + x])) >> 1
                buffer[startOffset + oddRow + x] = Int16(clamping: (Int(horizH[hRow + x]) << 1) + avg)
            }
        }
        let lastOddRow = ((w - 1) * 2 + 1) * total
        let lastEvenRow = ((w - 1) * 2) * total
        let lastHRow = (w - 1) * total
        for x in 0..<total {
            buffer[startOffset + lastOddRow + x] = Int16(clamping: (Int(horizH[lastHRow + x]) << 1) + Int(buffer[startOffset + lastEvenRow + x]))
        }
    }

    private static func idwt2DExtrapolateBlock(
        _ buffer: inout [Int16],
        startOffset: Int,
        lWidth: Int,
        hWidth: Int,
        lHeight: Int,
        hHeight: Int,
        padLast: Bool
    ) {
        let hlOff = startOffset
        let lhOff = startOffset + hWidth * lHeight
        let hhOff = hlOff + hWidth * lHeight + lWidth * hHeight
        let llOff = hhOff + hWidth * hHeight

        let effHWidth = padLast ? hWidth + 1 : hWidth
        let effHHeight = padLast ? hHeight + 1 : hHeight
        let fullW = lWidth + effHWidth // 17, 33, or 65
        let fullH = lHeight + effHHeight
        let outW = padLast ? fullW - 1 : fullW
        let outH = padLast ? fullH - 1 : fullH

        // Horizontal 1D extrapolate IDWT for L rows (ll + hl) and H rows (lh + hh).
        var horizL = [Int16](repeating: 0, count: lHeight * outW)
        var horizH = [Int16](repeating: 0, count: effHHeight * outW)

        var rowScratch = [Int16](repeating: 0, count: fullW)
        for y in 0..<lHeight {
            idwt1DExtrapolate(
                low: buffer, lowOffset: llOff + y * lWidth, lowCount: lWidth,
                high: buffer, highOffset: hlOff + y * hWidth, highCount: hWidth,
                padHighZero: padLast, output: &rowScratch)
            for x in 0..<outW { horizL[y * outW + x] = rowScratch[x] }
        }
        for y in 0..<hHeight {
            idwt1DExtrapolate(
                low: buffer, lowOffset: lhOff + y * lWidth, lowCount: lWidth,
                high: buffer, highOffset: hhOff + y * hWidth, highCount: hWidth,
                padHighZero: padLast, output: &rowScratch)
            for x in 0..<outW { horizH[y * outW + x] = rowScratch[x] }
        }
        // If padLast is true, horizH row `hHeight` remains zero per MS-RDPEGFX 3.3.8.2.2.

        // Vertical 1D extrapolate IDWT column by column.
        var lCol = [Int16](repeating: 0, count: lHeight)
        var hCol = [Int16](repeating: 0, count: effHHeight)
        var colOut = [Int16](repeating: 0, count: fullH)
        for x in 0..<outW {
            for y in 0..<lHeight { lCol[y] = horizL[y * outW + x] }
            for y in 0..<effHHeight { hCol[y] = horizH[y * outW + x] }
            idwt1DExtrapolate(
                low: lCol, lowOffset: 0, lowCount: lHeight,
                high: hCol, highOffset: 0, highCount: effHHeight,
                padHighZero: false, output: &colOut)
            for y in 0..<outH {
                buffer[startOffset + y * outW + x] = colOut[y]
            }
        }
    }

    private static func idwt1DExtrapolate(
        low: [Int16],
        lowOffset: Int,
        lowCount: Int,
        high: [Int16],
        highOffset: Int,
        highCount: Int,
        padHighZero: Bool,
        output: inout [Int16]
    ) {
        let m = padHighZero ? highCount + 1 : highCount // lowCount == m + 1
        @inline(__always)
        func hAt(_ i: Int) -> Int {
            if i < 0 { return highCount > 0 ? Int(high[highOffset]) : 0 }
            if i >= highCount { return padHighZero ? 0 : (highCount > 0 ? Int(high[highOffset + highCount - 1]) : 0) }
            return Int(high[highOffset + i])
        }

        for n in 0..<lowCount {
            let hPrev = n == 0 ? hAt(0) : hAt(n - 1)
            let hCurr = n >= m ? hAt(m - 1) : hAt(n)
            output[n * 2] = Int16(clamping: Int(low[lowOffset + n]) - ((hPrev + hCurr + 1) >> 1))
        }
        for n in 0..<m {
            let evenPrev = Int(output[n * 2])
            let evenNext = Int(output[n * 2 + 2])
            output[n * 2 + 1] = Int16(clamping: (hAt(n) << 1) + ((evenPrev + evenNext) >> 1))
        }
    }

    // MARK: - YCbCr -> BGRA ([MS-RDPRFX] 3.1.8.2.5)

    static func ycbcrToBGRA(y: [Int16], cb: [Int16], cr: [Int16]) -> [UInt8] {
        var bgra = [UInt8](repeating: 0xFF, count: tileSampleCount * 4)
        bgra.withUnsafeMutableBufferPointer { out in
            for i in 0..<tileSampleCount {
                let yFixed = Int32(y[i]) + 4096 // (128 << 5)
                let cbFixed = Int32(cb[i])
                let crFixed = Int32(cr[i])

                let r = (yFixed * 4096 + 5745 * crFixed + 65536) >> 17
                let g = (yFixed * 4096 - 1408 * cbFixed - 2926 * crFixed + 65536) >> 17
                let b = (yFixed * 4096 + 7249 * cbFixed + 65536) >> 17

                let o = i * 4
                out[o] = UInt8(clamping: b)
                out[o + 1] = UInt8(clamping: g)
                out[o + 2] = UInt8(clamping: r)
                out[o + 3] = 0xFF
            }
        }
        return bgra
    }
}

private struct MSBFirstBitReader {
    private let bytes: [UInt8]
    private var bitPosition = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    var isAtEnd: Bool {
        bitPosition >= bytes.count * 8
    }

    mutating func readBit() -> Int {
        let byteIdx = bitPosition >> 3
        guard byteIdx < bytes.count else { return 0 }
        let shift = 7 - (bitPosition & 7)
        bitPosition += 1
        return Int((bytes[byteIdx] >> shift) & 1)
    }

    mutating func readBits(_ count: Int) -> Int {
        guard count > 0 else { return 0 }
        var value = 0
        for _ in 0..<count {
            value = (value << 1) | readBit()
        }
        return value
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
