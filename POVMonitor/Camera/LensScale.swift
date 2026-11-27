import Foundation

enum LensScale {
    // POVZoom 3× lens, hardware 22.1.14.23. VISCA reports a combined zoom coordinate.
    static let opticalEnd = 6553
    static let hybridEnd = 16384

    // The internal focusing group moves with the zoom group. These are the far and near
    // stops measured at each optical zoom position on this lens.
    static let focusStops: [(zoom: Int, far: Int, near: Int)] = [
        (0, 9217, 13124), (327, 7166, 11072), (655, 5620, 9526),
        (983, 4412, 8318), (1310, 3512, 7419), (1638, 2894, 6772),
        (1966, 2444, 6323), (2293, 2163, 6042), (2621, 2051, 5929),
        (2949, 2023, 5901), (3276, 2135, 6014), (3604, 2304, 6182),
        (3932, 2529, 6407), (4227, 2810, 6716), (4587, 3203, 7110),
        (4915, 3625, 7503), (6488, 5620, 9526), (6553, 5676, 9583)
    ]

    static func focusRange(zoom: Int, actual: Int) -> ClosedRange<Int> {
        let z = min(opticalEnd, max(0, zoom))
        let upper = focusStops.firstIndex { $0.zoom >= z } ?? focusStops.count - 1
        let a = focusStops[max(0, upper - 1)], b = focusStops[upper]
        let t = Double(z - a.zoom) / Double(max(1, b.zoom - a.zoom))
        func interpolate(_ low: Int, _ high: Int) -> Int { low + Int((Double(high - low) * t).rounded()) }
        return min(actual, interpolate(a.far, b.far))...max(actual, interpolate(a.near, b.near))
    }

    static func cropLabel(_ hundredths: Int) -> String {
        String(format: "%g×", Double(hundredths) / 100)
    }
}
