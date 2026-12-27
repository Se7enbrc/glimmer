// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

// SPDX-FileCopyrightText: Moonlight Game Streaming Project contributors

//
//  RtspClient+Handshake.swift
//
//  Handshake helpers (SETUP building, response checks, port/ping/session
//  parsing) and the SDP negotiation that sniffs the host's offered formats,
//  encryption features, and reference-frame-invalidation support. Split out of
//  RtspClient.swift to keep each unit focused; see that file for the client's
//  stored state and the encrypted-RTSP framing.
//

import Foundation
import Network

extension RtspClient {

    // MARK: - Handshake helpers

    func makeSetup(_ target: String) -> RtspMessage {
        var msg = makeRequest("SETUP", target)
        if hasSessionId {
            msg.headers.append(("Session", sessionIdString))
        }
        // q[0]>=6 Transport value (host ignores port but needs one).
        msg.headers.append(("Transport", "unicast;X-GS-ClientPort=50000-50001"))
        msg.headers.append(("If-Modified-Since", "Thu, 01 Jan 1970 00:00:00 GMT"))
        return msg
    }

    /// The control ANNOUNCE and its SDP. RFI is advertised only when the PC offered it in DESCRIBE
    /// and the decoder supports it for the negotiated codec.
    func makeAnnounce(_ result: RtspHandshakeResult) -> RtspMessage {
        let sdpPayload = SdpBuilder(
            config: config,
            videoPort: result.videoPort,
            urlSafeAddr: urlSafeAddr,
            addrFamilyToken: addrFamilyToken,
            negotiatedVideoFormat: result.negotiatedVideoFormat,
            encryptionFeaturesEnabled: result.encryptionFeaturesEnabled,
            serverSupportsRfi: result.referenceFrameInvalidationSupported,
            decoderRfiCapabilities: decoderRfiCapabilities,
            highQualityAudio: result.highQualityAudio).build()
        var announce = makeRequest("ANNOUNCE", Self.controlStreamId)
        announce.headers.append(("Session", sessionIdString))
        announce.headers.append(("Content-type", "application/sdp"))
        announce.headers.append(("Content-length", "\(sdpPayload.count)"))
        announce.payload = sdpPayload
        return announce
    }

    func check(_ response: RtspMessage, step: String) throws {
        Diag.info("RTSP \(step) → \(response.statusCode)", Self.logCategory)
        if response.statusCode != 200 {
            Diag.error("RTSP \(step) failed: \(response.statusCode)", Self.logCategory)
            throw RtspError.nonOK(step: step, code: response.statusCode)
        }
    }

    /// parseServerPortFromTransport: Transport header → "server_port=NNNN".
    func parsePort(_ response: RtspMessage) -> UInt16? {
        guard let transport = response.headerValue("Transport"),
              let prefix = transport.range(of: "server_port=") else { return nil }
        let rest = transport[prefix.upperBound...]
        let digits = rest.prefix(while: { $0.isNumber })
        guard let port = Int(digits), port > 0, port <= 65535 else { return nil }
        return UInt16(port)
    }

    /// Capture X-SS-Ping-Payload from a SETUP response (RtspConnection.c:1269). The value must be EXACTLY
    /// 16 chars and is memcpy'd verbatim as raw bytes, no hex/base64 decode; anything else returns empty.
    func parsePingPayload(_ response: RtspMessage) -> [UInt8] {
        guard let value = response.headerValue("X-SS-Ping-Payload") else { return [] }
        // Latin-1 maps each char to one byte, matching the C memcpy of raw chars.
        let bytes = Array(value.unicodeScalars.map { UInt8($0.value & 0xFF) })
        guard bytes.count == 16 else { return [] }
        return bytes
    }

