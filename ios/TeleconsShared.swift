// TeleconsShared.swift: what the iOS/iPadOS and tvOS clients share. The library wrapper,
// the audio (AVAudioEngine pulls what the library decodes), the video (VideoToolbox into
// an AVSampleBufferDisplayLayer), the view that shows it with the host's pointer drawn
// over it, and gamepads (GameController to telecons_input).
//
// It talks to libtelecons only through include/telecons.h, with the client on
// TELECONS_BACKEND_APP: the library hands each frame's bitstream to on_video, which
// decodes it synchronously and returns whether it worked, so the library's loss
// recovery stays exact.
//
// The rest is per platform: TeleconsClient.swift (iPhone and iPad: touch, pointer,
// keyboard) and TeleconsTV.swift (Apple TV: Siri Remote, gamepads, keyboard). Build with
// `make sim` or `make tvsim` in ios/ (ios/README.md).

import AVFoundation
import GameController
import Metal
import UIKit
import VideoToolbox

// MARK: - Library wrapper

/// One telecons client (device key and paired hosts in its state directory, see
/// `StateDir`) and at most one session. Events are polled on a background thread and
/// delivered on the main queue.
final class Telecons {
    static let shared = Telecons()

    private(set) var client: OpaquePointer?
    private(set) var session: OpaquePointer?
    /// Why telecons_client_create failed, shown instead of the library's "not a client"
    /// when there is no client to pair or connect with.
    private var createError: String?
    let video = VideoDecoder()
    let audio = AudioPlayer()
    var onEvent: ((telecons_event) -> Void)?
    private var polling = false

    private init() {
        let dir = StateDir.prepare()

        var cfg = telecons_client_config()
        cfg.struct_size = UInt32(MemoryLayout<telecons_client_config>.size)
        cfg.backend = UInt32(TELECONS_BACKEND_APP)
        // AudioPlayer pulls the audio. The library's own Start + Back mode chord is off: the
        // app's D-pad Up + LB + RB (Gamepads.mouseModeChord) switches the gamepad mode.
        cfg.flags = UInt32(TELECONS_CLIENT_APP_AUDIO | TELECONS_CLIENT_NO_GAMEPAD_CHORD)
        // Keep-sharp: VideoDecoder keeps a sharp copy (Metal) and holds unchanged cells
        // through quality and resolution drops.
        if SharpKeeper.available { cfg.flags |= UInt32(TELECONS_CLIENT_KEEP_SHARP) }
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
        if st != TELECONS_OK {
            let why = "Can't start the client: \(Telecons.lastError()) (\(dir.path))"
            createError = why
            NSLog("telecons_client_create: %@", why)
        } else {
            StateDir.save(dir) // a new device key, on first run
        }
    }

    static func lastError() -> String {
        var buf = [CChar](repeating: 0, count: 512)
        var len = 0
        telecons_last_error(&buf, buf.count, &len)
        return String(cString: buf)
    }

    /// Blocking: call off the main thread. QR ticket alone, or address ticket and PIN.
    func pair(ticket: String, pin: String?) -> String? {
        guard let client else { return createError ?? "no client" }
        defer { StateDir.save() }
        let st = pin.map { p in p.withCString { telecons_client_pair(client, ticket, $0) } }
            ?? telecons_client_pair(client, ticket, nil)
        return st == TELECONS_OK ? nil : Telecons.lastError()
    }

    /// Blocking: call off the main thread.
    func connect(ticket: String) -> String? {
        disconnect()
        guard let client else { return createError ?? "no client" }
        var s: OpaquePointer?
        let st = telecons_client_connect(client, ticket, 30_000, &s)
        StateDir.save() // connecting can update a host's saved address
        guard st == TELECONS_OK else { return Telecons.lastError() }
        session = s
        audio.start(session: s!)
        // The setup screen's "Gamepad controls mouse" (also changed by the chord or Cmd-G).
        gamepadMouse = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
        startPolling()
        return nil
    }

    /// Gamepads drive the host's mouse (true) or pass through as gamepads (false). The
    /// library does the mapping; holding D-pad Up + LB + RB on the pad also switches it, and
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

    /// False for a SESSION_ENDED about a session this app already closed: the one left
    /// behind when switching hosts, which would otherwise end the new session's stream
    /// screen. (The session's pointer alone can't tell: the new one may reuse its address.)
    private func isCurrent(_ e: telecons_event) -> Bool {
        guard Int32(e.type) == TELECONS_EVENT_SESSION_ENDED else { return true }
        guard let s = session, e.session == s else { return false }
        return telecons_session_state(s) == TELECONS_STATE_ENDED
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
                    DispatchQueue.main.async {
                        guard self.isCurrent(e) else { return }
                        self.onEvent?(e)
                    }
                }
            }
        }
    }
}

