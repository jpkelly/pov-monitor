import SwiftUI
import Darwin

private let monitorBackground = Color(red: 0.055, green: 0.065, blue: 0.072)
private let recordRed = Color(red: 1.0, green: 0.32, blue: 0.29)
private let signalGreen = Color(red: 0.52, green: 0.89, blue: 0.67)

private enum MonitorSheet: String, Identifiable {
    case connection, clips, lastTake, settings, about
    var id: Self { self }
}

struct MonitorView: View {
    @AppStorage("network") private var network = CameraNetwork.automatic
    @State private var detectedNetwork = CameraNetwork.detected()
    @AppStorage("homeAddress") private var homeAddress = "10.0.0.169"
    @AppStorage("showAudioMeters") private var showAudioMeters = true
    @StateObject private var recorder = Recorder()
    @AppStorage("showPreviewOverlays") private var showOverlays = true
    @AppStorage("fullDetail") private var fullDetail = false
    @AppStorage("keepAwake") private var keepAwake = true
    @AppStorage("monitorHeadphones") private var headphones = false
    @AppStorage("showLiveBadge") private var liveBadge = true
    @AppStorage("showElapsedTimer") private var elapsedTimer = true
    @AppStorage("showTallyBorder") private var tallyBorder = true
    @AppStorage("tallyWhileRecording") private var tallyRed = false
    @AppStorage("tallyWhileConnected") private var tallyGreen = false
    @AppStorage("recordHaptics") private var recordHaptics = false
    @AppStorage("lowSpaceMinutes") private var lowSpaceMinutes = 0
    @State private var bitsPerSecond: Int?
    @State private var cameraAudio: Bool?
    @State private var encoderRevision = 0
    @State private var rtspPort = 554
    @State private var moreOpen = false
    @Environment(\.scenePhase) private var scene
    @State private var preview = PreviewStatus.connecting
    @State private var expanded = false
    @State private var sheet: MonitorSheet?