    /// Session capture: take the substring before the first ';' (strip
    /// "timeout=" garbage).
    func captureSession(from response: RtspMessage, step: String) throws {
        guard let sessionRaw = response.headerValue("Session") else {
            Diag.error("RTSP \(step) missing Session header", Self.logCategory)
            throw RtspError.badResponse("\(step) missing Session")
        }
        let token = sessionRaw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            Diag.error("RTSP \(step) malformed Session header", Self.logCategory)
            throw RtspError.badResponse("\(step) malformed Session")
        }
        sessionIdString = trimmed
        hasSessionId = true
    }

    /// strtoul(x, NULL, 0): auto base (0x → hex, else decimal).
    func parseUInt32Auto(_ value: String) -> UInt32 {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        // Parse only the leading digits of the selected base, like strtoul:
        // trailing non-digits end the number instead of invalidating it.
        if trimmed.lowercased().hasPrefix("0x") {
            let digits = trimmed.dropFirst(2).prefix(while: { $0.isASCII && $0.isHexDigit })
            guard !digits.isEmpty else { return 0 }
            return UInt32(digits, radix: 16) ?? 0
        }
        let digits = trimmed.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty else { return 0 }
        return UInt32(digits) ?? 0
    }

    // MARK: - SDP negotiation (faithful to the C substring sniffing)

    func negotiate(sdp: String, into result: inout RtspHandshakeResult) {
        let supported = config.supportedVideoFormats
        if supported & StreamProtocol.VIDEO_FORMAT_MASK_AV1 != 0 && sdp.contains("AV1/90000") {
            if serverCodecModeRaw & StreamProtocol.SCM_AV1_HIGH10_444 != 0
                && supported & StreamProtocol.VIDEO_FORMAT_AV1_HIGH10_444 != 0 {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_AV1_HIGH10_444
            } else if serverCodecModeRaw & StreamProtocol.SCM_AV1_MAIN10 != 0
                && supported & StreamProtocol.VIDEO_FORMAT_AV1_MAIN10 != 0 {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_AV1_MAIN10
            } else if serverCodecModeRaw & StreamProtocol.SCM_AV1_HIGH8_444 != 0
                && supported & StreamProtocol.VIDEO_FORMAT_AV1_HIGH8_444 != 0 {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_AV1_HIGH8_444
            } else {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_AV1_MAIN8
            }
        } else if supported & StreamProtocol.VIDEO_FORMAT_MASK_H265 != 0
            && sdp.contains("sprop-parameter-sets=AAAAAU") {
            if serverCodecModeRaw & StreamProtocol.SCM_HEVC_REXT10_444 != 0
                && supported & StreamProtocol.VIDEO_FORMAT_H265_REXT10_444 != 0 {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_H265_REXT10_444
            } else if serverCodecModeRaw & StreamProtocol.SCM_HEVC_MAIN10 != 0
                && supported & StreamProtocol.VIDEO_FORMAT_H265_MAIN10 != 0 {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_H265_MAIN10
            } else if serverCodecModeRaw & StreamProtocol.SCM_HEVC_REXT8_444 != 0
                && supported & StreamProtocol.VIDEO_FORMAT_H265_REXT8_444 != 0 {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_H265_REXT8_444
            } else {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_H265
            }
        } else {
            if serverCodecModeRaw & StreamProtocol.SCM_H264_HIGH8_444 != 0
                && supported & StreamProtocol.VIDEO_FORMAT_H264_HIGH8_444 != 0 {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_H264_HIGH8_444
            } else {
                result.negotiatedVideoFormat = StreamProtocol.VIDEO_FORMAT_H264
            }
        }

        result.referenceFrameInvalidationSupported =
            sdp.contains("x-nv-video[0].refPicInvalidation")
        result.encryptionFeaturesSupported =
            SdpScan.attributeUInt(sdp, "x-ss-general.encryptionSupported") ?? 0
        // Sunshine feature flags (RtspConnection.c:1145). Gates controllerTouch
        // (0x02 = LI_FF_CONTROLLER_TOUCH_EVENTS).
        result.featureFlags =
            SdpScan.attributeUInt(sdp, "x-ss-general.featureFlags") ?? 0
        let channels = AudioConfig.channelCount(packed: config.audioConfiguration)
        (result.opusConfig, result.highQualityAudio) = SdpScan.audioLayout(sdp, channelCount: channels)
    }

    static let ssEncControlV2: UInt32 = 0x01
    static let ssEncAudio: UInt32 = 0x04

    /// getAttributesList: control-V2 and audio encryption whenever the PC supports them (upstream's
    /// default). Video only when the PC requests it (its mandatory mode): like upstream we don't
    /// opt in, since decrypting costs CPU on every video packet.
    static func computeEncryptionEnabled(supported: UInt32, requested: UInt32) -> UInt32 {
        (supported & (ssEncControlV2 | ssEncAudio)) | (requested & VideoPacketLayout.ssEncVideo)
    }

    func codecName(_ format: Int32) -> String {
        if format & StreamProtocol.VIDEO_FORMAT_MASK_AV1 != 0 { return "AV1" }
        if format & StreamProtocol.VIDEO_FORMAT_MASK_H265 != 0 { return "HEVC" }
        return "H264"
    }
}
