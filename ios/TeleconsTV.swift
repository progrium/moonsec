// TeleconsTV.swift: the telecons client for Apple TV.
//
// TeleconsShared.swift has the library wrapper, video, audio and gamepads; this file is
// the tvOS screens and input. On a TV there is no touch screen and no pointer: input is
// the Siri Remote, gamepads and (sometimes) a Bluetooth keyboard.
//
// - Gamepads go through Gamepads (shared), as on iOS. "Gamepad controls mouse" is on by
//   default here, since a TV is usually streaming a desktop: the left stick moves the
//   host's pointer, A / B / X click, the right stick scrolls (the library's mouse mode).
//   Holding Start + Back switches modes as on iOS. Holding LB + RB + Start for a second
//   leaves the stream, and holding D-pad Down + LB + RB for a second switches to the next
//   saved host, as on iOS.
// - The Siri Remote is a trackpad: swipe on the touch surface to move the pointer, click
//   it to click (hold the click to drag), Play/Pause is a right click, and swiping while
//   Play/Pause is held scrolls. Holding Play/Pause for a second without swiping shows or
//   hides the stats overlay. Back (Menu) is Escape; holding it for a second leaves.
// - Keyboards come through GCKeyboard: GCKeyCode is a USB HID usage, as UIKey.keyCode
//   is on iOS. Cmd-G switches the gamepad mode.
//
// The stream screen is a GCEventViewController with controllerUserInteractionEnabled off,
// so the remote's and the pads' presses (Menu above all, which would otherwise dismiss
// the screen or quit the app) reach GameController and the host, not UIKit.
//
// Build: `make tvsim` in ios/ (ios/README.md).

import AVFoundation
import GameController
import UIKit

// MARK: - App

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ app: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // On a TV the pad usually drives a desktop: mouse mode unless turned off.
        UserDefaults.standard.register(defaults: [Telecons.gamepadMouseKey: true])
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = ConnectViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

// MARK: - Connect screen

