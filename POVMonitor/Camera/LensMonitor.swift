import Foundation
import Combine

@MainActor
final class LensMonitor: ObservableObject {
    enum Control { case zoom, focus, crop }
    private enum Action {
        case move(Control, Int, ZoomMode)
        case zoomMode(ZoomMode)
        case focusMode(Int)
        case refocus
        case recall(Int)
        case save(Int)
    }

    @Published private(set) var zoom: ZoomConfiguration?
    @Published private(set) var zoomPosition: Int?
    @Published private(set) var focusPosition: Int?
    @Published private(set) var focusMode: Int?
    @Published private(set) var presets: [LensPreset] = []
    /// The slot saved a moment ago, shown briefly as confirmation.
    @Published private(set) var savedPreset: Int?
    @Published private var configurationIssue: String?
    @Published private var motorIssue: String?
    @Published private var actionIssue: String?
    var issue: String? { actionIssue ?? configurationIssue ?? motorIssue }
    @Published private(set) var switching = false
    private var pending: [Action] = []
    private var readPositions = false
    private var refresh = false
    private var connectedHost: String?
    #if DEBUG
    private let diagnostics = ProcessInfo.processInfo.arguments.contains("-PreviewDiagnostics")
    #endif

    func showControls(_ visible: Bool) {
        readPositions = visible
        if visible { refresh = true }
        else { pending.removeAll(); switching = false }
    }

    func move(_ control: Control, to position: Int) {
        guard !switching, readPositions, let zoom else { return }
        if control == .focus && focusMode != 1 { return }
        if case .move(let previous, _, _) = pending.last, previous == control {
            pending.removeLast()
        }
        pending.append(.move(control, position, zoom.mode))
    }

    func chooseZoom(_ mode: ZoomMode) { choose(.zoomMode(mode)) }
    func chooseFocus(_ mode: Int) { choose(.focusMode(mode)) }
    func refocus() { choose(.refocus) }
    func recall(_ preset: LensPreset) { if preset.saved { choose(.recall(preset.id)) } }
    func save(_ preset: LensPreset) { choose(.save(preset.id)) }

    private func choose(_ action: Action) {
        guard !switching, readPositions else { return }
        switching = true
        pending.append(action)
    }

