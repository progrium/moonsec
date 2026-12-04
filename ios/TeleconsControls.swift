// TeleconsControls.swift: the iPhone and iPad stream's on-screen controls. The full
// keyboard (a PC layout with Esc, F1-F12, modifiers and arrows, that sends real key downs
// and ups) and the on-screen gamepad (sticks, D-pad, face buttons, shoulders and
// triggers, sent like a physical pad through Gamepads.sendPad, so the library's gamepad
// mouse mode works without a controller). StreamView in TeleconsClient.swift owns the
// keyboard; StreamViewController shows and hides the gamepad from the keyboard's menu.

import UIKit

// MARK: - Full keyboard

/// The input view StreamView shows in place of the system keyboard when "Full keyboard" is
/// on in the menu. A key goes down when it is touched and up when the touch ends, so the
/// host's own key repeat works and keys can be held for games. Ctrl, Alt, Cmd and Shift
/// latch for the next key (StreamView's latch, shared with the basic keyboard's bar).
final class FullKeyboardView: UIInputView {
    /// What a key does: a USB HID usage, or the menu (the bottom-left key).
    enum Action { case key(UInt32), menu }
    struct Key {
        let title: String
        let action: Action
        let width: CGFloat // in units of a letter key
    }

    private weak var owner: StreamView?
    private var rows: [[(Key, UIButton)]] = []
    /// The modifier buttons (two for Shift), for StreamView to show what is latched.
    private(set) var modifierButtons: [(UInt32, UIButton)] = []

    init(owner: StreamView, menuButton: UIButton) {
        self.owner = owner
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 240), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        isMultipleTouchEnabled = true
        for row in Self.layout {
            var buttons: [(Key, UIButton)] = []
            for key in row {
                let b: UIButton
                switch key.action {
                case .menu:
                    b = menuButton
                case let .key(usage):
                    b = UIButton(configuration: StreamView.keyStyle(key.title, latched: false))
                    b.isExclusiveTouch = false
                    if StreamView.isModifier(usage) {
                        b.addAction(UIAction { [weak self] _ in self?.owner?.toggleModifier(usage) }, for: .touchDown)
                        modifierButtons.append((usage, b))
                    } else {
                        b.addAction(UIAction { [weak self] _ in self?.owner?.keyDown(usage) }, for: .touchDown)
                        b.addAction(UIAction { [weak self] _ in self?.owner?.keyUp(usage) },
                                    for: [.touchUpInside, .touchUpOutside, .touchCancel])
                    }
                }
                addSubview(b)
                buttons.append((key, b))
            }
            rows.append(buttons)
        }
    }

    required init?(coder _: NSCoder) { fatalError() }

    /// Shorter rows in landscape on a phone, where the stream needs the height.
    private var keyHeight: CGFloat {
        if traitCollection.verticalSizeClass == .compact { return 30 }
        return traitCollection.horizontalSizeClass == .regular ? 50 : 40
    }

    private let gap: CGFloat = 5

    override var intrinsicContentSize: CGSize {
        let n = CGFloat(Self.layout.count)
        let keys: CGFloat = n * keyHeight
        let gaps: CGFloat = (n + 1) * gap
        return CGSize(width: UIView.noIntrinsicMetric, height: keys + gaps + safeAreaInsets.bottom)
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        invalidateIntrinsicContentSize()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    // Each row is as wide as the view (inside the safe area), its keys sized by their width
    // units; the rows share the height.
    override func layoutSubviews() {
        super.layoutSubviews()
        let area = bounds.inset(by: UIEdgeInsets(top: gap, left: safeAreaInsets.left + gap,
                                                 bottom: safeAreaInsets.bottom + gap, right: safeAreaInsets.right + gap))
        guard area.width > 0, area.height > 0, !rows.isEmpty else { return }
        let h = (area.height - gap * CGFloat(rows.count - 1)) / CGFloat(rows.count)
        for (r, row) in rows.enumerated() {
            let units = row.reduce(0) { $0 + $1.0.width }
            let unit = (area.width - gap * CGFloat(row.count - 1)) / units
            var x = area.minX
            let y = area.minY + CGFloat(r) * (h + gap)
            for (key, b) in row {
                let w = key.width * unit
                b.frame = CGRect(x: x, y: y, width: w, height: h).integral
                x += w + gap
            }
        }
    }

    // A US PC layout, 14.5 units a row. Single characters map through StreamView.usUsage.
    // Built row by row with explicit types: as one literal of concatenations it was too
    // much for the type checker.
    private static func key(_ title: String, _ usage: UInt32, _ width: CGFloat = 1) -> Key {
        Key(title: title, action: .key(usage), width: width)
    }

    private static func chars(_ s: String) -> [Key] {
        var keys: [Key] = []
        for ch in s {
            guard let (usage, _) = StreamView.usUsage(ch) else { continue }
            keys.append(key(ch.uppercased(), usage))
        }
        return keys
    }

    private static let layout: [[Key]] = {
        var fn: [Key] = [key("esc", 0x29, 1.25)]
        for i in 0 ..< 12 {
            let usage: UInt32 = 0x3A + UInt32(i) // F1...F12
            fn.append(key("F\(i + 1)", usage))
        }
        fn.append(key("del", 0x4C, 1.25))

        var numbers: [Key] = [key("`", 0x35)]
        numbers += chars("1234567890")
        numbers += [key("-", 0x2D), key("=", 0x2E), key("⌫", 0x2A, 1.5)]

        var top: [Key] = [key("tab", 0x2B, 1.5)]
        top += chars("qwertyuiop")
        top += [key("[", 0x2F), key("]", 0x30), key("\\", 0x31)]

        var home: [Key] = [key("caps", 0x39, 1.75)]
        home += chars("asdfghjkl")
        home += [key(";", 0x33), key("'", 0x34), key("return", 0x28, 1.75)]

        var bottom: [Key] = [key("⇧", 0xE1, 2.25)]
        bottom += chars("zxcvbnm")
        bottom += [key(",", 0x36), key(".", 0x37), key("/", 0x38), key("⇧", 0xE1, 2.25)]

        var space: [Key] = [Key(title: "", action: .menu, width: 1.25)]
        space += [key("ctrl", 0xE0, 1.25), key("alt", 0xE2, 1.25), key("⌘", 0xE3, 1.25), key("space", 0x2C, 5.5)]
        space += [key("←", 0x50), key("↑", 0x52), key("↓", 0x51), key("→", 0x4F)]

        let rows: [[Key]] = [fn, numbers, top, home, bottom, space]
        return rows
    }()
}