// MARK: - State directory

/// Where the library keeps this device's key (`identity.key`) and paired hosts
/// (`paired-hosts`).
///
/// iOS: Application Support. tvOS: an app can't write Application Support or Documents on
/// a real Apple TV (the simulator allows it, which hid this), only Caches and tmp, which
/// the system may purge; the persistent store is UserDefaults. So on tvOS the directory is
/// under Caches, and its files are copied into UserDefaults after every change and put
/// back before the client starts if the system purged them.
enum StateDir {
    private static let files = ["identity.key", "paired-hosts"]
    private static let defaultsKey = "teleconsState"

    static var url: URL {
        #if os(tvOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
        return base.appendingPathComponent("telecons", isDirectory: true)
    }

    /// Creates the directory (0700: the library refuses one others can write) and, on
    /// tvOS, restores files the system purged.
    static func prepare() -> URL {
        let dir = url
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            NSLog("telecons state dir %@: %@", dir.path, error.localizedDescription)
        }
        #if os(tvOS)
        let saved = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        for name in files {
            let f = dir.appendingPathComponent(name)
            guard let data = saved[name], !fm.fileExists(atPath: f.path) else { continue }
            // 0600: the library refuses a key file others can read.
            if !fm.createFile(atPath: f.path, contents: data, attributes: [.posixPermissions: 0o600]) {
                NSLog("telecons: could not restore %@", f.path)
            }
        }
        #endif
        return dir
    }

    /// tvOS: copies the files into UserDefaults (a few hundred bytes). iOS: nothing to do.
    static func save(_ dir: URL = url) {
        #if os(tvOS)
        var saved: [String: Data] = [:]
        for name in files {
            if let data = FileManager.default.contents(atPath: dir.appendingPathComponent(name).path) {
                saved[name] = data
            }
        }
        UserDefaults.standard.set(saved, forKey: defaultsKey)
        #endif
    }
}

// MARK: - Saved hosts

/// A host this device paired with: the library's saved list (telecons_client_paired_hosts),
/// and when this app last connected to it (kept here, in UserDefaults).
struct SavedHost {
    let id: String // 64 hex digits
    let name: String // what the host called itself when pairing, e.g. its computer name
    let ticket: String // an address ticket from the saved address; "" when none is saved
    let pairedAt: Date
    let lastConnected: Date?

    var title: String { name.isEmpty ? String(id.prefix(8)) : name }
}

extension Telecons {
    private static let lastConnectedKey = "hostLastConnected"

    /// The paired hosts, most recently used (connected, or else paired) first.
    func pairedHosts() -> [SavedHost] {
        guard let client else { return [] }
        var count = 0
        guard telecons_client_paired_hosts(client, nil, 0, &count) == TELECONS_OK, count > 0 else { return [] }
        var list = [telecons_paired_host](repeating: telecons_paired_host(), count: count)
        guard telecons_client_paired_hosts(client, &list, list.count, &count) == TELECONS_OK else { return [] }
        let last = UserDefaults.standard.dictionary(forKey: Telecons.lastConnectedKey) as? [String: Double] ?? [:]
        var hosts: [SavedHost] = []
        for h in list.prefix(min(count, list.count)) {
            let id = Telecons.string(h.id)
            hosts.append(SavedHost(id: id, name: Telecons.string(h.name), ticket: Telecons.string(h.ticket),
                                   pairedAt: Date(timeIntervalSince1970: TimeInterval(h.paired_unix_s)),
                                   lastConnected: last[id].map { Date(timeIntervalSince1970: $0) }))
        }
        hosts.sort { ($0.lastConnected ?? $0.pairedAt) > ($1.lastConnected ?? $1.pairedAt) }
        return hosts
    }

    /// The saved host to switch to from the one `ticket` names (the gamepad's D-pad Down +
    /// LB + RB): the next in pairing order, oldest first, wrapping around. Not the
    /// most-recent-first order of the list, which would only ever swap the last two.
    /// Hosts with no saved address are skipped. nil when there is no other host.
    func nextHost(after ticket: String) -> SavedHost? {
        let hosts = pairedHosts().filter { !$0.ticket.isEmpty }.sorted { ($0.pairedAt, $0.id) < ($1.pairedAt, $1.id) }
        let current = Telecons.hostID(ticket: ticket)
        guard let i = hosts.firstIndex(where: { $0.id == current }) else { return hosts.first }
        let next = hosts[(i + 1) % hosts.count]
        return next.id == current ? nil : next
    }

