import Foundation
import Combine

struct RecordingClock {
    let filename: String?
    let approximate: Bool
    private let seconds: TimeInterval
    private let observedAt: TimeInterval
    private let running: Bool

    init?(card: SDRecording?, previous: RecordingClock?, now: TimeInterval) {
        guard let card, card.isActive else { return nil }
        filename = card.curr_file_name
        observedAt = now
        running = card.recordingStatus == 1
        if let duration = card.duration, duration >= 0 {
            let reported = Double(duration)
            if let previous, previous.filename == filename, previous.running && running,
               abs(previous.elapsed(at: now) - reported) < 2 {
                // The camera reports whole seconds, sampled between our display ticks.
                seconds = max(reported, previous.elapsed(at: now))
            } else {
                seconds = reported
            }
            approximate = false
        } else if let previous, previous.filename == filename {
            seconds = previous.elapsed(at: now)
            approximate = true
        } else {
            seconds = 0
            approximate = true
        }
    }

    func elapsed(at now: TimeInterval) -> TimeInterval {
        seconds + (running ? max(0, now - observedAt) : 0)
    }

    func text(at now: TimeInterval) -> String {
        let total = Int(elapsed(at: now))
        let time = total < 3600 ? String(format: "%02d:%02d", total / 60, total % 60)
            : String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        return approximate ? "~" + time : time
    }
}

@MainActor
final class Recorder: ObservableObject {
    enum Connection: String {
        case connecting = "Connecting", connected = "Connected"
        case missing = "No SD card", unreachable = "Camera unreachable"
    }

    @Published private(set) var card: SDRecording?
    private(set) var clock: RecordingClock?
    private(set) var lastConfirmedAt: TimeInterval?
    @Published private(set) var connection = Connection.connecting
    @Published private(set) var pending: Bool?
    @Published private(set) var notice: String?

    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    private var host: String?
    private var revision = 0
    private var awaitingConfirmation: Bool?

    var canControl: Bool {
        guard pending == nil, connection == .connected, let card else { return false }
        return card.isReady || card.canStop
    }

    private func accept(_ sample: SDRecording?) {
        let now = ProcessInfo.processInfo.systemUptime
        // A still-enabled task can report "starting" between active samples.
        if sample?.canStop != true || sample?.isActive == true {
            clock = RecordingClock(card: sample, previous: clock, now: now)
        }
        lastConfirmedAt = now
        if card != sample { card = sample }
        let link: Connection = sample == nil ? .missing : .connected
        if connection != link { connection = link }
    }

    func monitor(_ address: String) async {
        revision += 1
        host = address
        card = nil
        clock = nil
        lastConfirmedAt = nil
        pending = nil
        notice = nil
        awaitingConfirmation = nil
        connection = .connecting
        let api = CameraAPI(host: address, session: session)
        while !Task.isCancelled && host == address {
            if pending == nil {
                let readRevision = revision
                do {
                    let current = try await api.readCard()
                    guard !Task.isCancelled, host == address else { return }
                    if readRevision == revision {
                        accept(current)
                        if let start = awaitingConfirmation, let current,
                           start ? current.isActive : current.isReady {
                            awaitingConfirmation = nil
                            notice = nil
                        }
                    }
                } catch {
                    guard !Task.isCancelled, host == address else { return }
                    if readRevision == revision {
                        connection = .unreachable
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
        }
    }

    func setRecording(_ start: Bool, on address: String) async {
        guard host == address, canControl, let card, start != card.canStop else { return }
        pending = start
        revision += 1
        let commandRevision = revision
        let api = CameraAPI(host: address, session: session)
        notice = nil
        awaitingConfirmation = nil
        defer {
            if commandRevision == revision { pending = nil }
        }

        // Changing Wi-Fi or losing a reply must never replay a start/stop command.
        // Read back the recorder even if the command acknowledgement was lost.
        var commandError: String?
        do {
            try await api.setRecording(start, card: card)
        } catch CameraAPI.Failure.camera("00009") where !start {
            // The camera explicitly rate-limited Stop. Check the same SD task before retrying once.
            do {
                try await Task.sleep(for: .seconds(2))
                guard host == address, revision == commandRevision else { return }
                let actual = try await api.readCard()
                guard host == address, revision == commandRevision, !Task.isCancelled else { return }
                if let actual, actual.index == card.index, actual.canStop {
                    try await api.setRecording(false, card: actual)
                }
            } catch {
                commandError = error.localizedDescription
            }
        } catch {
            commandError = error.localizedDescription
        }
        for _ in 0..<6 {
            guard host == address, revision == commandRevision, !Task.isCancelled else { return }
            do {
                let current = try await api.readCard()
                guard revision == commandRevision, !Task.isCancelled else { return }
                accept(current)
                guard let current else {
                    notice = "The camera no longer sees the SD card."
                    return
                }
                if start ? current.isActive : current.isReady { return }
                if !current.isActive && !current.isReady && current.enable == 0 {
                    notice = current.statusText
                    return
                }
            } catch {
                guard revision == commandRevision else { return }
                connection = .unreachable
            }
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
        }
        awaitingConfirmation = start
        notice = commandError ?? "The camera hasn’t confirmed the change. Check its recording status."
    }

    func suspend() {
        revision += 1
        host = nil
        card = nil
        clock = nil
        lastConfirmedAt = nil
        pending = nil
        connection = .connecting
    }
}