    private var effectiveNetwork: CameraNetwork { network == .automatic ? detectedNetwork : network }
    private var host: String { effectiveNetwork == .hotspot ? CameraNetwork.hotspotIP : homeAddress }
    private var awake: Bool { scene != .background }
    private var reviewing: Bool { sheet == .clips || sheet == .lastTake }
    private var monitorID: String { awake ? host : "" }

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let layout = landscape && !expanded
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                : AnyLayout(VStackLayout(spacing: expanded ? 0 : 12))
            VStack(alignment: .leading, spacing: expanded ? 0 : (landscape ? 4 : 8)) {
                if !expanded {
                    header
                    cardStatus
                }
                layout {
                    VStack(spacing: expanded ? 0 : (landscape ? 6 : 12)) {
                        video
                        if !expanded {
                            HStack(spacing: 0) {
                                Color.clear.frame(width: 44, height: 1).accessibilityHidden(true)
                                Spacer(minLength: 2)
                                recordButton
                                Spacer(minLength: 2)
                                Button { sheet = .lastTake } label: {
                                    Image(systemName: "play.rectangle")
                                        .font(.title3)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Play Last Take")
                                .help("Play Last Take")
                                .disabled(recorder.pending != nil)
                            }
                            if let notice = recorder.notice {
                                Text(notice).font(.caption).foregroundStyle(.orange)
                            }
                            if let notice = recorder.tallyNotice {
                                Text(notice).font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: expanded ? .infinity : nil)
                    CameraControlPanel(host: host, monitoring: awake && !expanded && !reviewing,
                                       recording: recorder.card?.canStop == true || recorder.pending != nil,
                                       cameraAudio: cameraAudio, showAudioMeters: $showAudioMeters) { tab in
                        if tab == .video || tab == .audio { encoderRevision += 1 }
                    }
                        .id(monitorID)
                        .frame(width: expanded ? 0 : (landscape ? min(335, geo.size.width * 0.43) : nil))
                        .frame(maxHeight: expanded ? 0 : .infinity, alignment: .top)
                        .clipped()
                        .disabled(expanded)
                        .accessibilityHidden(expanded)
                }
            }
            .accessibilityHidden(moreOpen)
            .padding(.horizontal, expanded ? 0 : (landscape ? 12 : 18))
            .padding(.vertical, expanded ? 0 : (landscape ? 4 : 12))
        }
        .overlayPreferenceValue(OptionsAnchor.self) { anchor in
            if moreOpen, let anchor {
                GeometryReader { geometry in
                    ZStack(alignment: .topTrailing) {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { moreOpen = false }
                            .accessibilityHidden(true)
                        MonitorOptions(showOverlays: $showOverlays) { destination in
                            moreOpen = false
                            sheet = destination
                        }
                        .accessibilityAction(.escape) { moreOpen = false }
                        .padding(.top, geometry[anchor].maxY + 4)
                        .padding(.trailing, max(8, geometry.size.width - geometry[anchor].maxX))
                    }
                }
            }
        }
        .ignoresSafeArea(edges: expanded ? .all : [])
        .statusBarHidden(expanded)
        .persistentSystemOverlays(expanded ? .hidden : .automatic)
        .foregroundStyle(.white)
        .background((expanded ? Color.black : monitorBackground).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task(id: scene == .active && network == .automatic) {
            guard scene == .active && network == .automatic else { return }
            while !Task.isCancelled {
                let current = CameraNetwork.detected()
                if current != detectedNetwork { detectedNetwork = current }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .task(id: monitorID) {
            guard awake else { return }
            await recorder.monitor(host)
        }
        .onChange(of: monitorID) { _ in
            preview = .connecting
            cameraAudio = nil
            if !awake { recorder.suspend() }
        }
        .onChange(of: scene) { phase in
            UIApplication.shared.isIdleTimerDisabled = keepAwake && phase == .active
            if phase == .background { moreOpen = false }
            // Ask iOS for a moment to switch off the green "connected" tally.
            let task = UIApplication.shared.beginBackgroundTask()
            Task {
                await recorder.setForeground(phase == .active)
                UIApplication.shared.endBackgroundTask(task)
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = keepAwake && scene == .active
            recorder.setTallyOptions(redWhileRecording: tallyRed, greenWhileConnected: tallyGreen)
        }
        .onChange(of: tallyRed) { recorder.setTallyOptions(redWhileRecording: $0, greenWhileConnected: tallyGreen) }
        .onChange(of: tallyGreen) { recorder.setTallyOptions(redWhileRecording: tallyRed, greenWhileConnected: $0) }
        .onChange(of: keepAwake) { UIApplication.shared.isIdleTimerDisabled = $0 && scene == .active }
        .task(id: "\(monitorID)-\(sheet == .settings)") {
            guard awake else { return }
            if let feeds = try? await CameraAPI(host: host).localFeeds(), !Task.isCancelled {
                rtspPort = feeds.rtsp.first.flatMap { URLComponents(string: $0.url)?.port } ?? 554
            }
        }
        // Refetch after Video or Audio changes and when a sheet closes, since Streaming settings
        // can also change the recording bitrate.
        .task(id: "\(monitorID)-\(sheet == nil)-\(encoderRevision)") {
            guard awake else { bitsPerSecond = nil; return }
            let api = CameraAPI(host: host)
            while !Task.isCancelled {
                do {
                    let video = VideoFormat(fields: try await api.settings(.video)).main?["bitrate"] as? Int
                    let audio = try await api.settings(.audio)
                    try Task.checkCancellation()
                    let choice = audio["bitrate"] as? CameraFields
                    let rates = choice?["bitrate_list"] as? [Int] ?? []
                    let index = choice?["selected_id"] as? Int ?? -1
                    let audioRate = audio["switch"] as? Int == 1 && rates.indices.contains(index) ? rates[index] : 0
                    bitsPerSecond = video.map { $0 + audioRate }
                } catch { if !Task.isCancelled { bitsPerSecond = nil } }
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
            }
        }
        // The remote's mic button also switches camera audio, so this is polled.
        .task(id: "\(monitorID)-\(reviewing)-\(encoderRevision)") {
            guard awake, !reviewing else { return }
            let api = CameraAPI(host: host)
            while !Task.isCancelled {
                let audio = try? await api.settings(.audio)
                guard !Task.isCancelled else { return }
                // A failed read keeps the last known state, so the audio-off warning doesn't blink out.
                if let on = audio?["switch"] as? Int { cameraAudio = on == 1 }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(item: $sheet) { item in
            switch item {
            case .connection:
                ConnectionsView(current: network, home: homeAddress) { selected, address in
                    homeAddress = address
                    network = selected
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            case .clips:
                ClipsView(host: host).id(host)
            case .lastTake:
                LastTakeView(host: host).id(host)
            case .settings:
                GeneralSettingsView(host: host, preview: preview, recorder: recorder).id(host)
            case .about:
                AboutView()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "viewfinder").font(.title2.weight(.semibold))
            ViewThatFits(in: .horizontal) {
                Text("POV Monitor").font(.title2.weight(.semibold)).fixedSize()
                Text("POV").font(.headline).fixedSize()
            }.accessibilityLabel("POV Monitor")
            Spacer(minLength: 0)
            Button {
                sheet = .connection
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "wifi")
                    Text(effectiveNetwork.name).font(.subheadline.weight(.medium)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 4).frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Camera connection, \(effectiveNetwork.name)")
            .disabled(recorder.pending != nil)
            Button { moreOpen.toggle() } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 32, height: 44)
            }
            .accessibilityLabel("More options")
            .anchorPreference(key: OptionsAnchor.self, value: .bounds) { $0 }
        }
    }

    private var video: some View {
        ZStack {
            Color.black
            if awake && !reviewing {
                Preview(host: host, streamPath: fullDetail ? "/main/av" : "/sub/av", port: rtspPort, headphones: headphones) { preview = $0 }
            }
            if preview != .live {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text(preview == .reconnecting ? "Reconnecting preview…" : "Connecting to camera…")
                        .font(.subheadline)
                    if recorder.connection == .unreachable {
                        Text("Check Wi-Fi and Local Network access for POV Monitor.")
                            .multilineTextAlignment(.center).font(.caption)
                    }
                }
                .padding(12)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .aspectRatio(16/9, contentMode: .fit)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 6) {
                // The audio-off warning stays when the other overlays are hidden.
                if let cameraAudio, showOverlays || !cameraAudio {
                    Image(systemName: cameraAudio ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(cameraAudio ? .white : .orange)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.black.opacity(0.65), in: Capsule())
                        .opacity(recorder.connection == .unreachable ? 0.4 : 1)
                        .accessibilityLabel(cameraAudio ? "Camera audio on" : "Camera audio off")
                }
                if showOverlays {
                    if let clock = recorder.clock, elapsedTimer {
                        HStack(spacing: 5) {
                            Image(systemName: recorder.connection == .unreachable ? "wifi.slash" :
                                    (recorder.card?.recordingStatus == 2 ? "pause.fill" : "record.circle"))
                                .foregroundStyle(recorder.connection == .unreachable ? .secondary : recordRed)
                            RecordingTimer(clock: clock, frozenAt: recorder.connection == .unreachable ? recorder.lastConfirmedAt : nil)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.black.opacity(0.6), in: Capsule())
                    } else if preview == .live && liveBadge && recorder.clock == nil {
                        HStack(spacing: 6) {
                            Circle().fill(signalGreen).frame(width: 7, height: 7)
                            Text("LIVE").font(.caption2.weight(.bold)).tracking(1)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.65), in: Capsule())
                        .accessibilityLabel("Live video")
                    }
                }
            }.padding(10)
        }
        .overlay(alignment: .leading) {
            if showOverlays && showAudioMeters && awake && !reviewing {
                GeometryReader { geometry in
                    CameraAudioMeter(host: host)
                        .id(host)
                        .frame(width: 48, height: geometry.size.height * 0.84)
                        .padding(.leading, 8)
                        .frame(maxHeight: .infinity, alignment: .center)
                }
                .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : 10))
        .overlay {
            // Tally: the camera confirms an SD recording is running. Dimmed while that can't be rechecked.
            if tallyBorder && recorder.card?.recordingStatus == 1 {
                RoundedRectangle(cornerRadius: expanded ? 0 : 10)
                    .strokeBorder(recordRed, lineWidth: expanded ? 6 : 4)
                    .opacity(recorder.connection == .unreachable ? 0.4 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .overlay(alignment: .bottomTrailing) {
            if showOverlays {
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .padding(7)
                        .background(.black.opacity(0.65), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Exit full screen" : "Expand preview")
            }
        }
        .accessibilityAction(named: expanded ? "Exit full screen" : "Expand preview") { expanded.toggle() }
        .accessibilityAction(.escape) { expanded = false }
    }

    private var cardStatus: some View {
        HStack(spacing: 6) {
            Image(systemName: "sdcard").accessibilityLabel("SD card")
            if let mib = recorder.card?.storageInfo?.freespace {
                let minutes = bitsPerSecond.flatMap { CameraAPI.minutesRemaining(freeMiB: mib, bitsPerSecond: $0) }
                if let minutes, lowSpaceMinutes > 0 && minutes <= lowSpaceMinutes {
                    Label("~\(minutes) min left", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    Text(String(format: "%.1f GiB free", Double(mib) / 1024)
                         + (minutes.map { " · " + CameraAPI.timeLeftText(minutes: $0) } ?? ""))
                        .monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            Spacer(minLength: 4)
            Text(recorder.connection == .connected ? (recorder.card?.statusText ?? "") : recorder.connection.rawValue)
                .fontWeight(.semibold)
                .foregroundStyle(recorder.card?.isActive == true ? recordRed :
                                    (recorder.card?.isReady == true ? signalGreen : .secondary))
                .lineLimit(1).minimumScaleFactor(0.8)
                .accessibilityIdentifier("recorderStatus")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var recordButton: some View {
        let stopping = recorder.card?.canStop == true
        return Button {
            Task {
                await recorder.setRecording(!stopping, on: host)
                if recordHaptics, recorder.connection == .connected, recorder.notice == nil,
                   (stopping ? recorder.card?.isReady : recorder.card?.isActive) == true {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            }
        } label: {
            let title = recorder.pending.map { $0 ? "Starting…" : "Stopping…" } ?? (stopping ? "Stop recording" : "Record")
            ViewThatFits(in: .horizontal) {
                recordLabel(title, reserve: "Stop recording", stopping: stopping).fixedSize()
                recordLabel(recorder.pending == nil && stopping ? "Stop" : title, reserve: "Record", stopping: stopping)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(minHeight: 32)
            .background(recorder.canControl ? recordRed : Color.white.opacity(0.12), in: Capsule())
            .foregroundStyle(recorder.canControl ? Color.black : Color.white.opacity(0.75))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!recorder.canControl)
        .accessibilityLabel(stopping ? "Stop recording" : "Record")
        .accessibilityIdentifier("recordButton")
    }

    private func recordLabel(_ title: String, reserve: String, stopping: Bool) -> some View {
        HStack(spacing: 6) {
            ZStack {
                if recorder.pending != nil { ProgressView().controlSize(.small) }
                else { Image(systemName: stopping ? "stop.fill" : "circle.fill").font(.caption) }
            }.frame(width: 16, height: 16)
            ZStack {
                Text(reserve).hidden().accessibilityHidden(true)
                Text(title)
            }
        }.lineLimit(1)
    }
}

private struct OptionsAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct MonitorOptions: View {
    @Binding var showOverlays: Bool
    let select: (MonitorSheet) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle("Show overlays", isOn: $showOverlays)
                .frame(minHeight: 46)
            Divider()
            Button { select(.clips) } label: {
                Label("SD card clips", systemImage: "film.stack")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            Button { select(.settings) } label: {
                Label("Settings", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            Button { select(.about) } label: {
                Label("About", systemImage: "info.circle")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
        }
        .font(.body)
        .buttonStyle(.plain)
        .toggleStyle(.switch)
        .padding(.horizontal, 14).padding(.vertical, 5)
        .frame(width: 230)
        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.14)).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

private struct RecordingTimer: View {
    let clock: RecordingClock
    let frozenAt: TimeInterval?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Text(clock.text(at: frozenAt ?? ProcessInfo.processInfo.systemUptime))
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .fixedSize()
                .accessibilityLabel("Elapsed recording time")
                .accessibilityValue(clock.text(at: frozenAt ?? ProcessInfo.processInfo.systemUptime))
        }
    }
}

struct ConnectionsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selection: CameraNetwork
    @State private var address: String
    let savedHome: String
    let save: (CameraNetwork, String) -> Void

    init(current: CameraNetwork, home: String, save: @escaping (CameraNetwork, String) -> Void) {
        _selection = State(initialValue: current)
        _address = State(initialValue: home)
        savedHome = home
        self.save = save
    }

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        var ipv4 = in_addr()
        return inet_pton(AF_INET, trimmed, &ipv4) == 1
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Connection", selection: $selection) {
                    ForEach(CameraNetwork.allCases) { Text($0.name).tag($0) }
                }.pickerStyle(.segmented)
                Section {
                    if selection != .hotspot {
                        TextField("Camera IP address", text: $address)
                            .keyboardType(.decimalPad).autocorrectionDisabled()
                    } else {
                        LabeledContent("Camera IP", value: CameraNetwork.hotspotIP)
                    }
                } header: {
                    Text(selection == .hotspot ? "Hotspot" : "Camera IP on Wi-Fi")
                } footer: {
                    switch selection {
                    case .automatic:
                        Text("Join the camera’s POVZoom hotspot or your home Wi-Fi. Auto selects the camera address for that network.")
                    case .home: Text("Join the same Wi-Fi network as your camera.")
                    case .hotspot: Text("Join the camera’s POVZoom hotspot in iPhone Wi-Fi settings.")
                    }
                }
            }
            .navigationTitle("Connection").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        save(selection, valid ? trimmed : savedHome)
                        dismiss()
                    }.disabled(selection != .hotspot && !valid)
                }
            }
        }
    }
}
