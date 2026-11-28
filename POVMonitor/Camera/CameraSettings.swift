import Foundation

typealias CameraFields = [String: Any]

enum SettingsTab: String, CaseIterable, Identifiable {
    case lens = "Lens", exposure = "Exposure", color = "Color", audio = "Audio", video = "Video"
    var id: Self { self }

    var path: String {
        switch self {
        case .lens: return "/ptz"
        case .color, .exposure: return "/camera"
        case .audio: return "/audio"
        case .video: return "/video"
        }
    }

    var readBody: CameraFields {
        switch self {
        case .lens: return ["group": "ptz", "opt": "get_focusmode"]
        case .exposure: return ["group": "camera", "opt": "get_exposure_info"]
        case .color: return ["group": "camera", "opt": "get_white_balance_info"]
        case .audio, .video: return ["group": "all"]
        }
    }
}

extension CameraAPI {
    func json(path: String, setting: Bool = false, body: CameraFields) async throws -> CameraFields {
        let bytes = try await requestData(path: path, setting: setting, body: JSONSerialization.data(withJSONObject: body))
        guard let reply = try JSONSerialization.jsonObject(with: bytes) as? CameraFields,
              let status = reply["status"] as? String else { throw Failure.unexpectedResponse }
        try check(status, reply["rsp"] as? String)
        return reply
    }

    func settings(_ tab: SettingsTab) async throws -> CameraFields {
        let reply = try await json(path: tab.path, body: tab.readBody)
        guard let fields = reply[[.video, .audio].contains(tab) ? "all" : "data"] as? CameraFields else {
            throw Failure.unexpectedResponse
        }
        return fields
    }

    func changeSetting(_ tab: SettingsTab, key: String, value: Int) async throws {
        let body: CameraFields
        if tab == .video {
            try await changeVideo(key, value: value)
            return
        }
        switch (tab, key) {
        case (.lens, "mode"):
            body = ["group": "ptz", "opt": "set_focus_mode", "data": ["focusmode": value]]
        case (.lens, "step"):
            body = ["group": "ptz", "opt": "control", "opid": value]
        case (.audio, "switch"):
            body = ["group": "audio_switch", "switch": value]
        case (.color, "wb_adjust"):
            body = ["group": "camera", "opt": "set_white_balance_info", "data": ["wb_adjust": 1]]
        default:
            // This firmware uses a full configuration object. Refresh before modifying one field
            // so changes made through the camera or another remote are preserved.
            var fields = try await settings(tab)
            if var choice = fields[key] as? CameraFields, choice["selected_id"] != nil {
                choice["selected_id"] = value
                fields[key] = choice
            } else if fields[key] is NSNumber {
                fields[key] = value
            } else {
                throw Failure.unexpectedResponse
            }
            if tab == .audio {
                if key == "ai_type", value == 1,
                   let volume = fields["volume"] as? Int { fields["volume"] = min(volume, 75) }
                body = ["group": "audio", "audio": fields]
            } else {
                body = ["group": "camera", "opt": tab == .exposure ? "set_exposure_info" : "set_white_balance_info",
                        "data": fields]
            }
        }
        _ = try await json(path: tab.path, setting: true, body: body)
    }
}

struct SDClip: Decodable, Identifiable {
    let filename: String
    let file_url: String
    let start_time: String?
    var end_time: String? = nil
    let duration: Int?
    let file_size: Int?
    var case_num: Int? = nil
    var id: String { file_url }

    var hasEnded: Bool {
        guard let end_time else { return true }
        return !end_time.isEmpty && !end_time.hasPrefix("0000") && end_time >= (start_time ?? "")
    }

    func playbackURL(host: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "http"
        parts.host = host
        parts.port = 8080
        let path = file_url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard path.hasPrefix("files/sdcard/"), !path.split(separator: "/").contains("..") else { return nil }
        parts.path = "/" + path
        return parts.url
    }
}

struct ClipPage: Decodable {
    struct Paging: Decodable { let currentPage: Int; let lastPage: Int; let sum: Int }
    struct Storage: Decodable { let status: Int }
    let control: Paging
    let storage_files: [SDClip]?
    let storage_info: Storage?
}

