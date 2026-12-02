// TeleconsClient.swift: a minimal telecons client for iPhone and iPad in one file.
//
// The library does the network, pairing, jitter buffer, loss recovery and input
// protocol. This file does what is left: decode and show the video (VideoToolbox into
// an AVSampleBufferDisplayLayer), play the audio the library decodes (AVAudioEngine),
// and turn touch, pointer, keyboard and gamepad input into telecons_input events. It talks to libtelecons only through include/telecons.h,
// with the client on TELECONS_BACKEND_APP: the library hands each frame's bitstream to
// on_video, which decodes it synchronously and returns whether it worked, so the
// library's loss recovery stays exact.
//
// Build: `make sim` in ios/ (ios/README.md). No Xcode project: swiftc with telecons.h
// as the bridging header, linked against libtelecons.a and libiroh_shim.a for iOS.
//
// Not here yet: AV1 (VideoToolbox needs an av1C
// from the sequence header), 10-bit/HDR, the tile layer, QR scanning, Keychain keys.

import AVFoundation
import GameController
import UIKit
import VideoToolbox

// MARK: - App

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ app: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = ConnectViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

// MARK: - Library wrapper

/// One telecons client (device key and paired hosts in Application Support) and at most
/// one session. Events are polled on a background thread and delivered on the main queue.
final class Telecons {
    static let shared = Telecons()

    private(set) var client: OpaquePointer?
    private(set) var session: OpaquePointer?
    let video = VideoDecoder()
    let audio = AudioPlayer()
    var onEvent: ((telecons_event) -> Void)?
    private var polling = false

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("telecons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var cfg = telecons_client_config()
        cfg.struct_size = UInt32(MemoryLayout<telecons_client_config>.size)
        cfg.backend = UInt32(TELECONS_BACKEND_APP)
        cfg.flags = UInt32(TELECONS_CLIENT_APP_AUDIO) // AudioPlayer pulls it
        cfg.codecs = VideoDecoder.codecs
        cfg.relay_mode = UInt32(TELECONS_RELAY_DEFAULT) // n0 relays when no direct path
        // Pixels, not points: the host scales its capture to fit.
        let px = UIScreen.main.nativeBounds.size
        cfg.max_width = UInt32(max(px.width, px.height))
        cfg.max_height = UInt32(min(px.width, px.height))
        cfg.video_ctx = Unmanaged.passUnretained(video).toOpaque()
        cfg.on_video = { ctx, au in
            guard let ctx, let au else { return Int32(TELECONS_VIDEO_SKIPPED) }
            return Unmanaged<VideoDecoder>.fromOpaque(ctx).takeUnretainedValue().decode(au.pointee)
        }
        let st = dir.path.withCString { path in
            UIDevice.current.name.withCString { name in
                cfg.state_dir = path
                cfg.name = name
                return telecons_client_create(&cfg, &client)
            }
        }
        if st != TELECONS_OK { NSLog("telecons_client_create: %@", Telecons.lastError()) }
    }

    static func lastError() -> String {
        var buf = [CChar](repeating: 0, count: 512)
        var len = 0
        telecons_last_error(&buf, buf.count, &len)
        return String(cString: buf)
    }

    /// Blocking: call off the main thread. QR ticket alone, or address ticket and PIN.
    func pair(ticket: String, pin: String?) -> String? {
        let st = pin.map { p in p.withCString { telecons_client_pair(client, ticket, $0) } }
            ?? telecons_client_pair(client, ticket, nil)
        return st == TELECONS_OK ? nil : Telecons.lastError()
    }

    /// Blocking: call off the main thread.
    func connect(ticket: String) -> String? {
        disconnect()
        var s: OpaquePointer?
        let st = telecons_client_connect(client, ticket, 30_000, &s)
        guard st == TELECONS_OK else { return Telecons.lastError() }
        session = s
        audio.start(session: s!)
        // The setup screen's "Gamepad controls mouse" (also changed by the chord or Cmd-G).
        gamepadMouse = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
        startPolling()
        return nil
    }

    /// Gamepads drive the host's mouse (true) or pass through as gamepads (false). The
    /// library does the mapping; holding Start + Back on the pad also switches it, and
    /// either way TELECONS_EVENT_GAMEPAD_MODE follows.
    static let gamepadMouseKey = "gamepadMouse"

