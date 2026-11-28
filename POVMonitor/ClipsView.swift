import AVKit
import SwiftUI

private struct ClipDeletionPrompt: Identifiable {
    let id = UUID()
    let clips: [SDClip]
}

/// Downloads clips to a temporary folder one after another, repairs the copies if needed, and
/// offers them to one share sheet. The copies are deleted when sharing ends.
@MainActor
final class ClipSharer: ObservableObject {
    struct Download: Identifiable { let id = UUID(); let urls: [URL] }
    enum Prompt: Identifiable {
        case failed(String)
        /// Some clips lack an index. `complete` holds the others, which may be empty.
        case incomplete(all: Download, complete: Download, count: Int)
        var id: String {
            switch self {
            case .failed(let message): return message
            case .incomplete(let all, _, _): return all.id.uuidString
            }
        }
    }

    @Published private(set) var busy = false
    @Published private(set) var progress: Double?
    @Published private(set) var label = ""
    @Published var ready: Download?
    @Published var prompt: Prompt?
    private var work: Task<Void, Never>?

    // Each sharer owns its folder, so a cancelled download can't remove a newer one.
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("Shared clips", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    func share(_ clips: [SDClip], host: String) {
        guard !busy, let first = clips.first else { return }
        busy = true
        label = clips.count == 1 ? "Downloading \(first.filename)" : "Downloading clip 1 of \(clips.count)"
        progress = 0
        work = Task {
            defer { progress = nil; work = nil }
            var current = first
            do {
                let folder = self.folder
                try? FileManager.default.removeItem(at: folder)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Every copy stays until the share sheet closes. The camera lists sizes in MiB.
                // Keep 500 MB spare for the system.
                let mib = clips.compactMap(\.file_size).reduce(0, +)
                if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage,
                   Int64(mib) * 1_048_576 + 500_000_000 > free {
                    let subject = clips.count == 1 ? "This clip needs" : "These \(clips.count) clips need"
                    prompt = .failed(String(format: "%@ about %.1f GB free on this iPhone.", subject,
                                            Double(mib) * 1_048_576 / 1e9 + 0.5))
                    finish()
                    return
                }
                // Weight progress by size so one long take doesn't look nearly done.
                let weights = clips.map { Double(max(1, $0.file_size ?? 1)) }
                let total = weights.reduce(0, +)
                var done = 0.0
                var files = [URL]()
                var incomplete = Set<URL>()
                let api = CameraAPI(host: host)
                for (index, clip) in clips.enumerated() {
                    current = clip
                    if clips.count > 1 { label = "Downloading clip \(index + 1) of \(clips.count)" }
                    let before = done, weight = weights[index]
                    let file = try await api.download(clip, to: folder) { value in
                        Task { @MainActor [weak self] in
                            if self?.progress != nil { self?.progress = (before + value * weight) / total }
                        }
                    }
                    done += weight
                    try Task.checkCancellation()
                    let outcome = try await Task.detached(priority: .userInitiated) { try ClipRepair.repair(fileAt: file) }.value
                    files.append(file)
                    if outcome == .unrepairable { incomplete.insert(file) }
                }
                try Task.checkCancellation()
                let all = Download(urls: files)
                if incomplete.isEmpty { ready = all }
                else { prompt = .incomplete(all: all, complete: Download(urls: files.filter { !incomplete.contains($0) }),
                                            count: incomplete.count) }
            } catch {
                finish()
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    let skipped = clips.count > 1 ? " No clips were shared." : ""
                    prompt = .failed("\(current.filename) couldn’t be downloaded. \(error.localizedDescription)" + skipped)
                }
            }
        }
    }

    func present(_ download: Download) { ready = download }

    func cancel() { work?.cancel() }

