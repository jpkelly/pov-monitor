import Foundation

enum LensMotor: UInt8 {
    case zoom = 0x47, focus = 0x48

    func command(position: Int? = nil) -> Data {
        var bytes: [UInt8] = [0x81, position == nil ? 0x09 : 0x01, 0x04, rawValue]
        if let position {
            bytes += [12, 8, 4, 0].map { UInt8((position >> $0) & 0x0f) }
        }
        return Data(bytes + [0xff])
    }

    static func decode(_ payload: Data) throws -> Int {
        guard payload.count == 4, payload.allSatisfy({ $0 < 16 }) else { throw CameraAPI.Failure.unexpectedResponse }
        return payload.reduce(0) { ($0 << 4) | Int($1) }
    }
}

struct LensReply {
    let inquiry: Bool
    private var acknowledgedSocket: UInt8?

    init(inquiry: Bool) { self.inquiry = inquiry }

    mutating func accept(_ frame: [UInt8]) throws -> Data? {
        guard frame.count >= 2, frame[0] == 0x90 else { throw CameraAPI.Failure.unexpectedResponse }
        let socket = frame[1] & 0x0f
        switch frame[1] & 0xf0 {
        case 0x40:
            acknowledgedSocket = socket
        case 0x50:
            // The POVZoom follows each position reply with a separate empty 90 51 FF.
            // It can arrive during the next exchange on the same TCP connection.
            if inquiry, frame[1] == 0x50, frame.count == 6 { return Data(frame.dropFirst(2)) }
            if !inquiry, socket == acknowledgedSocket, frame.count == 2 { return Data() }
        case 0x60: throw LensError.rejected
        default: throw CameraAPI.Failure.unexpectedResponse
        }
        return nil
    }
}

// LensMonitor serializes all exchanges on this connection.
final class LensTransport {
    private let task: URLSessionStreamTask
    private var buffer = Data()

    init(host: String, port: Int) {
        task = URLSession.shared.streamTask(withHostName: host, port: port)
        task.resume()
    }

    deinit { task.cancel() }

    func read(_ motor: LensMotor) async throws -> Int {
        try LensMotor.decode(await exchange(motor.command()))
    }

    func move(_ motor: LensMotor, to position: Int) async throws {
        _ = try await exchange(motor.command(position: position))
    }

    private func exchange(_ command: Data) async throws -> Data {
        let task = self.task
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await task.write(command, timeout: 2)
            var reply = LensReply(inquiry: command[1] == 0x09)
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while deadline > ProcessInfo.processInfo.systemUptime {
                try Task.checkCancellation()
                while let end = buffer.firstIndex(of: 0xff) {
                    let frame = Array(buffer[..<end])
                    buffer.removeSubrange(...end)
                    if let result = try reply.accept(frame) { return result }
                }
                guard buffer.count < 64 else { throw CameraAPI.Failure.unexpectedResponse }
                let (data, eof) = try await task.readData(ofMinLength: 1, maxLength: 64, timeout: 2)
                if let data, !data.isEmpty { buffer.append(data) }
                else if eof { throw URLError(.networkConnectionLost) }
            }
            throw URLError(.timedOut)
        } onCancel: { task.cancel() }
    }
}

enum LensError: LocalizedError {
    case rejected, modeChanged
    var errorDescription: String? {
        switch self {
        case .rejected: return "The camera declined the lens command."
        case .modeChanged: return "The camera zoom mode changed. Check the current setting."
        }
    }
}

enum ZoomMode: String, CaseIterable, Identifiable {
    case optical = "Optical", digital = "Digital", hybrid = "Hybrid"
    var id: Self { self }
}

struct ZoomConfiguration: Equatable {
    let enabled: Bool
    let hybrid: Bool
    let crop: Int
    let minimum: Int
    let maximum: Int

    var mode: ZoomMode { !enabled ? .optical : (hybrid ? .hybrid : .digital) }
    var activeCrop: Int { enabled ? crop : 100 }