extension CameraAPI {
    func lastTake() async throws -> SDClip? {
        let card = try await readCard()
        let openFile = card?.isActive == true ? card?.curr_file_name : nil
        var page = 1
        while true {
            try Task.checkCancellation()
            let result = try await clips(page: page)
            guard result.storage_info?.status != 0 else { return nil }
            // The camera lists newest first. An open recording can appear before it is playable.
            if let clip = result.storage_files?.first(where: { clip in
                clip.filename != openFile && clip.hasEnded && clip.playbackURL(host: host) != nil
            }) { return clip }
            guard result.control.currentPage == page, page < result.control.lastPage else { return nil }
            page += 1
        }
    }

    func clips(page: Int) async throws -> ClipPage {
        let body: CameraFields = ["group": "record", "opt": "get_task_savefiles_page",
                                  "data": ["index": "sdcard_0", "control": ["currentPage": page, "default_Record_Num": 25]]]
        let reply = try await json(path: "/record", body: body)
        guard let data = reply["data"] as? CameraFields else { throw Failure.unexpectedResponse }
        return try JSONDecoder().decode(ClipPage.self, from: JSONSerialization.data(withJSONObject: data))
    }

    func deleteClip(_ clip: SDClip) async throws {
        guard !clip.filename.isEmpty, let url = clip.playbackURL(host: host),
              url.lastPathComponent == clip.filename else { throw Failure.unexpectedResponse }
        guard let card = try await readCard(), card.storageInfo?.status != 0 else {
            throw ClipDeletionError.noCard
        }
        let openFile = card.curr_file_name ?? ""
        guard clip.hasEnded, !card.canStop || (!openFile.isEmpty && openFile != clip.filename) else {
            throw ClipDeletionError.recording
        }
        try Task.checkCancellation()
        // Match the single-file request in the POVZoom web interface.
        let data: CameraFields = ["storage_id": 0, "case_num": max(0, clip.case_num ?? 0),
                                  "filename": clip.filename, "file_url": clip.file_url]
        _ = try await json(path: "/record", setting: true,
                           body: ["group": "record", "opt": "del_record_file", "data": data])
    }

    func deleteClips(_ clips: [SDClip], didDelete: @MainActor (SDClip) -> Void) async throws {
        for clip in clips {
            try Task.checkCancellation()
            do {
                try await deleteClip(clip)
            } catch Failure.camera("00009") {
                // The camera explicitly rejected this command. Recheck the open file before retrying.
                try await Task.sleep(for: .seconds(2))
                try await deleteClip(clip)
            }
            await didDelete(clip)
        }
    }
}

struct ClipDownloadError: LocalizedError {
    let errorDescription: String?
}

extension CameraAPI {
    /// Downloads a clip into `folder`, named after the clip, and reports progress from 0 to 1.
    func download(_ clip: SDClip, to folder: URL,
                  progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
        guard clip.hasEnded, let source = clip.playbackURL(host: host) else {
            throw ClipDownloadError(errorDescription: "This clip isn’t available to download yet.")
        }
        let destination = folder.appendingPathComponent(source.lastPathComponent)
        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.allowsCellularAccess = false
        let transfer = Transfer()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let task = session.downloadTask(with: request) { temporary, response, error in
                    transfer.finish()
                    do {
                        if let error { throw error }
                        guard let temporary, let reply = response as? HTTPURLResponse, reply.statusCode == 200 else {
                            throw ClipDownloadError(errorDescription: "The camera didn’t send the clip.")
                        }
                        let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
                        if reply.expectedContentLength > 0 && size != reply.expectedContentLength {
                            throw ClipDownloadError(errorDescription: "The download ended early. Try again.")
                        }
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        continuation.resume(returning: destination)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                transfer.start(task, progress: progress)
            }
        } onCancel: {
            transfer.cancel()
        }
    }
}

/// Holds a download task so cancellation can reach it, and reports whole-percent progress.
private final class Transfer: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    private var cancelled = false

    func start(_ task: URLSessionDownloadTask, progress: @escaping (Double) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        self.task = task
        var reported = -1
        observation = task.progress.observe(\.fractionCompleted) { value, _ in
            let percent = Int(value.fractionCompleted * 100)
            guard percent != reported else { return }
            reported = percent
            progress(Double(percent) / 100)
        }
        if cancelled { task.cancel() } else { task.resume() }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        task?.cancel()
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        observation?.invalidate()
        observation = nil
    }
}

private enum ClipDeletionError: LocalizedError {
    case noCard, recording

    var errorDescription: String? {
        switch self {
        case .noCard: return "The SD card is unavailable."
        case .recording: return "Wait for the current recording to finish before deleting this clip."
        }
    }
}
