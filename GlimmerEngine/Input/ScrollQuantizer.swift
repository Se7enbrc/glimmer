// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation

package struct ScrollQuantizer {
    package static let notch = 120

    package init() {}

    private var vertical = 0
    private var horizontal = 0

    /// Units to send now: whole notches of a precise device's running total
    /// (same sign), or one whole notch per wheel event, regardless of the
    /// acceleration curve macOS applied to the amount.
    package mutating func consumeVertical(_ units: Int, precise: Bool) -> Int {
        precise ? Self.consume(units, residual: &vertical) : Self.wheelNotch(units)
    }

    package mutating func consumeHorizontal(_ units: Int, precise: Bool) -> Int {
        precise ? Self.consume(units, residual: &horizontal) : Self.wheelNotch(units)
    }

    private static func wheelNotch(_ units: Int) -> Int {
        guard units != 0 else { return 0 }
        return units > 0 ? Self.notch : -Self.notch
    }

    /// A finished gesture never banks into the next one.
    package mutating func reset() {
        vertical = 0
        horizontal = 0
    }

    private static func consume(_ units: Int, residual: inout Int) -> Int {
        // A direction change drops what the other direction had banked.
        if units != 0, residual != 0, (units < 0) != (residual < 0) { residual = 0 }
        residual += units
        let notches = residual / notch
        residual -= notches * notch
        return notches * notch
    }
}
