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
    private let hosts = SavedHostsView()

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The chord or Cmd-G may have changed it during the last session.
        gamepadMouse.isOn = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
        hosts.reload() // last connected times
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // Saved hosts: tap one to connect, the trash button forgets it. Pairing adds one.
        hosts.onConnect = { [weak self] h in self?.connect(ticket: h.ticket) }
        hosts.onForget = { [weak self] h in
            guard let self else { return }
            SavedHostsView.confirmForget(h, from: self, list: self.hosts, status: self.status)
        }
        hosts.reload()
        let addLabel = UILabel()
        addLabel.text = "Add a host: pair with its ticket, or connect with a new ticket"
        addLabel.font = .preferredFont(forTextStyle: .subheadline)
        addLabel.textColor = .secondaryLabel
        addLabel.numberOfLines = 0
        ticket.placeholder = "Ticket (TELECONS1:…)"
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
        let connectButton = UIButton(type: .system, primaryAction: UIAction(title: "Connect") { [weak self] _ in
            guard let self else { return }
            self.connect(ticket: self.ticket.text ?? "")
        })
        let buttons = UIStackView(arrangedSubviews: [pairButton, connectButton])
        buttons.distribution = .fillEqually
        // Gamepad controls mouse: the pad drives the host's pointer instead of reaching it as a
        // gamepad (D-pad Up + LB + RB held, or Cmd-G, switches during a session).
        gamepadMouse.isOn = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
        gamepadMouse.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.gamepadMouse.isOn, forKey: Telecons.gamepadMouseKey)
        }, for: .valueChanged)
        let gamepadLabel = UILabel()
        gamepadLabel.text = "Gamepad controls mouse"
        let gamepadRow = UIStackView(arrangedSubviews: [gamepadLabel, gamepadMouse])
        gamepadRow.spacing = 12
        let stack = UIStackView(arrangedSubviews: [hosts, addLabel, ticket, pin, gamepadRow, buttons, status])
        stack.axis = .vertical
        stack.spacing = 12
        stack.setCustomSpacing(28, after: hosts)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // In a scroll view: a long host list, or the keyboard, can need more than the screen.
        let scroll = UIScrollView()
        scroll.keyboardDismissMode = .interactive
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        let content = scroll.contentLayoutGuide, frame = scroll.frameLayoutGuide
        // As tall as the screen while it fits (centred in it), taller and scrolling once not.
        let fit = content.heightAnchor.constraint(equalTo: frame.heightAnchor)
        fit.priority = .defaultLow
        let full = stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor)
        full.priority = .defaultHigh // full width up to 520 points, centred beyond that
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -24),
            content.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
            fit,
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            full,
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.leadingAnchor),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
        ])
    }

    private func pair() {
        let t = ticket.text ?? "", p = pin.text.flatMap { $0.isEmpty ? nil : $0 }
        run("Pairing…") { Telecons.shared.pair(ticket: t, pin: p) } done: { [weak self] in
            guard let self else { return }
            // It is in the saved hosts now: the fields are free for the next one.
            self.ticket.text = nil
            self.pin.text = nil
            self.hosts.reload()
            let name = Telecons.hostID(ticket: t).flatMap { id in Telecons.shared.pairedHosts().first { $0.id == id } }?.title
            self.status.text = "Paired with \(name ?? "the host"). Tap it under Saved hosts to connect."
        }
    }

    /// `switching`: the host's name, when the gamepad's chord switched to it from a stream.
    private func connect(ticket t: String, switching: String? = nil) {
        let stream = StreamViewController()
        stream.loadViewIfNeeded() // the layer must exist before the first frame
        stream.ticket = t
        stream.onSwitchHost = { [weak self] h in self?.connect(ticket: h.ticket, switching: h.title) }
        run(switching.map { "Switching to \($0)…" } ?? "Connecting…") { Telecons.shared.connect(ticket: t) } done: { [weak self] in
            Telecons.shared.noteConnected(ticket: t)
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
    /// The ticket this stream connected with, and what to do with the next saved host after
    /// D-pad Down + LB + RB (connect to it, from the connect screen).
    var ticket = ""
    var onSwitchHost: ((SavedHost) -> Void)?
    private lazy var switchChord = PadChord(Gamepads.switchHostChord) { [weak self] in self?.switchHost() }
    private let mouseChord = PadChord(Gamepads.mouseModeChord) { Telecons.shared.gamepadMouse.toggle() }
    /// The gamepad mode the stream last showed: its icon appears only when this changes.
    private var mouseMode = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
    private let modeIcon = ModeIcon(size: 72)
    /// The on-screen gamepad, while the keyboard's menu has it on.
    private var gamepad: VirtualGamepadView?

    override func loadView() { view = StreamView() }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var prefersPointerLocked: Bool { pointerLocked }

    override func viewDidLoad() {
        super.viewDidLoad()
        modalPresentationStyle = .fullScreen
        Telecons.shared.video.layer = streamView.displayLayer
        Telecons.shared.video.badgeView = streamView
        Telecons.shared.onEvent = { [weak self] ev in self?.handle(ev) }

        // Three-finger tap: the on-screen keyboard, with the control menu on its bar.
        // Three-finger long press: leave.
        let kb = UITapGestureRecognizer(target: streamView, action: #selector(StreamView.toggleKeyboard))
        kb.numberOfTouchesRequired = 3
        kb.delegate = streamView // not touches on the on-screen gamepad
        view.addGestureRecognizer(kb)
        let quit = UILongPressGestureRecognizer(target: self, action: #selector(leave))
        quit.numberOfTouchesRequired = 3
        quit.delegate = streamView
        view.addGestureRecognizer(quit)
        streamView.menuItems = { [weak self] in self?.menuItems() ?? [] }
        // Cmd-Esc: pointer lock on or off (relative mouse for games).
        addKeyCommand(UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: .command, action: #selector(togglePointerLock)))
        // Cmd-G (StreamView.key), or D-pad Up + LB + RB held on the pad for a second: the
        // gamepad drives the mouse, or is a gamepad (an icon shows which, for a moment).
        // Backgrounding suspends the sockets. The session redials on its own for up to 60 s
        // (spec/c-abi-v1.md, "Reconnect"); after that SESSION_ENDED brings us back here.
        Gamepads.shared.start()
        // D-pad Down + LB + RB held for a second: the next saved host. D-pad Up + LB + RB:
        // the gamepad mode.
        Gamepads.shared.onButtons = { [weak self] b in
            self?.switchChord.update(b)
            self?.mouseChord.update(b)
        }

        stats.attach(to: view)
        addKeyCommand(UIKeyCommand(input: "i", modifierFlags: .command, action: #selector(toggleStats)))
        let stats = UITapGestureRecognizer(target: self, action: #selector(toggleStats))
        stats.numberOfTouchesRequired = 4
        stats.delegate = streamView
        view.addGestureRecognizer(stats)
    }

    // MARK: Control menu

    /// The menu on the on-screen keyboard (the bar's first button, or the full keyboard's
    /// bottom-left key), built each time it opens so the checkmarks are current.
    private func menuItems() -> [UIMenuElement] {
        let full = streamView.fullKeyboard
        let mouse = Telecons.shared.gamepadMouse
        let items: [UIMenuElement] = [
            UIAction(title: "Full keyboard", subtitle: "Function keys, modifiers and arrows",
                     image: UIImage(systemName: "keyboard"), state: full ? .on : .off) { [weak self] _ in
                self?.streamView.setFullKeyboard(!full)
            },
            // The same switch as D-pad Up + LB + RB and Cmd-G: GAMEPAD_MODE follows, and the
            // mode icon with it.
            UIAction(title: "Gamepad controls mouse", image: UIImage(systemName: "computermouse"),
                     state: mouse ? .on : .off) { _ in
                Telecons.shared.gamepadMouse = !mouse
            },
            UIAction(title: "On-screen gamepad", image: UIImage(systemName: "gamecontroller"),
                     state: gamepad != nil ? .on : .off) { [weak self] _ in
                self?.toggleGamepad()
            },
        ]
        let disconnect = UIAction(title: "Disconnect", image: UIImage(systemName: "xmark.circle"),
                                  attributes: .destructive) { [weak self] _ in self?.leave() }
        return items + [UIMenu(options: .displayInline, children: [disconnect])]
    }

    /// Shows the on-screen gamepad over the stream (and puts the keyboard away, which would
    /// cover it), or takes it away. It is the next pad after the physical ones, so it adds
    /// to them rather than fighting one over the same index.
    private func toggleGamepad() {
        if let g = gamepad {
            g.detach()
            g.removeFromSuperview()
            gamepad = nil
            streamView.overlay = nil
            return
        }
        let physical = GCController.controllers().compactMap(\.extendedGamepad).count
        let g = VirtualGamepadView(index: UInt32(min(physical, 3)))
        g.frame = view.bounds
        g.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(g, at: 0) // under the stats overlay and the notices
        // Over the video: AVSampleBufferDisplayLayer draws the picture in a sublayer of its
        // own, added once video starts, so a subview's layer at the same zPosition ends up
        // under the picture (only the parts over the letterbox bars showed). Under the
        // host's pointer (zPosition 1), which should show over the pad.
        g.layer.zPosition = 0.5
        gamepad = g
        streamView.overlay = g
        streamView.hideKeyboard()
    }

    private var cursorLink: CADisplayLink?

    // Stats overlay (Cmd-I, or a four-finger tap): video and audio, once a second.
    private let stats = StatsOverlay(fontSize: 12)
    @objc private func toggleStats() { stats.toggle() }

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
            if mouse != mouseMode { modeIcon.show(mouse: mouse, in: view) }
            mouseMode = mouse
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

    /// D-pad Down + LB + RB held for a second: leave, and the connect screen connects to the
    /// next saved host.
    private func switchHost() {
        guard let next = Telecons.shared.nextHost(after: ticket) else {
            return Notice.show("No other saved host to switch to", in: view, fontSize: 15)
        }
        let go = onSwitchHost
        endStream { go?(next) }
    }

    @objc private func leave() { endStream(then: nil) }

    /// `then` runs once the stream screen is gone.
    private func endStream(then: (() -> Void)?) {
        guard presentingViewController != nil, !isBeingDismissed else { return }
        switchChord.cancel()
        mouseChord.cancel()
        Gamepads.shared.onButtons = nil
        gamepad?.detach()
        gamepad?.removeFromSuperview()
        gamepad = nil
        streamView.overlay = nil
        stats.stop()
        cursorLink?.invalidate()
        cursorLink = nil
        Gamepads.shared.stop()
        Telecons.shared.disconnect()
        Telecons.shared.video.layer = nil
        Telecons.shared.video.badgeView = nil
        dismiss(animated: true, completion: then)
    }
}

/// The video (VideoView), and every input that lands on it.
final class StreamView: VideoView, UIKeyInput, UIGestureRecognizerDelegate {
    private var softKeyboard = false {
        didSet { if !softKeyboard { releaseLocked() } } // no key left held down on the host
    }
    /// The full keyboard (FullKeyboardView) in place of the system one.
    private(set) var fullKeyboard = false
    /// The control menu's items (StreamViewController), asked for each time it opens.
    var menuItems: (() -> [UIMenuElement])?
    /// The on-screen gamepad, when shown: touches on it are its own, not the stream's
    /// gestures (two thumbs on two sticks are not a two-finger scroll).
    weak var overlay: UIView?
    private lazy var fling = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
    private var held: UInt32 = 0 // the button a touch is holding down (0: none)

    override init() {
        super.init()
        isMultipleTouchEnabled = true

        // Pointer (trackpad or mouse) hover: absolute moves.
        let pointer = UIHoverGestureRecognizer(target: self, action: #selector(hover(_:)))
        addGestureRecognizer(pointer)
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
        for g in [pointer, fling, wheel, right] { g.delegate = self }
    }

    func gestureRecognizer(_: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let o = overlay, let v = touch.view else { return true }
        return !v.isDescendant(of: o)
    }

    /// Touches on the stream itself, not on the on-screen gamepad.
    private func streamTouches(_ event: UIEvent?) -> Int {
        event?.allTouches?.filter { $0.view === self }.count ?? 0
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
        guard let t = touches.first, streamTouches(event) == 1, held == 0 else { return releaseHeld() }
        Telecons.shared.send(absolute(t.location(in: self)))
        let secondary = t.type == .indirectPointer && event?.buttonMask.contains(.secondary) == true
        held = secondary ? 2 : 1
        sendButton(held, true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, streamTouches(event) == 1 else { return releaseHeld() }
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

    private var escapeHeld = false // Cmd-. sent an Escape down: its "." up lets go of it

    private func key(_ p: UIPress, down: Bool) -> Bool {
        guard let k = p.key else { return false }
        // Cmd-G: switch the gamepad mode here. This view takes every key press before
        // UIKit's key commands, so the view controller's UIKeyCommand never saw it.
        if k.keyCode == .keyboardG && k.modifierFlags.contains(.command) {
            if down { Telecons.shared.gamepadMouse.toggle() }
            return true
        }
        // Cmd-. is Escape, as in Mac dialogs: iPad keyboards (the Magic Keyboard among them)
        // have no Esc key. The host sees Cmd let go first, so it gets a plain Escape, and
        // Cmd pressed again after if it is still held.
        if k.keyCode == .keyboardPeriod && (escapeHeld || k.modifierFlags.contains(.command)) {
            if down {
                escapeHeld = true
                sendKey(0xE3, false)
                sendKey(0xE7, false)
                sendKey(0x29, true)
            } else {
                escapeHeld = false
                sendKey(0x29, false)
                if k.modifierFlags.contains(.command) { sendKey(0xE3, true) }
            }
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

    func hideKeyboard() {
        guard softKeyboard else { return }
        softKeyboard = false
        reloadInputViews()
    }

    /// The menu's "Full keyboard": the full keyboard, or the system one again.
    func setFullKeyboard(_ on: Bool) {
        fullKeyboard = on
        softKeyboard = true
        reloadInputViews()
    }

    override var inputView: UIView? {
        guard softKeyboard else { return UIView() } // empty view: no keyboard
        return fullKeyboard ? fullKeys : nil // nil: the system keyboard
    }

    // Above the system keyboard: the menu, then the keys it lacks (Esc, Tab, arrows) and
    // modifiers. The full keyboard has all of those, the menu on its bottom-left key.
    override var inputAccessoryView: UIView? { softKeyboard && !fullKeyboard ? keyBar : nil }

    private var fullKeysView: FullKeyboardView?
    private var fullKeys: FullKeyboardView {
        if let v = fullKeysView { return v }
        let v = FullKeyboardView(owner: self, menuButton: makeMenuButton())
        fullKeysView = v
        updateModifierButtons()
        return v
    }

    /// The control menu's button: disconnect, full keyboard, gamepad mouse, on-screen
    /// gamepad (StreamViewController.menuItems).
    private func makeMenuButton() -> UIButton {
        var cfg = UIButton.Configuration.gray()
        cfg.image = UIImage(systemName: "ellipsis.circle")
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2)
        let b = UIButton(configuration: cfg)
        b.accessibilityLabel = "Controls"
        b.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.menuItems?() ?? []) }])
        b.showsMenuAsPrimaryAction = true
        b.preferredMenuElementOrder = .fixed
        return b
    }

    // MARK: Extra keys

    /// Modifiers (HID usages) latched on the key bar or the full keyboard: held down for the
    /// next key, from either or the system keyboard, then let go.
    private var latched: Set<UInt32> = []
    /// Modifiers locked down by a double tap: held on the host until tapped again, so keys
    /// can be pressed under them (Cmd locked, then Tab, Tab: the host's app switcher, which
    /// iPadOS keeps for itself from a hardware keyboard).
    private var locked: Set<UInt32> = []
    /// The last modifier tap that latched one, for telling a double tap.
    private var lastLatch: (usage: UInt32, at: TimeInterval)?
    private var barModifierButtons: [(UInt32, UIButton)] = []

    static func isModifier(_ usage: UInt32) -> Bool { (0xE0 ... 0xE7).contains(usage) }

    /// A key's look: gray, filled while its modifier is latched, orange while locked.
    static func keyStyle(_ title: String?, latched: Bool, locked: Bool = false) -> UIButton.Configuration {
        var cfg = latched || locked ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
        if locked { cfg.baseBackgroundColor = .systemOrange }
        cfg.title = title
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2)
        cfg.titleLineBreakMode = .byClipping
        return cfg
    }

    private lazy var keyBar: UIView = {
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 0, height: 48), inputViewStyle: .keyboard)
        // (title, HID usage)
        let keys: [(String, UInt32)] = [
            ("esc", 0x29), ("tab", 0x2B),
            ("ctrl", 0xE0), ("alt", 0xE2), ("⌘", 0xE3), ("⇧", 0xE1),
            ("←", 0x50), ("↑", 0x52), ("↓", 0x51), ("→", 0x4F),
        ]
        let row = UIStackView()
        row.distribution = .fillEqually
        row.spacing = 6
        row.addArrangedSubview(makeMenuButton())
        for (title, usage) in keys {
            let modifier = Self.isModifier(usage)
            let b = UIButton(configuration: Self.keyStyle(title, latched: false), primaryAction: UIAction { [weak self] _ in
                if modifier { self?.toggleModifier(usage) } else { self?.tapKey(usage) }
            })
            if modifier { self.barModifierButtons.append((usage, b)) }
            row.addArrangedSubview(b)
        }
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: bar.layoutMarginsGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: bar.layoutMarginsGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
        ])
        return bar
    }()

    /// A tap on a modifier: latch it for the next key, or unlatch it. A second tap soon
    /// after the one that latched it locks it down instead, until it is tapped again.
    func toggleModifier(_ usage: UInt32) {
        let now = ProcessInfo.processInfo.systemUptime
        if locked.contains(usage) {
            locked.remove(usage)
            sendKey(usage, false)
        } else if latched.contains(usage), let last = lastLatch, last.usage == usage, now - last.at < 0.4 {
            latched.remove(usage)
            locked.insert(usage)
            sendKey(usage, true)
        } else if latched.contains(usage) {
            latched.remove(usage)
        } else {
            latched.insert(usage)
            lastLatch = (usage, now)
        }
        updateModifierButtons()
    }

    /// Let go of the locked modifiers on the host.
    func releaseLocked() {
        guard !locked.isEmpty else { return }
        for m in locked { sendKey(m, false) }
        locked.removeAll()
        updateModifierButtons()
    }

    private func updateModifierButtons() {
        for (usage, b) in barModifierButtons + (fullKeysView?.modifierButtons ?? []) {
            b.configuration = Self.keyStyle(b.configuration?.title, latched: latched.contains(usage), locked: locked.contains(usage))
        }
    }

    /// The full keyboard's keys go down and up with the touch: the latched modifiers go down
    /// with the key and up with it, and the latch is cleared.
    private var heldWith: [UInt32: Set<UInt32>] = [:]

    func keyDown(_ usage: UInt32) {
        if let mods = heldWith[usage] { // a second touch on a held key: let it go first
            sendKey(usage, false)
            for m in mods { sendKey(m, false) }
        }
        let mods = latched
        heldWith[usage] = mods
        for m in mods { sendKey(m, true) }
        sendKey(usage, true)
        if !latched.isEmpty {
            latched.removeAll()
            updateModifierButtons()
        }
    }

    func keyUp(_ usage: UInt32) {
        guard let mods = heldWith.removeValue(forKey: usage) else { return }
        sendKey(usage, false)
        for m in mods { sendKey(m, false) }
    }

    /// One key press and release, with the latched modifiers (and Shift when `shift`)
    /// held around it; the latch is cleared after.
    private func tapKey(_ usage: UInt32, shift: Bool = false) {
        var mods = latched
        if shift { mods.insert(0xE1) }
        for m in mods { sendKey(m, true) }
        sendKey(usage, true)
        sendKey(usage, false)
        for m in mods { sendKey(m, false) }
        if !latched.isEmpty {
            latched.removeAll()
            updateModifierButtons()
        }
    }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var keyboardType: UIKeyboardType { get { .asciiCapable } set {} }

    func insertText(_ text: String) {
        for ch in text {
            guard let (usage, shift) = Self.usUsage(ch) else { continue }
            tapKey(usage, shift: shift)
        }
    }

    func deleteBackward() { tapKey(0x2A) }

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
