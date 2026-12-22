import SwiftUI

struct CameraControlPanel: View {
    let host: String
    let monitoring: Bool
    let recording: Bool
    /// The camera's audio switch as last read by the monitor, nil while unknown.
    var cameraAudio: Bool? = nil
    @Binding var showAudioMeters: Bool
    /// Called after the panel sends a change, including one whose acknowledgement was lost.
    var didChange: (SettingsTab) -> Void = { _ in }
    @State private var tab = SettingsTab.lens
    @State private var fields: CameraFields = [:]
    @State private var busy = false
    @State private var message: String?
    @State private var confirmedSize: String?
    @State private var ndiMode: Int?
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Camera controls", selection: $tab) {
                ForEach(SettingsTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(busy)
            if tab == .audio {
                Toggle("Show audio meters", isOn: $showAudioMeters)
                    .toggleStyle(.switch)
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    // The iOS 26 and later switch draws wider than its layout slot, and the panel clips at its edge.
                    .padding(.trailing, 4)
                    .accessibilityHint("Shows the left and right input levels over the preview.")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if let message {
                        Button { refresh += 1 } label: { Label(message + " · Retry", systemImage: "arrow.clockwise") }
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if tab == .lens { LensControlsView(host: host, monitoring: monitoring) }
                    if tab != .lens && fields.isEmpty && message == nil { ProgressView().frame(maxWidth: .infinity) }
                    if !fields.isEmpty {
                        switch tab {
                        case .lens: EmptyView()
                        case .exposure: exposure
                        case .color: color
                        case .audio: audio
                        case .video: video
                        }
                    }
                }
                .disabled(busy)
            }
        }
        .onChange(of: cameraAudio) { on in
            // Reload the Audio tab when the switch was changed elsewhere, such as on the remote.
            guard tab == .audio, !busy, let on, let shown = selected("switch"), (shown == 1) != on else { return }
            refresh += 1
        }
        .task(id: "\(tab.rawValue)-\(refresh)") {
            fields = [:]
            confirmedSize = nil
            message = nil
            guard tab != .lens else { return }
            do {
                let api = CameraAPI(host: host)
                let values = try await api.settings(tab)
                if tab == .video { ndiMode = try await api.encoderNDIMode() }
                try Task.checkCancellation()
                fields = values
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    private func set(_ key: String, _ value: Int) {
        guard !busy else { return }
        busy = true
        confirmedSize = nil
        message = nil
        let api = CameraAPI(host: host), currentTab = tab
        Task {
            defer { busy = false; didChange(currentTab) }
            do {
                try await api.changeSetting(currentTab, key: key, value: value)
                let updated = try await api.settings(currentTab)
                if tab == currentTab {
                    fields = updated
                    if currentTab == .video && key == "resolution",
                       let verified = VideoFormat(fields: updated).main,
                       let w = verified["width"] as? Int, let h = verified["height"] as? Int {
                        if w * 10000 + h == value { confirmedSize = "Camera confirmed \(w) × \(h)." }
                        else { message = "The camera now reports \(w) × \(h)." }
                    }
                }
            } catch {
                guard currentTab == tab else { return }
                message = error.localizedDescription
                if currentTab == .video, let actual = try? await api.settings(.video), tab == currentTab { fields = actual }
                if currentTab == .audio, let actual = try? await api.settings(.audio) {
                    fields = actual
                    if selected(key) == value { message = nil }
                }
            }
        }
    }

    private func selected(_ key: String) -> Int? {
        (fields[key] as? CameraFields)?["selected_id"] as? Int ?? fields[key] as? Int
    }

    private func choice(_ title: String, key: String, options: [(Int, String)], current: Int?) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 6)
            Menu {
                ForEach(options, id: \.0) { option in
                    Button { set(key, option.0) } label: {
                        if option.0 == current { Label(option.1, systemImage: "checkmark") }
                        else { Text(option.1) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(options.first(where: { $0.0 == current })?.1 ?? "Select")
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .frame(minHeight: 36)
            }
            .disabled(options.isEmpty)
        }.font(.subheadline)
    }

    private func cameraList(_ key: String, list: String) -> [(Int, String)] {
        let values = (fields[key] as? CameraFields)?[list] as? [String] ?? []
        return values.enumerated().map { ($0.offset, $0.element) }
    }

    @ViewBuilder private var exposure: some View {
        let mode = selected("mode")
        choice("Exposure", key: "mode", options: [(0,"Auto"),(1,"Manual"),(2,"Shutter priority")], current: mode)
        if mode == 1 || mode == 2 {
            choice("Shutter", key: "shutter", options: cameraList("shutter", list: "shutter_list"), current: selected("shutter"))
        }
        if mode == 1 { level("Gain", key: "gain", max: 16) }
        if mode == 0 || mode == 2 {
            choice("Compensation", key: "bias_enable", options: [(0,"Off"),(1,"On")], current: selected("bias_enable"))
            if selected("bias_enable") == 1 {
                choice("Exposure bias", key: "bias", options: (-3...3).map { ($0, $0 > 0 ? "+\($0)" : String($0)) },
                       current: selected("bias"))
            }
            // The camera picks the gain in these modes. The limit caps it to hold noise down in dim light.
            level("Gain limit", key: "gain_limit", max: 16)
        }
    }

    @ViewBuilder private var color: some View {
        choice("White balance", key: "mode", options: [(0,"Auto"),(1,"Manual"),(2,"Kelvin"),(3,"One-push")], current: selected("mode"))
        if selected("mode") == 2 {
            choice("Temperature", key: "var", options: cameraList("var", list: "var_list"), current: selected("var"))
        } else if selected("mode") == 1 {
            level("Red gain", key: "rgain", max: 255)
            level("Blue gain", key: "bgain", max: 255)
        } else if selected("mode") == 3 {
            Button("Set white balance") { set("wb_adjust", 1) }.buttonStyle(.bordered)
        }
    }

    @ViewBuilder private var audio: some View {
        let source = selected("ai_type")
        choice("Camera audio", key: "switch", options: [(0,"Off"),(1,"On")], current: selected("switch"))
        if selected("switch") == 1 {
            choice("Input", key: "ai_type", options: [(0,"Line In"),(1,"Mic")], current: source)
            level("Input level", key: "volume", max: source == 1 ? 75 : 100)
            choice("Channels", key: "channel", options: [(1,"Mono"),(2,"Stereo")], current: selected("channel"))
        }
    }

    @ViewBuilder private var video: some View {
        let format = VideoFormat(fields: fields)
        if format.main != nil {
            if recording { Text("Stop recording to change the video format.").font(.caption).foregroundStyle(.secondary) }
            VStack(spacing: 2) {
                choice("HDMI/SDI output", key: "output", options: format.outputs.enumerated().map { ($0.offset, $0.element) },
                       current: format.outputs.firstIndex(of: format.output))
                EncoderFields(format: format, stream: .main, ndiMode: ndiMode) { control, value in
                    set(control.rawValue, value)
                }.font(.subheadline)
            }.disabled(recording)
            if busy { ProgressView("Applying video settings…").font(.caption) }
            if let confirmedSize { Label(confirmedSize, systemImage: "checkmark.circle").font(.caption) }
            Text("Recording resolution sets the SD video and main stream size. The Fast preview uses the smaller substream.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func level(_ title: String, key: String, max: Int) -> some View {
        if let value = selected(key) {
            SettingSlider(title: title, value: value, upper: max) { set(key, $0) }
                .id("\(key)-\(value)-\(max)")
        }
    }
}

private struct SettingSlider: View {
    let title: String
    let confirmedValue: Int
    let upper: Int
    let save: (Int) -> Void
    @State private var local: Double
    init(title: String, value: Int, upper: Int, save: @escaping (Int) -> Void) {
        self.title = title
        self.confirmedValue = value
        self.upper = upper
        self.save = save
        _local = State(initialValue: Double(min(max(value, 0), upper)))
    }
    var body: some View {
        HStack {
            Text(title).font(.subheadline)
            Slider(value: $local, in: 0...Double(upper), step: 1) { dragging in
                if !dragging {
                    save(Int(local))
                    local = Double(confirmedValue)
                }
            }.accessibilityLabel(title)
            Text(String(Int(local))).font(.caption.monospacedDigit()).frame(minWidth: 20)
        }.frame(minHeight: 36)
    }
}
