import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import VideoToolbox

/// The video codecs VideoToolbox can take directly.
public enum VideoCodec: String, Sendable, Hashable {
    case h264, hevc, av1, vp9
    /// Anything else (MPEG-4 Part 2, FLV1, MPEG-2, VC-1, ...): software only.
    case other

    init(_ id: AVCodecID) {
        switch id {
        case AV_CODEC_ID_H264: self = .h264
        case AV_CODEC_ID_HEVC: self = .hevc
        case AV_CODEC_ID_AV1: self = .av1
        case AV_CODEC_ID_VP9: self = .vp9
        default: self = .other
        }
    }

    public var cmCodecType: CMVideoCodecType? {
        switch self {
        case .h264: kCMVideoCodecType_H264
        case .hevc: kCMVideoCodecType_HEVC
        case .av1: kCMVideoCodecType_AV1
        case .vp9: kCMVideoCodecType_VP9
        case .other: nil
        }
    }

    var nalCodec: NALUnits.Codec? {
        switch self {
        case .h264: .h264
        case .hevc: .hevc
        default: nil
        }
    }
}

/// Everything the decoders need to know about the selected video stream.
public struct VideoFormat: Sendable {
    public var codec: VideoCodec
    /// FFmpeg codec name, e.g. "hevc".
    public var codecName: String
    public var width: Int
    public var height: Int
    public var bitDepth: Int
    public var color: VideoColor
    public var pixelAspect: Rational?
    /// Display rotation, clockwise degrees: 0, 90, 180 or 270.
    public var rotation: Int
    public var frameRate: Rational?
    /// H.264/HEVC NAL length size in the packets the decoder receives (4 after Annex B conversion).
    public var nalLengthSize: Int?
    /// Packets arrive with start codes and are rewritten to 4-byte lengths before decode.
    public var convertsAnnexB: Bool
    /// hvcC `numTemporalLayers` (HEVC only, 0 when unknown).
    public var hevcTemporalLayers: Int
    /// avcC or hvcC built from Annex B parameter sets. libavcodec gets it as extradata so it parses
    /// the converted, length-prefixed packets the store holds.
    public var convertedConfigurationRecord: Data?
    /// The compressed format description for VideoToolbox; nil for codecs it cannot take.
    public var formatDescription: CMVideoFormatDescription?
    /// The stream's field order (codecpar); VideoToolbox frames of an interlaced stream are
    /// deinterlaced by it.
    public var fieldOrder: FieldOrder = .progressive

    /// ReelCore's description of the stream.
    public var parameters: VideoParameters {
        VideoParameters(
            width: width,
            height: height,
            pixelAspect: pixelAspect,
            frameRate: frameRate,
            bitDepth: bitDepth,
            rotation: rotation,
            color: color.info
        )
    }

    public var frameDuration: MediaTime? { parameters.frameDuration }

    /// True when VideoToolbox reports a hardware decoder for this codec.
    public var isHardwareDecodeSupported: Bool {
        guard let type = codec.cmCodecType, formatDescription != nil else { return false }
        if codec == .vp9 { FormatDescriptionBuilder.registerSupplementalDecoders() }
        return VTIsHardwareDecodeSupported(type)
    }

    /// Rewrites an Annex B packet to length prefixes when the stream needs it; otherwise returns it.
    public func prepare(_ packet: Packet) -> Packet {
        guard convertsAnnexB, let nalCodec = codec.nalCodec, NALUnits.looksLikeAnnexB(packet.bytes) else { return packet }
        let converted = NALUnits.annexBToLengthPrefixed(packet.bytes, codec: nalCodec)
        return Packet(copying: packet, payload: converted) ?? packet
    }

    /// Reference flags of a prepared packet. AV1, VP9 and software codecs report nothing.
    public func pictureFlags(_ packet: Packet) -> NALUnits.PictureFlags {
        guard let nalCodec = codec.nalCodec, let nalLengthSize else { return NALUnits.PictureFlags() }
        return NALUnits.pictureFlags(packet.bytes, lengthSize: nalLengthSize, codec: nalCodec, hevcTemporalLayers: hevcTemporalLayers)
    }

    /// True when a frame that nothing references may be left out of a seek's pre-target decode
    /// (H.264 nal_ref_idc 0, HEVC sub-layer non-reference with one temporal sub-layer).
    public func isDisposable(_ packet: Packet) -> Bool {
        pictureFlags(packet).isDisposable
    }
}

/// Builds Core Media format descriptions from FFmpeg stream parameters (design section 7.3).
public enum FormatDescriptionBuilder {
    private static let supplementalDecodersRegistered: Void = {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
    }()

    /// Registers the VP9 supplemental decoder. Safe to call any number of times.
    public static func registerSupplementalDecoders() {
        supplementalDecodersRegistered
    }

