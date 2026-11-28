import SwiftUI

struct GeneralSettingsView: View {
    let host: String
    let preview: PreviewStatus
    @ObservedObject var recorder: Recorder
    @Environment(\.dismiss) private var dismiss
    @AppStorage("network") private var network = CameraNetwork.automatic
    @AppStorage("homeAddress") private var home = "10.0.0.169"
    @AppStorage("fullDetail") private var detail = false
    @AppStorage("keepAwake") private var keepAwake = true
    @AppStorage("monitorHeadphones") private var headphones = false
    @AppStorage("showLiveBadge") private var live = true
    @AppStorage("showElapsedTimer") private var elapsed = true
    @AppStorage("recordHaptics") private var haptics = false
    @AppStorage("lowSpaceMinutes") private var lowSpace = 0
    @AppStorage("showTallyBorder") private var tallyBorder = true
    @AppStorage("tallyWhileRecording") private var tallyRed = false
    @AppStorage("tallyWhileConnected") private var tallyGreen = false
    @State private var tally: TallyLight?
    @State private var identity: CameraIdentity?
    @State private var identityError: String?
    @State private var controls: String?
    @State private var storage: String?
    @State private var checking = false
    @State private var confirmRestart = false
    @State private var restarting = false
    @State private var restartMessage: String?
    @State private var copied = false
    @State private var testingSpeed = false
    @State private var speedMessage: String?
    private enum Panel: String, Identifiable { case connection, about; var id: Self { self } }
    @State private var panel: Panel?

