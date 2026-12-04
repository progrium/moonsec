// TeleconsShareCommon.swift: what the iPhone/iPad app and its screen broadcast extension
// share to make this device a view-only telecons host.
//
// iOS lets an app capture the whole screen only from a ReplayKit broadcast upload
// extension (TeleconsBroadcast.swift), a separate process that runs while the user
// broadcasts. So the host lives there, and the app only starts it (the system's broadcast
// picker) and pairs clients (TeleconsShare.swift). The two talk through the App Group:
//
//   - The host's state directory (its device key and paired clients) is in the group's
//     container, so the app and the extension are the same host to every client.
//   - Darwin notifications ring the other side, and the group's UserDefaults carry what
//     goes with them: the extension's state (sharing, who is watching, a pairing window's
//     ticket and PIN), and the app's requests (open or close a pairing window).
//
// At most one process runs the host at a time, so the device key never has two endpoints:
// while the extension shares, the app asks it to pair; otherwise the app opens a host of
// its own for the pairing window, and closes it when the extension starts.
//
// The library side is TELECONS_BACKEND_APP for hosts (include/telecons.h): the app hands
// in pictures and encodes the one the library picks in on_encode. Client input is dropped
// (iOS has no way to inject it).

import CoreVideo
import Foundation
import UIKit

// MARK: - App Group: shared state and notifications

enum ShareLink {
    /// The App Group both bundles are in: Info.plist's TeleconsAppGroup (the Makefile
    /// fills it in from the provisioning profile), "" when built without one.
    static var group: String { Bundle.main.object(forInfoDictionaryKey: "TeleconsAppGroup") as? String ?? "" }

    static var container: URL? {
        group.isEmpty ? nil : FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    static var defaults: UserDefaults? { group.isEmpty ? nil : UserDefaults(suiteName: group) }

    /// The host's state directory (0700: the library refuses one others can write), or nil
    /// when the App Group is missing.
    static func stateDir() -> URL? {
        guard let base = container else { return nil }
        let dir = base.appendingPathComponent("telecons-host", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            NSLog("telecons host state dir %@: %@", dir.path, error.localizedDescription)
            return nil
        }
        return dir
    }

    // Keys in the group's defaults.
    /// Extension: when it last said it is sharing (seconds since 1970, refreshed every 2 s).
    static let aliveKey = "share.alive"
    /// Extension: the names of the clients watching now.
    static let viewersKey = "share.viewers"
    /// Either host: the open pairing window, [qr, addr, pin, until], absent when none.
    static let pairKey = "share.pair"
    /// Either host: the last pairing outcome, [text, at].
    static let pairResultKey = "share.pairResult"
    /// Extension: why sharing stopped, when it stopped on an error.
    static let errorKey = "share.error"

    enum Note: String {
        /// App -> extension: open a pairing window.
        case pairRequest = "pair-request"
        /// App -> extension: close it.
        case pairCancel = "pair-cancel"
        /// Extension -> app: sharing started or stopped, viewers or the pairing window changed.
        case state
    }

    private static var center: CFNotificationCenter { CFNotificationCenterGetDarwinNotifyCenter() }

    private static func cfName(_ n: Note) -> CFNotificationName {
        CFNotificationName("\(group).\(n.rawValue)" as CFString)
    }

    static func post(_ n: Note) {
        guard !group.isEmpty else { return }
        CFNotificationCenterPostNotification(center, cfName(n), nil, nil, true)
    }

    /// Handlers run on the main queue. One per note per process.
    private static var handlers: [String: () -> Void] = [:]
    private static let token = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    static func observe(_ n: Note, _ handler: @escaping () -> Void) {
        guard !group.isEmpty else { return }
        let name = "\(group).\(n.rawValue)"
        DispatchQueue.main.async { handlers[name] = handler }
        CFNotificationCenterAddObserver(center, token, { _, _, name, _, _ in
            guard let key = name?.rawValue as String? else { return }
            DispatchQueue.main.async { ShareLink.handlers[key]?() }
        }, name as CFString, nil, .deliverImmediately)
    }

    static func stopObserving() {
        CFNotificationCenterRemoveEveryObserver(center, token)
        DispatchQueue.main.async { handlers.removeAll() }
    }

    /// The extension is sharing now (it said so in the last 5 s).
    static var sharing: Bool {
        guard let t = defaults?.double(forKey: aliveKey), t > 0 else { return false }
        return Date().timeIntervalSince1970 - t < 5
    }
}

// MARK: - The host

/// A pairing window to show: the QR ticket (with its one-time secret), the address ticket
/// and PIN to type instead, and when it closes.
struct PairWindow {
    let qr: String
    let addr: String
    let pin: String
    let until: Date

