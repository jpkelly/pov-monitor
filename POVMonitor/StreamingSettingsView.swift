import SwiftUI

struct StreamingSettingsView: View {
    let host: String
    @State private var feeds: LocalFeeds?
    @State private var lanAddress: String?
    @State private var ndi: NDISender?
    @State private var destinations: [StreamDestination] = []
    @State private var busy = true
    @State private var message: String?
    @State private var adding = false
    @State private var ndiChange: Bool?
    @State private var ndiRestartHint: String?
    private var api: CameraAPI { CameraAPI(host: host) }

    var body: some View {
        Form {
            if busy { ProgressView("Reading camera…") }
            if let message { Text(message).foregroundStyle(.orange) }
            Section("Local RTSP streams") {
                ForEach(feeds?.rtsp ?? []) { feed in
                    if let stream = EncoderStream(rawValue: feed.id) {
                        NavigationLink {
                            RTSPEncoderView(api: api, stream: stream)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                LabeledContent(stream.title, value: feed.enabled == 1 ? "On" : "Off")
                                if let w = feed.width, let h = feed.height, let fps = feed.framerate {
                                    Text("\(w) × \(h) · \(fps) fps").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.accessibilityHint("Edit video encoder settings")
                    }
                    copyFeed(feed.url)
                }
            }
            if let srt = feeds?.srt.first {
                Section("SRT Listener") {
                    Toggle("Enable listener", isOn: Binding(get: { srt.enabled == 1 }, set: { enabled in
                        apply { try await api.switchSRT(enabled) }
                    }))
                    copyFeed(srt.url)
                    NavigationLink("Listener settings") { SRTEditor(api: api, listener: srt) }
                }
            }
            if let ndi {
                Section("NDI Sender") {
                    Toggle("Enable NDI", isOn: Binding(get: { ndi.enabled == 1 }, set: { ndiChange = $0 }))
                        .disabled(ndi.activate != 1)
                    if ndi.activate == 1 {
                        NavigationLink {
                            NDIEditor(api: api, sender: ndi) {
                                ndiRestartHint = "Sender settings saved. Restart the camera from Settings to apply NDI changes."
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                LabeledContent("Sender settings", value: ndi.formatLabel)
                                Text(ndi.machinename).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        Button { UIPasteboard.general.string = ndi.machinename } label: {
                            Label("Copy source name", systemImage: "doc.on.doc")
                        }
                    } else {
                        Text("NDI activation is required on this camera.").font(.footnote)
                    }
                    if let ndiRestartHint { Text(ndiRestartHint).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            Section("Outgoing WAN streams") {
                ForEach(destinations) { dest in
                    Toggle(isOn: Binding(get: { dest.enabled == 1 }, set: { enabled in
                        apply { try await api.switchDestination(dest, enabled: enabled) }
                    })) {
                        VStack(alignment: .leading) {
                            Text(dest.name)
                            Text(dest.kind).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Add destination") { adding = true }
                NavigationLink("Manage destinations on camera") {
                    CameraWebPage(host: host, route: "/setting/stream/wanStream").navigationTitle("WAN streams")
                }
            }
        }
        .disabled(busy)
        .navigationTitle("Streaming").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
            .disabled(busy).accessibilityLabel("Refresh streams") }
        .task { await refresh() }
        .alert(ndiChange == true ? "Enable NDI Sender?" : "Disable NDI Sender?",
               isPresented: Binding(get: { ndiChange != nil }, set: { if !$0 { ndiChange = nil } }),
               presenting: ndiChange) { enabled in
            Button(enabled ? "Enable NDI" : "Disable NDI") {
                apply {
                    try await api.switchNDI(enabled)
                    ndiRestartHint = enabled ? "Restart the camera from Settings to finish enabling NDI."
                                             : "If the source still appears on the network, restart the camera from Settings."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { enabled in
            Text(enabled
                 ? "Zowietek recommends restarting after enabling NDI. Live streams may disconnect. You can restart later from Settings."
                 : "Disabling NDI disconnects its viewers. A camera restart may be needed. You can restart later from Settings.")
        }
        .sheet(isPresented: $adding, onDismiss: { Task { await refresh() } }) { DestinationEditor(api: api) }
    }

    @ViewBuilder private func copyFeed(_ raw: String) -> some View {
        let addresses = [host] + (lanAddress.flatMap { $0 == host || $0 == "0.0.0.0" ? nil : [$0] } ?? [])
        ForEach(addresses, id: \.self) { address in
            if let url = LocalFeeds.address(raw, on: address) {
                Button { UIPasteboard.general.string = url.absoluteString } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            if addresses.count > 1 {
                                Text(address == host ? "This connection" : "Camera Ethernet").font(.caption2)
                            }
                            Text(url.absoluteString).font(.caption.monospaced()).multilineTextAlignment(.leading)
                        }
                        Spacer()
                        Image(systemName: "doc.on.doc")
                    }
                }.accessibilityHint("Copies the stream address")
            }
        }
    }

    @MainActor private func refresh() async {
        busy = true
        message = nil
        await load()
        busy = false
    }

    @MainActor private func load() async {
        var errors: [String] = []
        lanAddress = try? await api.networkLAN().ip
        do { feeds = try await api.localFeeds() } catch { feeds = nil; errors.append("RTSP/SRT: " + error.localizedDescription) }
        do { ndi = try await api.ndiSender() } catch { ndi = nil; errors.append("NDI: " + error.localizedDescription) }
        do { destinations = try await api.destinations() } catch { destinations = []; errors.append("WAN: " + error.localizedDescription) }
        if !errors.isEmpty { message = ([message].compactMap { $0 } + errors).joined(separator: "\n") }
    }

    @MainActor private func apply(_ work: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            do { try await work() } catch { message = error.localizedDescription }
            await load()
            busy = false
        }
    }
}

private struct NDIEditor: View {
    let api: CameraAPI
    let sender: NDISender
    let onSave: () -> Void
    @State private var draft: NDISender
    @State private var advanced = false

    init(api: CameraAPI, sender: NDISender, onSave: @escaping () -> Void) {
        self.api = api
        self.sender = sender
        self.onSave = onSave
        _draft = State(initialValue: sender)
    }

    var body: some View {
        CameraEditForm(title: "NDI Sender", canSave: draft != sender, save: {
            try await api.saveNDI(original: sender, draft: draft)
            onSave()
        }) {
            Section {
                Picker("Format", selection: $draft.mode_id) {
                    ForEach(NDIFormat.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                    if NDIFormat(rawValue: sender.mode_id) == nil { Text(sender.formatLabel).tag(sender.mode_id) }
                }
                LabeledContent("Source name") { TextField("Source name", text: $draft.machinename).multilineTextAlignment(.trailing) }
                LabeledContent("Groups") { TextField("Public", text: $draft.groups).multilineTextAlignment(.trailing) }
            } footer: {
                Text("Separate group names with commas. Receivers use these groups to find the camera.")
            }
            Section {
                DisclosureGroup("Advanced", isExpanded: $advanced) {
                    if let multicast = Binding($draft.multicast) {
                        Toggle("Multicast", isOn: switchBinding(multicast.enable))
                        if multicast.wrappedValue.enable == 1 {
                            addressField("Multicast address", multicast.netprefix)
                            addressField("Subnet mask", multicast.netmask)
                            Stepper("TTL (hops)   \(multicast.wrappedValue.ttl)", value: multicast.ttl, in: 1...5)
                        }
                    }
                    if let discovery = Binding($draft.discovery_enable), let servers = Binding($draft.discovery) {
                        Toggle("Use discovery server", isOn: switchBinding(discovery))
                        if discovery.wrappedValue == 1 {
                            VStack(alignment: .leading) {
                                Text("Discovery server addresses")
                                TextField("192.168.1.10, 192.168.1.11", text: servers, axis: .vertical)
                                    .keyboardType(.numbersAndPunctuation)
                                Text("Separate multiple IPv4 addresses with commas.").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if draft.multicast == nil && (draft.discovery_enable == nil || draft.discovery == nil) {
                        Text("This firmware did not report advanced NDI settings.").font(.footnote)
                    }
                }
            } footer: {
                Text("After saving, restart the camera from Settings to apply NDI changes. Restarting interrupts live streams.")
            }
        }
    }

    private func switchBinding(_ field: Binding<Int>) -> Binding<Bool> {
        Binding(get: { field.wrappedValue == 1 }, set: { field.wrappedValue = $0 ? 1 : 0 })
    }
    private func addressField(_ label: String, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading) {
            Text(label)
            TextField(label, text: value).keyboardType(.decimalPad)
        }
    }
}

private struct SRTEditor: View {
    let api: CameraAPI
    let running: Bool
    @State var port: String
    @State var streamID: String
    @State var passphrase: String
    @State var keyLength: Int
    init(api: CameraAPI, listener: LocalFeeds.SRT) {
        self.api = api
        running = listener.enabled == 1
        _port = State(initialValue: String(listener.port))
        _streamID = State(initialValue: listener.streamId)
        _passphrase = State(initialValue: listener.passphrase ?? "")
        _keyLength = State(initialValue: listener.key_length ?? 32)
    }
    var body: some View {
        CameraEditForm(title: "SRT Listener", canSave: !running, save: {
            try await api.saveSRT(port: Int(port) ?? 0, streamID: streamID, passphrase: passphrase, keyLength: keyLength)
        }) {
            if running { Text("Turn off the listener to edit these settings.").font(.footnote) }
            Group {
                LabeledContent("Port") { TextField("Port", text: $port).keyboardType(.numberPad).multilineTextAlignment(.trailing) }
                TextField("Stream ID", text: $streamID)
                SecureField("Passphrase (optional)", text: $passphrase)
                Picker("Encryption key", selection: $keyLength) {
                    ForEach([16, 24, 32], id: \.self) { Text("\($0 * 8) bits").tag($0) }
                }
            }.disabled(running)
        }
    }
}

private struct DestinationEditor: View {
    let api: CameraAPI
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var key = ""
    var body: some View {
        NavigationStack {
            CameraEditForm(title: "Add destination", canSave: !name.isEmpty && !address.isEmpty, save: {
                try await api.addDestination(name: name, url: address, key: key)
            }) {
                TextField("Destination name", text: $name)
                TextField("RTMP, RTMPS, or SRT URL", text: $address).keyboardType(.URL)
                if !address.lowercased().hasPrefix("srt:") { SecureField("Stream key (optional)", text: $key) }
                Text("The destination starts when you enable it in Streaming.").font(.footnote).foregroundStyle(.secondary)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private struct CameraEditForm<Fields: View>: View {
    let title: String
    var canSave = true
    let save: () async throws -> Void
    @ViewBuilder let fields: () -> Fields
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        Form {
            fields()
            if let error { Text(error).foregroundStyle(.orange) }
            if busy { ProgressView() }
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .disabled(busy)
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard !busy else { return }
                    busy = true
                    error = nil
                    Task {
                        defer { busy = false }
                        do { try await save(); dismiss() } catch { self.error = error.localizedDescription }
                    }
                }.disabled(busy || !canSave)
            }
        }
        .interactiveDismissDisabled(busy)
    }
}