    /// Where this client last put the host's pointer (0...1 across the stream), and the
    /// milliseconds since a gamepad last moved it or clicked (UInt32.max: never).
    func pointer() -> (CGPoint, UInt32)? {
        guard let s = session else { return nil }
        var x: Int32 = 0, y: Int32 = 0
        var idle: UInt32 = 0
        guard telecons_session_pointer(s, &x, &y, &idle) == TELECONS_OK else { return nil }
        return (CGPoint(x: CGFloat(x) / 65535, y: CGFloat(y) / 65535), idle)
    }

    var gamepadMouse: Bool {
        get { session.map { telecons_session_gamepad_mode($0) == TELECONS_GAMEPAD_MOUSE } ?? false }
        set {
            guard let s = session else { return }
            telecons_session_set_gamepad_mode(s, UInt32(newValue ? TELECONS_GAMEPAD_MOUSE : TELECONS_GAMEPAD_PASSTHROUGH))
        }
    }

    func disconnect() {
        guard let s = session else { return }
        session = nil
        audio.stop() // no more reads before the release
        telecons_session_close(s)
        telecons_session_release(s)
    }

    func telemetry() -> telecons_telemetry? {
        guard let s = session else { return nil }
        var t = telecons_telemetry()
        t.struct_size = UInt32(MemoryLayout<telecons_telemetry>.size)
        return telecons_session_telemetry(s, &t) == TELECONS_OK ? t : nil
    }

    func send(_ input: telecons_input) {
        guard let s = session else { return }
        var i = input
        telecons_session_send_input(s, &i)
    }

    private func startPolling() {
        guard !polling else { return }
        polling = true
        Thread.detachNewThread { [weak self] in
            var ev = telecons_event()
            ev.struct_size = UInt32(MemoryLayout<telecons_event>.size)
            while let self, let c = self.client {
                if telecons_client_poll_event(c, &ev, 250) == 1 {
                    let e = ev
                    DispatchQueue.main.async { self.onEvent?(e) }
                }
            }
        }
    }
}

// MARK: - Audio: AVAudioEngine pulls 48 kHz stereo from the library