    var dict: [String: Any] { ["qr": qr, "addr": addr, "pin": pin, "until": until.timeIntervalSince1970] }

    init(qr: String, addr: String, pin: String, until: Date) {
        self.qr = qr
        self.addr = addr
        self.pin = pin
        self.until = until
    }

    init?(_ d: [String: Any]?) {
        guard let d, let qr = d["qr"] as? String, let addr = d["addr"] as? String, let pin = d["pin"] as? String,
              let until = d["until"] as? Double else { return nil }
        self.init(qr: qr, addr: addr, pin: pin, until: Date(timeIntervalSince1970: until))
    }
}

/// A view-only host on TELECONS_BACKEND_APP. With an encoder it streams what the
/// extension submits; without one (the app, pairing while nothing is shared) it only
/// pairs, and any client that connects gets no picture.
final class ShareHost {
    /// Guards `host` for submit (ReplayKit's thread) against close (the main thread).
    private let lock = NSLock()
    private var host: OpaquePointer?
    /// Events, on the main queue.
    var onEvent: ((telecons_event) -> Void)?
    private let encoder: AnyObject?
    /// The poll thread runs while `run` is set, and signals `exited` when it stops, so
    /// `close` never frees the host under it.
    private final class Poll {
        var run = true
        let exited = DispatchSemaphore(value: 0)
    }
    private let poll = Poll()

    /// The stream's settings. ReplayKit sends at most about 30 pictures a second on most
    /// devices (60 on some), and only when the screen changes.
    static let fps: UInt32 = 30
    static let startBitrate: UInt64 = 8_000_000
    /// Clients watching at once (the library's multi-user host: one encode for all).
    static let maxViewers: UInt32 = 4

    typealias EncodeFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<telecons_encode_request>?, UnsafeMutablePointer<telecons_encoded>?) -> Int32

    /// What the host says about this device: its name (shown to devices that pair) and
    /// its screen in pixels, upright. Read on the main thread.
    struct Device {
        let name: String
        let pixels: CGSize

        static var current: Device { Device(name: UIDevice.current.name, pixels: UIScreen.main.nativeBounds.size) }
    }

    /// `encode`: the C callback, called with `encoder` as its context; nil for a host that
    /// only pairs. Binds and listens, so it can take a moment: any thread.
    init(stateDir: URL, device: Device, encoder: AnyObject?, encode: EncodeFn?) throws {
        self.encoder = encoder
        var cfg = telecons_host_config()
        cfg.struct_size = UInt32(MemoryLayout<telecons_host_config>.size)
        cfg.backend = UInt32(TELECONS_BACKEND_APP)
        cfg.flags = UInt32(TELECONS_HOST_RATE_CONTROL | TELECONS_HOST_LOSS_POLICY)
        if encoder == nil { cfg.flags |= UInt32(TELECONS_HOST_NO_AUDIO) }
        cfg.relay_mode = UInt32(TELECONS_RELAY_DEFAULT)
        cfg.max_clients = ShareHost.maxViewers
        cfg.fps = ShareHost.fps
        cfg.bitrate_bps = ShareHost.startBitrate
        // Until the first picture: the screen in pixels, upright.
        cfg.width = UInt32(device.pixels.width)
        cfg.height = UInt32(device.pixels.height)
        if let encoder, let encode {
            cfg.encode_ctx = Unmanaged.passUnretained(encoder).toOpaque()
            cfg.on_encode = encode
        } else {
            cfg.on_encode = { _, _, _ in Int32(TELECONS_ENCODE_DROPPED) }
        }
        // Pictures are retained CVPixelBuffers (ShareHost.submit).
        cfg.release_image = { _, image in
            if let image { Unmanaged<CVPixelBuffer>.fromOpaque(image).release() }
        }
        var h: OpaquePointer?
        let st = stateDir.path.withCString { path in
            device.name.withCString { name in
                cfg.state_dir = path
                cfg.name = name
                return telecons_host_create(&cfg, &h)
            }
        }
        guard st == TELECONS_OK, let h else { throw ShareError("Can't start the host: \(teleconsLastError())") }
        guard telecons_host_listen(h) == TELECONS_OK else {
            let why = teleconsLastError()
            telecons_host_destroy(h)
            throw ShareError("Can't listen: \(why)")
        }
        host = h
        let poll = self.poll
        Thread.detachNewThread { [weak self] in
            var ev = telecons_event()
            ev.struct_size = UInt32(MemoryLayout<telecons_event>.size)
            while poll.run {
                if telecons_host_poll_event(h, &ev, 250) == 1 {
                    let e = ev
                    DispatchQueue.main.async { self?.onEvent?(e) }
                }
            }
            poll.exited.signal()
        }
    }

