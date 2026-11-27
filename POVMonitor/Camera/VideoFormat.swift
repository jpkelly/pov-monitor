import Foundation

enum EncoderStream: Int {
    case main = 0, sub
    var title: String { self == .main ? "RTSP Main" : "RTSP Sub" }
}

enum EncoderControl: String {
    case resolution, framerate, codec, bitrate, ndiQuality = "ndi_bitrate_pre"

    var title: String {
        switch self {
        case .resolution: return "Resolution"
        case .framerate: return "Frame rate"
        case .codec: return "Codec"
        case .bitrate: return "Bitrate"
        case .ndiQuality: return "NDI bitrate"
        }
    }

    func label(_ value: Int) -> String {
        switch self {
        case .resolution: return "\(value / 10000) × \(value % 10000)"
        case .framerate: return "\(value) fps"
        case .codec: return [0: "H.264", 1: "H.265", 2: "MJPEG"][value] ?? "Codec \(value)"
        case .bitrate: return String(format: "%g Mbps", Double(value) / 1_000_000)
        case .ndiQuality: return "\(value)%"
        }
    }
}

struct VideoFormat {
    let fields: CameraFields
    var encoders: [CameraFields] { fields["venc"] as? [CameraFields] ?? [] }
    func encoder(_ stream: EncoderStream) -> CameraFields? { encoders.first { $0["stream_id"] as? Int == stream.rawValue } }
    var main: CameraFields? { encoder(.main) }
    var outputs: [String] { fields["output_list"] as? [String] ?? [] }
    var output: String { (fields["vo"] as? [CameraFields])?.first?["format"] as? String ?? "" }
    var resolutions: [CameraFields] {
        let height = Int(output.prefix(while: { $0.isNumber })) ?? 0
        // The recording encoder scales down from the current camera output format.
        let sizes: [String]
        switch height {
        case 2160: sizes = ["3840*2160","2560*1440","1920*1080","1280*720","1080*1920"]
        case 1440: sizes = ["2560*1440","1920*1080","1280*720","1080*1920","720*1280"]
        case 1080: sizes = output.contains("i") ? ["1920*1080","1280*720"] : ["1920*1080","1280*720","720*1280"]
        case 720: sizes = ["1280*720"]
        default: sizes = []
        }
        return (fields["resolution_list"] as? [CameraFields] ?? []).filter { sizes.contains($0["desc"] as? String ?? "") }
    }
    var frameRates: [Int] {
        let rate = Int((Double(output.split(whereSeparator: { $0 == "p" || $0 == "i" }).last ?? "") ?? 0).rounded())
        switch rate {
        case 24, 25, 30: return [rate]
        case 50: return [25, 50]
        case 60: return [30, 60]
        default: return []
        }
    }
    func value(_ control: EncoderControl, stream: EncoderStream) -> Int? {
        guard let row = encoder(stream) else { return nil }
        switch control {
        case .resolution:
            guard let w = row["width"] as? Int, let h = row["height"] as? Int else { return nil }
            return w * 10000 + h
        case .codec: return (row["codec"] as? CameraFields)?["selected_id"] as? Int
        default: return row[control.rawValue] as? Int
        }
    }

    func choices(_ control: EncoderControl, stream: EncoderStream, ndiMode: Int?) -> [Int] {
        let current = value(control, stream: stream)
        let sub = stream == .sub
        let fourK = main?["height"] as? Int == 2160
        switch control {
        case .resolution:
            if sub && NDIFormat.usesHX(ndiMode) { return [] }
            let subSizes = ndiMode != nil || fourK || output.hasPrefix("1440") ? ["640*360"] : ["640*360", "1280*720"]
            let rows = sub ? (fields["resolution_list"] as? [CameraFields] ?? []).filter { subSizes.contains($0["desc"] as? String ?? "") } : resolutions
            return rows.compactMap {
                guard let w = $0["width"] as? Int, let h = $0["height"] as? Int else { return nil }
                return w * 10000 + h
            }
        case .framerate:
            if sub && (NDIFormat.usesHX(ndiMode) || (fourK && main?["framerate"] as? Int == 30)) { return [] }
            return sub && frameRates.contains(30) ? [15] + frameRates : frameRates
        case .codec:
            let codec = encoder(stream)?["codec"] as? CameraFields
            let available = codec?["codec_list"] as? [String] ?? ["H.264", "H.265"]
            return [0, 1].filter { available.indices.contains($0) }
        case .bitrate:
            guard !NDIFormat.usesHX(ndiMode) else { return [] }
            let rates = [64,128,256,512,1000,2000,4000,6000,8000,12000,16000,20000,25000,25600,35000,50000,51200]
                .map { $0 * 1000 }.filter { $0 <= (sub ? 25_600_000 : 51_200_000) }
            return Set(rates + [current].compactMap { $0 }).sorted()
        case .ndiQuality:
            guard NDIFormat.usesHX(ndiMode), let current else { return [] }
            return Set(Array(stride(from: 50, through: 125, by: 5)) + [current]).sorted()
        }
    }

}

