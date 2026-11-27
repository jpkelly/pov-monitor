import SwiftUI

struct EncoderFields: View {
    let format: VideoFormat
    let stream: EncoderStream
    let ndiMode: Int?
    let change: (EncoderControl, Int) -> Void

    var body: some View {
        let controls: [EncoderControl] = [.resolution, .framerate, .codec, NDIFormat.usesHX(ndiMode) ? .ndiQuality : .bitrate]
        ForEach(controls, id: \.rawValue) { control in
            if let current = format.value(control, stream: stream) {
                let options = format.choices(control, stream: stream, ndiMode: ndiMode)
                HStack {
                    Text(control == .resolution && stream == .main ? "Recording resolution" : control.title)
                    Spacer(minLength: 6)
                    if options.contains(where: { $0 != current }) {
                        Menu {
                            ForEach(options, id: \.self) { value in
                                Button { change(control, value) } label: {
                                    if value == current { Label(control.label(value), systemImage: "checkmark") }
                                    else { Text(control.label(value)) }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(control.label(current))
                                Image(systemName: "chevron.up.chevron.down").font(.caption2)
                            }.frame(minHeight: 36)
                        }
                        .accessibilityLabel(control.title)
                        .accessibilityValue(control.label(current))
                    } else {
                        Text(control.label(current)).foregroundStyle(.secondary).frame(minHeight: 36)
                    }
                }
            }
        }
    }
}

struct RTSPEncoderView: View {
    let api: CameraAPI
    let stream: EncoderStream
    @State private var format: VideoFormat?
    @State private var ndiMode: Int?
    @State private var recording = false
    @State private var busy = false
    @State private var feedback: String?
    @State private var error: String?

    var body: some View {
        Form {
            if let format {
                Section {
                    EncoderFields(format: format, stream: stream, ndiMode: ndiMode, change: change)
                        .disabled(busy || recording)
                } footer: {
                    if stream == .main {
                        Text("Main feeds SD recordings, the Full detail preview, and RTSP Main clients.")
                    } else if NDIFormat.usesHX(ndiMode) {
                        Text("Sub feeds the Fast preview. The active NDI HX format controls its resolution and frame rate.")
                    } else if format.main?["height"] as? Int == 2160 {
                        Text("Sub feeds the Fast preview. With a 4K main stream, the camera limits Sub to 640 × 360 and to 15 fps when Main is 30 fps.")
                    } else {
                        Text("Sub feeds the Fast iPhone preview and RTSP Sub clients.")
                    }
                }
            }
            if recording { Text("Stop the SD recording to edit the encoder.").font(.footnote) }
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(.orange) }
            if let feedback { Label(feedback, systemImage: "checkmark.circle").font(.footnote) }
        }
        .navigationTitle(stream.title).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .disabled(busy).accessibilityLabel("Refresh encoder")
        }
        .task { await refresh() }
    }

    @MainActor private func read() async throws {
        let card = try await api.readCard()
        recording = card?.canStop == true
        ndiMode = try await api.encoderNDIMode()
        let latest = VideoFormat(fields: try await api.settings(.video))
        guard latest.encoder(stream) != nil else { throw CameraSettingError("This camera did not report this encoder.") }
        format = latest
    }

    @MainActor private func refresh() async {
        guard !busy else { return }
        busy = true
        error = nil
        feedback = nil
        defer { busy = false }
        do { try await read() } catch { format = nil; if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    @MainActor private func change(_ control: EncoderControl, _ value: Int) {
        guard !busy else { return }
        busy = true
        feedback = nil
        error = nil
        Task {
            defer { busy = false }
            do {
                try await api.changeVideo(control.rawValue, value: value, stream: stream)
                try await read()
                if let actual = format?.value(control, stream: stream) {
                    feedback = "Camera reports \(control.title.lowercased()) at \(control.label(actual))."
                }
            } catch {
                self.error = error.localizedDescription
                try? await read()
            }
        }
    }
}