    deinit { close() }

    /// Ends every session (clients are told) and frees the host. Blocks up to a poll
    /// interval (250 ms) for the event thread to stop.
    func close() {
        lock.lock()
        let h = host
        host = nil
        lock.unlock()
        guard let h else { return }
        poll.run = false
        poll.exited.wait()
        telecons_host_destroy(h)
    }

    /// `f` with the host, unless it is closed.
    private func with<R>(_ f: (OpaquePointer) -> R) -> R? {
        lock.lock()
        defer { lock.unlock() }
        return host.map(f)
    }

    /// Opens a pairing window for one device: QR ticket and PIN, 120 s.
    func pairBegin() -> Result<PairWindow, ShareError> {
        var pc = telecons_pair_config()
        pc.struct_size = UInt32(MemoryLayout<telecons_pair_config>.size)
        pc.seconds = 120
        pc.pairings = 1
        pc.method = UInt32(TELECONS_PAIR_QR_AND_PIN)
        var info = telecons_pair_info()
        info.struct_size = UInt32(MemoryLayout<telecons_pair_info>.size)
        guard let st = with({ telecons_host_pair_begin($0, &pc, &info) }) else { return .failure(ShareError("the host is closed")) }
        guard st == TELECONS_OK else { return .failure(ShareError(teleconsLastError())) }
        return .success(PairWindow(qr: cString(info.qr_ticket), addr: cString(info.addr_ticket),
                                   pin: cString(info.pin), until: Date().addingTimeInterval(TimeInterval(info.seconds))))
    }

    func pairEnd() {
        _ = with { telecons_host_pair_end($0) }
    }

    /// Hands a picture to the library, which releases it when done.
    func submit(_ pb: CVPixelBuffer) {
        var im = telecons_app_image()
        im.struct_size = UInt32(MemoryLayout<telecons_app_image>.size)
        im.width = UInt32(CVPixelBufferGetWidth(pb))
        im.height = UInt32(CVPixelBufferGetHeight(pb))
        let ref = Unmanaged.passRetained(pb)
        im.image = ref.toOpaque()
        if with({ telecons_host_submit_frame($0, &im) }) != TELECONS_OK {
            ref.release() // still ours when the call failed or the host is closed
        }
    }

    /// 48 kHz stereo float, interleaved.
    func submitAudio(_ pcm: UnsafePointer<Float>, frames: Int) {
        _ = with { telecons_host_submit_audio($0, pcm, frames) }
    }

    /// What a pairing event says, for the app's status line.
    static func describe(_ e: telecons_event) -> String? {
        let name = cString(e.peer_name)
        let who = name.isEmpty ? String(cString(e.peer_id).prefix(8)) : name
        switch Int32(e.type) {
        case TELECONS_EVENT_PAIRED: return "Paired with \(who). It can watch whenever this device shares its screen."
        case TELECONS_EVENT_PAIR_FAILED: return "Pairing failed (wrong PIN or expired ticket). Try again."
        case TELECONS_EVENT_REFUSED: return "Turned away \(who): it is not paired."
        default: return nil
        }
    }
}

/// The library's last error on this thread.
func teleconsLastError() -> String {
    var buf = [CChar](repeating: 0, count: 512)
    var len = 0
    telecons_last_error(&buf, buf.count, &len)
    return String(cString: buf)
}

/// A NUL-terminated C char array (imported as a tuple) as a String.
func cString<T>(_ field: T) -> String {
    withUnsafeBytes(of: field) { raw in String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self) }
}

struct ShareError: Error {
    let text: String
    init(_ text: String) { self.text = text }
}