    /// Ends sharing and deletes the downloaded copy.
    func finish() {
        ready = nil
        busy = false
        try? FileManager.default.removeItem(at: folder)
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let urls: [URL]
    let completion: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in completion() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ClipSharing: ViewModifier {
    @ObservedObject var sharer: ClipSharer

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if let progress = sharer.progress {
                    HStack(spacing: 12) {
                        ProgressView(value: progress) {
                            Text(sharer.label).font(.caption).lineLimit(1).truncationMode(.middle)
                        } currentValueLabel: {
                            Text("\(Int(progress * 100))%").font(.caption2).monospacedDigit()
                        }
                        Button("Cancel") { sharer.cancel() }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
            .sheet(item: $sharer.ready, onDismiss: { sharer.finish() }) { download in
                ActivityView(urls: download.urls) { sharer.finish() }
                    .presentationDetents([.medium, .large])
                    .ignoresSafeArea()
            }
            .alert(title(sharer.prompt), isPresented: Binding(get: { sharer.prompt != nil },
                                                              set: { if !$0 { sharer.prompt = nil } }),
                   presenting: sharer.prompt) { prompt in
                switch prompt {
                case .failed:
                    Button("OK", role: .cancel) {}
                case .incomplete(let all, let complete, _):
                    Button("Share Anyway") { present(all) }
                    if !complete.urls.isEmpty { Button("Share Complete Clips Only") { present(complete) } }
                    Button("Cancel", role: .cancel) { sharer.finish() }
                }
            } message: { prompt in
                switch prompt {
                case .failed(let message): Text(message)
                case .incomplete(let all, _, let count):
                    Text(all.urls.count == 1 ? "The camera didn’t finish writing it, so other apps may not open it."
                         : "The camera didn’t finish writing \(count == 1 ? "one of them" : "\(count) of them"), so other apps may not open \(count == 1 ? "it" : "them").")
                }
            }
    }

    private func title(_ prompt: ClipSharer.Prompt?) -> String {
        switch prompt {
        case .failed: return "Couldn’t share"
        case .incomplete(let all, _, let count):
            return all.urls.count == 1 ? "This clip looks incomplete" : (count == 1 ? "One clip looks incomplete" : "\(count) clips look incomplete")
        case nil: return ""
        }
    }

    /// Lets the alert finish dismissing before presenting the share sheet.
    private func present(_ download: ClipSharer.Download) {
        Task { try? await Task.sleep(for: .milliseconds(400)); sharer.present(download) }
    }
}

struct ClipsView: View {
    let host: String
    @Environment(\.dismiss) private var dismiss
    @State private var page = 1
    @State private var result: ClipPage?
    @State private var error: String?
    @State private var revision = 0
    @State private var loading = true
    @State private var selecting = false
    @State private var selection: [SDClip.ID: SDClip] = [:]
    @State private var confirmation: ClipDeletionPrompt?
    @State private var deletionProgress: String?
    @State private var deletionNotice: String?
    @StateObject private var sharer = ClipSharer()

    var body: some View {
        NavigationStack {
            List {
                if let deletionProgress {
                    ProgressView(deletionProgress)
                } else if let deletionNotice {
                    Text(deletionNotice).foregroundStyle(.orange)
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("Retry") { Task { await load() } }
                } else if loading && result == nil {
                    ProgressView("Reading SD card…")
                } else if result?.storage_info?.status == 0 {
                    Text("No SD card mounted.")
                } else if let result {
                    let clips = result.storage_files ?? []
                    if clips.isEmpty { Text("No recorded clips on this card.") }
                    ForEach(clips) { clip in
                        if selecting {
                            selectionRow(clip)
                        } else {
                            clipRow(clip)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    if clip.hasEnded && !loading && !sharer.busy {
                                        Button { startDeletion([clip]) } label: {
                                            Label("Delete", systemImage: "trash")
                                        }.tint(.red)
                                    }
                                }
                                .swipeActions(edge: .leading) {
                                    if clip.hasEnded && !sharer.busy {
                                        Button { sharer.share([clip], host: host) } label: {
                                            Label("Share", systemImage: "square.and.arrow.up")
                                        }.tint(.blue)
                                    }
                                }
                                .contextMenu {
                                    if clip.hasEnded && !sharer.busy {
                                        Button { sharer.share([clip], host: host) } label: {
                                            Label("Share…", systemImage: "square.and.arrow.up")
                                        }
                                    }
                                    if clip.hasEnded && !loading && !sharer.busy {
                                        Button(role: .destructive) {
                                            confirmation = ClipDeletionPrompt(clips: [clip])
                                        } label: { Label("Delete", systemImage: "trash") }
                                    }
                                }
                        }
                    }
                    if result.control.lastPage > 1 {
                        HStack {
                            Button("Previous") { page -= 1 }.disabled(page <= 1)
                            Spacer()
                            Text("\(page) / \(result.control.lastPage)").font(.caption)
                            Spacer()
                            Button("Next") { page += 1 }.disabled(page >= result.control.lastPage)
                        }.buttonStyle(.borderless).disabled(loading)
                    }
                }
            }
            .disabled(deletionProgress != nil)
            .refreshable { await load() }
            .navigationTitle("SD card clips")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(selecting ? "Cancel" : "Select") {
                        selection.removeAll()
                        selecting.toggle()
                    }
                    .disabled(deletionProgress != nil || (!selecting && result?.storage_files?.isEmpty != false))
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if selecting {
                        Button { sharer.share(selection.values.sorted { $0.id < $1.id }, host: host) } label: {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityLabel(selection.isEmpty ? "Share" : "Share \(selection.count) clips")
                        .disabled(selection.isEmpty || sharer.busy || deletionProgress != nil)
                        Button(selection.isEmpty ? "Delete" : "Delete (\(selection.count))", role: .destructive) {
                            confirmation = ClipDeletionPrompt(clips: selection.values.sorted { $0.id < $1.id })
                        }
                        .tint(.red)
                        .disabled(selection.isEmpty || loading || error != nil || deletionProgress != nil || sharer.busy)
                    } else {
                        Button("Done") { dismiss() }.disabled(deletionProgress != nil)
                    }
                }
            }
            .task(id: page) { await load() }
            .alert(item: $confirmation) { prompt in
                let count = prompt.clips.count
                let title = count == 1 ? "Delete this clip?" : "Delete \(count) clips?"
                let subject = count == 1 ? "“\(prompt.clips[0].filename)”" : "These \(count) clips"
                return Alert(title: Text(title),
                             message: Text("\(subject) will be permanently removed from the camera’s SD card."),
                             primaryButton: .destructive(Text("Delete")) { startDeletion(prompt.clips) },
                             secondaryButton: .cancel())
            }
        }
        .modifier(ClipSharing(sharer: sharer))
        .interactiveDismissDisabled(deletionProgress != nil || sharer.progress != nil)
        .onDisappear { sharer.cancel(); sharer.finish() }
    }

    @ViewBuilder
    private func clipRow(_ clip: SDClip) -> some View {
        if let url = clip.playbackURL(host: host) {
            NavigationLink {
                ClipPlayer(url: url, sharing: sharer.busy, share: clip.hasEnded ? { sharer.share([clip], host: host) } : nil)
                    .navigationTitle(clip.filename).navigationBarTitleDisplayMode(.inline)
            } label: { clipLabel(clip) }
        } else { clipLabel(clip) }
    }

    private func selectionRow(_ clip: SDClip) -> some View {
        let selected = selection[clip.id] != nil
        return Button {
            if selected { selection.removeValue(forKey: clip.id) }
            else { selection[clip.id] = clip }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                clipLabel(clip)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!clip.hasEnded || loading)
    }

    private func clipLabel(_ clip: SDClip) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(clip.filename).font(.subheadline.weight(.medium)).lineLimit(2)
            let duration = clip.duration.map { String(format: "%d:%02d", $0 / 60, $0 % 60) }
            Text([clip.start_time, duration, clip.file_size.map { "\($0) MB" }].compactMap { $0 }.joined(separator: "  ·  "))
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    private func load(afterDeletion: Bool = false) async {
        revision += 1
        let current = revision
        error = nil
        loading = true
        do {
            let api = CameraAPI(host: host)
            // Some firmware rejects an out-of-range page after a batch empties the last page.
            if afterDeletion && page > 1 {
                let first = try await api.clips(page: 1)
                guard !Task.isCancelled, current == revision else { return }
                let last = max(1, first.control.lastPage)
                if page > last {
                    result = nil
                    page = last
                    return
                }
            }
            let found = try await api.clips(page: page)
            guard !Task.isCancelled, current == revision else { return }
            let lastPage = max(1, found.control.lastPage)
            if page > lastPage {
                page = lastPage
                return
            }
            result = found
            if found.control.sum == 0 || found.storage_info?.status == 0 {
                selection.removeAll()
                selecting = false
            }
        } catch {
            guard !Task.isCancelled, current == revision else { return }
            self.error = "Couldn’t read the SD card. " + error.localizedDescription
        }
        loading = false
    }

    @MainActor
    private func startDeletion(_ clips: [SDClip]) {
        guard deletionProgress == nil, !clips.isEmpty else { return }
        func progress(_ index: Int) -> String {
            clips.count == 1 ? "Deleting \(clips[0].filename)…" : "Deleting clip \(index + 1) of \(clips.count)…"
        }
        deletionProgress = progress(0)
        deletionNotice = nil
        Task {
            var completed = 0
            do {
                try await CameraAPI(host: host).deleteClips(clips) { clip in
                    selection.removeValue(forKey: clip.id)
                    completed += 1
                    if completed < clips.count { deletionProgress = progress(completed) }
                }
                selecting = false
            } catch {
                let clip = clips[completed]
                // A lost acknowledgement can mean the file is already gone. Retry only by reselecting it.
                selection.removeValue(forKey: clip.id)
                let prefix = clips.count > 1 ? "Deleted \(completed) of \(clips.count). " : ""
                deletionNotice = prefix + "Couldn’t confirm deletion of \(clip.filename). " + error.localizedDescription
            }
            await load(afterDeletion: true)
            deletionProgress = nil
        }
    }
}

struct LastTakeView: View {
    let host: String
    @Environment(\.dismiss) private var dismiss
    @State private var clip: SDClip?
    @State private var message: String?
    @State private var attempt = 0
    @StateObject private var sharer = ClipSharer()

