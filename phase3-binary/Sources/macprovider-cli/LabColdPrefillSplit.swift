#if DEBUG || MACPROVIDER_LAB_HARNESS
/// Lab-only (#2530, SPEC-038 FR-CB10 item 7 v0.3.74): the cold reference of
/// an HTTP AC-26 leg (a) run names the prefill chunk ends of its warm twin
/// through its own conversation key, so it runs the warm row's forward shapes
/// the way the in-process probe's cold turn does
/// (`ModelRuntime.cachedTurnsProbeColdResumeBoundaries`).
///
/// A key ending in `~labsplit:<spec>` (spec: comma-separated `N` or `A-B`,
/// inclusive, canonical decimals, A <= B) ends a prefill chunk at every named
/// position. Anything malformed or over the bounds names none. The marker
/// changes chunk ends only: no kernel, token or cache rule. Release builds do
/// not compile this, so a buyer's key never splits a prefill.
enum LabColdPrefillSplit {
    static let marker = "~labsplit:"
    static let maximumPositions = 8192
    static let maximumPosition = 1 << 24

    static func boundaries(conversationKey: String) -> [Int]? {
        guard let range = conversationKey.range(of: marker, options: .backwards) else { return nil }
        let spec = conversationKey[range.upperBound...]
        guard !spec.isEmpty else { return nil }
        var positions = Set<Int>()
        for item in spec.split(separator: ",", omittingEmptySubsequences: false) {
            let ends = item.split(separator: "-", omittingEmptySubsequences: false)
            guard (1 ... 2).contains(ends.count),
                  let low = decimal(ends[0]),
                  let high = ends.count == 2 ? decimal(ends[1]) : low,
                  low <= high, high - low < maximumPositions
            else { return nil }
            positions.formUnion(low ... high)
            guard positions.count <= maximumPositions else { return nil }
        }
        return positions.sorted()
    }

    private static func decimal(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.count <= 8, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              text == "0" || text.first != "0", let value = Int(text), value <= maximumPosition
        else { return nil }
        return value
    }
}
#endif