    /// Describes `stream`. `firstPackets` are the stream's first packets in decode order: they supply
    /// Annex B parameter sets when extradata has none, and the first-frame colour probe when
    /// codecpar leaves colour unspecified.
    public static func make(stream: UnsafePointer<AVStream>, firstPackets: [Packet] = []) throws -> VideoFormat {
        guard let parameters = stream.pointee.codecpar else { throw EngineError.noPlayableStream }
        let par = parameters.pointee
        let codec = VideoCodec(par.codec_id)
        let width = Int(par.width)
        let height = Int(par.height)
        guard width > 0, height > 0 else { throw EngineError.openFailed("video stream has no dimensions") }

        var color = VideoColor(codecParameters: parameters)
        if color.needsFrameProbe, let probed = probeColor(parameters: parameters, packets: firstPackets) {
            color = color.filling(from: probed)
        }

        var format = VideoFormat(
            codec: codec,
            codecName: String(cString: avcodec_get_name(par.codec_id)),
            width: width,
            height: height,
            bitDepth: bitDepth(par),
            color: color,
            pixelAspect: pixelAspect(stream),
            rotation: rotation(par),
            frameRate: frameRate(stream),
            nalLengthSize: nil,
            convertsAnnexB: false,
            hevcTemporalLayers: 0,
            convertedConfigurationRecord: nil,
            formatDescription: nil
        )
        format.fieldOrder = FieldOrder(par.field_order)

        var extensions = color.formatExtensions(width: width, height: height)
        if let pixelAspect = format.pixelAspect, pixelAspect.num != pixelAspect.den {
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: Int(pixelAspect.num),
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: Int(pixelAspect.den),
            ] as [CFString: Any]
        }
        let extradata = par.extradata_size > 0 && par.extradata != nil
            ? Data(bytes: par.extradata, count: Int(par.extradata_size)) : Data()

        switch codec {
        case .h264, .hevc:
            let nalCodec: NALUnits.Codec = codec == .h264 ? .h264 : .hevc
            let atomName = codec == .h264 ? "avcC" : "hvcC"
            var record = extradata
            if record.first != 1 {
                // Annex B (ts, raw streams): parameter sets from extradata or the first key packet.
                let sources = [extradata] + firstPackets.filter(\.isKeyframe).prefix(2).map(\.data)
                guard let sets = sources.lazy.compactMap({ NALUnits.parameterSets(inAnnexB: $0, codec: nalCodec) }).first else {
                    throw EngineError.unsupportedCodec("\(format.codecName) without parameter sets")
                }
                record = try configurationRecord(parameterSets: sets, codec: nalCodec)
                format.convertsAnnexB = true
                format.convertedConfigurationRecord = record
            }
            format.nalLengthSize = format.convertsAnnexB ? 4 : NALUnits.nalLengthSize(configurationRecord: record, codec: nalCodec)
            if codec == .hevc { format.hevcTemporalLayers = NALUnits.hevcTemporalLayerCount(hvcC: record) ?? 0 }
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [atomName: record]
        case .av1:
            guard extradata.count >= 4, extradata.first == 0x81 else {
                return format // No av1C: software decode with dav1d.
            }
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["av1C": extradata]
        case .vp9:
            registerSupplementalDecoders()
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["vpcC": vpcC(par, bitDepth: format.bitDepth, color: color)]
        case .other:
            return format
        }

