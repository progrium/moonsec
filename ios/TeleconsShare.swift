// TeleconsShare.swift: the iPhone/iPad app's side of sharing this device's screen.
//
// The connect screen gets a "Share this screen" section (SharePanel): a share button
// (the system's broadcast picker, preset to the app's TeleconsBroadcast extension, which
// starts and stops sharing), a line saying who is watching, and "Pair a device", which
// opens a pairing window (PairViewController) like `telecons pair` does on a computer: a
// QR code and its ticket, and an address ticket with a PIN. Paired devices can then
// watch whenever this device shares: `telecons connect <name>` on a computer, or the
// saved host in another Telecons app. View only: iOS can't take input from another
// device, so a client's mouse and keys go nowhere.
//
// While sharing, the extension runs the host and the pairing window is opened there (asked
// over the App Group, TeleconsShareCommon.swift); otherwise this app opens a host for the
// window itself, and hands over to the extension if sharing starts meanwhile.

import ReplayKit
import UIKit

extension Notification.Name {
    /// The extension's state changed (sharing, watchers, the pairing window), or may have.
    static let shareState = Notification.Name("TeleconsShareState")
}

enum Share {
    /// Built with the extension, and with an App Group to share its key with it.
    static var available: Bool { why == nil }

    /// Why sharing can't work in this build, or nil.
    static var why: String? {
        if ShareLink.group.isEmpty || ShareLink.container == nil {
            return "Sharing this screen needs a build with an App Group (see ios/README.md, \"Sharing this screen\")."
        }
        let ext = Bundle.main.builtInPlugInsURL?.appendingPathComponent("TeleconsBroadcast.appex")
        if ext.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
            return "This build has no screen broadcast extension (make device EXT_PROFILE=…, see ios/README.md)."
        }
        return nil
    }

    static var extensionID: String { (Bundle.main.bundleIdentifier ?? "") + ".broadcast" }

    /// Turns the extension's notes into a local notification, once per process.
    static func startListening() {
        ShareLink.observe(.state) { NotificationCenter.default.post(name: .shareState, object: nil) }
    }
}

// MARK: - The connect screen's section

final class SharePanel: UIStackView {
    private weak var owner: UIViewController?
    private let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
    private let shareLabel = UIButton(type: .system)
    private let watching = UILabel()
    private var timer: Timer?

    init(owner: UIViewController) {
        self.owner = owner
        super.init(frame: .zero)
        axis = .vertical
        spacing = 8
        let title = UILabel()
        title.text = "Share this \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")'s screen"
        title.font = .preferredFont(forTextStyle: .headline)
        addArrangedSubview(title)
        if let why = Share.why {
            let note = UILabel()
            note.text = why
            note.numberOfLines = 0
            note.font = .preferredFont(forTextStyle: .footnote)
            note.textColor = .secondaryLabel
            addArrangedSubview(note)
            return
        }
        Share.startListening()
        // The system's picker is the only way to start a broadcast: preset to our
        // extension it starts at once, and while it runs a tap stops it.
        picker.preferredExtension = Share.extensionID
        picker.showsMicrophoneButton = false
        picker.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([picker.widthAnchor.constraint(equalToConstant: 44), picker.heightAnchor.constraint(equalToConstant: 44)])
        // The label next to it taps the picker's own button.
        shareLabel.contentHorizontalAlignment = .leading
        shareLabel.addAction(UIAction { [weak self] _ in self?.tapPicker() }, for: .touchUpInside)
        let row = UIStackView(arrangedSubviews: [picker, shareLabel])
        row.spacing = 8
        row.alignment = .center
        addArrangedSubview(row)
        watching.numberOfLines = 0
        watching.font = .preferredFont(forTextStyle: .footnote)
        watching.textColor = .secondaryLabel
        addArrangedSubview(watching)
        let pair = UIButton(type: .system, primaryAction: UIAction(title: "Pair a device…") { [weak self] _ in
            self?.owner?.present(UINavigationController(rootViewController: PairViewController()), animated: true)
        })
        pair.contentHorizontalAlignment = .leading
        addArrangedSubview(pair)
        let hint = UILabel()
        hint.text = "Paired devices can watch while this screen is shared, view only: on a computer, telecons connect with this device's name."
        hint.numberOfLines = 0
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.textColor = .tertiaryLabel
        addArrangedSubview(hint)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .shareState, object: nil)
        // The extension's heartbeat goes stale if it is killed without a word.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) { fatalError() }

    deinit { timer?.invalidate() }

    private func tapPicker() {
        for case let b as UIButton in picker.subviews { b.sendActions(for: .touchUpInside) }
    }

    @objc func refresh() {
        guard Share.available else { return }
        let d = ShareLink.defaults
        if ShareLink.sharing {
            shareLabel.setTitle("Sharing. Tap to stop", for: .normal)
            let names = d?.stringArray(forKey: ShareLink.viewersKey) ?? []
            watching.text = names.isEmpty ? "No one is watching yet." : "Watching: \(names.joined(separator: ", "))"
        } else {
            shareLabel.setTitle("Start sharing", for: .normal)
            watching.text = d?.string(forKey: ShareLink.errorKey).map { "Sharing stopped: \($0)" } ?? "Not sharing."
        }
    }
}

