import Foundation

struct CameraAudioReading: Decodable {
    let lVolumeDb: Double
    let rVolumeDb: Double

    static func db(_ power: Double) -> Double {
        guard power > 0 else { return -.infinity }
        return min(0, 10 * log10(power / (32767 * 32767)))
    }
}

// Keep all displayed samples in the last two seconds so a second, quieter peak
// remains visible after the louder peak expires.
struct StereoPeakHold {
    private var samples: [(time: TimeInterval, left: Double, right: Double)] = []

    mutating func update(left: Double, right: Double, at time: TimeInterval) -> [Double] {
        samples.removeAll { $0.time <= time - 2 }
        samples.append((time, left, right))
        return [samples.map(\.left).max() ?? left, samples.map(\.right).max() ?? right]
    }
}