/// The library decodes the stream's Opus into a ring (TELECONS_CLIENT_APP_AUDIO); a source
/// node's render block drains it with telecons_session_read_audio, which takes no lock,
/// on the real-time audio thread. Missing audio comes back as silence.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var session: OpaquePointer?
    private static let chunk = 1024 // frames per read; the render block loops for more
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: AudioPlayer.chunk * 2)
    private var observer: NSObjectProtocol?
    /// Render callbacks so far (written on the audio thread, read for the stats overlay).
    private(set) var renders = 0
    var running: Bool { engine.isRunning }

    deinit { scratch.deallocate() }

    func start(session s: OpaquePointer) {
        stop()
        session = s
        let av = AVAudioSession.sharedInstance()
        // Playback: the ring/silent switch doesn't mute it. Short periods keep latency down.
        do {
            try av.setCategory(.playback, mode: .moviePlayback)
            try av.setPreferredSampleRate(48_000)
            try av.setPreferredIOBufferDuration(0.005)
            try av.setActive(true)
        } catch { NSLog("audio session: %@", error.localizedDescription) }

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let scratch = scratch
        renders = 0
        let node = AVAudioSourceNode(format: format) { [unowned self] _, _, frameCount, abl in
            self.renders &+= 1
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            guard bufs.count >= 2, let l = bufs[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = bufs[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            var done = 0
            let total = Int(frameCount)
            while done < total {
                let n = min(AudioPlayer.chunk, total - done)
                telecons_session_read_audio(s, scratch, n) // silence where there is none
                for i in 0 ..< n {
                    l[done + i] = scratch[2 * i]
                    r[done + i] = scratch[2 * i + 1]
                }
                done += n
            }
            return noErr
        }
        self.node = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        // A route change (headphones, AirPlay) stops the engine: start it again.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.session != nil else { return }
            try? self.engine.start()
        }
        do {
            try engine.start()
            NSLog("audio: engine running, output %.0f Hz, IO buffer %.1f ms", av.sampleRate, av.ioBufferDuration * 1000)
        } catch { NSLog("audio: engine start failed: %@", error.localizedDescription) }
    }

    /// Synchronous: once it returns, the render block no longer reads the session.
    func stop() {
        guard session != nil else { return }
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil
        engine.stop()
        if let n = node { engine.detach(n) }
        node = nil
        session = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - Video: VideoToolbox decode, AVSampleBufferDisplayLayer present

/// Runs on the library's decode thread (on_video), one frame at a time.
final class VideoDecoder {
    /// What this device decodes in hardware (the host picks from these).
    static var codecs: UInt32 {
        var m = UInt32(TELECONS_CODECS_H264)
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { m |= UInt32(TELECONS_CODECS_HEVC) }
        return m
    }

    /// Set from the main thread before the session starts; enqueue is thread-safe.
    var layer: AVSampleBufferDisplayLayer?
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var paramSets: [Data] = []

    func decode(_ au: telecons_access_unit) -> Int32 {
        guard let data = au.data, au.len > 0 else { return Int32(TELECONS_VIDEO_SKIPPED) }
        let hevc = au.codec == UInt32(TELECONS_CODEC_HEVC)
        guard hevc || au.codec == UInt32(TELECONS_CODEC_H264) else { return -1 }
        let nals = Self.splitAnnexB(UnsafeBufferPointer(start: data, count: au.len))

        // Parameter sets (in band on keyframes) make or remake the session.
        let ps = nals.filter { Self.isParamSet($0, hevc: hevc) }
        if !ps.isEmpty, ps != paramSets {
            paramSets = ps
            guard makeSession(hevc: hevc) else { return -1 }
        }
        guard let session, let format else { return -1 } // no keyframe seen yet: recover

        // AVCC: each NAL behind a 4-byte big-endian length.
        var avcc = Data()
        for n in nals where !Self.isParamSet(n, hevc: hevc) {
            var len = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(n)
        }
        guard let sample = Self.sampleBuffer(avcc, format: format) else { return -1 }

        // Synchronous: without _EnableAsynchronousDecompression the handler runs before
        // DecodeFrame returns.
        var shown = false
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            guard status == noErr, let image, let self else { return }
            shown = self.show(image)
        }
        if st == kVTInvalidSessionErr { self.session = nil; paramSets = [] }
        return st == noErr && shown ? Int32(TELECONS_VIDEO_SHOWN) : -1
    }

    private func makeSession(hevc: Bool) -> Bool {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
        format = nil
        var fmt: CMFormatDescription?
        let bufs = paramSets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ptrs = bufs.map { UnsafePointer($0) }
        let sizes = paramSets.map { $0.count }
        let st: OSStatus = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ptrs.count,
                                                                parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: ptrs.count,
                                                                parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        guard st == noErr, let fmt else { return false }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var s: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil,
                                           imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &s) == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        format = fmt
        return true
    }

    /// Wraps the decoded picture and puts it on screen now (no timebase, no pacing).
    private func show(_ image: CVImageBuffer) -> Bool {
        guard let layer else { return false }
        var fmt: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &fmt)
        guard let fmt else { return false }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: fmt,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return false }
        Self.displayImmediately(sample)
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)
        return true
    }

    // Annex B helpers.

    static func splitAnnexB(_ b: UnsafeBufferPointer<UInt8>) -> [Data] {
        var out: [Data] = []
        var i = 0, start = -1
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    if end > start, b[end - 1] == 0 { end -= 1 } // 4-byte start code
                    out.append(Data(b[start ..< end]))
                }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0, start < b.count { out.append(Data(b[start...])) }
        return out.filter { !$0.isEmpty }
    }

    static func isParamSet(_ nal: Data, hevc: Bool) -> Bool {
        guard let h = nal.first else { return false }
        if hevc { return (32 ... 34).contains((h >> 1) & 0x3F) } // VPS, SPS, PPS
        return [7, 8].contains(h & 0x1F) // SPS, PPS
    }

    static func sampleBuffer(_ avcc: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                  sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                  sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }

    static func displayImmediately(_ s: CMSampleBuffer) {
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true),
              CFArrayGetCount(atts) > 0 else { return }
        let d = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}

// MARK: - Connect screen