/// Saved hosts (select one to connect), then ticket, PIN, the gamepad mode and Pair /
/// Connect for adding one, navigated with the focus engine (the
/// remote, or a gamepad: GCSupportsControllerUserInteraction). The text fields open the
/// TV's full-screen keyboard, which an iPhone nearby can also type into.
final class ConnectViewController: UIViewController {
    private let ticket = UITextField()
    private let pin = UITextField()
    private let status = UILabel()
    private var gamepadMouseButton: UIButton!
    private var connectButton: UIButton!
    private let hosts = SavedHostsView()

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The chord or Cmd-G may have changed it during the last session.
        updateGamepadMouseTitle()
        hosts.reload() // last connected times
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        // Saved hosts: select one to connect, its trash button forgets it. Pairing adds one.
        hosts.onConnect = { [weak self] h in self?.connect(ticket: h.ticket) }
        hosts.onForget = { [weak self] h in
            guard let self else { return }
            SavedHostsView.confirmForget(h, from: self, list: self.hosts, status: self.status)
        }
        hosts.spacing = 20
        hosts.reload()
        let addLabel = UILabel()
        addLabel.text = "Add a host: pair with its ticket, or connect with a new ticket"
        addLabel.textColor = .secondaryLabel
        ticket.placeholder = "Ticket (TELECONS1:…)"
        pin.placeholder = "PIN (only with an address ticket)"
        pin.keyboardType = .numberPad
        for f in [ticket, pin] {
            f.autocapitalizationType = .none
            f.autocorrectionType = .no
        }
        status.numberOfLines = 0
        status.textColor = .secondaryLabel
        status.textAlignment = .center
        // tvOS has no UISwitch: a button that flips the setting and says where it is.
        gamepadMouseButton = UIButton(type: .system, primaryAction: UIAction { [weak self] _ in
            let d = UserDefaults.standard
            d.set(!d.bool(forKey: Telecons.gamepadMouseKey), forKey: Telecons.gamepadMouseKey)
            self?.updateGamepadMouseTitle()
        })
        updateGamepadMouseTitle()
        let pairButton = UIButton(type: .system, primaryAction: UIAction(title: "Pair") { [weak self] _ in self?.pair() })
        connectButton = UIButton(type: .system, primaryAction: UIAction(title: "Connect") { [weak self] _ in
            guard let self else { return }
            self.connect(ticket: self.ticket.text ?? "")
        })
        let buttons = UIStackView(arrangedSubviews: [pairButton, connectButton])
        buttons.distribution = .fillEqually
        buttons.spacing = 40
        let help = UILabel()
        help.numberOfLines = 0
        help.textColor = .secondaryLabel
        help.font = .preferredFont(forTextStyle: .footnote)
        help.text = "Siri Remote: swipe to move the pointer, click to click, Play/Pause to right click "
            + "(hold it and swipe to scroll, hold it still for stats), Back for Escape. "
            + "Hold Back, or LB + RB + Start on a gamepad, to leave. "
            + "Hold D-pad Down + LB + RB on a gamepad to switch to the next saved host."
        let stack = UIStackView(arrangedSubviews: [hosts, addLabel, ticket, pin, gamepadMouseButton, buttons, status, help])
        stack.axis = .vertical
        stack.spacing = 30
        stack.setCustomSpacing(60, after: hosts)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // In a scroll view, so the focus engine scrolls a host list taller than the screen.
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        let content = scroll.contentLayoutGuide, frame = scroll.frameLayoutGuide
        // As tall as the screen while it fits (centred in it), taller and scrolling once not.
        let fit = content.heightAnchor.constraint(equalTo: frame.heightAnchor)
        fit.priority = .defaultLow
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: 60),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -60),
            content.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
            fit,
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.widthAnchor.constraint(equalToConstant: 1000),
        ])
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        // Straight to the most recently used host when there is one.
        if let b = hosts.firstButton { return [b] }
        return [ticket]
    }

    private func updateGamepadMouseTitle() {
        let on = UserDefaults.standard.bool(forKey: Telecons.gamepadMouseKey)
        gamepadMouseButton?.setTitle("Gamepad controls mouse: \(on ? "On" : "Off")", for: .normal)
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
            self.status.text = "Paired with \(name ?? "the host"). Select it under Saved hosts to connect."
            self.setNeedsFocusUpdate()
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

final class StreamViewController: GCEventViewController {
    private var videoView: VideoView { view as! VideoView }
    private let remote = SiriRemote()
    private let keyboard = Keyboard()
    private let mouseBadge = UILabel()
    private var cursorLink: CADisplayLink?
    private var leaveTimer: Timer?
    /// The ticket this stream connected with, and what to do with the next saved host after
    /// D-pad Down + LB + RB (connect to it, from the connect screen).
    var ticket = ""
    var onSwitchHost: ((SavedHost) -> Void)?
    private lazy var switchChord = PadChord(Gamepads.switchHostChord) { [weak self] in self?.switchHost() }
    // Stats overlay: LB + RB + Back on a pad shows or hides it.
    private let stats = StatsOverlay(fontSize: 24)
    private var statsChordHeld = false

    override func loadView() { view = VideoView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        modalPresentationStyle = .fullScreen
        // Every controller press goes to GameController (and the host), none to UIKit:
        // Menu no longer dismisses this screen. Leaving is the remote's long Back, or the
        // pad's LB + RB + Start.
        controllerUserInteractionEnabled = false
        videoView.cursorScale = 2 // seen from across the room
        Telecons.shared.video.layer = videoView.displayLayer
        Telecons.shared.onEvent = { [weak self] ev in self?.handle(ev) }

        remote.streamSize = { [weak self] in self?.videoView.streamSize ?? CGSize(width: 16, height: 9) }
        remote.onLeave = { [weak self] in self?.leave() }
        remote.onStats = { [weak self] in self?.stats.toggle() }
        Gamepads.shared.onButtons = { [weak self] b in self?.gamepadButtons(b) }

        mouseBadge.text = "  Gamepad mouse: hold Start + Back to switch  "
        mouseBadge.font = .preferredFont(forTextStyle: .footnote)
        mouseBadge.textColor = .white
        mouseBadge.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        mouseBadge.layer.cornerRadius = 12
        mouseBadge.clipsToBounds = true
        mouseBadge.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mouseBadge)
        NSLayoutConstraint.activate([
            mouseBadge.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            mouseBadge.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            mouseBadge.heightAnchor.constraint(equalToConstant: 48),
        ])
        mouseBadge.isHidden = !Telecons.shared.gamepadMouse
        stats.attach(to: view)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Gamepads.shared.start()
        remote.start()
        keyboard.start()
        // The host's pointer, drawn here: the video from a Mac has no cursor in it.
        cursorLink = CADisplayLink(target: self, selector: #selector(updateCursor))
        cursorLink?.add(to: .main, forMode: .common)
    }

    /// Shown while the remote or a gamepad (in mouse mode) moves the pointer, fading out
    /// after 1.5 s without either.
    @objc private func updateCursor() {
        guard case let (at, padIdle)? = Telecons.shared.pointer() else {
            return videoView.showCursor(at: nil, alpha: 0)
        }
        let idle = min(Telecons.shared.gamepadMouse ? padIdle : UInt32.max, remote.idleMs)
        guard idle != UInt32.max else { return videoView.showCursor(at: nil, alpha: 0) }
        let alpha = idle < 1500 ? 1 : max(0, 1 - CGFloat(idle - 1500) / 500)
        videoView.showCursor(at: alpha > 0 ? at : nil, alpha: alpha)
    }

    private func handle(_ ev: telecons_event) {
        switch Int32(ev.type) {
        case TELECONS_EVENT_SESSION_STARTED, TELECONS_EVENT_FORMAT_CHANGED:
            videoView.streamSize = CGSize(width: Int(ev.width), height: Int(ev.height))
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

    /// LB + RB + Start held for a second: leave. (Start + Back is the library's mode chord,
    /// so this one leaves Back out.)
    private func gamepadButtons(_ b: UInt32) {
        // LB + RB + Back: the stats overlay, once per press of the chord.
        let statsChord = Gamepads.lbButton | Gamepads.rbButton | Gamepads.backButton
        let held = b & statsChord == statsChord
        if held && !statsChordHeld { stats.toggle() }
        statsChordHeld = held
        let chord = Gamepads.lbButton | Gamepads.rbButton | Gamepads.startButton
        if b & chord == chord {
            if leaveTimer == nil {
                leaveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in self?.leave() }
            }
        } else {
            leaveTimer?.invalidate()
            leaveTimer = nil
        }
        switchChord.update(b)
    }

    /// D-pad Down + LB + RB held for a second: leave, and the connect screen connects to the
    /// next saved host.
    private func switchHost() {
        guard let next = Telecons.shared.nextHost(after: ticket) else {
            return Notice.show("No other saved host to switch to", in: view, fontSize: 28)
        }
        let go = onSwitchHost
        leave { go?(next) }
    }

    /// `then` runs once the stream screen is gone.
    private func leave(then: (() -> Void)? = nil) {
        guard presentingViewController != nil, !isBeingDismissed else { return }
        leaveTimer?.invalidate()
        leaveTimer = nil
        switchChord.cancel()
        stats.stop()
        cursorLink?.invalidate()
        cursorLink = nil
        remote.stop()
        keyboard.stop()
        Gamepads.shared.onButtons = nil
        Gamepads.shared.stop()
        Telecons.shared.disconnect()
        Telecons.shared.video.layer = nil
        dismiss(animated: true, completion: then)
    }
}

// MARK: - Siri Remote: a trackpad for the host's pointer

/// The Siri Remote (GCMicroGamepad): its touch surface moves the host's pointer like a
/// trackpad, as absolute positions (TELECONS_INPUT_MOVE_ABS) from wherever the pointer
/// is, so telecons_session_pointer follows it and the cursor overlay draws it.
final class SiriRemote {
    var streamSize: () -> CGSize = { CGSize(width: 16, height: 9) }
    var onLeave: (() -> Void)?
    /// Play/Pause held a second without swiping: show or hide the stats overlay.
    var onStats: (() -> Void)?
    private var playTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var lastTouch: CGPoint? // the finger on the touch surface, -1...1 (nil: lifted)
    private var playHeld = false, scrolled = false
    private var scrollRest = CGPoint.zero
    private var backDown: Date?
    private var backTimer: Timer?
    private var clickHeld = false
    private var playDown = false, menuDown = false
    private var lastMove: Date?

    /// Milliseconds since the remote last moved the pointer or clicked (UInt32.max: never).
    var idleMs: UInt32 {
        guard let t = lastMove else { return UInt32.max }
        return UInt32(min(Double(UInt32.max - 1), max(0, -t.timeIntervalSinceNow * 1000)))
    }

    func start() {
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.attach() },
        ]
        attach()
    }

    func stop() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        for c in GCController.controllers() where c.extendedGamepad == nil {
            c.microGamepad?.valueChangedHandler = nil
            c.physicalInputProfile.valueDidChangeHandler = nil
        }
        backTimer?.invalidate()
        backTimer = nil
        playTimer?.invalidate()
        playTimer = nil
        if clickHeld { sendButton(1, false) }
        clickHeld = false
        playDown = false
        playHeld = false
        menuDown = false
    }

    private func attach() {
        // Gamepads also have a micro gamepad profile: only take controllers with nothing more.
        for c in GCController.controllers() where c.extendedGamepad == nil {
            guard let m = c.microGamepad else { continue }
            m.reportsAbsoluteDpadValues = true // where the finger is, not a virtual stick
            m.allowsRotation = false
            m.valueChangedHandler = { [weak self, weak c] m, element in
                if element === m.dpad {
                    self?.touch(CGPoint(x: CGFloat(m.dpad.xAxis.value), y: CGFloat(m.dpad.yAxis.value)))
                }
                if let c { self?.syncButtons(c) }
            }
            // The click doesn't always come through the micro profile's handler as buttonA:
            // the second generation remote's clickpad reports it as its own "Button Center"
            // element, which only the physical profile announces. Watch every element there
            // and read the buttons' state, rather than matching which one changed.
            c.physicalInputProfile.valueDidChangeHandler = { [weak self, weak c] _, _ in
                if let c { self?.syncButtons(c) }
            }
        }
    }

    /// Whether the touch surface (or the clickpad's centre) is clicked.
    private func clickPressed(_ c: GCController) -> Bool {
        if c.microGamepad?.buttonA.isPressed == true { return true }
        let buttons = c.physicalInputProfile.buttons
        return buttons["Button Center"]?.isPressed == true || buttons[GCInputButtonA]?.isPressed == true
    }

    /// Bring the host's buttons in line with the remote's: called on every change, so a
    /// press seen twice (by both handlers) goes out once.
    private func syncButtons(_ c: GCController) {
        guard let m = c.microGamepad else { return }
        let click = clickPressed(c)
        if click != clickHeld {
            // Clicking the touch surface: the left button, held as long as the click.
            clickHeld = click
            placePointer()
            sendButton(1, clickHeld)
        }
        let play = m.buttonX.isPressed
        if play != playDown {
            playDown = play
            // Play/Pause: a right click on release, unless the finger scrolled meanwhile or
            // it was held a second (the stats overlay).
            if play {
                playHeld = true
                scrolled = false
                scrollRest = .zero
                playTimer?.invalidate()
                playTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                    guard let self, self.playHeld, !self.scrolled else { return }
                    self.scrolled = true // no right click on release
                    self.onStats?()
                }
            } else if playHeld {
                playHeld = false
                playTimer?.invalidate()
                playTimer = nil
                if !scrolled {
                    placePointer()
                    sendButton(2, true)
                    sendButton(2, false)
                }
            }
        }
        let menu = m.buttonMenu.isPressed
        if menu != menuDown {
            menuDown = menu
            back(menu)
        }
    }

    /// Back (Menu): Escape on a short press, leave the stream after a second.
    private func back(_ down: Bool) {
        if down {
            backDown = Date()
            backTimer?.invalidate()
            backTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                self?.backDown = nil
                self?.onLeave?()
            }
        } else {
            backTimer?.invalidate()
            backTimer = nil
            guard backDown != nil else { return }
            backDown = nil
            sendKey(0x29, true) // Escape
            sendKey(0x29, false)
        }
    }

    /// The finger at `p` (-1...1, up positive). (0, 0) is a lifted finger.
    private func touch(_ p: CGPoint) {
        guard p != .zero else { lastTouch = nil; return }
        defer { lastTouch = p }
        guard let last = lastTouch else { return }
        let d = CGPoint(x: p.x - last.x, y: -(p.y - last.y)) // screen: down positive
        if playHeld {
            // Scroll: a full swipe is ten notches, the same way round as the iOS client's
            // two-finger drag (dragging down scrolls up).
            scrolled = true
            scrollRest.x -= d.x * 600
            scrollRest.y += d.y * 600
            let dx = Int32(scrollRest.x.rounded(.towardZero)), dy = Int32(scrollRest.y.rounded(.towardZero))
            guard dx != 0 || dy != 0 else { return }
            scrollRest.x -= CGFloat(dx)
            scrollRest.y -= CGFloat(dy)
            var i = telecons_input()
            i.kind = UInt32(TELECONS_INPUT_SCROLL)
            i.x = dx
            i.y = dy
            Telecons.shared.send(i)
            return
        }
        // Move: a full swipe is about 60% of the stream's width, faster for a quick flick.
        let speed = hypot(d.x, d.y)
        let gain = 0.3 * (1 + 4 * speed)
        let size = streamSize()
        let aspect = size.height > 0 ? size.width / size.height : 16.0 / 9.0
        var at = current()
        at.x = min(max(at.x + d.x * gain, 0), 1)
        at.y = min(max(at.y + d.y * gain * aspect, 0), 1)
        move(to: at)
    }

    /// Where the host's pointer is now (0...1), from the library: the remote's own moves
    /// and a gamepad's in mouse mode both land there. The middle before any move.
    private func current() -> CGPoint {
        Telecons.shared.pointer()?.0 ?? CGPoint(x: 0.5, y: 0.5)
    }

    /// Before a click with no move yet: put the pointer somewhere the host knows.
    private func placePointer() {
        if Telecons.shared.pointer() == nil { move(to: CGPoint(x: 0.5, y: 0.5)) }
        lastMove = Date()
    }

    private func move(to p: CGPoint) {
        var i = telecons_input()
        i.kind = UInt32(TELECONS_INPUT_MOVE_ABS)
        i.x = Int32(p.x * 65535)
        i.y = Int32(p.y * 65535)
        Telecons.shared.send(i)
        lastMove = Date()
    }
}

// MARK: - Keyboards (GCKeyboard)

/// A Bluetooth keyboard. GCKeyCode is a USB HID usage, so it goes out unmapped,
/// modifiers included. Cmd-G switches the gamepad mode, as on iOS.
final class Keyboard {
    private var observers: [NSObjectProtocol] = []

    func start() {
        observers = [
            NotificationCenter.default.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in self?.attach() },
        ]
        attach()
    }

    func stop() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
    }

    private func attach() {
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = { kb, _, code, pressed in
            let cmd = (kb.button(forKeyCode: .leftGUI)?.isPressed ?? false) || (kb.button(forKeyCode: .rightGUI)?.isPressed ?? false)
            if code == .keyG && cmd {
                if pressed { Telecons.shared.gamepadMouse.toggle() }
                return
            }
            sendKey(UInt32(code.rawValue), pressed)
        }
    }
}