extension CameraAPI {
    func changeVideo(_ key: String, value: Int, stream: EncoderStream = .main) async throws {
        if let card = try await readCard(), card.isActive || card.enable != 0 {
            throw VideoBusy()
        }
        let format = VideoFormat(fields: try await settings(.video))
        if key == "output" {
            guard format.outputs.indices.contains(value) else { throw Failure.unexpectedResponse }
            let reply = try await json(path: "/video", body: ["group": "hdmi", "opt": "get_output_info"])
            guard var data = reply["data"] as? CameraFields else { throw Failure.unexpectedResponse }
            data["format"] = format.outputs[value]
            _ = try await json(path: "/video", setting: true, body: ["group": "hdmi", "opt": "set_output_info", "data": data])
            return
        }
        guard let control = EncoderControl(rawValue: key) else { throw Failure.unexpectedResponse }
        let ndiMode = try await encoderNDIMode()
        let usesHX = NDIFormat.usesHX(ndiMode)
        var all = format.encoders
        guard let index = all.firstIndex(where: { $0["stream_id"] as? Int == stream.rawValue }) else { throw Failure.unexpectedResponse }
        let allowed: Bool
        switch control {
        case .bitrate: allowed = !usesHX && (64_000...(stream == .sub ? 25_600_000 : 51_200_000)).contains(value)
        case .ndiQuality: allowed = usesHX && (50...125).contains(value) && format.value(control, stream: stream) != nil
        default: allowed = format.choices(control, stream: stream, ndiMode: ndiMode).contains(value)
        }
        guard allowed else {
            throw CameraSettingError("The selected \(control.title.lowercased()) is unavailable with the current camera and NDI settings.")
        }
        switch control {
        case .resolution:
            // A fixed size must override the auto/follow mode present on some firmware.
            if all[index]["mode"] != nil { all[index]["mode"] = 0 }
            if all[index]["followVI"] != nil { all[index]["followVI"] = 0 }
            all[index]["width"] = value / 10000
            all[index]["height"] = value % 10000
            if stream == .main, value % 10000 == 2160,
               let sub = all.firstIndex(where: { $0["stream_id"] as? Int == 1 }) {
                all[sub]["width"] = 640
                all[sub]["height"] = 360
                if all[index]["framerate"] as? Int == 30 {
                    all[sub]["framerate"] = 15
                    // The encoder accepts a 30-frame key interval for the 15 fps substream.
                    if ndiMode == 3 { all[sub]["keyinterval"] = 20 }
                    else if (all[sub]["keyinterval"] as? Int ?? 0) < 24 { all[sub]["keyinterval"] = 30 }
                }
            }
        case .codec:
            guard var codec = all[index]["codec"] as? CameraFields else { throw Failure.unexpectedResponse }
            codec["selected_id"] = value
            all[index]["codec"] = codec
        case .framerate:
            all[index]["framerate"] = value
            if ndiMode == 3 { all[index]["keyinterval"] = 20 }
            else if stream == .main { all[index]["keyinterval"] = value }
            else { all[index]["keyinterval"] = usesHX ? max(30, value) : max(24, 2 * value) }
            if stream == .main, format.main?["height"] as? Int == 2160, value == 30,
               let sub = all.firstIndex(where: { $0["stream_id"] as? Int == 1 }) {
                all[sub]["framerate"] = 15
                all[sub]["keyinterval"] = ndiMode == 3 ? 20 : 30
            }
        case .bitrate, .ndiQuality: all[index][key] = value
        }
        let body: CameraFields = ["group": "venc", "venc": all]
        // Reconfiguring the encoder can interrupt the acknowledgement. Never resend the write.
        var acknowledgementError: Error?
        do { _ = try await json(path: "/video", setting: true, body: body) }
        catch { acknowledgementError = error }
        var actual: String?
        for attempt in 0..<6 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .milliseconds(550)) }
            guard let fields = try? await settings(.video),
                  let observed = VideoFormat(fields: fields).value(control, stream: stream) else { continue }
            if observed == value { return }
            actual = control.label(observed)
        }
        let requested = control.label(value)
        let detail = acknowledgementError.map { " " + $0.localizedDescription } ?? ""
        if let actual { throw CameraSettingError("Requested \(requested). The camera reports \(actual)." + detail) }
        throw CameraSettingError("The camera has not confirmed \(requested)." + detail)
    }
}

private struct VideoBusy: LocalizedError {
    var errorDescription: String? { "Stop recording to change the video format." }
}
