// TeleconsClient.swift: the telecons client for iPhone and iPad.
//
// TeleconsShared.swift has the library wrapper, video, audio and gamepads; this file is
// the iOS screens and input: touch, the iPad pointer, the keyboard (hardware and on
// screen) and the locked pointer, turned into telecons_input events.
//
// Build: `make sim` in ios/ (ios/README.md). No Xcode project: swiftc with telecons.h
// as the bridging header, linked against libtelecons.a and libiroh_shim.a for iOS.
//
// Not here yet: AV1 (VideoToolbox needs an av1C
// from the sequence header), 10-bit/HDR, the tile layer, QR scanning, Keychain keys.

import AVFoundation
import GameController
import UIKit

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

/// The video (VideoView), and every input that lands on it.
final class StreamView: VideoView, UIKeyInput {
    private var softKeyboard = false
    private lazy var fling = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
    private var held: UInt32 = 0 // the button a touch is holding down (0: none)

    override init() {
        super.init()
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

    // One finger, or a pointer click (UIApplicationSupportsIndirectInputEvents): the
    // pointer goes there and the button follows the touch. The secondary pointer button
    // is the right button.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopMomentum() // a touch stops a fling, as it does in a scroll view
        guard let t = touches.first, event?.allTouches?.count == 1, held == 0 else { return releaseHeld() }
        Telecons.shared.send(absolute(t.location(in: self)))
        let secondary = t.type == .indirectPointer && event?.buttonMask.contains(.secondary) == true
        held = secondary ? 2 : 1
        sendButton(held, true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, event?.allTouches?.count == 1 else { return releaseHeld() }
        Telecons.shared.send(absolute(t.location(in: self)))
    }

    override func touchesEnded(_: Set<UITouch>, with _: UIEvent?) { releaseHeld() }
    override func touchesCancelled(_: Set<UITouch>, with _: UIEvent?) { releaseHeld() }

    private func releaseHeld() {
        if held != 0 { sendButton(held, false) }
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
        sendButton(2, true)
        sendButton(2, false)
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