// MARK: - On-screen gamepad

/// A gamepad drawn over the stream: left stick and D-pad on the left, A/B/X/Y and the
/// right stick on the right, LT/LB and RB/RT along the top corners, Back and Start at the
/// top in the middle. Each control follows its own touch, so both thumbs (and more) work
/// at once. Touches that miss every control fall through to the stream (hitTest).
///
/// It sends a pad at `index` through Gamepads.sendPad, as a physical pad would, so in the
/// gamepad mouse mode the left stick moves the pointer, the right one scrolls and A / B / X
/// click; and D-pad Up + LB + RB switches the mode, as on a controller.
final class VirtualGamepadView: UIView {
    let index: UInt32
    private var buttons: UInt32 = 0
    private var left = CGPoint.zero, right = CGPoint.zero // -1...1, up positive
    private var lt: Float = 0, rt: Float = 0

    private let leftStick = StickControl(), rightStick = StickControl()
    private let dpad = DPadControl()
    private let faceButtons = ["A", "B", "X", "Y"].map { PadButtonControl(title: $0, round: true) }
    private let lb = PadButtonControl(title: "LB"), rb = PadButtonControl(title: "RB")
    private let ltButton = PadButtonControl(title: "LT"), rtButton = PadButtonControl(title: "RT")
    private let back = PadButtonControl(title: "⧉"), start = PadButtonControl(title: "≡")

    init(index: UInt32) {
        self.index = index
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        leftStick.onChange = { [weak self] v in self?.left = v; self?.changed() }
        rightStick.onChange = { [weak self] v in self?.right = v; self?.changed() }
        dpad.onChange = { [weak self] bits in self?.set(0x000F, bits) }
        // XInput bits: A 0x1000, B 0x2000, X 0x4000, Y 0x8000; LB 0x100, RB 0x200;
        // Start 0x10, Back 0x20.
        let faceBits: [UInt32] = [0x1000, 0x2000, 0x4000, 0x8000]
        var bits: [(PadButtonControl, UInt32)] = Array(zip(faceButtons, faceBits))
        bits += [(lb, 0x0100), (rb, 0x0200), (start, 0x0010), (back, 0x0020)]
        for (button, bit) in bits {
            button.onChange = { [weak self] down in self?.set(bit, down ? bit : 0) }
        }
        ltButton.onChange = { [weak self] down in self?.lt = down ? 1 : 0; self?.changed() }
        rtButton.onChange = { [weak self] down in self?.rt = down ? 1 : 0; self?.changed() }
        back.accessibilityLabel = "Back"
        start.accessibilityLabel = "Start"
        let all: [UIView] = [leftStick, rightStick, dpad, lb, rb, ltButton, rtButton, back, start]
        for v in all { addSubview(v) }
        for v in faceButtons { addSubview(v) }
    }

