import SwiftUI

@MainActor
private final class MeterFeed: ObservableObject {
    @Published var reading: (levels: [Double], heldPeaks: [Double])?
    private var lastReading = Date.distantPast
    private var receivedMiB = 0.0

    func listen(host: String) async {
        while !Task.isCancelled {
            do {
                let reply = try await CameraAPI(host: host).json(path: "/stream", body: ["group": "webview"])
                guard let web = reply["webview"] as? CameraFields, let port = web["port"] as? Int,
                      (1...65535).contains(port), web["switch"] as? Int == 1 else { throw URLError(.resourceUnavailable) }
                var parts = URLComponents()
                parts.scheme = "ws"; parts.host = host; parts.port = port; parts.path = "/"
                guard let url = parts.url else { throw URLError(.badURL) }
                var request = URLRequest(url: url)
                request.allowsCellularAccess = false
                let socket = URLSession.shared.webSocketTask(with: request)
                try await stream(socket)
            } catch { }
            reading = nil
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func stream(_ socket: URLSessionWebSocketTask) async throws {
        lastReading = .distantPast
        receivedMiB = 0
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        try await withTaskCancellationHandler {
            try await socket.send(.string(#"{"commandType":"start_play","datarate":1}"#))
            let heartbeat = Task {
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(2))
                        if Date().timeIntervalSince(lastReading) > 2 { reading = nil }
                        try await socket.send(.string(#"{"commandType":"ping","data_size":\#(receivedMiB)}"#))
                    }
                } catch { if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) } }
            }
            defer { heartbeat.cancel() }
            var peaks = [-Double.infinity, -Double.infinity]
            var peakHold = StereoPeakHold()
            var lastDisplay = Date.distantPast
            let decoder = JSONDecoder()
            while !Task.isCancelled {
                switch try await socket.receive() {
                case .data(let bytes): receivedMiB += Double(bytes.count) / 1048576
                case .string(let text):
                    guard let power = try? decoder.decode(CameraAudioReading.self, from: Data(text.utf8)) else { continue }
                    lastReading = Date()
                    peaks[0] = max(peaks[0], CameraAudioReading.db(power.lVolumeDb))
                    peaks[1] = max(peaks[1], CameraAudioReading.db(power.rVolumeDb))
                    if lastReading.timeIntervalSince(lastDisplay) >= 0.12 {
                        let held = peakHold.update(left: peaks[0], right: peaks[1], at: ProcessInfo.processInfo.systemUptime)
                        reading = (peaks, held)
                        peaks = [-.infinity, -.infinity]
                        lastDisplay = lastReading
                    }
                @unknown default: continue
                }
            }
        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
    }
}

struct CameraAudioMeter: View {
    let host: String
    @StateObject private var feed = MeterFeed()

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            StereoMeterScale(levels: feed.reading?.levels, heldPeaks: feed.reading?.heldPeaks)
            Text(reading).font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 1, y: 0.5)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Camera audio input")
        .accessibilityValue(reading)
        .task(id: host) { await feed.listen(host: host) }
    }

    private var reading: String {
        guard let maximum = feed.reading?.levels.max() else { return "No data" }
        return maximum.isFinite ? "\(Int(maximum.rounded())) dBFS" : "Silence"
    }
}

private struct StereoMeterScale: View {
    let levels: [Double]?
    let heldPeaks: [Double]?

    var body: some View {
        Canvas { context, size in
            let top: CGFloat = 6
            let height = size.height - 2 * top
            guard height > 0 else { return }
            let barWidth: CGFloat = 6
            let rowHeight = height / 60
            let gap = min(0.7, rowHeight * 0.25)
            for channel in 0..<2 {
                let x = CGFloat(channel) * (barWidth + 2)
                let level = levels?[channel] ?? -.infinity
                context.fill(Path(CGRect(x: x, y: top, width: barWidth, height: height)),
                             with: .color(.black.opacity(0.52)))
                for row in 0..<60 {
                    let db = -row
                    let color: Color = db > -10 ? .red : db > -20 ? .yellow : .green
                    let segment = CGRect(x: x, y: top + CGFloat(row) * rowHeight,
                                         width: barWidth, height: rowHeight - gap)
                    let lit = level > Double(db - 1)
                    context.fill(Path(segment), with: .color(color.opacity(lit ? 1 : 0.32)))
                }
                if let peak = heldPeaks?[channel], peak >= -60 {
                    let y = top + CGFloat(-min(peak, 0)) * rowHeight
                    let marker = CGRect(x: x - 0.5, y: y - 1, width: barWidth + 1, height: 2)
                    context.fill(Path(marker.insetBy(dx: -0.35, dy: -0.5)), with: .color(.black.opacity(0.8)))
                    context.fill(Path(marker), with: .color(.white))
                }
            }

            var scale = context
            scale.addFilter(.shadow(color: .black, radius: 0.8, y: 0.5))
            let marks = height >= 125 ? [0, -5, -10, -15, -20, -30, -40, -50, -60]
                : (height >= 75 ? [0, -10, -20, -30, -40, -50, -60] : [0, -20, -40, -60])
            let font = Font.system(size: 9, weight: .medium).monospacedDigit()
            for db in marks {
                let y = top + CGFloat(-db) * rowHeight
                scale.fill(Path(CGRect(x: 15, y: y - 0.4, width: 3, height: 0.8)),
                           with: .color(.white.opacity(0.8)))
                let label = Text(verbatim: String(db)).font(font).foregroundColor(.white)
                scale.draw(label, at: CGPoint(x: 20, y: y), anchor: .leading)
            }
        }
    }
}
