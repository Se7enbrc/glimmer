// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
@testable import GlimmerEngine

enum FuzzStreamFixtures {
    /// Builds one RTP video shard with Sunshine's 32-byte header.
    static func shard(seq: UInt16, frame: UInt32, spi: UInt32? = nil, fecIndex: Int, dataCount: Int,
                      fecPercent: Int, flags: UInt8, multiFecBlocks: UInt8 = 0,
                      payload: [UInt8]) -> [UInt8] {
        let spi = spi ?? UInt32(seq)
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes[0] = RtpVideoQueue.FLAG_EXTENSION
        bytes[2] = UInt8(seq >> 8)
        bytes[3] = UInt8(truncatingIfNeeded: seq)
        let fecInfo = UInt32(truncatingIfNeeded: dataCount << 22 | fecIndex << 12 | fecPercent << 4)
        for byte in 0..<4 {
            bytes[16 + byte] = UInt8(truncatingIfNeeded: (spi << 8) >> (8 * byte))
            bytes[20 + byte] = UInt8(truncatingIfNeeded: frame >> (8 * byte))
            bytes[28 + byte] = UInt8(truncatingIfNeeded: fecInfo >> (8 * byte))
        }
        bytes[24] = flags | RtpVideoQueue.FLAG_CONTAINS_PIC_DATA
        bytes[27] = multiFecBlocks
        return bytes + payload
    }

    /// Sunshine's 8-byte frame header: type 2 = IDR, 1 = P-frame, 4 = RFI recovery frame.
    static func frameHeader(type: UInt8, lastPayloadLength: Int) -> [UInt8] {
        [1, 0, 0, type, UInt8(truncatingIfNeeded: lastPayloadLength),
         UInt8(truncatingIfNeeded: lastPayloadLength >> 8), 0, 0]
    }

    /// Computes Cauchy RS parity shards matching `ReedSolomon`.
    static func cauchyParity(data: [[UInt8]], ds: Int, ps: Int, bs: Int) -> [[UInt8]] {
        var parity = [[UInt8]](repeating: [UInt8](repeating: 0, count: bs), count: ps)
        for j in 0..<ps {
            for i in 0..<ds {
                let coeff = GF256.inv[(ps + i) ^ j]
                if coeff == 0 { continue }
                for b in 0..<bs {
                    parity[j][b] ^= GF256.mul(coeff, data[i][b])
                }
            }
        }
        return parity
    }

    /// A profile 1, 10-bit AV1 sequence header OBU; the fuzz suite mutates it.
    static func av1SequenceHeader(decoderModel: Bool) -> Data {
        var bits = FuzzBitWriter()
        bits.write(1, count: 3) // profile = 1
        bits.write(0, count: 1)
        bits.write(0, count: 1)
        bits.write(1, count: 1)
        bits.write(0, count: 32)
        bits.write(0, count: 32)
        bits.write(0, count: 1)
        bits.write(decoderModel ? 1 : 0, count: 1)
        if decoderModel {
            bits.write(4, count: 5)
            bits.write(0, count: 32)
            bits.write(0, count: 5)
            bits.write(0, count: 5)
        }
        bits.write(0, count: 1)
        bits.write(0, count: 5)
        bits.write(0, count: 12)
        bits.write(0, count: 5)
        if decoderModel {
            bits.write(1, count: 1)
            bits.write(0, count: 5)
            bits.write(0, count: 5)
            bits.write(0, count: 1)
        }
        bits.write(0, count: 4) // width_bits_minus_1
        bits.write(0, count: 4) // height_bits_minus_1
        bits.write(0, count: 1) // max_frame_width_minus_1
        bits.write(0, count: 1) // max_frame_height_minus_1
        bits.write(0, count: 11)
        bits.write(1, count: 1)
        bits.write(0, count: 2)
        bits.write(1, count: 1) // high_bitdepth
        bits.write(0, count: 1) // color_description_present_flag
        bits.write(0, count: 1) // color_range
        bits.write(0, count: 1) // separate_uv_delta_q
        bits.write(0, count: 1) // film_grain_params_present
        bits.write(0, count: 1)
        return Data([0x0A, UInt8(bits.bytes.count)] + bits.bytes)
    }
}

private struct FuzzBitWriter {
    private(set) var bytes: [UInt8] = []
    private var offset = 0

    mutating func write(_ value: Int, count: Int) {
        for bit in (0..<count).reversed() {
            if offset == 0 { bytes.append(0) }
            if value & (1 << bit) != 0 {
                bytes[bytes.count - 1] |= 1 << (7 - offset)
            }
            offset = (offset + 1) % 8
        }
    }
}