    required init?(coder _: NSCoder) { fatalError() }

    /// Only the controls take touches; everything else reaches the stream underneath.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        return v === self ? nil : v
    }

    private func set(_ mask: UInt32, _ bits: UInt32) {
        buttons = (buttons & ~mask) | (bits & mask)
        changed()
    }

    private func changed() {
        Gamepads.sendPad(index: index, buttons: buttons, lx: Float(left.x), ly: Float(left.y),
                         rx: Float(right.x), ry: Float(right.y), lt: lt, rt: rt)
    }

    /// Lets go of everything on the host; call before removing the view.
    func detach() {
        Gamepads.sendDisconnected(index: index)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let area = bounds.inset(by: safeAreaInsets).insetBy(dx: 16, dy: 12)
        guard area.width > 0, area.height > 0 else { return }
        let s = min(bounds.width, bounds.height)
        let d = min(170, s * 0.36) // left stick, and the face-button cluster
        let d2 = d * 0.8 // D-pad and right stick
        let gap: CGFloat = 12
        let shoulder = CGSize(width: d * 0.42, height: max(30, d * 0.22))

        // Left: stick in the corner, D-pad above it.
        leftStick.frame = CGRect(x: area.minX, y: area.maxY - d, width: d, height: d)
        dpad.frame = CGRect(x: area.minX + (d - d2) / 2, y: leftStick.frame.minY - gap - d2, width: d2, height: d2)
        // Right: A/B/X/Y in the corner (a diamond), right stick above it.
        let cluster = CGRect(x: area.maxX - d, y: area.maxY - d, width: d, height: d)
        let b = d * 0.34
        let centers: [CGPoint] = [CGPoint(x: cluster.midX, y: cluster.maxY - b / 2), // A, bottom
                       CGPoint(x: cluster.maxX - b / 2, y: cluster.midY), // B, right
                       CGPoint(x: cluster.minX + b / 2, y: cluster.midY), // X, left
                       CGPoint(x: cluster.midX, y: cluster.minY + b / 2)] // Y, top
        for (btn, c) in zip(faceButtons, centers) {
            btn.frame = CGRect(x: c.x - b / 2, y: c.y - b / 2, width: b, height: b)
        }
        rightStick.frame = CGRect(x: cluster.minX + (d - d2) / 2, y: cluster.minY - gap - d2, width: d2, height: d2)
        // Top corners: LT outside, LB inside; RB inside, RT outside.
        ltButton.frame = CGRect(origin: CGPoint(x: area.minX, y: area.minY), size: shoulder)
        lb.frame = CGRect(origin: CGPoint(x: ltButton.frame.maxX + gap, y: area.minY), size: shoulder)
        rtButton.frame = CGRect(origin: CGPoint(x: area.maxX - shoulder.width, y: area.minY), size: shoulder)
        rb.frame = CGRect(origin: CGPoint(x: rtButton.frame.minX - gap - shoulder.width, y: area.minY), size: shoulder)
        // Back and Start: top middle.
        let small = CGSize(width: shoulder.height * 1.3, height: shoulder.height)
        back.frame = CGRect(origin: CGPoint(x: area.midX - gap / 2 - small.width, y: area.minY), size: small)
        start.frame = CGRect(origin: CGPoint(x: area.midX + gap / 2, y: area.minY), size: small)
    }
}

/// A control that follows the one touch that began on it, to its end: `track` gets the
/// touch's place in the view, then nil when it ends.
class TouchControl: UIView {
    private weak var touch: UITouch?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        backgroundColor = UIColor.white.withAlphaComponent(0.12)
        layer.borderColor = UIColor.white.withAlphaComponent(0.45).cgColor
        layer.borderWidth = 1.5
    }

    required init?(coder _: NSCoder) { fatalError() }

    func track(_: CGPoint?) {}

    override func touchesBegan(_ touches: Set<UITouch>, with _: UIEvent?) {
        guard touch == nil, let t = touches.first else { return }
        touch = t
        track(t.location(in: self))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with _: UIEvent?) {
        guard let t = touch, touches.contains(t) else { return }
        track(t.location(in: self))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with _: UIEvent?) { end(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with _: UIEvent?) { end(touches) }

    private func end(_ touches: Set<UITouch>) {
        guard let t = touch, touches.contains(t) else { return }
        touch = nil
        track(nil)
    }

    override func willMove(toWindow w: UIWindow?) {
        super.willMove(toWindow: w)
        if w == nil, touch != nil { touch = nil; track(nil) }
    }
}

