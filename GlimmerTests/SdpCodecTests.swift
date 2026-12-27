// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

//
//  SdpCodecTests.swift
//
//  Round-trip + known-answer coverage for the RTSP/SDP codec:
//   - RtspMessage.serialize / parseResponse (wire framing),
//   - SdpScan.attributeUInt (the loose attribute sniffing the C does), and
//   - SdpBuilder.build (a few load-bearing, format-derived attributes + the
//     exact header/attribute/tail framing, including the trailing-space quirks).
//

@testable import GlimmerEngine
import Foundation
import Testing
@testable import Glimmer

struct SdpCodecTests {
    private let settings = IsolatedDefaults()

    // MARK: - RtspMessage.serialize known-answer

    @Test func serializeRequestNoPayload() {
        var msg = RtspMessage(command: "OPTIONS", target: "rtsp://host")
        msg.headers.append(("CSeq", "1"))
        msg.headers.append(("X-GS-ClientVersion", "14"))
        let text = String(data: msg.serialize(), encoding: .utf8)
        #expect(text == "OPTIONS rtsp://host RTSP/1.0\r\nCSeq: 1\r\nX-GS-ClientVersion: 14\r\n\r\n")
    }

    @Test func serializeRequestWithPayload() {
        var msg = RtspMessage(command: "ANNOUNCE", target: "streamid=control")
        msg.headers.append(("CSeq", "3"))
        msg.payload = Data("v=0\r\n".utf8)
        let text = String(data: msg.serialize(), encoding: .utf8)
        // Payload is appended verbatim with NO trailing CRLF added by the serializer.
        #expect(text == "ANNOUNCE streamid=control RTSP/1.0\r\nCSeq: 3\r\n\r\nv=0\r\n")
    }

    // MARK: - parseResponse known-answer + round-trip

    @Test func parseResponseBasic() throws {
        let raw = Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\nSession: ABCDEF;timeout=30\r\n\r\n".utf8)
        let msg = try #require(RtspMessage.parseResponse(raw))
        #expect(msg.statusCode == 200)
        #expect(msg.statusString == "OK")
        #expect(msg.headerValue("CSeq") == "1")
        #expect(msg.headerValue("Session") == "ABCDEF;timeout=30")
        // Case-sensitive lookup (matches C strcmp).
        #expect(msg.headerValue("cseq") == nil)
    }