final class ConnectViewController: UIViewController {
    private let ticket = UITextField()
    private let pin = UITextField()
    private let status = UILabel()
    private let gamepadMouse = UISwitch()

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The chord or Cmd-G may have changed it during the last session.
        gamepadMouse.isOn = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        ticket.placeholder = "Ticket (TELECONS1:…)"
        ticket.text = UserDefaults.standard.string(forKey: "ticket")
        pin.placeholder = "PIN (only with an address ticket)"
        pin.keyboardType = .numberPad
        for f in [ticket, pin] {
            f.borderStyle = .roundedRect
            f.autocapitalizationType = .none
            f.autocorrectionType = .no
        }
        status.numberOfLines = 0
        status.textColor = .secondaryLabel
        let pairButton = UIButton(type: .system, primaryAction: UIAction(title: "Pair") { [weak self] _ in self?.pair() })
        let connectButton = UIButton(type: .system, primaryAction: UIAction(title: "Connect") { [weak self] _ in self?.connect() })
        let buttons = UIStackView(arrangedSubviews: [pairButton, connectButton])
        buttons.distribution = .fillEqually
        // Gamepad controls mouse: the pad drives the host's pointer instead of reaching it as a
        // gamepad (Start + Back held, or Cmd-G, switches during a session).
        gamepadMouse.isOn = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
        gamepadMouse.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.gamepadMouse.isOn, forKey: Telecons.gamepadMouseKey)
        }, for: .valueChanged)
        let gamepadLabel = UILabel()
        gamepadLabel.text = "Gamepad controls mouse"
        let gamepadRow = UIStackView(arrangedSubviews: [gamepadLabel, gamepadMouse])
        gamepadRow.spacing = 12
        let stack = UIStackView(arrangedSubviews: [ticket, pin, gamepadRow, buttons, status])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
        ])
    }

    private func pair() {
        let t = ticket.text ?? "", p = pin.text.flatMap { $0.isEmpty ? nil : $0 }
        run("Pairing…") { Telecons.shared.pair(ticket: t, pin: p) } done: { [weak self] in self?.status.text = "Paired. Connect when ready." }
    }

    private func connect() {
        let t = ticket.text ?? ""
        UserDefaults.standard.set(t, forKey: "ticket")
        let stream = StreamViewController()
        stream.loadViewIfNeeded() // the layer must exist before the first frame
        run("Connecting…") { Telecons.shared.connect(ticket: t) } done: { [weak self] in
            self?.status.text = nil
            self?.present(stream, animated: true)
        }
    }

    private func run(_ what: String, _ work: @escaping () -> String?, done: @escaping () -> Void) {
        status.text = what
        DispatchQueue.global(qos: .userInitiated).async {
            let err = work()
            DispatchQueue.main.async { [weak self] in
                if let err { self?.status.text = err } else { done() }
            }
        }
    }
}

// MARK: - Stream screen and input

final class StreamViewController: UIViewController {
    private var streamView: StreamView { view as! StreamView }
    private var pointerLocked = false

    override func loadView() { view = StreamView() }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var prefersPointerLocked: Bool { pointerLocked }