    /// Removes a host from the saved list: connecting to it needs pairing again.
    func forget(hostID: String) -> String? {
        guard let client else { return createError ?? "no client" }
        let st = telecons_client_forget_host(client, hostID)
        StateDir.save()
        var last = UserDefaults.standard.dictionary(forKey: Telecons.lastConnectedKey) ?? [:]
        last.removeValue(forKey: hostID)
        UserDefaults.standard.set(last, forKey: Telecons.lastConnectedKey)
        return st == TELECONS_OK ? nil : Telecons.lastError()
    }

    /// Records a connection to the host the ticket names (a "TELECONS1:" ticket).
    func noteConnected(ticket: String) {
        guard let id = Telecons.hostID(ticket: ticket) else { return }
        var last = UserDefaults.standard.dictionary(forKey: Telecons.lastConnectedKey) ?? [:]
        last[id] = Date().timeIntervalSince1970
        UserDefaults.standard.set(last, forKey: Telecons.lastConnectedKey)
    }

    /// The host ID in a "TELECONS1:" ticket (spec/pairing-v0.md, "Tickets": base32 of
    /// version, flags, then the 32-byte host ID), as 64 lower-case hex digits.
    static func hostID(ticket: String) -> String? {
        let text = ticket.uppercased().filter { !$0.isWhitespace }
        guard text.hasPrefix("TELECONS1:") else { return nil }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bytes: [UInt8] = []
        var acc: UInt32 = 0, bits = 0
        for ch in text.dropFirst("TELECONS1:".count) {
            guard let v = alphabet.firstIndex(of: ch) else { return nil }
            acc = (acc << 5) | UInt32(v)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((acc >> UInt32(bits)) & 0xFF))
                acc &= (1 << UInt32(bits)) - 1
                if bytes.count == 34 { break }
            }
        }
        guard bytes.count == 34 else { return nil }
        return bytes[2...].map { String(format: "%02x", $0) }.joined()
    }

    /// A NUL-terminated C char array (imported as a tuple) as a String.
    static func string<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { raw in String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }
}

/// The connect screen's list of saved hosts: a row per host with its name and when it was
/// last connected (selecting it connects), and a trash button that forgets it. Hidden when
/// there are none. Both apps use it; the controller owns the confirmations.
final class SavedHostsView: UIStackView {
    var onConnect: ((SavedHost) -> Void)?
    var onForget: ((SavedHost) -> Void)?
    /// The first host's button, for the TV's initial focus.
    private(set) var firstButton: UIButton?

    init() {
        super.init(frame: .zero)
        axis = .vertical
        spacing = 8
    }

    required init(coder _: NSCoder) { fatalError() }

    func reload() {
        for v in arrangedSubviews { v.removeFromSuperview() }
        firstButton = nil
        let hosts = Telecons.shared.pairedHosts()
        isHidden = hosts.isEmpty
        guard !hosts.isEmpty else { return }
        let header = UILabel()
        header.text = "Saved hosts"
        header.font = .preferredFont(forTextStyle: .headline)
        addArrangedSubview(header)
        for h in hosts { addArrangedSubview(row(h)) }
    }

    private func row(_ host: SavedHost) -> UIView {
        var cfg = UIButton.Configuration.gray()
        cfg.title = host.title
        cfg.subtitle = SavedHostsView.subtitle(host)
        cfg.titleAlignment = .leading
        let connect = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in self?.onConnect?(host) })
        connect.contentHorizontalAlignment = .leading
        connect.isEnabled = !host.ticket.isEmpty
        if firstButton == nil, connect.isEnabled { firstButton = connect }
        var trash = UIButton.Configuration.plain()
        trash.image = UIImage(systemName: "trash")
        let forget = UIButton(configuration: trash, primaryAction: UIAction { [weak self] _ in self?.onForget?(host) })
        forget.accessibilityLabel = "Forget \(host.title)"
        forget.setContentHuggingPriority(.required, for: .horizontal)
        forget.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [connect, forget])
        row.spacing = 12
        return row
    }

    private static func subtitle(_ host: SavedHost) -> String {
        if host.ticket.isEmpty { return "No saved address: pair again" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        if let d = host.lastConnected { return "Connected " + f.localizedString(for: d, relativeTo: Date()) }
        return "Paired " + f.localizedString(for: host.pairedAt, relativeTo: Date())
    }

    /// Asks before forgetting `host`, then forgets it and reloads (or puts the error in `status`).
    static func confirmForget(_ host: SavedHost, from vc: UIViewController, list: SavedHostsView, status: UILabel) {
        let a = UIAlertController(title: "Forget \(host.title)?",
                                  message: "Connecting to it again needs pairing again.", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Forget", style: .destructive) { _ in
            status.text = Telecons.shared.forget(hostID: host.id)
            list.reload()
        })
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        vc.present(a, animated: true)
    }
}

// MARK: - Stats overlay