    func monitor(_ host: String, active: Bool) async {
        connectedHost = active ? host : nil
        pending.removeAll()
        switching = false
        zoom = nil
        zoomPosition = nil
        focusPosition = nil
        focusMode = nil
        presets = []
        savedPreset = nil
        configurationIssue = nil
        motorIssue = nil
        actionIssue = nil
        guard active else { return }
        #if DEBUG
        if diagnostics { NSLog("POV lens monitoring %@", host) }
        #endif
        let api = CameraAPI(host: host)
        var transport: LensTransport?
        var nextConfig = 0.0, nextMotor = 0.0, nextAction = 0.0, nextPresets = 0.0, savedUntil = 0.0
        while !Task.isCancelled && connectedHost == host {
            let now = ProcessInfo.processInfo.systemUptime
            if refresh {
                refresh = false
                nextConfig = 0
                nextMotor = 0
                nextPresets = 0
            }
            if !pending.isEmpty && now >= nextAction {
                let action = pending.removeFirst()
                do {
                    try await perform(action, api: api, transport: transport)
                    try Task.checkCancellation()
                    actionIssue = nil
                    if case .save(let id) = action {
                        savedPreset = id
                        savedUntil = ProcessInfo.processInfo.systemUptime + 3
                        nextPresets = 0
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    actionIssue = error.localizedDescription
                    transport = nil
                    pending.removeAll()
                }
                nextAction = ProcessInfo.processInfo.systemUptime + 0.18
                // Read back each change before processing the next gesture sample.
                nextMotor = 0
                switch action {
                case .move(.zoom, _, _), .move(.focus, _, _): break
                default: nextConfig = 0
                }
            }
            if now >= nextConfig {
                do {
                    let config = try await api.zoomConfiguration()
                    try Task.checkCancellation()
                    #if DEBUG
                    if diagnostics && zoom == nil { NSLog("POV zoom mode %@", config.mode.rawValue) }
                    #endif
                    zoom = config
                    if readPositions {
                        let settings = try await api.settings(.lens)
                        try Task.checkCancellation()
                        focusMode = settings["selected_id"] as? Int
                    }
                    configurationIssue = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    zoom = nil
                    focusMode = nil
                    #if DEBUG
                    if diagnostics && configurationIssue == nil { NSLog("POV zoom settings: %@", error.localizedDescription) }
                    #endif
                    configurationIssue = error.localizedDescription
                }
                nextConfig = ProcessInfo.processInfo.systemUptime + (configurationIssue == nil ? 2 : 4)
                if pending.isEmpty { switching = false }
            }
            if savedPreset != nil && now >= savedUntil { savedPreset = nil }
            if readPositions && now >= nextPresets {
                // Presets are optional, so a failed read only hides their buttons.
                let list = try? await api.lensPresets()
                guard !Task.isCancelled else { return }
                if let list { presets = list }
                nextPresets = list == nil ? ProcessInfo.processInfo.systemUptime + 5 : .infinity
            }
            if readPositions && now >= nextMotor {
                do {
                    if transport == nil {
                        let port = (try? await api.lensPort()) ?? 5230
                        try Task.checkCancellation()
                        transport = LensTransport(host: host, port: port)
                    }
                    if let transport {
                        let z = try await transport.read(.zoom)
                        let f = try await transport.read(.focus)
                        try Task.checkCancellation()
                        #if DEBUG
                        if diagnostics && zoomPosition == nil {
                            NSLog("POV Monitor received lens positions: zoom %d, focus %d", z, f)
                        }
                        #endif
                        let refreshCrop = zoom?.mode == .hybrid && z != zoomPosition &&
                            (z > LensScale.opticalEnd || (zoom?.activeCrop ?? 100) > 100)
                        zoomPosition = z
                        focusPosition = f
                        motorIssue = nil
                        if refreshCrop, let config = try? await api.readCrop(hybrid: true) {
                            try Task.checkCancellation()
                            zoom = config
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    transport = nil
                    zoomPosition = nil
                    focusPosition = nil
                    #if DEBUG
                    if diagnostics && motorIssue == nil { NSLog("POV lens feedback: %@", error.localizedDescription) }
                    #endif
                    motorIssue = "Lens position unavailable. " + error.localizedDescription
                }
                nextMotor = now + (transport == nil ? 1.5 : 0.35)
            }
            do { try await Task.sleep(for: .milliseconds(readPositions ? 75 : 300)) }
            catch { return }
        }
    }

    private func perform(_ action: Action, api: CameraAPI, transport: LensTransport?) async throws {
        switch action {
        case .zoomMode(let mode):
            try await api.setZoomMode(mode)
        case .focusMode(let mode):
            try await api.changeSetting(.lens, key: "mode", value: mode)
        case .refocus:
            try await api.changeSetting(.lens, key: "step", value: 25)
        case .recall(let id):
            try await api.recallPreset(id)
        case .save(let id):
            try await api.savePreset(id)
        case let .move(control, target, selectedMode):
            switch control {
            case .crop:
                try await api.setDigitalCrop(target)
            case .zoom:
                guard let transport else { throw URLError(.notConnectedToInternet) }
                guard zoom?.mode == selectedMode else { throw LensError.modeChanged }
                try Task.checkCancellation()
                try await transport.move(.zoom, to: target)
            case .focus:
                guard let transport else { throw URLError(.notConnectedToInternet) }
                guard focusMode == 1 else { throw LensError.rejected }
                try Task.checkCancellation()
                try await transport.move(.focus, to: target)
            }
        }
    }
}