    override func viewDidLoad() {
        super.viewDidLoad()
        modalPresentationStyle = .fullScreen
        Telecons.shared.video.layer = streamView.displayLayer
        Telecons.shared.onEvent = { [weak self] ev in self?.handle(ev) }

        // Three-finger tap: the on-screen keyboard. Three-finger long press: leave.
        let kb = UITapGestureRecognizer(target: streamView, action: #selector(StreamView.toggleKeyboard))
        kb.numberOfTouchesRequired = 3
        view.addGestureRecognizer(kb)
        let quit = UILongPressGestureRecognizer(target: self, action: #selector(leave))
        quit.numberOfTouchesRequired = 3
        view.addGestureRecognizer(quit)
        // Cmd-Esc: pointer lock on or off (relative mouse for games).
        addKeyCommand(UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: .command, action: #selector(togglePointerLock)))
        // Cmd-G (StreamView.key), or Start + Back held on the pad: the gamepad drives the
        // mouse, or is a gamepad.
        // Backgrounding suspends the sockets. The session redials on its own for up to 60 s
        // (spec/c-abi-v1.md, "Reconnect"); after that SESSION_ENDED brings us back here.
        Gamepads.shared.start()

        // Shown while the gamepad drives the mouse.
        mouseBadge.text = "  Gamepad mouse: hold Start + Back to switch  "
        mouseBadge.font = .preferredFont(forTextStyle: .footnote)
        mouseBadge.textColor = .white
        mouseBadge.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        mouseBadge.layer.cornerRadius = 8
        mouseBadge.clipsToBounds = true
        mouseBadge.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mouseBadge)
        NSLayoutConstraint.activate([
            mouseBadge.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            mouseBadge.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            mouseBadge.heightAnchor.constraint(equalToConstant: 28),
        ])
        mouseBadge.isHidden = !Telecons.shared.gamepadMouse

        statsLabel.numberOfLines = 0
        statsLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        statsLabel.textColor = .white
        statsLabel.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        statsLabel.isHidden = true
        view.addSubview(statsLabel)
        NSLayoutConstraint.activate([
            statsLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            statsLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
        ])
        addKeyCommand(UIKeyCommand(input: "i", modifierFlags: .command, action: #selector(toggleStats)))
        let stats = UITapGestureRecognizer(target: self, action: #selector(toggleStats))
        stats.numberOfTouchesRequired = 4
        view.addGestureRecognizer(stats)
    }

    private let mouseBadge = UILabel()
    private var cursorLink: CADisplayLink?

    // Stats overlay (Cmd-I, or a four-finger tap): video and audio, once a second.
    private let statsLabel = UILabel()
    private var statsTimer: Timer?

    @objc private func toggleStats() {
        if statsTimer != nil {
            statsTimer?.invalidate()
            statsTimer = nil
            statsLabel.isHidden = true
            return
        }
        statsLabel.isHidden = false
        updateStats()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateStats() }
    }

    private func updateStats() {
        guard let t = Telecons.shared.telemetry() else { statsLabel.text = " no session "; return }
        let a = Telecons.shared.audio
        var lines = [
            String(format: " %ux%u  %llu frames  %llu lost  rtt %.1f ms%@ ", t.width, t.height, t.frames, t.frames_lost,
                   Double(t.rtt_us) / 1000, t.flags & UInt32(TELECONS_TELEMETRY_RELAYED) != 0 ? "  relayed" : ""),
        ]
        if t.audio == 0 {
            lines.append(" audio: off in the library ")
        } else {
            // packets: from the host; decoded: into the ring; played: read by the engine as audio.
            lines.append(String(format: " audio: %llu packets  %llu decoded  %llu errors ", t.audio_packets, t.audio_frames, t.audio_errors))
            lines.append(String(format: " played %.1f s  engine %@  %ld renders ", Double(t.audio_played) / 48_000,
                                a.running ? "running" : "stopped", a.renders))
        }
        statsLabel.text = lines.joined(separator: "\n")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        streamView.becomeFirstResponder()
        // The host's pointer, drawn here: the video from a Mac has no cursor in it, and in
        // mouse mode nothing else shows where the gamepad has put it.
        cursorLink = CADisplayLink(target: self, selector: #selector(updateCursor))
        cursorLink?.add(to: .main, forMode: .common)
    }

    /// Shown while the gamepad drives the pointer, fading out after 1.5 s without pad input.
    @objc private func updateCursor() {
        guard Telecons.shared.gamepadMouse, case let (at, idle)? = Telecons.shared.pointer(), idle != UInt32.max else {
            return streamView.showCursor(at: nil, alpha: 0)
        }
        let alpha = idle < 1500 ? 1 : max(0, 1 - CGFloat(idle - 1500) / 500)
        streamView.showCursor(at: alpha > 0 ? at : nil, alpha: alpha)
    }

    private func handle(_ ev: telecons_event) {
        switch Int32(ev.type) {
        case TELECONS_EVENT_SESSION_STARTED, TELECONS_EVENT_FORMAT_CHANGED:
            streamView.streamSize = CGSize(width: Int(ev.width), height: Int(ev.height))
        case TELECONS_EVENT_SESSION_ENDED:
            leave()
        case TELECONS_EVENT_GAMEPAD_MODE:
            let mouse = ev.code == TELECONS_GAMEPAD_MOUSE
            mouseBadge.isHidden = !mouse
            UserDefaults.standard.set(mouse, forKey: Telecons.gamepadMouseKey)
        default:
            break
        }
    }

    @objc private func togglePointerLock() {
        pointerLocked.toggle()
        setNeedsUpdateOfPrefersPointerLocked()
        Gamepads.shared.relativeMouse = pointerLocked
    }

    @objc private func leave() {
        statsTimer?.invalidate()
        statsTimer = nil
        cursorLink?.invalidate()
        cursorLink = nil
        Gamepads.shared.stop()
        Telecons.shared.disconnect()
        Telecons.shared.video.layer = nil
        dismiss(animated: true)
    }
}

/// The video layer, and every input that lands on it.
final class StreamView: UIView, UIKeyInput {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    var streamSize = CGSize(width: 16, height: 9)
    /// The host's pointer (StreamViewController.updateCursor): an arrow with its tip at the
    /// layer's origin.
    private let cursor: CAShapeLayer = {
        let l = CAShapeLayer()
        let p = UIBezierPath()
        for (i, pt) in [(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)].enumerated() {
            let q = CGPoint(x: pt.0, y: pt.1)
            if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
        }
        p.close()
        l.path = p.cgPath
        l.bounds = CGRect(x: 0, y: 0, width: 12, height: 20)
        l.anchorPoint = .zero
        l.fillColor = UIColor.black.cgColor
        l.strokeColor = UIColor.white.cgColor
        l.lineWidth = 1.5
        l.lineJoin = .round
        l.shadowOpacity = 0.4
        l.shadowRadius = 1.5
        l.shadowOffset = CGSize(width: 0, height: 1)
        l.isHidden = true
        return l
    }()

    /// Draw the host's pointer at `at` (0...1 across the stream), or hide it (nil).
    func showCursor(at: CGPoint?, alpha: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let at else { cursor.isHidden = true; return }
        let r = AVMakeRect(aspectRatio: streamSize, insideRect: bounds)
        cursor.position = CGPoint(x: r.minX + at.x * r.width, y: r.minY + at.y * r.height)
        cursor.opacity = Float(alpha)
        cursor.isHidden = false
    }
    private var softKeyboard = false
    private lazy var fling = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
    private var held: UInt32 = 0 // the button a touch is holding down (0: none)

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        cursor.zPosition = 1
        layer.addSublayer(cursor)
        displayLayer.videoGravity = .resizeAspect
        isMultipleTouchEnabled = true

        // Pointer (trackpad or mouse) hover: absolute moves.
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))))
        // Two-finger drag or trackpad: scroll, with momentum after the fingers lift.
        fling.minimumNumberOfTouches = 2
        fling.allowedScrollTypesMask = .continuous
        addGestureRecognizer(fling)
        // Mouse wheel: scroll by its notches, no momentum (touches can't start this one).
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
        wheel.maximumNumberOfTouches = 0
        wheel.allowedScrollTypesMask = .discrete
        addGestureRecognizer(wheel)
        // Two-finger tap: right click.
        let right = UITapGestureRecognizer(target: self, action: #selector(rightClick(_:)))
        right.numberOfTouchesRequired = 2
        addGestureRecognizer(right)
    }

    required init?(coder _: NSCoder) { fatalError() }
    override var canBecomeFirstResponder: Bool { true }

    // Coordinates: the letterboxed video rect, to 0..65535 across the stream.
    private func absolute(_ p: CGPoint) -> telecons_input {
        let r = AVMakeRect(aspectRatio: streamSize, insideRect: bounds)
        let x = min(max((p.x - r.minX) / r.width, 0), 1), y = min(max((p.y - r.minY) / r.height, 0), 1)
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_MOVE_ABS)
        i.x = Int32(x * 65535)
        i.y = Int32(y * 65535)
        return i
    }