    init(digital: CameraFields, hybrid: Bool) throws {
        guard let enabled = digital["digital_zoom_enable"] as? Int, (0...1).contains(enabled),
              let crop = digital["digital_zoom"] as? Int,
              let maximum = digital["digital_zoom_max"] as? Int, maximum >= 100 else {
            throw CameraAPI.Failure.unexpectedResponse
        }
        let minimum = digital["digital_zoom_min"] as? Int ?? 100
        guard minimum >= 100, minimum <= maximum, (minimum...maximum).contains(crop) else {
            throw CameraAPI.Failure.unexpectedResponse
        }
        self.enabled = enabled == 1
        self.hybrid = hybrid
        self.crop = crop
        self.minimum = minimum
        self.maximum = maximum
    }
}

/// A lens position saved on the camera. The remote's P1 to P3 buttons recall ids 1 to 3.
struct LensPreset: Equatable, Identifiable {
    let id: Int
    /// False for a remote slot that holds no position yet.
    var saved = true

    enum Operation: Int { case save = 26, recall = 29 }

    /// The camera's saved slots, plus the remote's three slots when they are still empty.
    static func list(from reply: CameraFields) -> [LensPreset] {
        let rows = reply["data"] as? [CameraFields] ?? []
        let saved = Set(rows.compactMap { $0["id"] as? Int })
        return saved.union(1...3).sorted().map { LensPreset(id: $0, saved: saved.contains($0)) }
    }

    static func request(_ operation: Operation, id: Int) -> CameraFields {
        ["group": "ptz", "opt": "control", "opid": operation.rawValue, "data": ["id": id]]
    }
}

extension CameraAPI {
    func lensPresets() async throws -> [LensPreset] {
        LensPreset.list(from: try await json(path: "/ptz", body: ["group": "ptz", "opt": "get_presets"]))
    }

    /// Moves zoom, focus and digital crop to the saved position. The camera replies before the lens arrives.
    func recallPreset(_ id: Int) async throws {
        _ = try await json(path: "/ptz", setting: true, body: LensPreset.request(.recall, id: id))
    }

    /// Stores the current zoom, focus and digital crop in the slot, replacing what it held.
    func savePreset(_ id: Int) async throws {
        _ = try await json(path: "/ptz", setting: true, body: LensPreset.request(.save, id: id))
    }

    func lensPort() async throws -> Int {
        let reply = try await json(path: "/network", body: ["group": "ports", "opt": "get_ports_info"])
        guard let port = (reply["data"] as? CameraFields)?["visca_tcp"] as? Int, (1...65535).contains(port) else {
            throw Failure.unexpectedResponse
        }
        return port
    }

    func zoomConfiguration() async throws -> ZoomConfiguration {
        let hybrid = try await json(path: "/system", body: ["group": "hybrid_zoom"])
        guard let combined = hybrid["hybrid_zoom_mode"] as? Int, (0...1).contains(combined) else {
            throw Failure.unexpectedResponse
        }
        return try await readCrop(hybrid: combined == 1)
    }

    func readCrop(hybrid: Bool) async throws -> ZoomConfiguration {
        let digital = try await json(path: "/video", body: ["group": "digital_zoom"])
        return try ZoomConfiguration(digital: digital, hybrid: hybrid)
    }

    private func setCrop(enabled: Bool, value: Int, maximum: Int) async throws {
        _ = try await json(path: "/video", setting: true, body: [
            "group": "digital_zoom", "digital_zoom_enable": enabled ? 1 : 0,
            "digital_zoom": value, "digital_zoom_max": maximum
        ])
    }

    func setZoomMode(_ mode: ZoomMode) async throws {
        let current = try await zoomConfiguration()
        guard current.mode != mode else { return }
        if mode != .optical, current.hybrid != (mode == .hybrid) {
            _ = try await json(path: "/system", setting: true, body: [
                "group": "hybrid_zoom", "hybrid_zoom_mode": mode == .hybrid ? 1 : 0
            ])
        }
        let crop = mode == .optical ? 100 : current.activeCrop
        try await setCrop(enabled: mode != .optical, value: crop, maximum: current.maximum)
        guard try await zoomConfiguration().mode == mode else { throw LensError.modeChanged }
    }

    func setDigitalCrop(_ value: Int) async throws {
        let config = try await zoomConfiguration()
        guard config.mode == .digital else { throw LensError.modeChanged }
        try await setCrop(enabled: true, value: min(config.maximum, max(config.minimum, value)), maximum: config.maximum)
    }
}