    private var videoStatus: String {
        switch preview {
        case .live: return "Receiving frames"
        case .connecting: return "Waiting for frames"
        case .reconnecting: return "Reconnecting"
        }
    }
    private var api: CameraAPI { CameraAPI(host: host) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    Button { panel = .connection } label: { LabeledContent("Connection", value: network.name) }
                    LabeledContent("Camera address", value: host)
                    Button { Task { await testConnection() } } label: {
                        HStack { Text("Test connection"); if checking { Spacer(); ProgressView() } }
                    }.disabled(checking)
                    if let controls {
                        LabeledContent("Camera controls", value: controls)
                        LabeledContent("Preview", value: videoStatus)
                        LabeledContent("SD card", value: storage ?? "Checking…")
                    }
                }
                Section("Camera") {
                    NavigationLink { StreamingSettingsView(host: host) } label: { Label("Streaming", systemImage: "dot.radiowaves.left.and.right") }
                    NavigationLink { CameraNetworkSettingsView(host: host) } label: { Label("Network", systemImage: "network") }
                    Button("Restart camera…", role: .destructive) { confirmRestart = true }
                        .disabled(restarting || recorder.card?.canStop == true || recorder.pending != nil)
                    if recorder.card?.canStop == true { Text("Stop recording to restart the camera.").font(.footnote) }
                    if let restartMessage { Text(restartMessage).font(.footnote) }
                }
                if tally?.supports(.red) == true || tally?.supports(.green) == true || tallyRed || tallyGreen {
                    Section {
                        if tally?.supports(.red) != false || tallyRed {
                            Toggle("Red while recording", isOn: $tallyRed)
                        }
                        if tally?.supports(.green) != false || tallyGreen {
                            Toggle("Green while connected", isOn: $tallyGreen)
                        }
                        if tallyRed || tallyGreen, let notice = recorder.tallyNotice { Text(notice).font(.footnote) }
                    } header: { Text("Camera tally light") } footer: {
                        Text("POV Monitor sets the camera’s front LED while the app is open and connected. Green switches off when you leave the app. These options put the camera’s tally in Manual mode, which replaces NDI tally.")
                    }
                }
                Section {
                    Picker("Preview quality", selection: $detail) {
                        Text("Fast").tag(false)
                        Text("Full detail").tag(true)
                    }
                    Toggle("Keep screen awake", isOn: $keepAwake)
                    Toggle("Monitor audio on headphones", isOn: $headphones)
                } header: { Text("iPhone preview") } footer: {
                    Text("Fast uses the substream. Full detail shows the main stream used for recording.")
                }
                Section("Recording") {
                    Toggle("Vibrate on confirmed start or stop", isOn: $haptics)
                    Picker("Low space warning", selection: $lowSpace) {
                        Text("Off").tag(0)
                        ForEach([5, 10, 15, 30], id: \.self) { Text("\($0) min remaining").tag($0) }
                    }
                }
                Section {
                    let speed = recorder.card?.storageInfo?.speed ?? .untested
                    let busy = testingSpeed || speed == .testing
                    if let storage = recorder.card?.storageInfo, storage.status != 0 {
                        if let format = storage.fileSystemName { LabeledContent("Format", value: format) }
                        if let size = storage.sizeText { LabeledContent("Size", value: size) }
                    }
                    Button { Task { await testCardSpeed() } } label: {
                        HStack { Text(busy ? "Testing card speed…" : "Test card speed"); if busy { Spacer(); ProgressView() } }
                    }
                    .disabled(busy || recorder.card?.isReady != true || recorder.pending != nil)
                    if !busy, case .measured(let write, let read) = speed {
                        LabeledContent("Write speed", value: String(format: "%.1f MB/s", write))
                        LabeledContent("Read speed", value: String(format: "%.1f MB/s", read))
                        switch CardSpeed.rating(write: write) {
                        case .tooSlow:
                            Label("Too slow to record. The camera needs at least 10 MB/s.", systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote).foregroundStyle(.orange)
                        case .usable:
                            Text("Fast enough to record. The camera recommends 20 MB/s or more.").font(.footnote)
                        case .recommended:
                            Text("Meets the camera’s 20 MB/s recommendation.").font(.footnote)
                        }
                    }
                    if recorder.card?.canStop == true { Text("Stop recording to test the card.").font(.footnote) }
                    if let speedMessage { Text(speedMessage).font(.footnote) }
                } header: { Text("SD card") } footer: {
                    Text("The camera writes and reads back a test file, which takes a few seconds. Outgoing streams can lower the result.")
                }
                Section("Preview overlays") {
                    Toggle("LIVE indicator", isOn: $live)
                    Toggle("Elapsed recording timer", isOn: $elapsed)
                    Toggle("Red border while recording", isOn: $tallyBorder)
                }
                Section("Camera & app info") {
                    LabeledContent("Camera", value: identity?.device_name ?? "Unavailable")
                    if let model = identity?.model { LabeledContent("Model", value: model) }
                    if let firmware = identity?.firmware_version { LabeledContent("Firmware", value: firmware) }
                    if let identityError { Text(identityError).font(.footnote) }
                    Button(copied ? "Diagnostics copied" : "Copy diagnostics") {
                        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
                        UIPasteboard.general.string = ["POV Monitor \(version)", "Camera \(identity?.model ?? "Unknown")",
                            "Firmware \(identity?.firmware_version ?? "Unknown")", "Address \(host)",
                            "Preview \(videoStatus)", "Recorder \(recorder.connection.rawValue)",
                            "SD card \(recorder.card?.statusText ?? "Unknown")"].joined(separator: "\n")
                        copied = true
                    }
                    Button("About & signing expiration") { panel = .about }
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: host) {
                do { identity = try await api.identity(); identityError = nil }
                catch { if !Task.isCancelled { identityError = error.localizedDescription } }
                // Cameras without a tally LED reject this read. The setting stays hidden for them.
                tally = try? await api.tallyLight()
            }
            .alert("Restart camera?", isPresented: $confirmRestart) {
                Button("Restart", role: .destructive) { Task { await restart() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Live streams will disconnect while the camera restarts. The preview reconnects automatically.") }
            .sheet(item: $panel) { item in
                switch item {
                case .connection:
                    ConnectionsView(current: network, home: home) { choice, address in home = address; network = choice }
                case .about: AboutView()
                }
            }
        }
    }

    @MainActor private func testConnection() async {
        guard !checking else { return }
        checking = true
        controls = "Checking…"
        storage = nil
        defer { checking = false }
        do {
            identity = try await api.identity()
            identityError = nil
            controls = "Reachable"
        } catch { controls = error.localizedDescription }
        do { storage = try await api.readCard()?.statusText ?? "No SD card" }
        catch { storage = error.localizedDescription }
    }

    @MainActor private func testCardSpeed() async {
        guard !testingSpeed else { return }
        testingSpeed = true
        speedMessage = nil
        defer { testingSpeed = false }
        do { _ = try await api.testCardSpeed() }
        catch { if !Task.isCancelled { speedMessage = error.localizedDescription } }
    }

    @MainActor private func restart() async {
        guard !restarting else { return }
        restarting = true
        defer { restarting = false }
        do {
            try await api.restartCamera()
            restartMessage = "Restart accepted. Waiting for the camera…"
        } catch let error as URLError where [.timedOut, .networkConnectionLost].contains(error.code) {
            restartMessage = "The connection closed. Checking whether the camera returns…"
        } catch { restartMessage = error.localizedDescription; return }
        // Send the restart once. Subsequent requests only look for the returning camera.
        for _ in 0..<24 {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            if let camera = try? await api.identity() {
                identity = camera
                restartMessage = "Camera reachable again."
                return
            }
        }
        restartMessage = "Camera is still unreachable. Check the Wi-Fi connection and camera address."
    }
}