    @Test func parseResponseWithPayload() throws {
        let raw = Data("RTSP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
        let msg = try #require(RtspMessage.parseResponse(raw))
        #expect(msg.statusCode == 200)
        #expect(msg.payload == Data("hello".utf8))
    }

    @Test func parseResponseMultiWordStatusString() throws {
        let raw = Data("RTSP/1.0 404 Not Found\r\n\r\n".utf8)
        let msg = try #require(RtspMessage.parseResponse(raw))
        #expect(msg.statusCode == 404)
        #expect(msg.statusString == "Not Found")
    }

    @Test func parseResponseRejectsOutOfRangeStatusCodes() throws {
        let oversized = Data("RTSP/1.0 2147483648 Broken\r\n\r\n".utf8)
        let negative = Data("RTSP/1.0 -1 Broken\r\n\r\n".utf8)
        let valid = Data("RTSP/1.0 454 x\r\n\r\n".utf8)

        #expect(try #require(RtspMessage.parseResponse(oversized)).statusCode == 0)
        #expect(try #require(RtspMessage.parseResponse(negative)).statusCode == 0)
        #expect(try #require(RtspMessage.parseResponse(valid)).statusCode == 454)
    }

    @Test func serializeThenParseRoundTrip() throws {
        // Build a response-shaped message by hand, serialize... actually serialize
        // emits a REQUEST line, so round-trip the header semantics via a crafted
        // response string and confirm header values survive the colon-space split.
        let raw = Data("RTSP/1.0 200 OK\r\nA: 1\r\nB: two words\r\nC:nospace\r\n\r\n".utf8)
        let msg = try #require(RtspMessage.parseResponse(raw))
        #expect(msg.headerValue("A") == "1")
        #expect(msg.headerValue("B") == "two words")
        // Only a single leading space is stripped; "C:nospace" has none.
        #expect(msg.headerValue("C") == "nospace")
    }

    // MARK: - SdpScan.attributeUInt

    @Test func attributeUIntDecimal() {
        let sdp = "a=x-ss-general.featureFlags:163 \r\n"
        #expect(SdpScan.attributeUInt(sdp, "x-ss-general.featureFlags") == 163)
    }

    @Test func attributeUIntHex() {
        let sdp = "a=x-nv-video[0].something:0x1A \r\n"
        #expect(SdpScan.attributeUInt(sdp, "x-nv-video[0].something") == 0x1A)
    }

    @Test func attributeUIntMissingReturnsNil() {
        let sdp = "a=x-ss-general.featureFlags:163 \r\n"
        #expect(SdpScan.attributeUInt(sdp, "x-nope.absent") == nil)
    }

    @Test func attributeUIntStopsAtNonToken() {
        // Value followed by a trailing space then CRLF; only digits are consumed.
        let sdp = "a=x-nv-vqos[0].bw.minimumBitrateKbps:50000 \r\nnext"
        #expect(SdpScan.attributeUInt(sdp, "x-nv-vqos[0].bw.minimumBitrateKbps") == 50000)
    }

    @Test func attributeUIntStopsAtTrailingLettersLikeStrtoul() {
        let sdp = "a=x-nv-video[0].something:123abc \r\n"
        #expect(SdpScan.attributeUInt(sdp, "x-nv-video[0].something") == 123)
        let hexSdp = "a=x-nv-video[0].something:0x1Azz \r\n"
        #expect(SdpScan.attributeUInt(hexSdp, "x-nv-video[0].something") == 0x1A)
    }

    @Test func attributeUIntStopsAtNonASCIIDigits() {
        // Swift isNumber accepts Unicode digits; strtoul does not.
        let sdp = "a=x-nv-video[0].something:12² \r\n"
        #expect(SdpScan.attributeUInt(sdp, "x-nv-video[0].something") == 12)
    }

    @Test func scanContains() {
        #expect(SdpScan.contains("foo AV1/90000 bar", "AV1/90000"))
        #expect(!SdpScan.contains("foo bar", "AV1/90000"))
    }

    // MARK: - SdpBuilder.build framing + format-derived attributes

    private func makeConfig(
        width: Int32 = 1920, height: Int32 = 1080, fps: Int32 = 60,
        bitrate: Int32 = 20000, packetSize: Int32 = 1392,
        streamingRemotely: Int32 = 0, audioConfiguration: Int32 = 0x00010002,
        clientRefreshRateX100: Int32 = 6000,
        colorSpace: Int32 = 1, colorRange: Int32 = 0
    ) -> BackendStreamConfig {
        BackendStreamConfig(
            width: width, height: height, fps: fps, bitrate: bitrate,
            packetSize: packetSize, streamingRemotely: streamingRemotely,
            audioConfiguration: audioConfiguration,
            supportedVideoFormats: 0, clientRefreshRateX100: clientRefreshRateX100,
            colorSpace: colorSpace, colorRange: colorRange, encryptionFlags: 0,
            remoteInputAesKey: [UInt8](repeating: 0, count: 16),
            remoteInputAesIv: [UInt8](repeating: 0, count: 16))
    }

    private func builder(format: Int32, remote: Int32 = 0) -> SdpBuilder {
        SdpBuilder(
            config: makeConfig(streamingRemotely: remote),
            videoPort: 47998,
            urlSafeAddr: "10.0.0.5",
            addrFamilyToken: "IPv4",
            negotiatedVideoFormat: format,
            encryptionFeaturesEnabled: 0)
    }

    private func sdpString(_ b: SdpBuilder) -> String {
        String(data: b.build(), encoding: .utf8) ?? ""
    }

    @Test func buildHeaderAndTailFraming() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H265))
        #expect(sdp.hasPrefix("v=0\r\n"))
        #expect(sdp.contains("o=android 0 14 IN IPv4 10.0.0.5\r\n"))
        #expect(sdp.contains("s=NVIDIA Streaming Client\r\n"))
        #expect(sdp.contains("t=0 0\r\n"))
        // "m=video <port>  \r\n" - TWO spaces before CRLF.
        #expect(sdp.hasSuffix("m=video 47998  \r\n"))
    }

    @Test func buildAttributeTrailingSpaceQuirk() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H265))
        // "a=<name>:<value> \r\n" - trailing SPACE before CRLF is real.
        #expect(sdp.contains("a=x-nv-video[0].maxFPS:60 \r\n"))
        #expect(sdp.contains("a=x-nv-video[0].clientViewportWd:1920 \r\n"))
        #expect(sdp.contains("a=x-nv-video[0].clientViewportHt:1080 \r\n"))
    }

    @Test func buildHevcCodecBlock() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H265))
        #expect(sdp.contains("a=x-nv-clientSupportHevc:1 \r\n"))
        #expect(sdp.contains("a=x-nv-vqos[0].bitStreamFormat:1 \r\n"))
        // H265 (not 10-bit, not 444) -> dynamicRangeMode 0, chroma 0.
        #expect(sdp.contains("a=x-nv-video[0].dynamicRangeMode:0 \r\n"))
        #expect(sdp.contains("a=x-ss-video[0].chromaSamplingType:0 \r\n"))
    }

    @Test func buildH264CodecBlock() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H264))
        #expect(sdp.contains("a=x-nv-clientSupportHevc:0 \r\n"))
        #expect(sdp.contains("a=x-nv-vqos[0].bitStreamFormat:0 \r\n"))
    }

    @Test func buildAv1CodecBlock() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_AV1_MAIN8))
        #expect(sdp.contains("a=x-nv-vqos[0].bitStreamFormat:2 \r\n"))
    }

    @Test func build10BitSetsDynamicRange() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H265_MAIN10))
        #expect(sdp.contains("a=x-nv-video[0].dynamicRangeMode:1 \r\n"))
    }

    @Test func build444SetsChroma() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H265_REXT8_444))
        #expect(sdp.contains("a=x-ss-video[0].chromaSamplingType:1 \r\n"))
    }

    @Test func buildCscModeIsColorSpaceShiftedOrRange() {
        // colorSpace=1, colorRange=0 -> csc = (1<<1)|0 = 2.
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H264))
        #expect(sdp.contains("a=x-nv-video[0].encoderCscMode:2 \r\n"))
    }

    @Test func buildLocalQosTrafficType() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H264, remote: 0))
        #expect(sdp.contains("a=x-nv-vqos[0].qosTrafficType:5 \r\n"))
        #expect(sdp.contains("a=x-nv-aqos.qosTrafficType:4 \r\n"))
        // Local session advertises the full configured packet size (no clamp).
        #expect(sdp.contains("a=x-nv-video[0].packetSize:1392 \r\n"))
    }

    /// Sunshine's 7.1.431 never took moonlight's 7.1.446 DRC table, so small modes ask for none either.
    @Test func smallResolutionsKeepDynamicResolutionOff() {
        for (width, height) in [(640, 360), (1280, 480), (1920, 1080)] {
            let small = SdpBuilder(
                config: makeConfig(width: Int32(width), height: Int32(height)), videoPort: 47998,
                urlSafeAddr: "10.0.0.5", addrFamilyToken: "IPv4",
                negotiatedVideoFormat: StreamProtocol.VIDEO_FORMAT_H265, encryptionFeaturesEnabled: 0)
            let sdp = sdpString(small)
            #expect(sdp.contains("a=x-nv-vqos[0].drc.enable:0 \r\n"))
            #expect(!sdp.contains("drc.tableType"))
        }
    }

    @Test func encryptedVideoAdvertisesThePacketSizeLessItsHeader() {
        func sdp(encryption: UInt32) -> String {
            sdpString(SdpBuilder(
                config: makeConfig(), videoPort: 47998, urlSafeAddr: "10.0.0.5", addrFamilyToken: "IPv4",
                negotiatedVideoFormat: StreamProtocol.VIDEO_FORMAT_H265, encryptionFeaturesEnabled: encryption))
        }
        #expect(sdp(encryption: 7).contains("a=x-nv-video[0].packetSize:1360 \r\n"))
        #expect(sdp(encryption: 7).contains("a=x-ss-general.encryptionEnabled:7 \r\n"))
        #expect(sdp(encryption: 5).contains("a=x-nv-video[0].packetSize:1392 \r\n"))
    }

    @Test func buildRemoteSetsQosAndEchoesTheResolvedPacketSize() {
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H264, remote: 1))
        #expect(sdp.contains("a=x-nv-vqos[0].qosTrafficType:0 \r\n"))
        #expect(sdp.contains("a=x-nv-aqos.qosTrafficType:0 \r\n"))
        // The builder no longer derives its own packet size. The remote clamp
        // moved UPSTREAM to StreamSession.makeBackendConfig, because the same
        // resolved number must reach the host, the receive buffer, AND the
        // Reed-Solomon shard length the FEC reconstructor rebuilds recovered
        // packets at - advertising one size while reconstructing at another
        // corrupts every FEC-recovered frame (see StreamPathMTUTests'
        // advertisedSizeIsExactlyTheStoredSizeUsedForFecReconstruction).
        // This config carries the LAN 1392, so 1392 is what must be advertised;
        // the clamp itself is covered in StreamPathMTUTests.
        #expect(sdp.contains("a=x-nv-video[0].packetSize:1392 \r\n"))
    }

    @Test func buildMaxNumReferenceFramesDefaultsToOneWithoutRfi() {
        // serverSupportsRfi defaults false -> RFI inactive -> "1".
        let sdp = sdpString(builder(format: StreamProtocol.VIDEO_FORMAT_H265))
        #expect(sdp.contains("a=x-nv-video[0].maxNumReferenceFrames:1 \r\n"))
    }

    /// RFI needs the PC's support and a decoder capability for the negotiated codec family.
    @Test(arguments: [
        (StreamProtocol.VIDEO_FORMAT_H264, StreamProtocol.CAPABILITY_REFERENCE_FRAME_INVALIDATION_AVC, "0"),
        (StreamProtocol.VIDEO_FORMAT_H264, StreamProtocol.CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC, "1"),
        (StreamProtocol.VIDEO_FORMAT_H265, StreamProtocol.CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC, "0"),
        (StreamProtocol.VIDEO_FORMAT_AV1_MAIN8, StreamProtocol.CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1, "0"),
        (StreamProtocol.VIDEO_FORMAT_AV1_MAIN8, StreamProtocol.CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC, "1")
    ])
    func buildMaxNumReferenceFramesFollowsDecoderRfi(format: Int32, capability: Int32, frames: String) {
        var announce = builder(format: format)
        announce.serverSupportsRfi = true
        announce.decoderRfiCapabilities = capability
        #expect(sdpString(announce).contains("a=x-nv-video[0].maxNumReferenceFrames:\(frames) \r\n"))
    }

    @Test func buildAudioQualityFollowsTheNegotiatedTier() {
        var announce = builder(format: StreamProtocol.VIDEO_FORMAT_H264)
        #expect(sdpString(announce).contains("a=x-nv-audio.surround.AudioQuality:1 \r\n"))
        announce.highQualityAudio = false
        #expect(sdpString(announce).contains("a=x-nv-audio.surround.AudioQuality:0 \r\n"))
    }

    // MARK: - SdpScan.audioLayout (DESCRIBE surround-params)

    /// Sunshine's DESCRIBE lists every tier: stereo, 5.1 and 7.1, each normal then high.
    private let sunshineTiers = """
        a=fmtp:97 surround-params=21101
        a=fmtp:97 surround-params=21101
        a=fmtp:97 surround-params=642012453
        a=fmtp:97 surround-params=660012345
        a=fmtp:97 surround-params=85301245367
        a=fmtp:97 surround-params=88001234567
        """

    private struct Layout: Equatable {
        var streams: Int32, coupled: Int32, mapping: [UInt8], high: Bool
    }

    private func layout(_ sdp: String, _ channels: Int) -> Layout {
        let result = SdpScan.audioLayout(sdp, channelCount: channels)
        #expect(result.opus.channelCount == Int32(channels))
        #expect(result.opus.sampleRate == 48000 && result.opus.samplesPerFrame == 240)
        return Layout(streams: result.opus.streams, coupled: result.opus.coupledStreams,
                      mapping: result.opus.mapping, high: result.highQuality)
    }

    @Test func stereoIsTheSameLayoutInBothTiers() {
        let stereo = Layout(streams: 1, coupled: 1, mapping: [0, 1], high: true)
        #expect(layout(sunshineTiers, 2) == stereo)
        #expect(layout("", 2) == stereo)
    }

    @Test func surroundTakesTheHighTierThePcLists() {
        #expect(layout(sunshineTiers, 6) == Layout(streams: 6, coupled: 0, mapping: [0, 1, 2, 3, 4, 5], high: true))
        #expect(layout(sunshineTiers, 8)
            == Layout(streams: 8, coupled: 0, mapping: [0, 1, 2, 3, 4, 5, 6, 7], high: true))
    }

    @Test func normalTierMovesLfeBackBehindCenter() {
        // Sunshine pre-rotates its 5.1 line, so undoing GFE's order lands on its identity layout.
        #expect(layout("a=fmtp:97 surround-params=642012453\n", 6)
            == Layout(streams: 4, coupled: 2, mapping: [0, 1, 2, 3, 4, 5], high: false))
        #expect(layout("a=fmtp:97 surround-params=85301234567\n", 8)
            == Layout(streams: 5, coupled: 3, mapping: [0, 1, 2, 7, 3, 4, 5, 6], high: false))
    }

    @Test func malformedHighTierFallsBackToNormal() {
        let sdp = "a=fmtp:97 surround-params=642012453\na=fmtp:97 surround-params=66x012345\n"
        #expect(layout(sdp, 6) == Layout(streams: 4, coupled: 2, mapping: [0, 1, 2, 3, 4, 5], high: false))
    }

    @Test func missingOrMalformedParamsKeepTheFixedLayouts() {
        let fixed51 = Layout(streams: 4, coupled: 2, mapping: [0, 4, 1, 5, 2, 3], high: false)
        #expect(layout("", 6) == fixed51)
        #expect(layout("a=fmtp:97 surround-params=6420124\n", 6) == fixed51)
        #expect(layout("", 8) == Layout(streams: 5, coupled: 3, mapping: [0, 6, 1, 7, 2, 3, 4, 5], high: false))
    }

    @Test func decoderRefusesALayoutForAnotherChannelCount() {
        // A stereo layout on a 5.1 stream: opus would read six mapping entries from two.
        let stereoLayout = SdpScan.defaultOpusConfig
        #expect(AudioDecoder(defaults: settings.defaults).initialize(audioConfig: AudioConfig.surround51.cValue, opus: stereoLayout) == -1)
    }

    /// Limelight.h's packed audio configuration read back, and /launch's surroundAudioInfo (mask over count).
    @Test func audioConfigurationUnpacksLikeLimelight() {
        #expect(AudioConfig.stereo.surroundAudioInfo == 0x0003_0002)
        #expect(AudioConfig.surround51.surroundAudioInfo == 0x003F_0006)
        #expect(AudioConfig.surround71.surroundAudioInfo == 0x063F_0008)
        for config in [AudioConfig.stereo, .surround51, .surround71] {
            #expect(AudioConfig.channelCount(packed: config.cValue) == config.channelCount)
        }
    }
}
