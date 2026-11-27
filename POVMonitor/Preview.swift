import SwiftUI
import AVFAudio
import MobileVLCKit

enum PreviewStatus: Equatable {
    case connecting, live, reconnecting
}

// Keep VLCKit’s drawable independent of SwiftUI updates from the SD recorder.
struct Preview: UIViewRepresentable {
    let host: String
    let streamPath: String
    let port: Int
    let headphones: Bool
    let report: (PreviewStatus) -> Void

    func makeUIView(context: Context) -> VideoSurface { VideoSurface() }
    func updateUIView(_ view: VideoSurface, context: Context) {
        view.connect(host: host, path: streamPath, port: port, headphones: headphones, report: report)
    }
    static func dismantleUIView(_ view: VideoSurface, coordinator: ()) { view.close() }
}

final class VideoSurface: UIView {
    private let canvas = UIView()
    private var host: String?
    private var path = "/sub/av"
    private var port = 554
    private var headphones = false
    private var playingAudio = false
    private var player: VLCMediaPlayer?
    private var sampler: Timer?
    private var report: ((PreviewStatus) -> Void)?
    private var status: PreviewStatus?
    private var lastPictureCount: Int32 = 0
    private var lastProgress = ProcessInfo.processInfo.systemUptime
#if DEBUG
    private let diagnostics = ProcessInfo.processInfo.arguments.contains("-PreviewDiagnostics")
#endif

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        canvas.backgroundColor = .black
        canvas.isUserInteractionEnabled = false
        addSubview(canvas)
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged),
                                              name: AVAudioSession.routeChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = bounds
    }

    private var headphoneRoute: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP].contains($0.portType)
        }
    }

    @objc private func routeChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.host != nil, self.headphones, self.playingAudio != self.headphoneRoute else { return }
            self.closePlayer()
            self.startPlayer()
        }
    }

    func connect(host: String, path: String, port: Int, headphones: Bool, report: @escaping (PreviewStatus) -> Void) {
        self.report = report
        guard self.host != host || self.path != path || self.port != port || self.headphones != headphones else { return }
        closePlayer()
        self.host = host
        self.path = path
        self.port = port
        self.headphones = headphones
        status = nil
        startPlayer()
        sampler?.invalidate()
        sampler = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.sample()
        }
    }

    private func startPlayer() {
        guard let host else { return }
        var components = URLComponents()
        components.scheme = "rtsp"
        components.host = host
        components.port = port
        components.path = path
        guard let url = components.url else { return }
        // LIVE555 otherwise waits for multicast loopback to discover its own IP
        // during each track's setup, even when streaming over unicast TCP.
        let interface = CameraNetwork.wifiAddress?.s_addr ?? 0
        if ReceivingInterfaceAddr != interface { ReceivingInterfaceAddr = interface }
        playingAudio = headphones && headphoneRoute
        var options = ["--rtsp-tcp", "--network-caching=400", "--stats"]
        if !playingAudio { options.append("--no-audio") }
        let playback = VLCMediaPlayer(options: options)
#if DEBUG
        if diagnostics {
            let logger = VLCConsoleLogger()
            logger.level = .debug
            playback.libraryInstance.loggers = [logger]
        }
#endif
        playback.drawable = canvas
        playback.media = VLCMedia(url: url)
        player = playback
        lastPictureCount = 0
        lastProgress = ProcessInfo.processInfo.systemUptime
        playback.play()
    }

    private func sample() {
        guard let player, let media = player.media else { return }
        let frameCount = media.statistics.displayedPictures
#if DEBUG
        if diagnostics && (status != .live || lastPictureCount < 60) {
            let stats = media.statistics
            NSLog("POV preview %@ state=%ld size=%@ bytes=%d decoded=%d displayed=%d surface=%@",
                  media.url?.lastPathComponent ?? "", player.state.rawValue, NSCoder.string(for: player.videoSize),
                  stats.demuxReadBytes, stats.decodedVideo, frameCount, NSCoder.string(for: canvas.bounds.size))
        }
#endif
        let now = ProcessInfo.processInfo.systemUptime
        if frameCount > lastPictureCount {
            lastProgress = now
            lastPictureCount = frameCount
            publish(.live)
        } else if now - lastProgress >= (lastPictureCount == 0 ? 75 : 9)
                    || (player.state == .error && now - lastProgress >= 3) {
            publish(.reconnecting)
            closePlayer()
            startPlayer()
        } else if now - lastProgress >= 3 && status == .live {
            publish(.reconnecting)
        } else if status == nil {
            publish(.connecting)
        }
    }

    private func publish(_ value: PreviewStatus) {
        guard value != status else { return }
        status = value
        report?(value)
    }

    private func closePlayer() {
        player?.stop()
        player?.drawable = nil
        player = nil
    }

    func close() {
        sampler?.invalidate()
        sampler = nil
        host = nil
        report = nil
        closePlayer()
    }
}