/// A corner readout of the stream, once a second while shown: size, frames, loss and rtt,
/// then the audio path (packets from the host, frames decoded, seconds the engine played
/// as audio, and whether the engine runs), so a silent stream shows where audio stops.
final class StatsOverlay: UILabel {
    private var timer: Timer?
    /// Frames presented at the last update, and when: for frames shown per second.
    private var lastFrames: UInt64 = 0
    private var lastAt = Date()

    init(fontSize: CGFloat) {
        super.init(frame: .zero)
        numberOfLines = 0
        font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textColor = .white
        backgroundColor = UIColor.black.withAlphaComponent(0.6)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
    }

    required init?(coder _: NSCoder) { fatalError() }

    /// Bottom left of `view`'s safe area.
    func attach(to view: UIView) {
        view.addSubview(self)
        // Over the video's own sublayer, which the display layer adds after this (see
        // StreamViewController.toggleGamepad).
        layer.zPosition = 0.5
        NSLayoutConstraint.activate([
            bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
        ])
    }

    func toggle() {
        guard timer == nil else { return stop() }
        isHidden = false
        lastFrames = Telecons.shared.telemetry()?.frames ?? 0
        lastAt = Date()
        update()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.update() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isHidden = true
    }

    private func update() {
        guard let t = Telecons.shared.telemetry() else { text = " no session "; return }
        let a = Telecons.shared.audio
        let now = Date(), dt = now.timeIntervalSince(lastAt)
        let fps = dt > 0 ? Double(t.frames &- lastFrames) / dt : 0
        lastFrames = t.frames
        lastAt = now
        let v = Telecons.shared.video.stats()
        // p50/p95 in ms of a library stage, or "-" before it has samples.
        func stage(_ i: Int32) -> String {
            let s = withUnsafeBytes(of: t.stages) { $0.load(fromByteOffset: Int(i) * MemoryLayout<telecons_stage_stats>.stride, as: telecons_stage_stats.self) }
            return s.count == 0 ? "-" : String(format: "%.1f/%.1f", Double(s.p50_us) / 1000, Double(s.p95_us) / 1000)
        }
        var lines = [
            String(format: " %ux%u  %llu frames  %llu lost  rtt %.1f ms%@ ", t.width, t.height, t.frames, t.frames_lost,
                   Double(t.rtt_us) / 1000, t.flags & UInt32(TELECONS_TELEMETRY_RELAYED) != 0 ? "  relayed" : ""),
            String(format: " %.0f fps shown  %llu freezes  longest gap %.0f ms  %ld decode failures ", fps, t.freezes,
                   Double(t.longest_gap_us) / 1000, v.failures),
            " decode \(stage(TELECONS_STAGE_DECODE))  present \(stage(TELECONS_STAGE_PRESENT))  glass \(stage(TELECONS_STAGE_TOTAL)) ms  "
                + String(format: "VT %.1f/%.1f ms ", v.p50Ms, v.p95Ms),
        ]
        if t.audio == 0 {
            lines.append(" audio: off in the library ")
        } else {
            lines.append(String(format: " audio: %llu packets  %llu decoded  %llu errors ", t.audio_packets, t.audio_frames, t.audio_errors))
            lines.append(String(format: " played %.1f s  engine %@  %ld renders ", Double(t.audio_played) / 48_000,
                                a.running ? "running" : "stopped", a.renders))
            // Glitches: underruns (the ring ran dry: the cushion grows), concealed and late
            // frames (network loss and jitter: the jitter target grows), and the buffering now.
            lines.append(String(format: " underruns %llu  concealed %llu  late %llu  buffer %.0f ms ", t.audio_underruns,
                                t.audio_concealed, t.audio_late, Double(t.audio_buffer_us) / 1000))
        }
        text = lines.joined(separator: "\n")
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
    /// Where the keep-sharp badge shows (the view of `layer`); set with it.
    weak var badgeView: VideoView?
    /// Keep-sharp (spec/sharp-v0.md): the sharp copy, on the decode thread only.
    private lazy var sharp = SharpKeeper()
    private var holding = false
    /// The access unit's plan for the frame being decoded (nil: show the video).
    private var plan: UnsafePointer<telecons_sharp_plan>?
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var paramSets: [Data] = []
    /// For the stats overlay: VideoToolbox's decode times of the last frames (ms) and the
    /// frames that did not decode. Written on the decode thread, read on the main one.
    private let statsLock = NSLock()
    private var decodeMs: [Double] = []
    private var failures = 0

    /// Decode failures so far and VideoToolbox's p50/p95 decode time over the last 120 frames.
    func stats() -> (failures: Int, p50Ms: Double, p95Ms: Double) {
        statsLock.lock()
        defer { statsLock.unlock() }
        let s = decodeMs.sorted()
        guard !s.isEmpty else { return (failures, 0, 0) }
        return (failures, s[s.count / 2], s[min(s.count - 1, s.count * 95 / 100)])
    }

    private func note(ms: Double?, failed: Bool) {
        statsLock.lock()
        defer { statsLock.unlock() }
        if failed { failures += 1 }
        guard let ms else { return }
        decodeMs.append(ms)
        if decodeMs.count > 120 { decodeMs.removeFirst(decodeMs.count - 120) }
    }

    func decode(_ au: telecons_access_unit) -> Int32 {
        let r = decodeFrame(au)
        if r < 0 { note(ms: nil, failed: true) }
        return r
    }

    private func decodeFrame(_ au: telecons_access_unit) -> Int32 {
        // The plan field came after on_video: only where the library's struct has it.
        plan = au.struct_size >= UInt32(MemoryLayout<telecons_access_unit>.size) ? au.sharp : nil
        defer { plan = nil }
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
        let t0 = CACurrentMediaTime()
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            guard status == noErr, let image, let self else { return }
            shown = self.show(image)
        }
        if st == kVTInvalidSessionErr { self.session = nil; paramSets = [] }
        if st == noErr { note(ms: (CACurrentMediaTime() - t0) * 1000, failed: false) }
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

    /// Wraps the decoded picture and puts it on screen now (no timebase, no pacing). With
    /// a keep-sharp plan, the sharp copy takes the cells the plan says to copy, and when
    /// any cell holds, what goes on screen is the picture at the sharp size with those
    /// cells from the copy.
    private func show(_ decoded: CVImageBuffer) -> Bool {
        guard let layer else { return false }
        var image = decoded
        var held = 0
        if let p = plan?.pointee, let sharp {
            if let out = sharp.apply(p, video: decoded) { image = out }
            held = sharp.lastHeld
        }
        let nowHolding = held > 0
        if nowHolding != holding {
            holding = nowHolding
            DispatchQueue.main.async { [weak self] in self?.badgeView?.showSharpBadge(nowHolding) }
        }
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

// MARK: - Keep-sharp: the sharp copy

/// The sharp copy of keep-sharp (spec/sharp-v0.md, include/telecons.h
/// `telecons_sharp_plan`): NV12 planes at the stream's top size, kept on the GPU. Per
/// frame, cells the plan marks COPY take the decoded picture (scaled up when the stream is
/// on a lower rung); when any cell is HOLD, the picture that goes on screen is the video
/// scaled to the top size with the held cells taken from the copy. Both planes are copied
/// as they are (Y and CbCr, video range), so held and live cells convert to RGB alike in
/// the display layer. Decode thread only.
final class SharpKeeper {
    static let available: Bool = MTLCreateSystemDefaultDevice() != nil

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let copyPipe: MTLComputePipelineState
    private let composePipe: MTLComputePipelineState
    private var cache: CVMetalTextureCache?
    private var copyY: MTLTexture?
    private var copyC: MTLTexture?
    private var space: UInt32 = 0
    private var pool: CVPixelBufferPool?
    private var poolSize = (w: 0, h: 0)
    /// Held cells in the last plan applied (0 when the copy could not be used).
    private(set) var lastHeld = 0

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Grid { uint cols; uint rows; uint cell; uint scale; };
    static uint cellOf(uint2 gid, constant Grid &g) {
        uint2 sp = gid * g.scale; // the plane's pixel in the sharp space
        return min(sp.y / g.cell, g.rows - 1) * g.cols + min(sp.x / g.cell, g.cols - 1);
    }
    constexpr sampler lin(coord::normalized, filter::linear, address::clamp_to_edge);
    // COPY cells: the video, scaled to the copy's size, into the copy.
    kernel void copyCells(texture2d<float, access::sample> video [[texture(0)]],
                          texture2d<float, access::write> copy [[texture(1)]],
                          constant uchar *ops [[buffer(0)]], constant Grid &g [[buffer(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= copy.get_width() || gid.y >= copy.get_height()) return;
        if (ops[cellOf(gid, g)] != 1) return;
        float2 uv = (float2(gid) + 0.5) / float2(copy.get_width(), copy.get_height());
        copy.write(video.sample(lin, uv), gid);
    }
    // What goes on screen: HOLD cells from the copy, the rest the scaled video.
    kernel void compose(texture2d<float, access::sample> video [[texture(0)]],
                        texture2d<float, access::read> copy [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        constant uchar *ops [[buffer(0)]], constant Grid &g [[buffer(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        if (ops[cellOf(gid, g)] == 2) { out.write(copy.read(gid), gid); return; }
        float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
        out.write(video.sample(lin, uv), gid);
    }
    """

    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
              let lib = try? d.makeLibrary(source: Self.source, options: nil),
              let fc = lib.makeFunction(name: "copyCells"), let fo = lib.makeFunction(name: "compose"),
              let pc = try? d.makeComputePipelineState(function: fc),
              let po = try? d.makeComputePipelineState(function: fo) else { return nil }
        device = d
        queue = q
        copyPipe = pc
        composePipe = po
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
        if cache == nil { return nil }
    }

    private struct Grid { var cols: UInt32; var rows: UInt32; var cell: UInt32; var scale: UInt32 }

    /// Follows `p` for the decoded picture `video` (NV12). Returns the picture to show
    /// instead of `video` when cells hold, else nil (show `video`).
    func apply(_ p: telecons_sharp_plan, video: CVImageBuffer) -> CVPixelBuffer? {
        lastHeld = 0
        let w = Int(p.width), h = Int(p.height)
        guard w > 0, h > 0, let ops = p.ops, p.cols > 0, p.rows > 0,
              CVPixelBufferGetPixelFormatType(video) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return nil }
        if p.reset != 0 || p.space != space || copyY?.width != w || copyY?.height != h {
            space = p.space
            copyY = makeTexture(.r8Unorm, w, h)
            copyC = makeTexture(.rg8Unorm, (w + 1) / 2, (h + 1) / 2)
        }
        guard let copyY, let copyC,
              let vY = texture(video, plane: 0, .r8Unorm), let vC = texture(video, plane: 1, .rg8Unorm),
              let opsBuf = device.makeBuffer(bytes: ops, length: Int(p.cols * p.rows)),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        // The CVMetalTextures must outlive the GPU's use of them (until the wait below).
        var keep: [CVMetalTexture] = [vY.cv, vC.cv]
        let gY = Grid(cols: p.cols, rows: p.rows, cell: p.cell, scale: 1)
        let gC = Grid(cols: p.cols, rows: p.rows, cell: p.cell, scale: 2)
        if p.copies > 0 {
            enc.setComputePipelineState(copyPipe)
            enc.setBuffer(opsBuf, offset: 0, index: 0)
            for (src, dst, g) in [(vY.tex, copyY, gY), (vC.tex, copyC, gC)] {
                var grid = g
                enc.setTexture(src, index: 0)
                enc.setTexture(dst, index: 1)
                enc.setBytes(&grid, length: MemoryLayout<Grid>.size, index: 1)
                dispatch(enc, copyPipe, dst.width, dst.height)
            }
        }
        var out: CVPixelBuffer?
        if p.held > 0, let o = outputBuffer(w, h, like: video),
           let oY = texture(o, plane: 0, .r8Unorm), let oC = texture(o, plane: 1, .rg8Unorm) {
            enc.setComputePipelineState(composePipe)
            enc.setBuffer(opsBuf, offset: 0, index: 0)
            for (src, cp, dst, g) in [(vY.tex, copyY, oY.tex, gY), (vC.tex, copyC, oC.tex, gC)] {
                var grid = g
                enc.setTexture(src, index: 0)
                enc.setTexture(cp, index: 1)
                enc.setTexture(dst, index: 2)
                enc.setBytes(&grid, length: MemoryLayout<Grid>.size, index: 1)
                dispatch(enc, composePipe, dst.width, dst.height)
            }
            out = o
            keep += [oY.cv, oC.cv]
        }
        enc.endEncoding()
        cb.commit()
        // The copy must be current before the next frame's plan, and the output written
        // before it is enqueued; at about a millisecond, waiting is simpler than fencing.
        cb.waitUntilCompleted()
        withExtendedLifetime(keep) {}
        if out != nil { lastHeld = Int(p.held) }
        return out
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pipe: MTLComputePipelineState, _ w: Int, _ h: Int) {
        let tw = pipe.threadExecutionWidth
        let th = max(1, pipe.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreadgroups(MTLSize(width: (w + tw - 1) / tw, height: (h + th - 1) / th, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    private func makeTexture(_ f: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    /// A plane of a pixel buffer as a Metal texture; the CVMetalTexture keeps it alive.
    private func texture(_ pb: CVPixelBuffer, plane: Int, _ f: MTLPixelFormat) -> (cv: CVMetalTexture, tex: MTLTexture)? {
        guard let cache else { return nil }
        var t: CVMetalTexture?
        let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, f, w, h, plane, &t) == kCVReturnSuccess,
              let t, let tex = CVMetalTextureGetTexture(t) else { return nil }
        return (t, tex)
    }

    /// An NV12 buffer at the sharp size for the composed picture, with the decoded
    /// picture's colour attachments.
    private func outputBuffer(_ w: Int, _ h: Int, like src: CVPixelBuffer) -> CVPixelBuffer? {
        if pool == nil || poolSize.w != w || poolSize.h != h {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: w,
                kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVBufferPropagateAttachments(src, pb)
        return pb
    }
}

// MARK: - The video view and the host's pointer

/// The video layer, with the host's pointer drawn over it. The per-platform stream views
/// add their input on top.
class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    var streamSize = CGSize(width: 16, height: 9)
    /// The host's pointer (the stream view controller's updateCursor): an arrow with its
    /// tip at the layer's origin.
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

    /// Keep-sharp badge: a small sparkle in the top right corner while the sharp copy is
    /// covering a quality or resolution drop, and for a moment after.
    private let sharpBadge: UIImageView = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let v = UIImageView(image: UIImage(systemName: "sparkles", withConfiguration: cfg))
        v.tintColor = .white
        v.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        v.contentMode = .center
        v.layer.cornerRadius = 11
        v.clipsToBounds = true
        v.alpha = 0
        v.isUserInteractionEnabled = false
        v.accessibilityLabel = "Keeping the picture sharp"
        return v
    }()
    private var badgeHide: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        cursor.zPosition = 1
        layer.addSublayer(cursor)
        displayLayer.videoGravity = .resizeAspect
        addSubview(sharpBadge)
        // The display layer draws the picture in a sublayer it adds once video starts, above
        // anything added before at zPosition 0: lift what must show over the picture.
        sharpBadge.layer.zPosition = 1
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let r = AVMakeRect(aspectRatio: streamSize, insideRect: bounds)
        let s: CGFloat = 22 * max(1, cursorScale * 0.75)
        sharpBadge.frame = CGRect(x: r.maxX - s - 8, y: r.minY + 8, width: s, height: s)
        sharpBadge.layer.cornerRadius = s / 2
        bringSubviewToFront(sharpBadge)
    }

    /// Main thread. On: show the badge now. Off: hide it after 1.5 s (a drop that comes
    /// and goes still shows long enough to see).
    func showSharpBadge(_ on: Bool) {
        badgeHide?.cancel()
        badgeHide = nil
        if on {
            setNeedsLayout()
            UIView.animate(withDuration: 0.15) { self.sharpBadge.alpha = 1 }
            return
        }
        let w = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.4) { self?.sharpBadge.alpha = 0 }
        }
        badgeHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    required init?(coder _: NSCoder) { fatalError() }

    /// The arrow's size in points: 1 on a phone or tablet, larger on a TV across the room.
    var cursorScale: CGFloat = 1 {
        didSet { cursor.setAffineTransform(CGAffineTransform(scaleX: cursorScale, y: cursorScale)) }
    }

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
}

/// One telecons_input key event (a USB HID keyboard usage).
func sendKey(_ usage: UInt32, _ down: Bool) {
    var i = telecons_input()
    i.kind = UInt32(TELECONS_INPUT_KEY)
    i.code = usage
    i.down = down ? 1 : 0
    Telecons.shared.send(i)
}

/// One telecons_input mouse button event (1 left, 2 right, 3 middle).
func sendButton(_ code: UInt32, _ down: Bool) {
    var i = telecons_input()
    i.kind = UInt32(TELECONS_INPUT_BUTTON)
    i.code = code
    i.down = down ? 1 : 0
    Telecons.shared.send(i)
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
        // Gamepads only: on tvOS the Siri Remote is a controller too (a micro gamepad, see
        // TeleconsTV.swift), and must not take a pad index.
        let pads = GCController.controllers().compactMap(\.extendedGamepad)
        for (index, g) in pads.prefix(4).enumerated() {
            // iOS keeps Menu, Options (Share / Create / View) and Home for its own gestures
            // (screenshots, recording, the Home screen) and holds back or drops their presses,
            // so holding them never reached the library (or the host).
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
        sendPad(index: index, buttons: b,
                lx: g.leftThumbstick.xAxis.value, ly: g.leftThumbstick.yAxis.value,
                rx: g.rightThumbstick.xAxis.value, ry: g.rightThumbstick.yAxis.value,
                lt: g.leftTrigger.value, rt: g.rightTrigger.value)
    }

    /// One pad's state to the host: the XInput button bits `b`, sticks -1...1 with up
    /// positive (GameController's sense), triggers 0...1. Physical pads (above) and the
    /// iPhone's on-screen gamepad both come through here, so the app's chords and the
    /// library's gamepad mouse mode treat them alike.
    static func sendPad(index: UInt32, buttons b: UInt32, lx: Float, ly: Float, rx: Float, ry: Float, lt: Float, rt: Float) {
        func axis(_ v: Float) -> Int16 { Int16(max(-1, min(1, v)) * 32767) }
        func trigger(_ v: Float) -> UInt16 { UInt16(max(0, min(1, v)) * 65535) }
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_GAMEPAD)
        i.code = index
        i.down = 1
        // The app's own chords stay here: once all of a chord's buttons are down, the host
        // sees them let go, and each stays hidden until it is let go too (so letting go one
        // at a time doesn't leave, say, D-pad Up + RB pressed on the host).
        var hidden = shared.hiddenButtons[index, default: 0] & b
        for c in appChords where b & c == c { hidden |= c }
        shared.hiddenButtons[index] = hidden
        i.pad_buttons = b & ~hidden
        i.pad_lx = axis(lx); i.pad_ly = axis(ly)
        i.pad_rx = axis(rx); i.pad_ry = axis(ry)
        i.pad_lt = trigger(lt); i.pad_rt = trigger(rt)
        Telecons.shared.send(i)
        shared.onButtons?(b)
    }

    /// The pad at `index` is gone (down = 0): the host lets go of everything it held.
    static func sendDisconnected(index: UInt32) {
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_GAMEPAD)
        i.code = index
        i.down = 0
        shared.hiddenButtons[index] = nil
        Telecons.shared.send(i)
        shared.onButtons?(0)
    }

    /// A pad's buttons (the XInput bits above) after each change, on the main queue:
    /// for the app's own chords (switch hosts, gamepad mode; on tvOS also leave the stream,
    /// stats).
    var onButtons: ((UInt32) -> Void)?
    static let startButton: UInt32 = 0x0010, backButton: UInt32 = 0x0020, lbButton: UInt32 = 0x0100, rbButton: UInt32 = 0x0200
    static let upButton: UInt32 = 0x0001, downButton: UInt32 = 0x0002
    /// D-pad Down + LB + RB, held for a second: switch to the next saved host
    /// (Telecons.nextHost). Not sent to the host (send above).
    static let switchHostChord = downButton | lbButton | rbButton
    /// D-pad Up + LB + RB, held for a second: the gamepad drives the mouse, or is a gamepad
    /// again (Telecons.gamepadMouse). Not sent to the host (send above).
    static let mouseModeChord = upButton | lbButton | rbButton
    private static let appChords = [switchHostChord, mouseModeChord]
    /// Per pad: chord buttons still held after their chord, kept from the host.
    private var hiddenButtons: [UInt32: UInt32] = [:]
}

/// A chord of pad buttons (Gamepads.onButtons) held for `seconds`: `action` runs once per
/// hold, and letting go of any of them before then cancels it.
final class PadChord {
    private let buttons: UInt32
    private let seconds: TimeInterval
    private let action: () -> Void
    private var timer: Timer?

    init(_ buttons: UInt32, seconds: TimeInterval = 1, action: @escaping () -> Void) {
        self.buttons = buttons
        self.seconds = seconds
        self.action = action
    }

    func update(_ b: UInt32) {
        if b & buttons == buttons {
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.action() }
            }
        } else {
            cancel()
        }
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }
}

/// A line of text over the stream that fades out after two seconds (e.g. "No other saved
/// host").
enum Notice {
    static func show(_ text: String, in view: UIView, fontSize: CGFloat) {
        let l = UILabel()
        l.text = "  \(text)  "
        l.font = .systemFont(ofSize: fontSize)
        l.textColor = .white
        l.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        l.layer.cornerRadius = fontSize / 2
        l.clipsToBounds = true
        l.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(l)
        NSLayoutConstraint.activate([
            l.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            l.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            l.heightAnchor.constraint(equalToConstant: fontSize * 2.2),
        ])
        UIView.animate(withDuration: 0.5, delay: 2, options: []) { l.alpha = 0 } completion: { _ in l.removeFromSuperview() }
    }
}

/// The gamepad mode, shown for a moment when it changes (the chord, Cmd-G): a mouse or a
/// gamepad icon in the middle of the stream, in the Notice style, fading out after a
/// second. Only one at a time: a quick second switch replaces the first.
final class ModeIcon {
    private let size: CGFloat
    private weak var current: UIView?

    init(size: CGFloat) { self.size = size }

    func show(mouse: Bool, in view: UIView) {
        current?.removeFromSuperview()
        let box = UIView()
        box.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        box.layer.cornerRadius = size / 4
        box.isUserInteractionEnabled = false
        box.translatesAutoresizingMaskIntoConstraints = false
        let icon = UIImageView(image: UIImage(systemName: mouse ? "computermouse.fill" : "gamecontroller.fill"))
        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: size * 0.45)
        icon.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(icon)
        view.addSubview(box)
        NSLayoutConstraint.activate([
            box.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            box.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            box.widthAnchor.constraint(equalToConstant: size),
            box.heightAnchor.constraint(equalToConstant: size),
            icon.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        current = box
        UIView.animate(withDuration: 0.4, delay: 1, options: []) { box.alpha = 0 } completion: { _ in box.removeFromSuperview() }
    }
}