    var body: some View {
        NavigationStack {
            Group {
                if let clip, let url = clip.playbackURL(host: host) {
                    ClipPlayer(url: url, sharing: sharer.busy) { sharer.share([clip], host: host) }
                } else if let message {
                    VStack(spacing: 12) {
                        Text(message).multilineTextAlignment(.center)
                        Button("Check again") { attempt += 1 }
                    }.padding()
                } else {
                    ProgressView("Finding the last take…")
                }
            }
            .navigationTitle(clip?.filename ?? "Last take")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: attempt) {
                message = nil
                do {
                    let latest = try await CameraAPI(host: host).lastTake()
                    try Task.checkCancellation()
                    clip = latest
                    if latest == nil { message = "No completed take is available on the SD card." }
                } catch {
                    if !Task.isCancelled { message = error.localizedDescription }
                }
            }
        }
        .modifier(ClipSharing(sharer: sharer))
        .interactiveDismissDisabled(sharer.progress != nil)
        .onDisappear { sharer.cancel(); sharer.finish() }
    }
}

private struct ClipPlayer: View {
    let url: URL
    var sharing = false
    var share: (() -> Void)?
    @State private var player: AVPlayer?
    @State private var failure: String?
    @State private var observation: NSKeyValueObservation?
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let failure {
                VStack {
                    Text(failure).multilineTextAlignment(.center)
                    Button("Retry playback") { start() }
                }.padding()
            } else if let player { VideoPlayer(player: player) }
        }
        .toolbar {
            if let share {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: share) { Label("Share", systemImage: "square.and.arrow.up") }.disabled(sharing)
                }
            }
        }
        .onAppear { start() }
        .onDisappear { observation = nil; player?.pause(); player = nil }
    }

    private func start() {
        observation = nil
        player?.pause()
        failure = nil
        let item = AVPlayerItem(url: url)
        let next = AVPlayer(playerItem: item)
        player = next
        observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
            if item.status == .failed {
                Task { @MainActor in
                    if player?.currentItem === item { failure = item.error?.localizedDescription ?? "The clip could not be played." }
                }
            }
        }
        next.play()
    }
}