// MARK: - Pairing window

/// Like `telecons pair` on a computer: a QR code and its ticket (pair with the ticket
/// alone), or the address ticket and a PIN, for 120 s. The other device pairs with
/// `telecons pair <ticket>` (it asks for the PIN when the ticket has no secret), or with
/// another Telecons app's Pair.
final class PairViewController: UIViewController {
    private let qr = UIImageView()
    private let ticket = UILabel()
    private let addr = UILabel()
    private let pin = UILabel()
    private let countdown = UILabel()
    private let result = UILabel()
    private let again = UIButton(type: .system)
    private var copyQR: UIButton!
    private var copyAddr: UIButton!

    /// The app's own host for the window, when the extension isn't sharing.
    private var local: ShareHost?
    /// Asked the extension; showing its window when it answers.
    private var remote = false
    private var asked = Date()
    private var window: PairWindow?
    private var timer: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Pair a device"
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        qr.contentMode = .scaleAspectFit
        qr.layer.magnificationFilter = .nearest
        qr.translatesAutoresizingMaskIntoConstraints = false
        let intro = label("On the other device, pair with this ticket:", style: .subheadline)
        for l in [ticket, addr] {
            l.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            l.numberOfLines = 0
            l.lineBreakMode = .byCharWrapping
        }
        copyQR = UIButton(type: .system, primaryAction: UIAction(title: "Copy ticket") { [weak self] _ in
            UIPasteboard.general.string = self?.window?.qr
        })
        let or = label("Or with the address ticket and the PIN:", style: .subheadline)
        copyAddr = UIButton(type: .system, primaryAction: UIAction(title: "Copy address ticket") { [weak self] _ in
            UIPasteboard.general.string = self?.window?.addr
        })
        pin.font = .monospacedDigitSystemFont(ofSize: 40, weight: .semibold)
        pin.textAlignment = .center
        countdown.font = .preferredFont(forTextStyle: .footnote)
        countdown.textColor = .secondaryLabel
        result.numberOfLines = 0
        result.font = .preferredFont(forTextStyle: .body)
        again.setTitle("Pair another device", for: .normal)
        again.addAction(UIAction { [weak self] _ in self?.begin() }, for: .touchUpInside)
        again.isHidden = true
        let stack = UIStackView(arrangedSubviews: [qr, intro, ticket, copyQR, or, addr, copyAddr, pin, countdown, result, again])
        stack.axis = .vertical
        stack.spacing = 10
        stack.setCustomSpacing(24, after: copyQR)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        let content = scroll.contentLayoutGuide, frame = scroll.frameLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.widthAnchor.constraint(equalTo: frame.widthAnchor, constant: -40).withPriority(.defaultHigh),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            qr.heightAnchor.constraint(equalToConstant: 220),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(extensionChanged), name: .shareState, object: nil)
        begin()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || navigationController?.isBeingDismissed == true else { return }
        end()
    }

    private func label(_ text: String, style: UIFont.TextStyle) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .preferredFont(forTextStyle: style)
        l.numberOfLines = 0
        return l
    }

    /// Opens a window: the extension's while it shares, else the app's own.
    private func begin() {
        show(nil)
        result.text = nil
        again.isHidden = true
        asked = Date()
        if ShareLink.sharing {
            remote = true
            countdown.text = "Asking the screen share for a ticket…"
            ShareLink.defaults?.removeObject(forKey: ShareLink.pairKey)
            ShareLink.post(.pairRequest)
            return
        }
        remote = false
        countdown.text = "Opening…"
        let me = ShareHost.Device.current
        DispatchQueue.global(qos: .userInitiated).async {
            let opened: Result<(ShareHost, PairWindow), ShareError>
            if let host = self.local {
                opened = host.pairBegin().map { (host, $0) }
            } else if let dir = ShareLink.stateDir() {
                do {
                    let host = try ShareHost(stateDir: dir, device: me, encoder: nil, encode: nil)
                    opened = host.pairBegin().map { (host, $0) }
                } catch {
                    opened = .failure(error as? ShareError ?? ShareError("\(error)"))
                }
            } else {
                opened = .failure(ShareError("no App Group container"))
            }
            DispatchQueue.main.async {
                switch opened {
                case let .success((host, w)):
                    self.local = host
                    host.onEvent = { [weak self] e in self?.localEvent(e) }
                    self.show(w)
                case let .failure(err):
                    self.countdown.text = nil
                    self.result.text = "Can't pair: \(err.text)"
                    self.again.isHidden = false
                }
            }
        }
    }

    private func end() {
        timer?.invalidate()
        timer = nil
        if remote { ShareLink.post(.pairCancel) }
        remote = false
        if let host = local {
            local = nil
            DispatchQueue.global(qos: .utility).async {
                host.pairEnd()
                host.close()
            }
        }
    }

    private func show(_ w: PairWindow?) {
        window = w
        for v in [qr, ticket, copyQR, addr, copyAddr, pin] as [UIView] { v.isHidden = w == nil }
        guard let w else { return }
        qr.image = PairViewController.qrImage(w.qr)
        ticket.text = w.qr
        addr.text = w.addr
        pin.text = w.pin
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    private func tick() {
        guard let w = window else { return }
        let left = Int(w.until.timeIntervalSinceNow.rounded(.up))
        if left > 0 {
            countdown.text = "Open for \(left) s"
        } else {
            closed("The pairing window closed.")
        }
    }

    private func closed(_ text: String?) {
        timer?.invalidate()
        timer = nil
        show(nil)
        countdown.text = nil
        if let text, result.text == nil { result.text = text }
        again.isHidden = false
    }

    /// The app's own host: its pairing outcome.
    private func localEvent(_ e: telecons_event) {
        switch Int32(e.type) {
        case TELECONS_EVENT_PAIRED, TELECONS_EVENT_PAIR_FAILED:
            result.text = ShareHost.describe(e)
        case TELECONS_EVENT_PAIR_CLOSED:
            closed(nil)
        default:
            break
        }
    }

    /// The extension started or stopped sharing, or answered.
    @objc private func extensionChanged() {
        let d = ShareLink.defaults
        if remote {
            if let r = d?.array(forKey: ShareLink.pairResultKey), r.count == 2, let text = r[0] as? String,
               let at = r[1] as? Double, at >= asked.timeIntervalSince1970 {
                result.text = text
            }
            if let w = PairWindow(d?.dictionary(forKey: ShareLink.pairKey)) {
                if window == nil { show(w) }
            } else if window != nil || !ShareLink.sharing {
                // Closed (paired, timed out, or sharing stopped).
                remote = false
                closed(ShareLink.sharing ? nil : "Sharing stopped, and the pairing window with it.")
            }
        } else if local != nil, ShareLink.sharing {
            // Sharing started: the extension is the host now. Ours goes (one endpoint per
            // key) and the window reopens there.
            end()
            begin()
        }
    }

    /// A crisp QR code of `text`.
    static func qrImage(_ text: String) -> UIImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let img = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(img, from: img.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: UILayoutPriority) -> NSLayoutConstraint {
        priority = p
        return self
    }
}
