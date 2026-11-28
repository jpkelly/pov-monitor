import Foundation

struct SDRecording: Decodable, Equatable {
    let index: String
    let status: Int
    let enable: Int
    let storageInfo: Storage?
    let duration: Int?
    let curr_file_name: String?

    struct Storage: Decodable, Equatable {
        let status: Int?
        let freespace: Int?
        var index: Int? = nil
        var totalspace: Int? = nil
        var file_system: Int? = nil
        var speed_test_status: Int? = nil
        var write_speed: Double? = nil
        var read_speed: Double? = nil

        /// The file system codes used by the POVZoom web interface.
        var fileSystemName: String? {
            guard let file_system, file_system > 0 else { return nil }
            let names = ["FAT32", "exFAT", "NTFS", "CIFS", "NFS", "ext2", "ext3", "ext4"]
            return file_system <= names.count ? names[file_system - 1] : "Type \(file_system)"
        }

        /// The camera reports space in MiB.
        var sizeText: String? {
            guard let totalspace, totalspace > 0 else { return nil }
            return String(format: "%.1f GiB", Double(totalspace) / 1024)
        }

        var speed: CardSpeed {
            switch speed_test_status {
            case nil, 0: return .untested
            case 1: return .testing
            case 3: return .failed
            default: return .measured(write: write_speed ?? 0, read: read_speed ?? 0)
            }
        }

        var problem: String? {
            switch status {
            case 0: return "No mounted SD card"
            case 2: return "Card full"
            case 3: return "Card is read-only"
            case 4: return "Card failed to mount"
            default: return nil
            }
        }
    }

    // This firmware alternates between status 0 and a stale status 2 even after Stop.
    // The enable field identifies whether the SD task is actually armed.
    var recordingStatus: Int {
        guard (0...2).contains(status) else { return status }
        if enable == 0 { return 0 }
        if enable == 2 { return 2 }
        return status
    }

    var isActive: Bool { recordingStatus == 1 || recordingStatus == 2 }
    var canStop: Bool { enable != 0 && (0...2).contains(recordingStatus) }
    var isReady: Bool { recordingStatus == 0 && enable == 0 && storageInfo?.problem == nil }
    var statusText: String {
        if !isActive, let problem = storageInfo?.problem { return problem }
        switch recordingStatus {
        case 0: return isReady ? "Ready" : "Starting"
        case 1: return "Recording"
        case 2: return "Paused"
        case 3: return "Card full"
        case 4, 9: return "Invalid card"
        case 5: return "No video signal"
        case 7: return "Card is read-only"
        case 8: return "Card needs repair"
        case 10: return "Unsupported card format"
        default: return "Card unavailable"
        }
    }
}

struct CameraAPI {
    let host: String
    var session: URLSession = .shared

    private struct Request: Encodable {
        let group = "record"
        let opt: String
        let data: Command?
    }
    private struct Command: Encodable {
        let index: String
        let enable: Int
    }
    private struct Reply: Decodable {
        let status: String
        let rsp: String?
        let data: [SDRecording]?
    }
    private struct Acknowledgement: Decodable {
        let status: String
        let rsp: String?
    }

    enum Failure: LocalizedError {
        case unexpectedResponse
        case camera(String)
        var errorDescription: String? {
            switch self {
            case .unexpectedResponse: return "The camera returned an unreadable response."
            case .camera("00009"): return "The camera received commands too close together. Wait a moment and try again."
            case .camera("10000"): return "The camera asked you to try again later (10000)."
            case .camera("90002"): return "The camera locks the audio switch while recording."
            case .camera(let code): return "The camera returned code \(code)."
            }
        }
    }

    func readCard() async throws -> SDRecording? {
        let bytes = try await post(Request(opt: "get_task_list", data: nil), setting: false)
        let response = try JSONDecoder().decode(Reply.self, from: bytes)
        try check(response.status, response.rsp)
        guard let tasks = response.data else { throw Failure.unexpectedResponse }
        return tasks.first { $0.index == "sdcard_0" }
    }

    func setRecording(_ on: Bool, card: SDRecording) async throws {
        let command = Command(index: card.index, enable: on ? 1 : 0)
        let bytes = try await post(Request(opt: "set_task_enable", data: command), setting: true)
        let response = try JSONDecoder().decode(Acknowledgement.self, from: bytes)
        try check(response.status, response.rsp)
    }

    func check(_ status: String, _ result: String?) throws {
        guard ["00000", "000000"].contains(status), result != "error" else {
            throw Failure.camera(status)
        }
    }

    private func post(_ body: Request, setting: Bool) async throws -> Data {
        try await requestData(path: "/record", setting: setting, body: JSONEncoder().encode(body))
    }

    func requestData(path: String, setting: Bool, body: Data) async throws -> Data {
        var url = URLComponents()
        url.scheme = "http"
        url.host = host
        url.path = path
        url.queryItems = [
            URLQueryItem(name: "option", value: setting ? "setinfo" : "getinfo"),
            URLQueryItem(name: "login_check_flag", value: "1")
        ]
        guard let address = url.url else { throw URLError(.badURL) }
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.allowsCellularAccess = false
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, reply) = try await session.data(for: request)
        guard let http = reply as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw Failure.unexpectedResponse
        }
        return data
    }
}

/// The camera's SD card speed test result, kept by the camera for the inserted card.
enum CardSpeed: Equatable {
    case untested, testing, failed
    case measured(write: Double, read: Double)

    enum Rating { case tooSlow, usable, recommended }

    /// The POVZoom web interface grades write speed in MB/s: below 10 is unusable for recording,
    /// 10 to 20 is usable, and above 20 is recommended.
    static func rating(write: Double) -> Rating {
        write < 10 ? .tooSlow : (write <= 20 ? .usable : .recommended)
    }
}

enum CardSpeedTestError: LocalizedError, Equatable {
    case unavailable, failed, noResult

    var errorDescription: String? {
        switch self {
        case .unavailable: return "The SD card must be ready and not recording to test its speed."
        case .failed: return "The camera couldn’t complete the speed test."
        case .noResult: return "The camera didn’t report a result. Check the SD card and try again."
        }
    }
}

extension CameraAPI {
    /// Starts the camera's SD card speed test and waits for the camera to report the result.
    /// The camera keeps the previous result while it tests, so a result counts only after the
    /// test was observed running or the reported speeds changed.
    func testCardSpeed(poll interval: Duration = .milliseconds(500),
                       timeout: Duration = .seconds(90)) async throws -> CardSpeed {
        guard let card = try await readCard(), card.isReady, let storage = card.storageInfo,
              storage.speed != .testing else { throw CardSpeedTestError.unavailable }
        _ = try await json(path: "/storage", setting: true,
                           body: ["group": "test_storage_speed", "data": ["storage_id": storage.index ?? 0]])
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var sawTest = false
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: interval)
            guard let current = try await readCard()?.storageInfo, current.status != 0 else {
                throw CardSpeedTestError.failed
            }
            switch current.speed {
            case .testing:
                sawTest = true
            case .measured where sawTest || current.speed != storage.speed:
                return current.speed
            case .failed where sawTest || storage.speed != .failed:
                throw CardSpeedTestError.failed
            case .untested where sawTest:
                throw CardSpeedTestError.failed
            default:
                break
            }
        }
        throw CardSpeedTestError.noResult
    }
}
