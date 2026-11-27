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
    @Published private(set) var tallyNotice: String?

    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    private var host: String?
    private var revision = 0
    private var awaitingConfirmation: Bool?

    // Tally: while this app is connected, the camera's LED shows red during a confirmed SD
    // recording and, optionally, green otherwise. With both options off the app leaves it alone.
    private(set) var redWhileRecording = false
    private(set) var greenWhileConnected = false
    private var appliedTally: TallyColor?
    private var foreground = true
    private var tallyHost: String?
    private var tallyRetryAt: TimeInterval = 0
    private var syncingTally = false

    private var wantedTally: TallyColor? {
        guard redWhileRecording || greenWhileConnected, connection == .connected, let card else { return nil }
        if redWhileRecording && card.recordingStatus == 1 { return .red }
        return greenWhileConnected && foreground ? .green : .off
    }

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

    func setTallyOptions(redWhileRecording red: Bool, greenWhileConnected green: Bool) {
        guard red != redWhileRecording || green != greenWhileConnected else { return }
        redWhileRecording = red
        greenWhileConnected = green
        tallyRetryAt = 0
        tallyNotice = nil
        // Leave the LED dark rather than stuck on when both options are switched off.
        if !red && !green {
            let lit = appliedTally != nil && appliedTally != .off
            appliedTally = nil
            if lit, let tallyHost {
                let api = CameraAPI(host: tallyHost, session: session)
                Task { _ = try? await api.setTally(.off) }
            }
        }
    }

    /// Green means the app is in use. It switches off as soon as the app stops being active,
    /// including the app switcher, because iOS ends an app there without warning. A red recording
    /// tally stays on, because the camera keeps recording without the app.
    func setForeground(_ active: Bool) async {
        guard active != foreground else { return }
        foreground = active
        guard !active, appliedTally == .green, let tallyHost else { return }
        appliedTally = nil
        if (try? await CameraAPI(host: tallyHost, session: session).setTally(.off)) != nil, !foreground {
            appliedTally = .off
        }
    }

    private func syncTally(_ api: CameraAPI, address: String) async {
        guard !syncingTally, let wanted = wantedTally, wanted != appliedTally,
              ProcessInfo.processInfo.systemUptime >= tallyRetryAt else { return }
        syncingTally = true
        defer { syncingTally = false }
        do {
            try await api.setTally(wanted)
            guard host == address else { return }
            if !redWhileRecording && !greenWhileConnected {
                // Both options were switched off while this change was in flight.
                if wanted != .off { _ = try? await api.setTally(.off) }
                return
            }
            appliedTally = wanted
            tallyHost = address
            tallyNotice = nil
        } catch {
            guard host == address, wantedTally != nil else { return }
            // Retry on a later poll, spaced out so the camera isn't flooded with commands.
            tallyRetryAt = ProcessInfo.processInfo.systemUptime + 5
            tallyNotice = "Tally light: \(error.localizedDescription)"
        }
    }

    func monitor(_ address: String) async {
        revision += 1
        host = address
        appliedTally = nil
        tallyRetryAt = 0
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
                        await syncTally(api, address: address)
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
        // The camera rejects commands sent too close together. Let a tally change finish first.
        for _ in 0..<30 where syncingTally {
            try? await Task.sleep(for: .milliseconds(100))
        }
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