/// A thumbstick: the knob follows the touch inside the ring; the value is -1...1 on each
/// axis, up positive, and springs back to the middle when the touch ends.
final class StickControl: TouchControl {
    var onChange: ((CGPoint) -> Void)?
    private let knob = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        knob.backgroundColor = UIColor.white.withAlphaComponent(0.5)
        knob.isUserInteractionEnabled = false
        addSubview(knob)
    }

    required init?(coder _: NSCoder) { fatalError() }

    private var value = CGPoint.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.width / 2
        let k = bounds.width * 0.42
        knob.bounds = CGRect(x: 0, y: 0, width: k, height: k)
        knob.layer.cornerRadius = k / 2
        placeKnob()
    }

    private func placeKnob() {
        let r = (bounds.width - knob.bounds.width) / 2
        knob.center = CGPoint(x: bounds.midX + value.x * r, y: bounds.midY - value.y * r)
    }

    override func track(_ p: CGPoint?) {
        var v = CGPoint.zero
        if let p {
            let r = bounds.width / 2 * 0.8 // full deflection a little inside the ring
            v = CGPoint(x: (p.x - bounds.midX) / r, y: (bounds.midY - p.y) / r)
            let len = hypot(v.x, v.y)
            if len > 1 { v = CGPoint(x: v.x / len, y: v.y / len) }
        }
        value = v
        placeKnob()
        onChange?(v)
    }
}

/// A D-pad: the direction of the touch from the middle, in eight sectors (diagonals press
/// two), as the XInput bits Up 0x1, Down 0x2, Left 0x4, Right 0x8.
final class DPadControl: TouchControl {
    var onChange: ((UInt32) -> Void)?
    private var bits: UInt32 = 0
    private var arrows: [(UInt32, UILabel)] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        for (bit, text) in [(UInt32(0x1), "▲"), (0x2, "▼"), (0x4, "◀"), (0x8, "▶")] {
            let l = UILabel()
            l.text = text
            l.textColor = .white
            l.textAlignment = .center
            l.isUserInteractionEnabled = false
            l.alpha = 0.6
            addSubview(l)
            arrows.append((bit, l))
        }
    }

    required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.width / 2
        let s = bounds.width / 3
        for (bit, l) in arrows {
            let c: CGPoint
            switch bit {
            case 0x1: c = CGPoint(x: bounds.midX, y: s / 2)
            case 0x2: c = CGPoint(x: bounds.midX, y: bounds.maxY - s / 2)
            case 0x4: c = CGPoint(x: s / 2, y: bounds.midY)
            default: c = CGPoint(x: bounds.maxX - s / 2, y: bounds.midY)
            }
            l.font = .systemFont(ofSize: s * 0.45)
            l.bounds = CGRect(x: 0, y: 0, width: s, height: s)
            l.center = c
        }
    }

    override func track(_ p: CGPoint?) {
        var b: UInt32 = 0
        if let p {
            let dx = p.x - bounds.midX, dy = bounds.midY - p.y
            if hypot(dx, dy) > bounds.width * 0.12 { // a dead zone in the middle
                // Sector 0 is right, counter-clockwise in 45° steps.
                let angle: CGFloat = atan2(dy, dx)
                let step: CGFloat = CGFloat.pi / 4
                let sector: Int = (Int((angle / step).rounded()) + 8) % 8
                let bySector: [UInt32] = [0x8, 0x8 | 0x1, 0x1, 0x1 | 0x4, 0x4, 0x4 | 0x2, 0x2, 0x2 | 0x8]
                b = bySector[sector]
            }
        }
        guard b != bits else { return }
        bits = b
        for (bit, l) in arrows { l.alpha = b & bit != 0 ? 1 : 0.6 }
        onChange?(b)
    }
}

/// One button: down while the touch that began on it lasts.
final class PadButtonControl: TouchControl {
    private let label = UILabel()
    private let round: Bool
    var onChange: ((Bool) -> Void)?
    private var down = false

    init(title: String, round: Bool = false) {
        self.round = round
        super.init(frame: .zero)
        label.text = title
        label.textColor = .white
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = title
        accessibilityTraits = .button
    }

    required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = round ? bounds.height / 2 : 8
        label.frame = bounds
        label.font = .boldSystemFont(ofSize: bounds.height * 0.42)
    }

    override func track(_ p: CGPoint?) {
        let d = p != nil
        guard d != down else { return }
        down = d
        backgroundColor = UIColor.white.withAlphaComponent(d ? 0.45 : 0.12)
        onChange?(d)
    }
}