    private func button(_ code: UInt32, _ down: Bool) {
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_BUTTON)
        i.code = code
        i.down = down ? 1 : 0
        Telecons.shared.send(i)
    }

    // One finger, or a pointer click (UIApplicationSupportsIndirectInputEvents): the
    // pointer goes there and the button follows the touch. The secondary pointer button
    // is the right button.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopMomentum() // a touch stops a fling, as it does in a scroll view
        guard let t = touches.first, event?.allTouches?.count == 1, held == 0 else { return releaseHeld() }
        Telecons.shared.send(absolute(t.location(in: self)))
        let secondary = t.type == .indirectPointer && event?.buttonMask.contains(.secondary) == true
        held = secondary ? 2 : 1
        button(held, true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, event?.allTouches?.count == 1 else { return releaseHeld() }
        Telecons.shared.send(absolute(t.location(in: self)))
    }

    override func touchesEnded(_: Set<UITouch>, with _: UIEvent?) { releaseHeld() }
    override func touchesCancelled(_: Set<UITouch>, with _: UIEvent?) { releaseHeld() }

    private func releaseHeld() {
        if held != 0 { button(held, false) }
        held = 0
    }

    private var lastHover = CGPoint.zero
    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .changed || g.state == .began else { return }
        let p = g.location(in: self)
        // Moving the pointer means a finger is on the trackpad again: that stops a fling.
        if hypot(p.x - lastHover.x, p.y - lastHover.y) > 1 { stopMomentum() }
        lastHover = p
        Telecons.shared.send(absolute(p))
    }

    @objc private func scroll(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            stopMomentum()
            scrollRest = .zero
            releaseHeld()
        case .ended where g === fling:
            startMomentum(g.velocity(in: self))
        default: break
        }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        scrollBy(t)
    }

    // Momentum: after a fling the scroll keeps going and slows down the way a
    // UIScrollView's does (its .normal rate: the speed falls by 0.998 every millisecond),
    // one step per display frame, until it is slow or a touch, pointer move or new scroll
    // stops it. The host gets plain scroll deltas, so it needs nothing new.
    private var momentum: CADisplayLink?
    private var velocity = CGPoint.zero // points per second
    private var lastTick: CFTimeInterval = 0

    private func startMomentum(_ v: CGPoint) {
        stopMomentum()
        guard hypot(v.x, v.y) > 100 else { return } // a stop, not a fling
        velocity = v
        lastTick = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(momentumStep))
        link.add(to: .main, forMode: .common)
        momentum = link
    }

    private func stopMomentum() {
        momentum?.invalidate() // the link holds this view: let it go
        momentum = nil
    }

    @objc private func momentumStep() {
        let now = CACurrentMediaTime()
        let ms = (now - lastTick) * 1000
        lastTick = now
        let rate = Double(UIScrollView.DecelerationRate.normal.rawValue)
        let k = pow(rate, ms)
        // The distance over this step: the integral of v·rate^t, t in milliseconds.
        let d = CGFloat((k - 1) / log(rate) / 1000)
        scrollBy(CGPoint(x: velocity.x * d, y: velocity.y * d))
        velocity.x *= CGFloat(k)
        velocity.y *= CGFloat(k)
        if hypot(velocity.x, velocity.y) < 20 { stopMomentum() }
    }

    override func willMove(toWindow w: UIWindow?) {
        super.willMove(toWindow: w)
        if w == nil { stopMomentum() }
    }

    private var scrollRest = CGPoint.zero
    /// 10 points make one 120-unit notch; dragging down scrolls up (positive dy).
    private func scrollBy(_ t: CGPoint) {
        scrollRest.x += t.x * 12
        scrollRest.y += t.y * 12
        let dx = Int32(scrollRest.x.rounded(.towardZero)), dy = Int32(scrollRest.y.rounded(.towardZero))
        guard dx != 0 || dy != 0 else { return }
        scrollRest.x -= CGFloat(dx)
        scrollRest.y -= CGFloat(dy)
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_SCROLL)
        i.x = -dx
        i.y = dy
        Telecons.shared.send(i)
    }

    @objc private func rightClick(_ g: UITapGestureRecognizer) {
        releaseHeld()
        Telecons.shared.send(absolute(g.location(in: self)))
        button(2, true)
        button(2, false)
    }

    // Hardware keyboards: UIKey.keyCode is already a USB HID usage, modifiers included.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses { if !key(p, down: true) { rest.insert(p) } }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses { if !key(p, down: false) { rest.insert(p) } }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { _ = key(p, down: false) }
    }

    private func key(_ p: UIPress, down: Bool) -> Bool {
        guard let k = p.key else { return false }
        // Cmd-G: switch the gamepad mode here. This view takes every key press before
        // UIKit's key commands, so the view controller's UIKeyCommand never saw it.
        if k.keyCode == .keyboardG && k.modifierFlags.contains(.command) {
            if down { Telecons.shared.gamepadMouse.toggle() }
            return true
        }
        sendKey(UInt32(k.keyCode.rawValue), down)
        return true
    }

    private func sendKey(_ usage: UInt32, _ down: Bool) {
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_KEY)
        i.code = usage
        i.down = down ? 1 : 0
        Telecons.shared.send(i)
    }

    // The on-screen keyboard (UIKeyInput): characters back to US-layout key presses.
    // With a hardware keyboard attached iOS shows no software keyboard, and keys
    // arrive through pressesBegan instead.
    @objc func toggleKeyboard() {
        softKeyboard.toggle()
        reloadInputViews()
    }

    override var inputView: UIView? { softKeyboard ? nil : UIView() } // empty view: no keyboard
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var keyboardType: UIKeyboardType { get { .asciiCapable } set {} }

    func insertText(_ text: String) {
        for ch in text {
            guard let (usage, shift) = Self.usUsage(ch) else { continue }
            if shift { sendKey(0xE1, true) }
            sendKey(usage, true)
            sendKey(usage, false)
            if shift { sendKey(0xE1, false) }
        }
    }

    func deleteBackward() {
        sendKey(0x2A, true)
        sendKey(0x2A, false)
    }

    /// A character to (HID usage, needs shift) on a US keyboard.
    static func usUsage(_ ch: Character) -> (UInt32, Bool)? {
        let s = String(ch)
        if let a = ch.asciiValue {
            switch a {
            case 97 ... 122: return (UInt32(a - 97) + 0x04, false) // a-z
            case 65 ... 90: return (UInt32(a - 65) + 0x04, true) // A-Z
            case 49 ... 57: return (UInt32(a - 49) + 0x1E, false) // 1-9
            case 48: return (0x27, false) // 0
            default: break
            }
        }
        let plain: [String: UInt32] = ["\n": 0x28, "\t": 0x2B, " ": 0x2C, "-": 0x2D, "=": 0x2E, "[": 0x2F, "]": 0x30,
                                       "\\": 0x31, ";": 0x33, "'": 0x34, "`": 0x35, ",": 0x36, ".": 0x37, "/": 0x38]
        let shifted: [String: UInt32] = ["!": 0x1E, "@": 0x1F, "#": 0x20, "$": 0x21, "%": 0x22, "^": 0x23, "&": 0x24,
                                         "*": 0x25, "(": 0x26, ")": 0x27, "_": 0x2D, "+": 0x2E, "{": 0x2F, "}": 0x30,
                                         "|": 0x31, ":": 0x33, "\"": 0x34, "~": 0x35, "<": 0x36, ">": 0x37, "?": 0x38]
        if let u = plain[s] { return (u, false) }
        if let u = shifted[s] { return (u, true) }
        return nil
    }
}