        guard let type = codec.cmCodecType else { return format }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: type,
            width: Int32(width),
            height: Int32(height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            throw MediaStatusError(status: status, operation: "CMVideoFormatDescriptionCreate(\(format.codecName))")
        }
        format.formatDescription = description
        return format
    }

    /// The avcC or hvcC record Core Media builds from raw parameter sets, with 4-byte NAL lengths.
    public static func configurationRecord(parameterSets: [Data], codec: NALUnits.Codec) throws -> Data {
        var description: CMFormatDescription?
        let status: OSStatus = withPointers(parameterSets) { pointers, sizes in
            switch codec {
            case .h264:
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            case .hevc:
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &description
                )
            }
        }
        guard status == noErr, let description else {
            throw MediaStatusError(status: status, operation: "format description from parameter sets")
        }
        let atomName = codec == .h264 ? "avcC" : "hvcC"
        guard let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any],
              let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
              let record = atoms[atomName] as? Data else {
            throw EngineError.unsupportedCodec("no \(atomName) from parameter sets")
        }
        return record
    }

    private static func withPointers<R>(_ sets: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
        let buffers = sets.map { data -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(1, data.count))
            _ = buffer.initialize(from: data)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        return body(buffers.compactMap { buffer in buffer.baseAddress.map { UnsafePointer($0) } }, sets.map(\.count))
    }

    /// VPCodecConfigurationBox payload (version 1, flags 0). FFmpeg does not put vpcC in extradata
    /// for VP9; mkv and mp4 fill codecpar fields instead.
    public static func vpcC(_ par: AVCodecParameters, bitDepth: Int, color: VideoColor) -> Data {
        var chroma: UInt8 = 1 // 4:2:0 colocated with luma
        if let descriptor = av_pix_fmt_desc_get(AVPixelFormat(rawValue: par.format))?.pointee {
            switch (descriptor.log2_chroma_w, descriptor.log2_chroma_h) {
            case (1, 1): chroma = par.chroma_location == AVCHROMA_LOC_LEFT ? 0 : 1
            case (1, 0): chroma = 2
            case (0, 0): chroma = 3
            default: break
            }
        }
        func byte(_ value: UInt32) -> UInt8 { value < 256 ? UInt8(value) : 2 }
        let profile = UInt8(clamping: max(0, par.profile))
        let level = UInt8(clamping: max(0, par.level))
        let fullRange: UInt8 = color.isFullRange ? 1 : 0
        var data = Data([1, 0, 0, 0])
        data.append(contentsOf: [
            profile, level, (UInt8(clamping: bitDepth) << 4) | (chroma << 1) | fullRange,
            byte(color.primaries.rawValue), byte(color.transfer.rawValue), byte(color.matrix.rawValue),
        ])
        data.append(contentsOf: [0, 0]) // codecInitializationDataSize
        return data
    }

    // MARK: Stream properties

    static func bitDepth(_ par: AVCodecParameters) -> Int {
        if let descriptor = av_pix_fmt_desc_get(AVPixelFormat(rawValue: par.format)) {
            return Int(descriptor.pointee.comp.0.depth)
        }
        if par.codec_id == AV_CODEC_ID_HEVC, par.profile == 2 { return 10 }
        return 8
    }

    static func pixelAspect(_ stream: UnsafePointer<AVStream>) -> Rational? {
        var ratio = stream.pointee.sample_aspect_ratio
        if ratio.num <= 0 || ratio.den <= 0 { ratio = stream.pointee.codecpar.pointee.sample_aspect_ratio }
        guard ratio.num > 0, ratio.den > 0 else { return nil }
        return Rational(ratio.num, ratio.den)
    }

    static func frameRate(_ stream: UnsafePointer<AVStream>) -> Rational? {
        for rate in [stream.pointee.avg_frame_rate, stream.pointee.r_frame_rate] where rate.num > 0 && rate.den > 0 {
            return Rational(rate.num, rate.den)
        }
        return nil
    }

    /// Clockwise rotation from the display matrix. `av_display_rotation_get` returns the
    /// counterclockwise angle, so a matrix of +90 means the picture is shown turned 270 clockwise.
    static func rotation(_ par: AVCodecParameters) -> Int {
        guard let side = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX),
              side.pointee.size >= 36 else { return 0 }
        let counterclockwise = av_display_rotation_get(UnsafeRawPointer(side.pointee.data).assumingMemoryBound(to: Int32.self))
        guard counterclockwise.isFinite else { return 0 }
        let quarterTurns = Int((-counterclockwise / 90).rounded())
        return ((quarterTurns % 4) + 4) % 4 * 90
    }

    // MARK: Colour probe

    /// Reads in-band colour and HDR static metadata from the first keyframe without reconstructing
    /// pixels for modern codecs (H.264, HEVC, VP9, AV1), falling back to a one-frame software
    /// decode for legacy codecs.
    public static func probeColor(parameters: UnsafePointer<AVCodecParameters>, packets: [Packet]) -> VideoColor? {
        guard let start = packets.firstIndex(where: \.isKeyframe) else { return nil }
        let codec = VideoCodec(parameters.pointee.codec_id)
        switch codec {
        case .h264, .hevc, .vp9, .av1:
            if let fast = probeColorHeaders(codec: codec, parameters: parameters, keyframe: packets[start]) {
                return fast
            }
        case .other:
            break
        }
        return probeColorByDecoding(parameters: parameters, packets: Array(packets[start...]))
    }

    private static func probeColorByDecoding(parameters: UnsafePointer<AVCodecParameters>, packets: [Packet]) -> VideoColor? {
        guard let context = try? SoftwareVideoDecoder.openCodecContext(parameters: parameters, threads: 1) else { return nil }
        var contextPointer: UnsafeMutablePointer<AVCodecContext>? = context
        defer { avcodec_free_context(&contextPointer) }
        var frame = av_frame_alloc()
        defer { av_frame_free(&frame) }
        guard let frame else { return nil }
        // Drains right after the keyframe: with B-frame reordering the decoder would otherwise
        // decode several more frames before returning one (163 ms instead of 56 on 20 Mbps H.264).
        for packet in packets.prefix(8) {
            guard avcodec_send_packet(context, packet.avPacket) >= 0 else { continue }
            if avcodec_receive_frame(context, frame) >= 0 { return VideoColor(frame: frame) }
            avcodec_send_packet(context, nil)
            if avcodec_receive_frame(context, frame) >= 0 { return VideoColor(frame: frame) }
            return nil
        }
        return nil
    }

    /// Parses bitstream headers (VUI, VP9 frame header, AV1 sequence header) and HDR static
    /// metadata (HEVC/H.264 SEI 137/144, AV1 metadata OBUs) without decoding pixels.
    private static func probeColorHeaders(
        codec: VideoCodec,
        parameters: UnsafePointer<AVCodecParameters>,
        keyframe: Packet
    ) -> VideoColor? {
        var color = VideoColor(codecParameters: parameters)
        switch codec {
        case .vp9:
            guard let header = parseVP9KeyframeHeader(keyframe.bytes) else { return nil }
            return color.filling(from: header.color)
        case .av1:
            guard let parsed = parseStreamHeader(codecID: AV_CODEC_ID_AV1, parameters: parameters, packetBytes: keyframe.bytes) else {
                return nil
            }
            color = color.filling(from: parsed.color)
            return color.filling(from: parseAV1HDRMetadata(keyframe.bytes))
        case .h264, .hevc:
            guard let nalCodec = codec.nalCodec,
                  let vui = parseNALParameterSetColor(parameters: parameters, keyframe: keyframe, codec: nalCodec) else {
                return nil
            }
            color = color.filling(from: vui)
            if color.masteringDisplay == nil || color.contentLightLevel == nil {
                color = color.filling(from: parseSEIHDRMetadata(parameters: parameters, keyframe: keyframe, codec: nalCodec))
            }
            return color
        case .other:
            return nil
        }
    }

    /// Reads H.264/HEVC SPS VUI colour fields via Core Media's parameter-set parser without
    /// opening a software decoder.
    private static func parseNALParameterSetColor(
        parameters: UnsafePointer<AVCodecParameters>,
        keyframe: Packet,
        codec: NALUnits.Codec
    ) -> VideoColor? {
        let par = parameters.pointee
        let extradata = par.extradata_size > 0 && par.extradata != nil
            ? Data(bytes: par.extradata, count: Int(par.extradata_size)) : Data()
        let sets: [Data]
        if extradata.first == 1 {
            sets = extractParameterSets(fromConfigurationRecord: extradata, codec: codec)
        } else {
            sets = [extradata, keyframe.data].lazy.compactMap { NALUnits.parameterSets(inAnnexB: $0, codec: codec) }.first ?? []
        }
        guard !sets.isEmpty else { return nil }
        var description: CMFormatDescription?
        let status: OSStatus = withPointers(sets) { pointers, sizes in
            switch codec {
            case .h264:
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            case .hevc:
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &description
                )
            }
        }
        guard status == noErr, let description,
              let extensions = CMFormatDescriptionGetExtensions(description) as? [CFString: Any] else { return nil }
        return color(fromFormatExtensions: extensions)
    }

    /// Extracts raw SPS/PPS (or VPS/SPS/PPS) NAL payloads from an ISO `avcC` or `hvcC` record.
    private static func extractParameterSets(fromConfigurationRecord data: Data, codec: NALUnits.Codec) -> [Data] {
        var sets: [Data] = []
        data.withUnsafeBytes { raw in
            switch codec {
            case .h264:
                guard raw.count >= 7, raw[0] == 1 else { return }
                var offset = 5
                let spsCount = Int(raw[offset] & 0x1f)
                offset += 1
                for _ in 0..<spsCount {
                    guard offset + 2 <= raw.count else { return }
                    let len = (Int(raw[offset]) << 8) | Int(raw[offset + 1])
                    offset += 2
                    guard offset + len <= raw.count else { return }
                    sets.append(Data(raw[offset..<(offset + len)]))
                    offset += len
                }
                guard offset < raw.count else { return }
                let ppsCount = Int(raw[offset])
                offset += 1
                for _ in 0..<ppsCount {
                    guard offset + 2 <= raw.count else { return }
                    let len = (Int(raw[offset]) << 8) | Int(raw[offset + 1])
                    offset += 2
                    guard offset + len <= raw.count else { return }
                    sets.append(Data(raw[offset..<(offset + len)]))
                    offset += len
                }
            case .hevc:
                guard raw.count >= 23, raw[0] == 1 else { return }
                let arrayCount = Int(raw[22])
                var offset = 23
                for _ in 0..<arrayCount {
                    guard offset + 3 <= raw.count else { return }
                    let nalType = Int(raw[offset] & 0x3f)
                    let nalCount = (Int(raw[offset + 1]) << 8) | Int(raw[offset + 2])
                    offset += 3
                    for _ in 0..<nalCount {
                        guard offset + 2 <= raw.count else { return }
                        let len = (Int(raw[offset]) << 8) | Int(raw[offset + 1])
                        offset += 2
                        guard offset + len <= raw.count else { return }
                        if nalType == 32 || nalType == 33 || nalType == 34 {
                            sets.append(Data(raw[offset..<(offset + len)]))
                        }
                        offset += len
                    }
                }
            }
        }
        return sets
    }

    /// Maps Core Media format-description colour extensions back to `VideoColor` (FFmpeg enums).
    private static func color(fromFormatExtensions extensions: [CFString: Any]) -> VideoColor {
        let primariesMap: [String: AVColorPrimaries] = [
            kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String: AVCOL_PRI_BT709,
            kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String: AVCOL_PRI_BT2020,
            kCMFormatDescriptionColorPrimaries_P3_D65 as String: AVCOL_PRI_SMPTE432,
            kCMFormatDescriptionColorPrimaries_DCI_P3 as String: AVCOL_PRI_SMPTE431,
            kCMFormatDescriptionColorPrimaries_EBU_3213 as String: AVCOL_PRI_BT470BG,
            kCMFormatDescriptionColorPrimaries_SMPTE_C as String: AVCOL_PRI_SMPTE170M,
        ]
        let transferMap: [String: AVColorTransferCharacteristic] = [
            kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String: AVCOL_TRC_BT709,
            kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String: AVCOL_TRC_SMPTE2084,
            kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String: AVCOL_TRC_ARIB_STD_B67,
            kCMFormatDescriptionTransferFunction_Linear as String: AVCOL_TRC_LINEAR,
            kCMFormatDescriptionTransferFunction_sRGB as String: AVCOL_TRC_IEC61966_2_1,
            kCMFormatDescriptionTransferFunction_SMPTE_240M_1995 as String: AVCOL_TRC_SMPTE240M,
            kCMFormatDescriptionTransferFunction_UseGamma as String: AVCOL_TRC_GAMMA22,
        ]
        let matrixMap: [String: AVColorSpace] = [
            kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String: AVCOL_SPC_BT709,
            kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4 as String: AVCOL_SPC_SMPTE170M,
            kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String: AVCOL_SPC_BT2020_NCL,
            kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995 as String: AVCOL_SPC_SMPTE240M,
        ]
        let primaries = (extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String).flatMap { primariesMap[$0] } ?? AVCOL_PRI_UNSPECIFIED
        let transfer = (extensions[kCMFormatDescriptionExtension_TransferFunction] as? String).flatMap { transferMap[$0] } ?? AVCOL_TRC_UNSPECIFIED
        let matrix = (extensions[kCMFormatDescriptionExtension_YCbCrMatrix] as? String).flatMap { matrixMap[$0] } ?? AVCOL_SPC_UNSPECIFIED
        let range: AVColorRange
        if let full = extensions[kCMFormatDescriptionExtension_FullRangeVideo] as? Bool {
            range = full ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG
        } else {
            range = AVCOL_RANGE_UNSPECIFIED
        }
        return VideoColor(primaries: primaries, transfer: transfer, matrix: matrix, range: range)
    }

    /// Header fields extracted by FFmpeg's codec parser (`h264_parser`, `hevc_parser`, `av1_parser`)
    /// without opening a decoder or reconstructing pixels.
    struct ParsedStreamHeader {
        var pixelFormat: AVPixelFormat
        var videoDelay: Int32
        var fieldOrder: AVFieldOrder
        var color: VideoColor
    }

    /// Runs FFmpeg's `AVCodecParserContext` on `parameters` (extradata) and optional packet slices
    /// to read `pix_fmt`, reorder delay (`has_b_frames` or out-of-order POC/B-slices), `field_order`,
    /// and VUI/sequence-header colour fields without opening a decoder or reconstructing pixels.
    static func parseStreamHeader(
        codecID: AVCodecID,
        parameters: UnsafePointer<AVCodecParameters>,
        packetBytes: UnsafeRawBufferPointer?
    ) -> ParsedStreamHeader? {
        parseStreamHeader(codecID: codecID, parameters: parameters, packets: packetBytes.map { [Data($0)] } ?? [])
    }

    static func parseStreamHeader(
        codecID: AVCodecID,
        parameters: UnsafePointer<AVCodecParameters>,
        packets: [Data]
    ) -> ParsedStreamHeader? {
        guard let parser = av_parser_init(codecID) else { return nil }
        defer { av_parser_close(parser) }
        guard let codec = avcodec_find_decoder(codecID),
              let context = avcodec_alloc_context3(codec) else { return nil }
        var contextPointer: UnsafeMutablePointer<AVCodecContext>? = context
        defer { avcodec_free_context(&contextPointer) }
        guard avcodec_parameters_to_context(context, parameters) >= 0 else { return nil }
        parser.pointee.flags |= PARSER_FLAG_COMPLETE_FRAMES
        let padding = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        var outData: UnsafeMutablePointer<UInt8>?
        var outSize: Int32 = 0
        var pixelFormat = context.pointee.pix_fmt
        var fieldOrder = context.pointee.field_order
        var sawReorder = false
        var lastPOC: Int32?
        if packets.isEmpty {
            // Feeding zero bytes triggers extradata (avcC / hvcC / av1C) parsing in FFmpeg's parsers.
            let padded = [UInt8](repeating: 0, count: padding)
            padded.withUnsafeBufferPointer { buf in
                _ = av_parser_parse2(parser, context, &outData, &outSize, buf.baseAddress, 0, reel_av_nopts(), reel_av_nopts(), 0)
            }
            if pixelFormat == AV_PIX_FMT_NONE {
                pixelFormat = context.pointee.pix_fmt != AV_PIX_FMT_NONE
                    ? context.pointee.pix_fmt
                    : AVPixelFormat(rawValue: parser.pointee.format)
            }
            if fieldOrder == AV_FIELD_UNKNOWN {
                fieldOrder = context.pointee.field_order != AV_FIELD_UNKNOWN
                    ? context.pointee.field_order
                    : parser.pointee.field_order
            }
        } else {
            // Pad every input buffer with AV_INPUT_BUFFER_PADDING_SIZE zero bytes as required by
            // av_parser_parse2 (libavcodec/avcodec.h) so SIMD/64-bit RBSP readers never over-read.
            var padded: [UInt8] = []
            for data in packets where !data.isEmpty {
                padded.removeAll(keepingCapacity: true)
                padded.reserveCapacity(data.count + padding)
                padded.append(contentsOf: data)
                padded.append(contentsOf: repeatElement(0, count: padding))
                parser.pointee.output_picture_number = Int32.min
                parser.pointee.pict_type = 0
                parser.pointee.key_frame = -1
                padded.withUnsafeBufferPointer { buf in
                    _ = av_parser_parse2(parser, context, &outData, &outSize, buf.baseAddress, Int32(data.count), reel_av_nopts(), reel_av_nopts(), 0)
                }
                if pixelFormat == AV_PIX_FMT_NONE {
                    pixelFormat = context.pointee.pix_fmt != AV_PIX_FMT_NONE
                        ? context.pointee.pix_fmt
                        : AVPixelFormat(rawValue: parser.pointee.format)
                }
                if fieldOrder == AV_FIELD_UNKNOWN {
                    fieldOrder = context.pointee.field_order != AV_FIELD_UNKNOWN
                        ? context.pointee.field_order
                        : parser.pointee.field_order
                }
                if parser.pointee.key_frame == 1 {
                    lastPOC = nil
                }
                if parser.pointee.pict_type == Int32(AV_PICTURE_TYPE_B.rawValue) {
                    sawReorder = true
                }
                let poc = parser.pointee.output_picture_number
                if poc != Int32.min {
                    if let prev = lastPOC, poc < prev { sawReorder = true }
                    lastPOC = poc
                }
            }
        }
        let color = VideoColor(
            primaries: context.pointee.color_primaries,
            transfer: context.pointee.color_trc,
            matrix: context.pointee.colorspace,
            range: context.pointee.color_range
        )
        let videoDelay = max(context.pointee.has_b_frames, sawReorder ? 1 : 0)
        return ParsedStreamHeader(
            pixelFormat: pixelFormat,
            videoDelay: videoDelay,
            fieldOrder: fieldOrder,
            color: color
        )
    }

    /// Parsed VP9 uncompressed keyframe header (VP9 spec section 6.2.2).
    struct VP9KeyframeHeader {
        var profile: Int32
        var pixelFormat: AVPixelFormat
        var color: VideoColor
    }

    /// Parses the VP9 uncompressed keyframe header from the first bytes of a keyframe packet.
    /// Superframes store their index at the end of the packet, so byte 0 is always the first frame.
    static func parseVP9KeyframeHeader(_ bytes: UnsafeRawBufferPointer) -> VP9KeyframeHeader? {
        guard bytes.count >= 6 else { return nil }
        var bitOffset = 0
        func readBits(_ count: Int) -> Int? {
            guard bitOffset + count <= bytes.count * 8 else { return nil }
            var value = 0
            for _ in 0..<count {
                let byte = bytes[bitOffset >> 3]
                let shift = 7 - (bitOffset & 7)
                value = (value << 1) | Int((byte >> shift) & 1)
                bitOffset += 1
            }
            return value
        }
        guard readBits(2) == 2 else { return nil } // frame_marker
        guard let low = readBits(1), let high = readBits(1) else { return nil }
        let profile = low | (high << 1)
        if profile == 3, readBits(1) != 0 { return nil } // reserved_zero
        guard readBits(1) == 0 else { return nil } // show_existing_frame == 0
        guard readBits(1) == 0 else { return nil } // frame_type == KEY_FRAME
        guard readBits(2) != nil else { return nil } // show_frame, error_resilient_mode
        guard readBits(24) == 0x49_83_42 else { return nil } // frame_sync_code

        let bitDepth: Int
        if profile >= 2 {
            guard let twelveBit = readBits(1) else { return nil }
            bitDepth = twelveBit == 1 ? 12 : 10
        } else {
            bitDepth = 8
        }
        guard let colorSpaceCode = readBits(3) else { return nil }
        // Matches FFmpeg libavcodec/vp9.c `colorspaces[8]`.
        let matrix: AVColorSpace
        switch colorSpaceCode {
        case 1: matrix = AVCOL_SPC_BT470BG
        case 2: matrix = AVCOL_SPC_BT709
        case 3: matrix = AVCOL_SPC_SMPTE170M
        case 4: matrix = AVCOL_SPC_SMPTE240M
        case 5: matrix = AVCOL_SPC_BT2020_NCL
        case 6: matrix = AVCOL_SPC_RESERVED
        case 7: matrix = AVCOL_SPC_RGB
        default: matrix = AVCOL_SPC_UNSPECIFIED
        }
        let range: AVColorRange
        let subsamplingX: Int
        let subsamplingY: Int
        if colorSpaceCode != 7 {
            guard let rangeBit = readBits(1) else { return nil }
            range = rangeBit == 1 ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG
            if profile == 1 || profile == 3 {
                guard let sx = readBits(1), let sy = readBits(1), readBits(1) == 0 else { return nil }
                subsamplingX = sx
                subsamplingY = sy
            } else {
                subsamplingX = 1
                subsamplingY = 1
            }
        } else {
            range = AVCOL_RANGE_JPEG
            subsamplingX = 0
            subsamplingY = 0
        }
        let pixelFormat: AVPixelFormat
        if colorSpaceCode == 7 {
            switch bitDepth {
            case 10: pixelFormat = AV_PIX_FMT_GBRP10LE
            case 12: pixelFormat = AV_PIX_FMT_GBRP12LE
            default: pixelFormat = AV_PIX_FMT_GBRP
            }
        } else {
            switch (bitDepth, subsamplingX, subsamplingY) {
            case (8, 1, 1): pixelFormat = AV_PIX_FMT_YUV420P
            case (8, 1, 0): pixelFormat = AV_PIX_FMT_YUV422P
            case (8, 0, 1): pixelFormat = AV_PIX_FMT_YUV440P
            case (8, 0, 0): pixelFormat = AV_PIX_FMT_YUV444P
            case (10, 1, 1): pixelFormat = AV_PIX_FMT_YUV420P10LE
            case (10, 1, 0): pixelFormat = AV_PIX_FMT_YUV422P10LE
            case (10, 0, 1): pixelFormat = AV_PIX_FMT_YUV440P10LE
            case (10, 0, 0): pixelFormat = AV_PIX_FMT_YUV444P10LE
            case (12, 1, 1): pixelFormat = AV_PIX_FMT_YUV420P12LE
            case (12, 1, 0): pixelFormat = AV_PIX_FMT_YUV422P12LE
            case (12, 0, 1): pixelFormat = AV_PIX_FMT_YUV440P12LE
            case (12, 0, 0): pixelFormat = AV_PIX_FMT_YUV444P12LE
            default: pixelFormat = AV_PIX_FMT_NONE
            }
        }
        return VP9KeyframeHeader(
            profile: Int32(profile),
            pixelFormat: pixelFormat,
            color: VideoColor(matrix: matrix, range: range)
        )
    }

    /// Reads Mastering Display (SEI 137) and Content Light Level (SEI 144) from H.264/HEVC
    /// extradata (`hvcC` SEI arrays) and the first keyframe's NAL units.
    private static func parseSEIHDRMetadata(
        parameters: UnsafePointer<AVCodecParameters>,
        keyframe: Packet,
        codec: NALUnits.Codec
    ) -> VideoColor {
        var result = VideoColor()
        let par = parameters.pointee
        let extradata = par.extradata_size > 0 && par.extradata != nil
            ? Data(bytes: par.extradata, count: Int(par.extradata_size)) : Data()

        func inspectNAL(_ unit: UnsafeRawBufferPointer) {
            guard !unit.isEmpty else { return }
            let nalType = NALUnits.type(of: unit[0], codec: codec)
            let headerBytes: Int
            switch codec {
            case .h264:
                guard nalType == 6 else { return }
                headerBytes = 1
            case .hevc:
                guard nalType == 39 || nalType == 40 else { return }
                headerBytes = 2
            }
            guard unit.count > headerBytes else { return }
            let rbsp = stripEmulationPrevention(unit, from: headerBytes)
            parseSEIPayload(rbsp, into: &result)
        }

        // hvcC extradata can carry prefix SEI arrays (array NAL unit type 39 or 40).
        if codec == .hevc, extradata.count >= 23, extradata[0] == 1 {
            extradata.withUnsafeBytes { raw in
                let arrayCount = Int(raw[22])
                var offset = 23
                for _ in 0..<arrayCount {
                    guard offset + 3 <= raw.count else { break }
                    let arrayType = Int(raw[offset] & 0x3f)
                    let nalCount = (Int(raw[offset + 1]) << 8) | Int(raw[offset + 2])
                    offset += 3
                    for _ in 0..<nalCount {
                        guard offset + 2 <= raw.count else { break }
                        let length = (Int(raw[offset]) << 8) | Int(raw[offset + 1])
                        offset += 2
                        guard offset + length <= raw.count else { break }
                        if arrayType == 39 || arrayType == 40 {
                            inspectNAL(UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + length)]))
                        }
                        offset += length
                    }
                }
            }
        }

        let lengthSize = NALUnits.nalLengthSize(configurationRecord: extradata, codec: codec)
        let bytes = keyframe.bytes
        let units: [Range<Int>]
        if let lengthSize {
            let split = NALUnits.splitLengthPrefixed(bytes, lengthSize: lengthSize)
            units = !split.isEmpty ? split : (NALUnits.looksLikeAnnexB(bytes) ? NALUnits.splitAnnexB(bytes) : [])
        } else {
            units = NALUnits.splitAnnexB(bytes)
        }
        for range in units {
            inspectNAL(UnsafeRawBufferPointer(rebasing: bytes[range]))
            if result.masteringDisplay != nil, result.contentLightLevel != nil { break }
        }
        return result
    }

    /// Removes H.264/HEVC emulation prevention bytes (`00 00 03` -> `00 00`) from a NAL payload.
    private static func stripEmulationPrevention(_ bytes: UnsafeRawBufferPointer, from start: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(max(0, bytes.count - start))
        var zeros = 0
        for index in start..<bytes.count {
            let byte = bytes[index]
            if zeros >= 2, byte == 0x03 {
                zeros = 0
                continue
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// Walks SEI messages in an RBSP buffer, extracting payload types 137 (MDCV) and 144 (CLL).
    private static func parseSEIPayload(_ rbsp: [UInt8], into color: inout VideoColor) {
        var offset = 0
        while offset < rbsp.count {
            if rbsp[offset] == 0x80, offset + 1 == rbsp.count { break }
            var payloadType = 0
            while offset < rbsp.count, rbsp[offset] == 0xff {
                payloadType += 255
                offset += 1
            }
            guard offset < rbsp.count else { break }
            payloadType += Int(rbsp[offset])
            offset += 1

            var payloadSize = 0
            while offset < rbsp.count, rbsp[offset] == 0xff {
                payloadSize += 255
                offset += 1
            }
            guard offset < rbsp.count else { break }
            payloadSize += Int(rbsp[offset])
            offset += 1
            guard offset + payloadSize <= rbsp.count else { break }

            if payloadType == 137, payloadSize >= 24, color.masteringDisplay == nil {
                color.masteringDisplay = Data(rbsp[offset..<(offset + 24)])
            } else if payloadType == 144, payloadSize >= 4, color.contentLightLevel == nil {
                color.contentLightLevel = Data(rbsp[offset..<(offset + 4)])
            }
            offset += payloadSize
        }
    }

    /// Scans AV1 OBUs for `OBU_METADATA` (type 5) carrying `METADATA_TYPE_HDR_CLL` (1) or
    /// `METADATA_TYPE_HDR_MDCV` (2).
    private static func parseAV1HDRMetadata(_ bytes: UnsafeRawBufferPointer) -> VideoColor {
        var color = VideoColor()
        var offset = 0
        while offset < bytes.count {
            let header = bytes[offset]
            offset += 1
            guard (header & 0x80) == 0 else { break }
            let obuType = (header >> 3) & 0x0f
            let hasExtension = (header & 0x04) != 0
            let hasSize = (header & 0x02) != 0
            if hasExtension {
                guard offset < bytes.count else { break }
                offset += 1
            }
            let payloadSize: Int
            if hasSize {
                guard let (size, consumed) = readLEB128(bytes, at: offset, limit: bytes.count), size <= UInt64(bytes.count - offset - consumed) else { break }
                offset += consumed
                payloadSize = Int(size)
            } else {
                payloadSize = bytes.count - offset
            }
            let payloadEnd = offset + payloadSize
            if obuType == 5, payloadSize > 0, let (metaType, consumed) = readLEB128(bytes, at: offset, limit: payloadEnd) {
                let start = offset + consumed
                let remaining = payloadEnd - start
                if metaType == 1, remaining >= 4, color.contentLightLevel == nil {
                    color.contentLightLevel = Data(bytes[start..<(start + 4)])
                } else if metaType == 2, remaining >= 24, color.masteringDisplay == nil {
                    color.masteringDisplay = av1MDCVToISO(bytes, at: start)
                }
            }
            offset = payloadEnd
            if color.masteringDisplay != nil, color.contentLightLevel != nil { break }
        }
        return color
    }

    private static func readLEB128(_ bytes: UnsafeRawBufferPointer, at start: Int, limit: Int) -> (value: UInt64, consumed: Int)? {
        let bound = min(limit, bytes.count)
        var value: UInt64 = 0
        for index in 0..<8 {
            guard start + index < bound else { return nil }
            let byte = bytes[start + index]
            value |= UInt64(byte & 0x7f) << UInt64(index * 7)
            if (byte & 0x80) == 0 { return (value, index + 1) }
        }
        return nil
    }

    /// Converts an AV1 `metadata_hdr_mdcv` payload (primaries in 0.16 fixed point, max luminance
    /// 24.8, min luminance 18.14) into the 24-byte ISO 23001-8 layout Core Media expects.
    private static func av1MDCVToISO(_ bytes: UnsafeRawBufferPointer, at start: Int) -> Data {
        func read16(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 8) | UInt32(bytes[offset + 1])
        }
        func read32(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        }
        func quantizeChroma(_ fixed016: UInt32) -> UInt16 {
            let scaled = (Double(fixed016) / 65_536.0 / 0.00002).rounded()
            return UInt16(clamping: Int64(scaled))
        }
        // AV1 stores primaries in R, G, B order (c = 0, 1, 2); Core Media expects G, B, R.
        let r = (read16(start), read16(start + 2))
        let g = (read16(start + 4), read16(start + 6))
        let b = (read16(start + 8), read16(start + 10))
        let wp = (read16(start + 12), read16(start + 14))
        let maxLum = UInt32(clamping: Int64((Double(read32(start + 16)) / 256.0 / 0.0001).rounded()))
        let minLum = UInt32(clamping: Int64((Double(read32(start + 20)) / 16_384.0 / 0.0001).rounded()))
        var data = Data()
        data.reserveCapacity(24)
        func append16(_ value: UInt16) {
            data.append(UInt8(truncatingIfNeeded: value >> 8))
            data.append(UInt8(truncatingIfNeeded: value))
        }
        func append32(_ value: UInt32) {
            append16(UInt16(truncatingIfNeeded: value >> 16))
            append16(UInt16(truncatingIfNeeded: value))
        }
        for point in [g, b, r, wp] {
            append16(quantizeChroma(point.0))
            append16(quantizeChroma(point.1))
        }
        append32(maxLum)
        append32(minLum)
        return data
    }
}
