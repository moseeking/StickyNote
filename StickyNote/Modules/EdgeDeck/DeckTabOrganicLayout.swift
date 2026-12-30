/// Shared tilt for the live paper and its image during edge transfers.
nonisolated enum DeckTabOrganicLayout {
    private static let anglePolarities: [Double] = [-1, 1, -1, 1, 1, -1, -1, 1]

    static func restingAngle(for noteID: NoteID, index: Int, edge: DeckEdge) -> Double {
        guard edge != .bottom else { return 0 }
        let seed = stableFNV1a64(noteID.rawValue)
        let fraction = unitInterval(mix64(seed ^ 0x9E37_79B9_7F4A_7C15))
        let polarity = anglePolarities[abs(index % anglePolarities.count)]
        let angle = polarity * (1.4 + fraction * 2.4)
        return (edge == .right ? angle : -angle) * 0.34
    }

    private static func stableFNV1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return hash
    }

    private static func mix64(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private static func unitInterval(_ bits: UInt64) -> Double {
        // Use top 53 bits for full IEEE-754 mantissa precision in [0.0, 1.0].
        Double(bits >> 11) / Double(1 << 53)
    }
}