// MARK: - Gamepads and the locked pointer (GameController)

final class Gamepads {
    static let shared = Gamepads()
    /// Pointer lock on: GCMouse deltas go out as relative motion.
    var relativeMouse = false
    private var observers: [NSObjectProtocol] = []

    func start() {
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.attach() },
            nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in self?.attach() },
            nc.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] _ in self?.attachMice() },
        ]
        attach()
        attachMice()
    }

    func stop() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
    }

    private func attach() {
        for (index, pad) in GCController.controllers().prefix(4).enumerated() {
            guard let g = pad.extendedGamepad else { continue }
            // iOS keeps Menu, Options (Share / Create / View) and Home for its own gestures
            // (screenshots, recording, the Home screen) and holds back or drops their presses,
            // so holding Start + Back never reached the library and the chord never fired.
            // The host is where these buttons mean something: take them.
            for b in [g.buttonMenu, g.buttonOptions, g.buttonHome].compactMap({ $0 }) {
                b.preferredSystemGestureState = .disabled
            }
            g.valueChangedHandler = { g, _ in Gamepads.send(g, index: UInt32(index)) }
        }
    }

    private func attachMice() {
        for m in GCMouse.mice() {
            m.mouseInput?.mouseMovedHandler = { [weak self] _, dx, dy in
                guard self?.relativeMouse == true else { return }
                var i = telecons_input()
                i.kind = UInt32(TELECONS_INPUT_MOVE_REL)
                i.x = Int32(dx.rounded())
                i.y = Int32(-dy.rounded()) // GCMouse: up positive; telecons: down positive
                Telecons.shared.send(i)
            }
        }
    }

    static func send(_ g: GCExtendedGamepad, index: UInt32) {
        var b: UInt32 = 0
        func bit(_ on: Bool, _ v: UInt32) { if on { b |= v } }
        bit(g.dpad.up.isPressed, 0x0001); bit(g.dpad.down.isPressed, 0x0002)
        bit(g.dpad.left.isPressed, 0x0004); bit(g.dpad.right.isPressed, 0x0008)
        bit(g.buttonMenu.isPressed, 0x0010); bit(g.buttonOptions?.isPressed ?? false, 0x0020)
        bit(g.leftThumbstickButton?.isPressed ?? false, 0x0040); bit(g.rightThumbstickButton?.isPressed ?? false, 0x0080)
        bit(g.leftShoulder.isPressed, 0x0100); bit(g.rightShoulder.isPressed, 0x0200)
        bit(g.buttonHome?.isPressed ?? false, 0x0400)
        bit(g.buttonA.isPressed, 0x1000); bit(g.buttonB.isPressed, 0x2000)
        bit(g.buttonX.isPressed, 0x4000); bit(g.buttonY.isPressed, 0x8000)
        func axis(_ v: Float) -> Int16 { Int16(max(-1, min(1, v)) * 32767) }
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_GAMEPAD)
        i.code = index
        i.down = 1
        i.pad_buttons = b
        i.pad_lx = axis(g.leftThumbstick.xAxis.value); i.pad_ly = axis(g.leftThumbstick.yAxis.value)
        i.pad_rx = axis(g.rightThumbstick.xAxis.value); i.pad_ry = axis(g.rightThumbstick.yAxis.value)
        i.pad_lt = UInt16(g.leftTrigger.value * 65535); i.pad_rt = UInt16(g.rightTrigger.value * 65535)
        Telecons.shared.send(i)
    }
}
