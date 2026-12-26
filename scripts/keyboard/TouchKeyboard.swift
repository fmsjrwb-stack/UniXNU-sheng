// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native iOS/Android-style floating popup touch keyboard for macOS on Xiaomi Pad 6S Pro (sheng).
// Automatically appears when focusing/tapping any editable text box (via Accessibility) and
// hides when dismissed or when focus leaves text inputs, without stealing window focus.

import AppKit
import ApplicationServices
import Darwin
import Foundation
import IOKit
import IOKit.hid
import ObjectiveC
import QuartzCore

// MARK: - Key Model

private enum KeyAction: Sendable {
    case char(lower: String, upper: String, keyCode: CGKeyCode? = nil)
    case special(title: String, keyCode: CGKeyCode, repeatable: Bool = false, accent: Bool = false)
    case shift
    case switchPage(Int)
    case commandToggle
    case dismiss
}

private struct KeySpec: Sendable {
    let action: KeyAction
    let weight: CGFloat
    let isFunction: Bool

    init(_ action: KeyAction, weight: CGFloat = 1.0, isFunction: Bool = false) {
        self.action = action
        self.weight = weight
        self.isFunction = isFunction
    }
}

private enum ShiftMode {
    case off
    case once
    case capsLock
}

// MARK: - Non-Activating Floating Panel

private final class TouchKeyboardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        ignoresMouseEvents = false
    }
}

// MARK: - Drag Handle Bar

private final class DragBarView: NSView {
    var onDragDelta: ((NSPoint) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onRotateTap: (() -> Void)?
    var onRotationLockTap: (() -> Void)?
    var rotationLocked: Bool = false { didSet { needsDisplay = true } }
    private var dragStartScreen: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var rotateButtonRect: NSRect {
        NSRect(x: bounds.width - 48, y: 1, width: 38, height: bounds.height - 2)
    }

    private var lockButtonRect: NSRect {
        NSRect(x: bounds.width - 92, y: 1, width: 40, height: bounds.height - 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let pillW: CGFloat = 44
        let pillH: CGFloat = 4.5
        let rect = NSRect(
            x: (bounds.width - pillW) * 0.5,
            y: (bounds.height - pillH) * 0.5,
            width: pillW,
            height: pillH
        )
        NSColor.labelColor.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: rect, xRadius: pillH * 0.5, yRadius: pillH * 0.5).fill()

        let lockRect = lockButtonRect
        let lockAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: rotationLocked
                ? NSColor.controlAccentColor
                : NSColor.labelColor.withAlphaComponent(0.55),
        ]
        let lockLabel = (rotationLocked ? "LOCK" : "AUTO") as NSString
        let lockSize = lockLabel.size(withAttributes: lockAttrs)
        lockLabel.draw(
            at: NSPoint(x: lockRect.midX - lockSize.width * 0.5, y: lockRect.midY - lockSize.height * 0.5),
            withAttributes: lockAttrs
        )

        let btnRect = rotateButtonRect
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.65),
        ]
        let label = "⟳" as NSString
        let size = label.size(withAttributes: attrs)
        label.draw(
            at: NSPoint(x: btnRect.midX - size.width * 0.5, y: btnRect.midY - size.height * 0.5 - 0.5),
            withAttributes: attrs
        )
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if lockButtonRect.contains(pt) {
            onRotationLockTap?()
            return
        }
        if rotateButtonRect.contains(pt) {
            onRotateTap?()
            return
        }
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        dragStartScreen = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard let prev = dragStartScreen else { return }
        let cur = NSEvent.mouseLocation
        dragStartScreen = cur
        onDragDelta?(NSPoint(x: cur.x - prev.x, y: cur.y - prev.y))
    }

    override func mouseUp(with event: NSEvent) {
        dragStartScreen = nil
    }
}

// MARK: - Gboard / SwiftKey Style Writing Tools Ribbon

private enum ToolPillAction: Sendable {
    case writingTools
    case proofread
    case rewrite
    case friendly
    case professional
    case concise
    case caseCycle
    case selectAll
    case paste
    case undo
}

private struct ToolPillSpec: Sendable {
    let title: String
    let action: ToolPillAction
    let accent: Bool
    let weight: CGFloat
}

private final class ToolPillButtonView: NSView {
    let spec: ToolPillSpec
    var onTap: ((ToolPillAction) -> Void)?
    private var pressed: Bool = false

    init(spec: ToolPillSpec) {
        self.spec = spec
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bg: NSColor
        let fg: NSColor
        if spec.accent {
            bg = pressed
                ? NSColor.controlAccentColor.blended(withFraction: 0.25, of: .black) ?? NSColor.controlAccentColor
                : NSColor.controlAccentColor.withAlphaComponent(0.92)
            fg = .white
        } else if pressed {
            bg = dark ? NSColor(white: 0.44, alpha: 0.96) : NSColor(white: 0.78, alpha: 0.96)
            fg = dark ? .white : .black
        } else {
            bg = dark ? NSColor(white: 0.24, alpha: 0.92) : NSColor(white: 0.92, alpha: 0.96)
            fg = dark ? NSColor(white: 0.94, alpha: 1.0) : NSColor(white: 0.12, alpha: 1.0)
        }

        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height * 0.5, yRadius: rect.height * 0.5)
        bg.setFill()
        path.fill()
        NSColor.labelColor.withAlphaComponent(dark ? 0.16 : 0.10).setStroke()
        path.lineWidth = 0.6
        path.stroke()

        let fontSize: CGFloat = bounds.width < 52 ? 11.0 : 11.8
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: spec.accent ? .semibold : .medium),
            .foregroundColor: fg,
        ]
        let text = spec.title as NSString
        let sz = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: (bounds.width - sz.width) * 0.5, y: (bounds.height - sz.height) * 0.5 - 0.5), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = pressed
        pressed = false
        needsDisplay = true
        if wasPressed {
            let pt = convert(event.locationInWindow, from: nil)
            if bounds.insetBy(dx: -4, dy: -4).contains(pt) {
                onTap?(spec.action)
            }
        }
    }
}

private final class WritingToolsBarView: NSView {
    var onAction: ((ToolPillAction) -> Void)?
    private var pillButtons: [ToolPillButtonView] = []

    private static let specs: [ToolPillSpec] = [
        ToolPillSpec(title: "✨ Writing Tools", action: .writingTools, accent: true, weight: 1.85),
        ToolPillSpec(title: "Proofread", action: .proofread, accent: false, weight: 1.25),
        ToolPillSpec(title: "Rewrite", action: .rewrite, accent: false, weight: 1.1),
        ToolPillSpec(title: "Friendly", action: .friendly, accent: false, weight: 1.1),
        ToolPillSpec(title: "Pro", action: .professional, accent: false, weight: 0.78),
        ToolPillSpec(title: "Concise", action: .concise, accent: false, weight: 1.05),
        ToolPillSpec(title: "Aa", action: .caseCycle, accent: false, weight: 0.68),
        ToolPillSpec(title: "All", action: .selectAll, accent: false, weight: 0.68),
        ToolPillSpec(title: "Paste", action: .paste, accent: false, weight: 0.85),
        ToolPillSpec(title: "↩︎", action: .undo, accent: false, weight: 0.66),
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for spec in Self.specs {
            let btn = ToolPillButtonView(spec: spec)
            btn.onTap = { [weak self] act in self?.onAction?(act) }
            addSubview(btn)
            pillButtons.append(btn)
        }
        layoutPills()
    }

    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        layoutPills()
    }

    func layoutPills() {
        guard !pillButtons.isEmpty else { return }
        let gap: CGFloat = 5.0
        let totalWeight = pillButtons.reduce(CGFloat(0)) { $0 + $1.spec.weight }
        let usableW = max(100, bounds.width - gap * CGFloat(pillButtons.count - 1))
        let h = max(20, bounds.height - 2)
        var x: CGFloat = 0
        for btn in pillButtons {
            let w = usableW * (btn.spec.weight / totalWeight)
            btn.frame = NSRect(x: x, y: 1, width: w, height: h)
            x += w + gap
        }
    }
}

// MARK: - Tactile Key View

private final class KeyButtonView: NSView {
    let spec: KeySpec
    var displayTitle: String = "" {
        didSet {
            if displayTitle != oldValue { needsDisplay = true }
        }
    }
    var isActiveHighlight: Bool = false {
        didSet {
            if isActiveHighlight != oldValue { needsDisplay = true }
        }
    }
    var isAccent: Bool = false {
        didSet {
            if isAccent != oldValue { needsDisplay = true }
        }
    }
    var onPress: ((KeySpec) -> Void)?

    private var pressed: Bool = false
    private var repeatDelayTimer: Timer?
    private var repeatFireTimer: Timer?

    init(spec: KeySpec) {
        self.spec = spec
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var isRepeatable: Bool {
        if case .special(_, _, let rep, _) = spec.action { return rep }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        needsDisplay = true
        onPress?(spec)

        if isRepeatable {
            stopRepeat()
            repeatDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
                guard let self = self, self.pressed else { return }
                self.repeatFireTimer = Timer.scheduledTimer(withTimeInterval: 0.055, repeats: true) { [weak self] _ in
                    guard let self = self, self.pressed else { return }
                    self.onPress?(self.spec)
                }
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        stopRepeat()
        pressed = false
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        stopRepeat()
        if pressed {
            pressed = false
            needsDisplay = true
        }
    }

    private func stopRepeat() {
        repeatDelayTimer?.invalidate()
        repeatDelayTimer = nil
        repeatFireTimer?.invalidate()
        repeatFireTimer = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 8.5, yRadius: 8.5)

        let bg: NSColor
        let fg: NSColor
        if isAccent || isActiveHighlight {
            bg = pressed ? NSColor.controlAccentColor.blended(withFraction: 0.22, of: .black) ?? NSColor.controlAccentColor
                         : NSColor.controlAccentColor
            fg = NSColor.white
        } else if spec.isFunction {
            if isDark {
                bg = pressed ? NSColor(white: 0.42, alpha: 0.95) : NSColor(white: 0.24, alpha: 0.92)
                fg = NSColor.white
            } else {
                bg = pressed ? NSColor(white: 0.68, alpha: 0.96) : NSColor(white: 0.80, alpha: 0.94)
                fg = NSColor.labelColor
            }
        } else {
            if isDark {
                bg = pressed ? NSColor(white: 0.52, alpha: 0.98) : NSColor(white: 0.34, alpha: 0.95)
                fg = NSColor.white
            } else {
                bg = pressed ? NSColor(white: 0.84, alpha: 0.98) : NSColor(white: 0.99, alpha: 0.98)
                fg = NSColor.labelColor
            }
        }

        // Subtle iOS-style bottom keycap lip
        let lipRect = NSRect(x: insetRect.minX, y: insetRect.minY - 0.5, width: insetRect.width, height: insetRect.height)
        NSColor.black.withAlphaComponent(isDark ? 0.38 : 0.16).setFill()
        NSBezierPath(roundedRect: lipRect, xRadius: 8.5, yRadius: 8.5).fill()

        bg.setFill()
        path.fill()

        NSColor.white.withAlphaComponent(isDark ? 0.10 : 0.45).setStroke()
        path.lineWidth = 0.75
        path.stroke()

        let fontSize: CGFloat = displayTitle.count > 2 ? 13.5 : (spec.isFunction ? 15.5 : 18.0)
        let weight: NSFont.Weight = (isAccent || spec.isFunction) ? .medium : .regular
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: weight),
            .foregroundColor: fg,
        ]
        let str = displayTitle as NSString
        let size = str.size(withAttributes: attrs)
        let drawPoint = NSPoint(
            x: (bounds.width - size.width) * 0.5,
            y: (bounds.height - size.height) * 0.5 + 0.5
        )
        str.draw(at: drawPoint, withAttributes: attrs)
    }
}

// MARK: - Keyboard Layout Definitions

private enum KeyboardLayouts {
    static let pages: [[[KeySpec]]] = [
        // Page 0: Letters (QWERTY + compact number/arrow strip)
        [
            [
                KeySpec(.special(title: "esc", keyCode: 0x35), weight: 1.1, isFunction: true),
                KeySpec(.special(title: "tab", keyCode: 0x30), weight: 1.1, isFunction: true),
                KeySpec(.char(lower: "1", upper: "!", keyCode: 0x12)),
                KeySpec(.char(lower: "2", upper: "@", keyCode: 0x13)),
                KeySpec(.char(lower: "3", upper: "#", keyCode: 0x14)),
                KeySpec(.char(lower: "4", upper: "$", keyCode: 0x15)),
                KeySpec(.char(lower: "5", upper: "%", keyCode: 0x17)),
                KeySpec(.char(lower: "6", upper: "^", keyCode: 0x16)),
                KeySpec(.char(lower: "7", upper: "&", keyCode: 0x1A)),
                KeySpec(.char(lower: "8", upper: "*", keyCode: 0x1C)),
                KeySpec(.char(lower: "9", upper: "(", keyCode: 0x19)),
                KeySpec(.char(lower: "0", upper: ")", keyCode: 0x1D)),
                KeySpec(.special(title: "←", keyCode: 0x7B, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "↑", keyCode: 0x7E, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "↓", keyCode: 0x7D, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "→", keyCode: 0x7C, repeatable: true), weight: 0.95, isFunction: true),
            ],
            [
                KeySpec(.char(lower: "q", upper: "Q", keyCode: 0x0C)),
                KeySpec(.char(lower: "w", upper: "W", keyCode: 0x0D)),
                KeySpec(.char(lower: "e", upper: "E", keyCode: 0x0E)),
                KeySpec(.char(lower: "r", upper: "R", keyCode: 0x0F)),
                KeySpec(.char(lower: "t", upper: "T", keyCode: 0x11)),
                KeySpec(.char(lower: "y", upper: "Y", keyCode: 0x10)),
                KeySpec(.char(lower: "u", upper: "U", keyCode: 0x20)),
                KeySpec(.char(lower: "i", upper: "I", keyCode: 0x22)),
                KeySpec(.char(lower: "o", upper: "O", keyCode: 0x1F)),
                KeySpec(.char(lower: "p", upper: "P", keyCode: 0x23)),
                KeySpec(.special(title: "⌫", keyCode: 0x33, repeatable: true), weight: 1.5, isFunction: true),
            ],
            [
                KeySpec(.char(lower: "a", upper: "A", keyCode: 0x00)),
                KeySpec(.char(lower: "s", upper: "S", keyCode: 0x01)),
                KeySpec(.char(lower: "d", upper: "D", keyCode: 0x02)),
                KeySpec(.char(lower: "f", upper: "F", keyCode: 0x03)),
                KeySpec(.char(lower: "g", upper: "G", keyCode: 0x05)),
                KeySpec(.char(lower: "h", upper: "H", keyCode: 0x04)),
                KeySpec(.char(lower: "j", upper: "J", keyCode: 0x26)),
                KeySpec(.char(lower: "k", upper: "K", keyCode: 0x28)),
                KeySpec(.char(lower: "l", upper: "L", keyCode: 0x25)),
                KeySpec(.char(lower: "'", upper: "\"")),
                KeySpec(.special(title: "return", keyCode: 0x24, accent: true), weight: 1.85, isFunction: true),
            ],
            [
                KeySpec(.shift, weight: 1.5, isFunction: true),
                KeySpec(.char(lower: "z", upper: "Z", keyCode: 0x06)),
                KeySpec(.char(lower: "x", upper: "X", keyCode: 0x07)),
                KeySpec(.char(lower: "c", upper: "C", keyCode: 0x08)),
                KeySpec(.char(lower: "v", upper: "V", keyCode: 0x09)),
                KeySpec(.char(lower: "b", upper: "B", keyCode: 0x0B)),
                KeySpec(.char(lower: "n", upper: "N", keyCode: 0x2D)),
                KeySpec(.char(lower: "m", upper: "M", keyCode: 0x2E)),
                KeySpec(.char(lower: ",", upper: "!")),
                KeySpec(.char(lower: ".", upper: "?")),
                KeySpec(.shift, weight: 1.5, isFunction: true),
            ],
            [
                KeySpec(.switchPage(1), weight: 1.45, isFunction: true),
                KeySpec(.commandToggle, weight: 1.15, isFunction: true),
                KeySpec(.char(lower: "@", upper: "@")),
                KeySpec(.special(title: "space", keyCode: 0x31), weight: 5.2),
                KeySpec(.char(lower: "/", upper: "\\")),
                KeySpec(.char(lower: "-", upper: "_")),
                KeySpec(.dismiss, weight: 1.45, isFunction: true),
            ],
        ],
        // Page 1: Numbers & Common Symbols (123)
        [
            [
                KeySpec(.special(title: "esc", keyCode: 0x35), weight: 1.1, isFunction: true),
                KeySpec(.special(title: "tab", keyCode: 0x30), weight: 1.1, isFunction: true),
                KeySpec(.char(lower: "1", upper: "1", keyCode: 0x12)),
                KeySpec(.char(lower: "2", upper: "2", keyCode: 0x13)),
                KeySpec(.char(lower: "3", upper: "3", keyCode: 0x14)),
                KeySpec(.char(lower: "4", upper: "4", keyCode: 0x15)),
                KeySpec(.char(lower: "5", upper: "5", keyCode: 0x17)),
                KeySpec(.char(lower: "6", upper: "6", keyCode: 0x16)),
                KeySpec(.char(lower: "7", upper: "7", keyCode: 0x1A)),
                KeySpec(.char(lower: "8", upper: "8", keyCode: 0x1C)),
                KeySpec(.char(lower: "9", upper: "9", keyCode: 0x19)),
                KeySpec(.char(lower: "0", upper: "0", keyCode: 0x1D)),
                KeySpec(.special(title: "←", keyCode: 0x7B, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "↑", keyCode: 0x7E, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "↓", keyCode: 0x7D, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "→", keyCode: 0x7C, repeatable: true), weight: 0.95, isFunction: true),
            ],
            [
                KeySpec(.char(lower: "1", upper: "1")),
                KeySpec(.char(lower: "2", upper: "2")),
                KeySpec(.char(lower: "3", upper: "3")),
                KeySpec(.char(lower: "4", upper: "4")),
                KeySpec(.char(lower: "5", upper: "5")),
                KeySpec(.char(lower: "6", upper: "6")),
                KeySpec(.char(lower: "7", upper: "7")),
                KeySpec(.char(lower: "8", upper: "8")),
                KeySpec(.char(lower: "9", upper: "9")),
                KeySpec(.char(lower: "0", upper: "0")),
                KeySpec(.special(title: "⌫", keyCode: 0x33, repeatable: true), weight: 1.5, isFunction: true),
            ],
            [
                KeySpec(.char(lower: "@", upper: "@")),
                KeySpec(.char(lower: "#", upper: "#")),
                KeySpec(.char(lower: "$", upper: "$")),
                KeySpec(.char(lower: "%", upper: "%")),
                KeySpec(.char(lower: "&", upper: "&")),
                KeySpec(.char(lower: "-", upper: "-")),
                KeySpec(.char(lower: "+", upper: "+")),
                KeySpec(.char(lower: "(", upper: "(")),
                KeySpec(.char(lower: ")", upper: ")")),
                KeySpec(.char(lower: "/", upper: "/")),
                KeySpec(.special(title: "return", keyCode: 0x24, accent: true), weight: 1.85, isFunction: true),
            ],
            [
                KeySpec(.switchPage(2), weight: 1.5, isFunction: true),
                KeySpec(.char(lower: "*", upper: "*")),
                KeySpec(.char(lower: "\"", upper: "\"")),
                KeySpec(.char(lower: "'", upper: "'")),
                KeySpec(.char(lower: ":", upper: ":")),
                KeySpec(.char(lower: ";", upper: ";")),
                KeySpec(.char(lower: "!", upper: "!")),
                KeySpec(.char(lower: "?", upper: "?")),
                KeySpec(.char(lower: "_", upper: "_")),
                KeySpec(.char(lower: "=", upper: "=")),
                KeySpec(.switchPage(2), weight: 1.5, isFunction: true),
            ],
            [
                KeySpec(.switchPage(0), weight: 1.45, isFunction: true),
                KeySpec(.commandToggle, weight: 1.15, isFunction: true),
                KeySpec(.char(lower: ",", upper: ",")),
                KeySpec(.special(title: "space", keyCode: 0x31), weight: 5.2),
                KeySpec(.char(lower: ".", upper: ".")),
                KeySpec(.char(lower: ".com", upper: ".com")),
                KeySpec(.dismiss, weight: 1.45, isFunction: true),
            ],
        ],
        // Page 2: Extended Symbols (#+=)
        [
            [
                KeySpec(.special(title: "esc", keyCode: 0x35), weight: 1.1, isFunction: true),
                KeySpec(.special(title: "tab", keyCode: 0x30), weight: 1.1, isFunction: true),
                KeySpec(.char(lower: "~", upper: "~")),
                KeySpec(.char(lower: "`", upper: "`")),
                KeySpec(.char(lower: "|", upper: "|")),
                KeySpec(.char(lower: "^", upper: "^")),
                KeySpec(.char(lower: "<", upper: "<")),
                KeySpec(.char(lower: ">", upper: ">")),
                KeySpec(.char(lower: "€", upper: "€")),
                KeySpec(.char(lower: "£", upper: "£")),
                KeySpec(.char(lower: "¥", upper: "¥")),
                KeySpec(.char(lower: "৳", upper: "৳")),
                KeySpec(.special(title: "←", keyCode: 0x7B, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "↑", keyCode: 0x7E, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "↓", keyCode: 0x7D, repeatable: true), weight: 0.95, isFunction: true),
                KeySpec(.special(title: "→", keyCode: 0x7C, repeatable: true), weight: 0.95, isFunction: true),
            ],
            [
                KeySpec(.char(lower: "[", upper: "[")),
                KeySpec(.char(lower: "]", upper: "]")),
                KeySpec(.char(lower: "{", upper: "{")),
                KeySpec(.char(lower: "}", upper: "}")),
                KeySpec(.char(lower: "#", upper: "#")),
                KeySpec(.char(lower: "%", upper: "%")),
                KeySpec(.char(lower: "^", upper: "^")),
                KeySpec(.char(lower: "*", upper: "*")),
                KeySpec(.char(lower: "+", upper: "+")),
                KeySpec(.char(lower: "=", upper: "=")),
                KeySpec(.special(title: "⌫", keyCode: 0x33, repeatable: true), weight: 1.5, isFunction: true),
            ],
            [
                KeySpec(.char(lower: "_", upper: "_")),
                KeySpec(.char(lower: "\\", upper: "\\")),
                KeySpec(.char(lower: "|", upper: "|")),
                KeySpec(.char(lower: "~", upper: "~")),
                KeySpec(.char(lower: "<", upper: "<")),
                KeySpec(.char(lower: ">", upper: ">")),
                KeySpec(.char(lower: "`", upper: "`")),
                KeySpec(.char(lower: "•", upper: "•")),
                KeySpec(.char(lower: "…", upper: "…")),
                KeySpec(.char(lower: "—", upper: "—")),
                KeySpec(.special(title: "return", keyCode: 0x24, accent: true), weight: 1.85, isFunction: true),
            ],
            [
                KeySpec(.switchPage(1), weight: 1.5, isFunction: true),
                KeySpec(.char(lower: ".", upper: ".")),
                KeySpec(.char(lower: ",", upper: ",")),
                KeySpec(.char(lower: "?", upper: "?")),
                KeySpec(.char(lower: "!", upper: "!")),
                KeySpec(.char(lower: "'", upper: "'")),
                KeySpec(.char(lower: "\"", upper: "\"")),
                KeySpec(.char(lower: ":", upper: ":")),
                KeySpec(.char(lower: ";", upper: ";")),
                KeySpec(.char(lower: "/", upper: "/")),
                KeySpec(.switchPage(1), weight: 1.5, isFunction: true),
            ],
            [
                KeySpec(.switchPage(0), weight: 1.45, isFunction: true),
                KeySpec(.commandToggle, weight: 1.15, isFunction: true),
                KeySpec(.char(lower: ",", upper: ",")),
                KeySpec(.special(title: "space", keyCode: 0x31), weight: 5.2),
                KeySpec(.char(lower: ".", upper: ".")),
                KeySpec(.char(lower: ".org", upper: ".org")),
                KeySpec(.dismiss, weight: 1.45, isFunction: true),
            ],
        ],
    ]
}

// MARK: - Kernel Virtual Keyboard Client (ShengVkbdDevice, Zero-TCC HID Injection)

private final class VkbdHidClient {
    static let shared = VkbdHidClient()

    private let lock = NSLock()
    private var device: IOHIDDevice?
    private var lastOpenAttempt: TimeInterval = 0
    private var preferStrippedReportID: Bool = false

    private init() {}

    private func ioProp(_ service: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private func sendPacket(_ dev: IOHIDDevice, packet: [UInt8], stripped: Bool) -> IOReturn {
        packet.withUnsafeBufferPointer { buf -> IOReturn in
            guard let base = buf.baseAddress else { return kIOReturnBadArgument }
            if stripped {
                guard buf.count > 1 else { return kIOReturnBadArgument }
                return IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, CFIndex(7), base.advanced(by: 1), CFIndex(buf.count - 1))
            }
            return IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, CFIndex(7), base, CFIndex(buf.count))
        }
    }

    private func sendFeatureLocked(_ dev: IOHIDDevice, packet: [UInt8]) -> IOReturn {
        var kr = sendPacket(dev, packet: packet, stripped: preferStrippedReportID)
        if kr != kIOReturnSuccess {
            let alt = !preferStrippedReportID
            let kr2 = sendPacket(dev, packet: packet, stripped: alt)
            if kr2 == kIOReturnSuccess {
                preferStrippedReportID = alt
                kr = kr2
            }
        }
        return kr
    }

    private func ensureOpenLocked() -> IOHIDDevice? {
        if let dev = device { return dev }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastOpenAttempt < 0.5 { return nil }
        lastOpenAttempt = now

        guard let match = IOServiceMatching("IOHIDDevice") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        let probe: [UInt8] = [7, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            let isCtrlProp = (ioProp(service, "ShengVkbdCtrl") as? NSNumber)?.boolValue ?? false
            let vid = (ioProp(service, "VendorID") as? NSNumber)?.intValue ?? 0
            let pid = (ioProp(service, "ProductID") as? NSNumber)?.intValue ?? 0
            guard isCtrlProp || (vid == 0x27c6 && pid == 0x9969) else { continue }

            guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { continue }
            guard IOHIDDeviceOpen(dev, IOOptionBits(0)) == kIOReturnSuccess else { continue }

            if sendFeatureLocked(dev, packet: probe) == kIOReturnSuccess {
                device = dev
                return dev
            }
            IOHIDDeviceClose(dev, IOOptionBits(0))
        }
        return nil
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ensureOpenLocked() != nil
    }

    func sendKeyState(mods: UInt8, usage: UInt8) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let dev = ensureOpenLocked() else { return false }
        let pkt: [UInt8] = [7, 1, mods, usage, 0, 0, 0, 0, 0, 0, 0, 0]
        var kr = sendFeatureLocked(dev, packet: pkt)
        if kr != kIOReturnSuccess {
            IOHIDDeviceClose(dev, IOOptionBits(0))
            device = nil
            lastOpenAttempt = 0
            if let reopened = ensureOpenLocked() {
                kr = sendFeatureLocked(reopened, packet: pkt)
            }
        }
        return kr == kIOReturnSuccess
    }

    func releaseAll() {
        lock.lock()
        defer { lock.unlock() }
        guard let dev = device else { return }
        let pkt: [UInt8] = [7, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        _ = sendFeatureLocked(dev, packet: pkt)
    }
}

// MARK: - Key Synthesis

private enum KeySynthesizer {
    static let syntheticMagic: Int64 = 0x544B4231 // "TKB1"
    static var lastInjectedUptime: TimeInterval = 0

    private static let modCtrl: UInt8 = 0x01
    private static let modShift: UInt8 = 0x02
    private static let modAlt: UInt8 = 0x04
    private static let modCmd: UInt8 = 0x08

    private static func hidMods(from flags: CGEventFlags) -> UInt8 {
        var m: UInt8 = 0
        if flags.contains(.maskControl) { m |= modCtrl }
        if flags.contains(.maskShift) { m |= modShift }
        if flags.contains(.maskAlternate) { m |= modAlt }
        if flags.contains(.maskCommand) { m |= modCmd }
        return m
    }

    private static func hidUsage(forCGKeyCode code: CGKeyCode) -> UInt8? {
        switch code {
        case 0x00: return 0x04 // a
        case 0x0B: return 0x05 // b
        case 0x08: return 0x06 // c
        case 0x02: return 0x07 // d
        case 0x0E: return 0x08 // e
        case 0x03: return 0x09 // f
        case 0x05: return 0x0A // g
        case 0x04: return 0x0B // h
        case 0x22: return 0x0C // i
        case 0x26: return 0x0D // j
        case 0x28: return 0x0E // k
        case 0x25: return 0x0F // l
        case 0x2E: return 0x10 // m
        case 0x2D: return 0x11 // n
        case 0x1F: return 0x12 // o
        case 0x23: return 0x13 // p
        case 0x0C: return 0x14 // q
        case 0x0F: return 0x15 // r
        case 0x01: return 0x16 // s
        case 0x11: return 0x17 // t
        case 0x20: return 0x18 // u
        case 0x09: return 0x19 // v
        case 0x0D: return 0x1A // w
        case 0x07: return 0x1B // x
        case 0x10: return 0x1C // y
        case 0x06: return 0x1D // z
        case 0x12: return 0x1E // 1
        case 0x13: return 0x1F // 2
        case 0x14: return 0x20 // 3
        case 0x15: return 0x21 // 4
        case 0x17: return 0x22 // 5
        case 0x16: return 0x23 // 6
        case 0x1A: return 0x24 // 7
        case 0x1C: return 0x25 // 8
        case 0x19: return 0x26 // 9
        case 0x1D: return 0x27 // 0
        case 0x24: return 0x28 // Return
        case 0x35: return 0x29 // Escape
        case 0x33: return 0x2A // Backspace
        case 0x30: return 0x2B // Tab
        case 0x31: return 0x2C // Space
        case 0x1B: return 0x2D // -
        case 0x18: return 0x2E // =
        case 0x21: return 0x2F // [
        case 0x1E: return 0x30 // ]
        case 0x2A: return 0x31 // backslash
        case 0x29: return 0x33 // ;
        case 0x27: return 0x34 // '
        case 0x32: return 0x35 // `
        case 0x2B: return 0x36 // ,
        case 0x2F: return 0x37 // .
        case 0x2C: return 0x38 // /
        case 0x7C: return 0x4F // Right Arrow
        case 0x7B: return 0x50 // Left Arrow
        case 0x7D: return 0x51 // Down Arrow
        case 0x7E: return 0x52 // Up Arrow
        default: return nil
        }
    }

    private static func hidChord(forChar ch: Character) -> (usage: UInt8, mods: UInt8)? {
        guard let ascii = ch.asciiValue else { return nil }
        if ascii >= 97 && ascii <= 122 { // 'a'..'z'
            return (UInt8(0x04 + (ascii - 97)), 0)
        }
        if ascii >= 65 && ascii <= 90 { // 'A'..'Z'
            return (UInt8(0x04 + (ascii - 65)), modShift)
        }
        if ascii >= 49 && ascii <= 57 { // '1'..'9'
            return (UInt8(0x1E + (ascii - 49)), 0)
        }
        switch ch {
        case "0": return (0x27, 0)
        case "\n", "\r": return (0x28, 0)
        case "\t": return (0x2B, 0)
        case " ": return (0x2C, 0)
        case "!": return (0x1E, modShift)
        case "@": return (0x1F, modShift)
        case "#": return (0x20, modShift)
        case "$": return (0x21, modShift)
        case "%": return (0x22, modShift)
        case "^": return (0x23, modShift)
        case "&": return (0x24, modShift)
        case "*": return (0x25, modShift)
        case "(": return (0x26, modShift)
        case ")": return (0x27, modShift)
        case "-": return (0x2D, 0)
        case "_": return (0x2D, modShift)
        case "=": return (0x2E, 0)
        case "+": return (0x2E, modShift)
        case "[": return (0x2F, 0)
        case "{": return (0x2F, modShift)
        case "]": return (0x30, 0)
        case "}": return (0x30, modShift)
        case "\\": return (0x31, 0)
        case "|": return (0x31, modShift)
        case ";": return (0x33, 0)
        case ":": return (0x33, modShift)
        case "'": return (0x34, 0)
        case "\"": return (0x34, modShift)
        case "`": return (0x35, 0)
        case "~": return (0x35, modShift)
        case ",": return (0x36, 0)
        case "<": return (0x36, modShift)
        case ".": return (0x37, 0)
        case ">": return (0x37, modShift)
        case "/": return (0x38, 0)
        case "?": return (0x38, modShift)
        default: return nil
        }
    }

    @discardableResult
    private static func tapHid(usage: UInt8, mods: UInt8) -> Bool {
        lastInjectedUptime = ProcessInfo.processInfo.systemUptime
        if mods != 0 {
            guard VkbdHidClient.shared.sendKeyState(mods: mods, usage: 0) else { return false }
            usleep(3_000)
        }
        guard VkbdHidClient.shared.sendKeyState(mods: mods, usage: usage) else { return false }
        usleep(6_000)
        _ = VkbdHidClient.shared.sendKeyState(mods: 0, usage: 0)
        lastInjectedUptime = ProcessInfo.processInfo.systemUptime
        return true
    }

    private static func pasteUnicodeViaVkbd(_ text: String) -> Bool {
        guard VkbdHidClient.shared.isAvailable else { return false }
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let ok = tapHid(usage: 0x19, mods: modCmd) // Cmd+V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            if let prev = saved {
                pb.clearContents()
                pb.setString(prev, forType: .string)
            }
        }
        return ok
    }

    static func sendKeyCode(_ code: CGKeyCode, flags: CGEventFlags = []) {
        if let usage = hidUsage(forCGKeyCode: code),
           tapHid(usage: usage, mods: hidMods(from: flags)) {
            return
        }
        lastInjectedUptime = ProcessInfo.processInfo.systemUptime
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: syntheticMagic)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticMagic)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    static func sendText(_ text: String, keyCode: CGKeyCode?, commandHeld: Bool) {
        if commandHeld {
            if let code = keyCode {
                sendKeyCode(code, flags: [.maskCommand])
                return
            }
            if let first = text.first, let chord = hidChord(forChar: first),
               tapHid(usage: chord.usage, mods: modCmd) {
                return
            }
        }

        // Fast zero-TCC kernel HID path for all ASCII characters and multi-char keys (.com, .org).
        var chords: [(UInt8, UInt8)] = []
        chords.reserveCapacity(text.count)
        var allAsciiMapped = !text.isEmpty
        for ch in text {
            if let c = hidChord(forChar: ch) {
                chords.append(c)
            } else {
                allAsciiMapped = false
                break
            }
        }
        if allAsciiMapped {
            var allSent = true
            for (idx, chord) in chords.enumerated() {
                if !tapHid(usage: chord.0, mods: chord.1) {
                    allSent = false
                    break
                }
                if idx + 1 < chords.count {
                    usleep(3_000)
                }
            }
            if allSent { return }
        }

        // Non-ASCII symbols (€, £, ¥, ৳, •, …, —): paste through kernel Cmd+V when Accessibility isn't granted.
        if !AXIsProcessTrusted(), pasteUnicodeViaVkbd(text) {
            return
        }

        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }
        lastInjectedUptime = ProcessInfo.processInfo.systemUptime
        let vk = keyCode ?? 0
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: false) else {
            return
        }
        down.setIntegerValueField(.eventSourceUserData, value: syntheticMagic)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticMagic)
        down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - Tablet Display Rotation (SkyLight SLSSetDisplayRotation + MonitorPanel Fallback)

private enum DisplayRotator {
    private typealias SLSRotationFn = @convention(c) (CGDirectDisplayID, UInt32) -> CGError

    static func builtinDisplayID() -> CGDirectDisplayID {
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(8, &displays, &count) == .success {
            for i in 0..<Int(count) {
                if CGDisplayIsBuiltin(displays[i]) != 0 {
                    return displays[i]
                }
            }
        }
        return CGMainDisplayID()
    }

    static func currentRotation() -> Int {
        let raw = Int(CGDisplayRotation(builtinDisplayID()).rounded())
        let normalized = ((raw % 360) + 360) % 360
        switch normalized {
        case 45..<135: return 90
        case 135..<225: return 180
        case 225..<315: return 270
        default: return 0
        }
    }

    static func label(for degrees: Int) -> String {
        switch degrees {
        case 90: return "Portrait (90°)"
        case 180: return "Landscape Flipped (180°)"
        case 270: return "Portrait Flipped (270°)"
        default: return "Landscape (0°)"
        }
    }

    private static func findMode(width: Int, height: Int, hidpiOnly: Bool, display: CGDirectDisplayID) -> CGDisplayMode? {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(display, opts) as? [CGDisplayMode] else { return nil }
        var best: CGDisplayMode?
        var bestAreaDiff = Int.max
        for m in modes {
            let mw = m.width
            let mh = m.height
            if mw != width || mh != height { continue }
            if hidpiOnly && m.pixelWidth != mw * 2 { continue }
            let areaDiff = abs(m.pixelWidth * m.pixelHeight - width * height * 4)
            if areaDiff < bestAreaDiff {
                bestAreaDiff = areaDiff
                best = m
            }
        }
        return best
    }

    private static func preserveHiDPISize(display: CGDirectDisplayID, prevW: Int, prevH: Int, targetDeg: Int) {
        let wasLandscape = prevW >= prevH
        let nowLandscape = (targetDeg % 180 == 0)
        let tw = (wasLandscape == nowLandscape) ? prevW : prevH
        let th = (wasLandscape == nowLandscape) ? prevH : prevW
        let cur = CGDisplayCopyDisplayMode(display)
        if cur?.width == tw && cur?.height == th { return }

        guard let mode = findMode(width: tw, height: th, hidpiOnly: true, display: display)
            ?? findMode(width: tw, height: th, hidpiOnly: false, display: display) else {
            return
        }
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        guard let cfg = cfg else { return }
        CGConfigureDisplayWithDisplayMode(cfg, display, mode, nil)
        _ = CGCompleteDisplayConfiguration(cfg, CGConfigureOption(rawValue: 1))
    }

    private static func applySkyLight(display: CGDirectDisplayID, deg: Int) -> Bool {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let sym = dlsym(handle, "SLSSetDisplayRotation") else {
            return false
        }
        let fn = unsafeBitCast(sym, to: SLSRotationFn.self)
        return fn(display, UInt32(deg)) == .success
    }

    private static func applyMonitorPanel(display: CGDirectDisplayID, deg: Int) -> Bool {
        _ = dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_NOW)
        guard let mgrCls = NSClassFromString("MPDisplayMgr") as? NSObject.Type else { return false }
        let mgr = mgrCls.init()
        guard let msgSendRaw = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend") else {
            return false
        }
        typealias MsgSendObjInt = @convention(c) (AnyObject, Selector, Int32) -> AnyObject?
        typealias MsgSendVoidInt = @convention(c) (AnyObject, Selector, Int32) -> Void
        typealias MsgSendObj = @convention(c) (AnyObject, Selector) -> AnyObject?
        let msgObjInt = unsafeBitCast(msgSendRaw, to: MsgSendObjInt.self)
        let msgVoidInt = unsafeBitCast(msgSendRaw, to: MsgSendVoidInt.self)
        let msgObj = unsafeBitCast(msgSendRaw, to: MsgSendObj.self)

        let selWithID = NSSelectorFromString("displayWithID:")
        var mp: AnyObject?
        if mgr.responds(to: selWithID) {
            mp = msgObjInt(mgr, selWithID, Int32(display))
        }
        if mp == nil, mgr.responds(to: NSSelectorFromString("mainDisplay")) {
            mp = msgObj(mgr, NSSelectorFromString("mainDisplay"))
        }
        guard let displayObj = mp else { return false }
        let selSet = NSSelectorFromString("setOrientation:")
        guard displayObj.responds(to: selSet) else { return false }
        msgVoidInt(displayObj, selSet, Int32(deg))
        return true
    }

    @discardableResult
    static func setRotation(_ degrees: Int) -> Bool {
        let target = ((degrees % 360) + 360) % 360
        guard target == 0 || target == 90 || target == 180 || target == 270 else { return false }
        if currentRotation() == target { return true }

        let display = builtinDisplayID()
        let curMode = CGDisplayCopyDisplayMode(display)
        let prevW = curMode.map { $0.width } ?? Int(CGDisplayBounds(display).width)
        let prevH = curMode.map { $0.height } ?? Int(CGDisplayBounds(display).height)

        var usedMonitorPanel = false
        var ok = applySkyLight(display: display, deg: target)
        if !ok {
            usedMonitorPanel = true
            ok = applyMonitorPanel(display: display, deg: target)
        }
        guard ok else { return false }

        usleep(150_000)
        let modeAfter = CGDisplayCopyDisplayMode(display)
        let pixelChanged = modeAfter.map { m in
            m.pixelWidth != (curMode?.pixelWidth ?? m.pixelWidth) ||
            m.pixelHeight != (curMode?.pixelHeight ?? m.pixelHeight)
        } ?? false
        if usedMonitorPanel || pixelChanged {
            preserveHiDPISize(display: display, prevW: prevW, prevH: prevH, targetDeg: target)
        }
        return true
    }
}

// MARK: - Hardware Accelerometer / QSH Auto-Rotate Sensor

private enum HardwareOrientationSensor {
    struct VkbdOrient {
        let degrees: Int
        let seq: Int
        let stage: Int
        let samples: Int
    }

    struct Sample {
        let stage: Int
        let enabled: Bool
        let deviceOrient: Int
        let ax: Int
        let ay: Int
        let az: Int
        let samples: Int
    }

    @discardableResult
    static func setStreamEnabled(_ enabled: Bool) -> Bool {
        var val: Int32 = enabled ? 1 : 0
        return sysctlbyname("kern.unixnu_orient_enable", nil, nil, &val, MemoryLayout<Int32>.size) == 0
    }

    private static func readIntProp(_ service: io_service_t, _ key: String) -> Int? {
        guard let cf = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return (cf.takeRetainedValue() as? NSNumber)?.intValue
    }

    /// Primary hardware-verified orientation stream published by ShengAls.c -> ShengVkbdDevice.
    static func readVkbdOrient() -> VkbdOrient? {
        guard let match = IOServiceMatching("ShengVkbdDevice") else { return nil }
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while true {
            let entry = IOIteratorNext(it)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }
            if let degRaw = readIntProp(entry, "ShengOrient") {
                let deg = ((degRaw % 360) + 360) % 360
                let seq = readIntProp(entry, "ShengOrientSeq") ?? deg
                let stage = readIntProp(entry, "ShengOrientStage") ?? 41
                let samples = readIntProp(entry, "ShengOrientSamples") ?? 1
                return VkbdOrient(degrees: deg, seq: seq, stage: stage, samples: samples)
            }
            if let stage = readIntProp(entry, "ShengOrientStage") {
                let samples = readIntProp(entry, "ShengOrientSamples") ?? 0
                return VkbdOrient(degrees: -1, seq: -1, stage: stage, samples: samples)
            }
        }
        return nil
    }

    static func readSample() -> Sample? {
        var len: Int = 0
        guard sysctlbyname("kern.unixnu_orient", nil, &len, nil, 0) == 0, len > 1, len <= 512 else {
            return nil
        }
        var buf = [CChar](repeating: 0, count: len)
        var outLen = len
        guard sysctlbyname("kern.unixnu_orient", &buf, &outLen, nil, 0) == 0 else { return nil }
        let text = String(cString: buf)
        var kv: [String: Int] = [:]
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" }) {
            let parts = token.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let v = Int(parts[1]) {
                kv[String(parts[0])] = v
            }
        }
        guard let st = kv["st"] else { return nil }
        return Sample(
            stage: st,
            enabled: (kv["en"] ?? 0) != 0,
            deviceOrient: kv["do"] ?? -1,
            ax: kv["ax"] ?? 0,
            ay: kv["ay"] ?? 0,
            az: kv["az"] ?? 0,
            samples: kv["smp"] ?? 0
        )
    }

    /// Infer target macOS display rotation (0, 90, 180, 270) from QSH quadrant or 3-axis gravity (milli-m/s^2).
    static func targetRotation(from sample: Sample) -> Int? {
        switch sample.deviceOrient {
        case 0: return 0
        case 1: return 90
        case 2: return 180
        case 3: return 270
        default: break
        }
        guard sample.samples > 0 else { return nil }
        let ax = sample.ax
        let ay = sample.ay
        let az = sample.az
        let absX = abs(ax)
        let absY = abs(ay)
        let absZ = abs(az)
        if absZ > 8042 { return nil }
        let primaryThreshold = 5800
        let dominanceMargin = 1800
        if absY >= primaryThreshold && absY > absX + dominanceMargin {
            return ay >= 0 ? 90 : 270
        }
        if absX >= primaryThreshold && absX > absY + dominanceMargin {
            return ax >= 0 ? 0 : 180
        }
        return nil
    }
}

// MARK: - Zero-TCC Floating Edge Keyboard Pill

private final class EdgePillView: NSView {
    var onTap: (() -> Void)?
    var onDragDelta: ((NSPoint) -> Void)?
    private var startScreen: NSPoint?
    private var dragged = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height * 0.5, yRadius: rect.height * 0.5)
        (dark ? NSColor(white: 0.18, alpha: 0.86) : NSColor(white: 0.96, alpha: 0.90)).setFill()
        path.fill()
        NSColor.labelColor.withAlphaComponent(dark ? 0.28 : 0.18).setStroke()
        path.lineWidth = 1.0
        path.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .medium),
            .foregroundColor: dark ? NSColor.white : NSColor.labelColor,
        ]
        let label = "⌨" as NSString
        let sz = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: (bounds.width - sz.width) * 0.5, y: (bounds.height - sz.height) * 0.5 + 0.5), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        startScreen = NSEvent.mouseLocation
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let prev = startScreen else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - prev.x
        let dy = cur.y - prev.y
        if abs(dx) > 3 || abs(dy) > 3 { dragged = true }
        startScreen = cur
        onDragDelta?(NSPoint(x: dx, y: dy))
    }

    override func mouseUp(with event: NSEvent) {
        let wasDrag = dragged
        startScreen = nil
        dragged = false
        if !wasDrag {
            onTap?()
        }
    }
}

private final class KeyboardEdgeCapsulePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        ignoresMouseEvents = false
    }
}

// MARK: - Accessibility, Zero-TCC Cursor & Physical Keyboard Inspection

private enum SystemInspector {
    private static let editableRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
    ]

    private static let iBeamTiff: Data? = NSCursor.iBeam.image.tiffRepresentation
    private static let verticalIBeamTiff: Data? = NSCursor.iBeamCursorForVerticalLayout.image.tiffRepresentation

    static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    /// Zero-TCC editable-text heuristic: returns true whenever macOS shows an I-beam text cursor.
    static func isIBeamCursorActive() -> Bool {
        guard let cur = NSCursor.currentSystem else { return false }
        if cur === NSCursor.iBeam || cur === NSCursor.iBeamCursorForVerticalLayout {
            return true
        }
        guard let tiff = cur.image.tiffRepresentation else { return false }
        if let ref = iBeamTiff, tiff == ref { return true }
        if let vref = verticalIBeamTiff, tiff == vref { return true }
        return false
    }

    private static func ioProperty(_ service: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func isKeyboardUsageDevice(_ service: io_registry_entry_t) -> Bool {
        if let page = ioProperty(service, "PrimaryUsagePage") as? NSNumber,
           let usage = ioProperty(service, "PrimaryUsage") as? NSNumber,
           page.intValue == 1 && usage.intValue == 6 {
            return true
        }
        if let pairs = ioProperty(service, "DeviceUsagePairs") as? [[String: Any]] {
            for pair in pairs {
                let page = (pair["DeviceUsagePage"] as? NSNumber)?.intValue ?? 0
                let usage = (pair["DeviceUsage"] as? NSNumber)?.intValue ?? 0
                if page == 1 && usage == 6 {
                    return true
                }
            }
        }
        return false
    }

    static func isPhysicalKeyboardAttached() -> Bool {
        // 1. Xiaomi magnetic pogo-pin keyboard cover (stays in IORegistry when detached; check ShengCoverAttached).
        if let coverMatch = IOServiceMatching("ShengKeyboardCover") {
            let cover = IOServiceGetMatchingService(kIOMainPortDefault, coverMatch)
            if cover != 0 {
                let attached = (ioProperty(cover, "ShengCoverAttached") as? NSNumber)?.boolValue ?? false
                IOObjectRelease(cover)
                if attached { return true }
            }
        }

        // 2. Any physical USB or Bluetooth HID keyboard (GenericDesktop / Keyboard = 0x01 / 0x06)
        guard let hidMatch = IOServiceMatching("IOHIDDevice") else { return false }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, hidMatch, &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }

        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            if IOObjectConformsTo(service, "NativeHidInput") != 0 { continue }
            if IOObjectConformsTo(service, "ShengTrackpadCover") != 0 { continue }
            if IOObjectConformsTo(service, "ShengKeyboardCover") != 0 { continue }
            if IOObjectConformsTo(service, "ShengVkbdDevice") != 0 { continue }
            if (ioProperty(service, "ShengVkbdKbd") as? NSNumber)?.boolValue == true { continue }
            if (ioProperty(service, "ShengVkbdCtrl") as? NSNumber)?.boolValue == true { continue }

            guard isKeyboardUsageDevice(service) else { continue }

            let transport = (ioProperty(service, "Transport") as? String ?? "").lowercased()
            if transport.contains("virtual") || transport.contains("fifo") { continue }

            let vendorID = (ioProperty(service, "VendorID") as? NSNumber)?.intValue ?? 0
            let productID = (ioProperty(service, "ProductID") as? NSNumber)?.intValue ?? 0
            if vendorID == 0x2717 { continue } // Xiaomi Focus Pen BLE HID
            if vendorID == 0x0627 && productID == 0x0001 { continue } // ShengVkbdDevice virtual keyboard
            if vendorID == 0x27c6 && productID == 0x9969 { continue } // ShengVkbdDevice control HID

            let product = (ioProperty(service, "Product") as? String ?? "").lowercased()
            if product.contains("focus pen") || product.contains("stylus") ||
               product.contains("m80p") || product.contains("touchkeyboard") ||
               product.contains("sheng virtual") || product.contains("sheng keyboard") ||
               product.contains("virtual") || product.contains("karabiner") {
                continue
            }

            return true
        }
        return false
    }

    private static func copyAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func isAttributeSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    static func isEditableTextFocused() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        guard let rawFocused = copyAttribute(systemWide, "AXFocusedUIElement"),
              CFGetTypeID(rawFocused) == AXUIElementGetTypeID() else { return false }
        let element = rawFocused as! AXUIElement

        if let enabled = copyAttribute(element, "AXEnabled") as? NSNumber, !enabled.boolValue {
            return false
        }

        let role = copyAttribute(element, "AXRole") as? String ?? ""
        let subrole = copyAttribute(element, "AXSubrole") as? String ?? ""

        if let editable = copyAttribute(element, "AXEditable") as? NSNumber {
            if editable.boolValue { return true }
            if editableRoles.contains(role) { return false }
        }

        if editableRoles.contains(role) || subrole == "AXSearchField" {
            return true
        }

        // Catch Safari / Chrome / Electron / rich-text inputs where role is AXWebArea or AXGroup
        if role == "AXWebArea" || role == "AXGroup" || role == "AXGenericElement" || role == "AXStaticText" {
            if isAttributeSettable(element, "AXValue") {
                return true
            }
            if isAttributeSettable(element, "AXSelectedTextRange"),
               copyAttribute(element, "AXInsertionPointLineNumber") != nil {
                return true
            }
        }
        return false
    }
}

// MARK: - Writing Tools Engine (macOS Native Writing Tools + Offline Fallback)

private enum WritingToolsEngine {
    private static func copyAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success else { return nil }
        return val
    }

    private static func childElements(_ el: AXUIElement) -> [AXUIElement] {
        guard let arr = copyAttr(el, "AXChildren") as? [Any] else { return [] }
        return arr.compactMap { item in
            let ref = item as CFTypeRef
            guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return (ref as! AXUIElement)
        }
    }

    private static func titleOf(_ el: AXUIElement) -> String {
        (copyAttr(el, "AXTitle") as? String) ?? ""
    }

    private static func findMenuItem(_ root: AXUIElement, matching keywords: [String], depth: Int = 0) -> AXUIElement? {
        if depth > 5 { return nil }
        for child in childElements(root) {
            let t = titleOf(child).lowercased()
            if !t.isEmpty && keywords.contains(where: { t.contains($0) }) {
                return child
            }
            if let hit = findMenuItem(child, matching: keywords, depth: depth + 1) {
                return hit
            }
        }
        return nil
    }

    @discardableResult
    static func triggerNativeMenu(subKeywords: [String]) -> Bool {
        guard AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication else { return false }
        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        guard let rawBar = copyAttr(appEl, "AXMenuBar"),
              CFGetTypeID(rawBar) == AXUIElementGetTypeID() else { return false }
        let menuBar = rawBar as! AXUIElement

        guard let wtItem = findMenuItem(menuBar, matching: ["writing tools"]) else {
            return false
        }
        if subKeywords.isEmpty {
            if let showItem = findMenuItem(wtItem, matching: ["show writing tools"]) {
                return AXUIElementPerformAction(showItem, "AXPress" as CFString) == .success
            }
            return AXUIElementPerformAction(wtItem, "AXPress" as CFString) == .success
        }
        if let subItem = findMenuItem(wtItem, matching: subKeywords) {
            return AXUIElementPerformAction(subItem, "AXPress" as CFString) == .success
        }
        if let showItem = findMenuItem(wtItem, matching: ["show writing tools"]) {
            return AXUIElementPerformAction(showItem, "AXPress" as CFString) == .success
        }
        return false
    }

    private static func replaceWord(_ text: String, _ pattern: String, _ replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }

    static func proofreadLocally(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return input }
        // Collapse repeated horizontal spaces while keeping line breaks intact.
        while s.contains("  ") {
            s = s.replacingOccurrences(of: "  ", with: " ")
        }
        for punct in [".", ",", "!", "?", ";", ":"] {
            s = s.replacingOccurrences(of: " " + punct, with: punct)
        }
        let fixes: [(String, String)] = [
            ("\\bi\\b", "I"),
            ("\\bim\\b", "I'm"),
            ("\\bive\\b", "I've"),
            ("\\bill\\b", "I'll"),
            ("\\bdont\\b", "don't"),
            ("\\bcant\\b", "can't"),
            ("\\bwont\\b", "won't"),
            ("\\bdidnt\\b", "didn't"),
            ("\\bisnt\\b", "isn't"),
            ("\\barent\\b", "aren't"),
            ("\\bwasnt\\b", "wasn't"),
            ("\\bwerent\\b", "weren't"),
            ("\\bhasnt\\b", "hasn't"),
            ("\\bhavent\\b", "haven't"),
            ("\\bshouldnt\\b", "shouldn't"),
            ("\\bwouldnt\\b", "wouldn't"),
            ("\\bcouldnt\\b", "couldn't"),
            ("\\bthats\\b", "that's"),
            ("\\bwhats\\b", "what's"),
            ("\\byoure\\b", "you're"),
            ("\\btheyre\\b", "they're"),
            ("\\bweve\\b", "we've"),
            ("\\btheres\\b", "there's"),
            ("\\bheres\\b", "here's"),
            ("\\blets\\b", "let's"),
            ("\\bteh\\b", "the"),
            ("\\brecieve\\b", "receive"),
            ("\\bseperate\\b", "separate"),
            ("\\boccured\\b", "occurred"),
            ("\\bdefinately\\b", "definitely"),
        ]
        for (pat, rep) in fixes {
            s = replaceWord(s, pat, rep)
        }
        // Sentence-start capitalization
        var out = ""
        var capitalizeNext = true
        for ch in s {
            if capitalizeNext && ch.isLetter {
                out.append(contentsOf: String(ch).uppercased())
                capitalizeNext = false
            } else {
                out.append(ch)
                if ch == "." || ch == "!" || ch == "?" || ch == "\n" {
                    capitalizeNext = true
                } else if !ch.isWhitespace {
                    capitalizeNext = false
                }
            }
        }
        return out
    }

    static func transformLocally(_ input: String, mode: ToolPillAction) -> String {
        switch mode {
        case .proofread, .rewrite, .writingTools:
            return proofreadLocally(input)
        case .professional:
            var s = input
            let formal: [(String, String)] = [
                ("\\bu\\b", "you"),
                ("\\bur\\b", "your"),
                ("\\bpls\\b", "please"),
                ("\\bplz\\b", "please"),
                ("\\bthx\\b", "thank you"),
                ("\\bty\\b", "thank you"),
                ("\\bbtw\\b", "by the way"),
                ("\\basap\\b", "as soon as possible"),
                ("\\bfyi\\b", "for your information"),
                ("\\bidk\\b", "I am not sure"),
                ("\\bwanna\\b", "want to"),
                ("\\bgonna\\b", "going to"),
                ("\\bgotta\\b", "need to"),
                ("\\bkinda\\b", "somewhat"),
            ]
            for (pat, rep) in formal { s = replaceWord(s, pat, rep) }
            return proofreadLocally(s)
        case .concise:
            var s = input
            let trims: [(String, String)] = [
                ("\\bin order to\\b", "to"),
                ("\\bdue to the fact that\\b", "because"),
                ("\\bat this point in time\\b", "now"),
                ("\\bfor the purpose of\\b", "for"),
                ("\\bactually\\s+", ""),
                ("\\bbasically\\s+", ""),
                ("\\bliterally\\s+", ""),
                ("\\bvery\\s+", ""),
            ]
            for (pat, rep) in trims { s = replaceWord(s, pat, rep) }
            return proofreadLocally(s)
        case .friendly:
            var s = proofreadLocally(input)
            if let last = s.last, last.isLetter || last.isNumber {
                s.append("!")
            }
            return s
        case .caseCycle:
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return input }
            if input == input.lowercased() {
                return proofreadLocally(input)
            } else if input == input.uppercased() {
                return input.lowercased()
            } else if input == input.localizedCapitalized {
                return input.uppercased()
            } else {
                return input.localizedCapitalized
            }
        default:
            return input
        }
    }

    static func runLocalClipboardTransform(mode: ToolPillAction) {
        let pb = NSPasteboard.general
        let savedText = pb.string(forType: .string)
        let beforeCount = pb.changeCount

        // First copy current selection (Cmd+C).
        KeySynthesizer.sendKeyCode(0x08, flags: [.maskCommand])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            let applyAndRestore: (String) -> Void = { original in
                let updated = transformLocally(original, mode: mode)
                if updated != original {
                    pb.clearContents()
                    pb.setString(updated, forType: .string)
                    KeySynthesizer.sendKeyCode(0x09, flags: [.maskCommand]) // Cmd+V
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    if let saved = savedText {
                        pb.clearContents()
                        pb.setString(saved, forType: .string)
                    }
                }
            }

            if pb.changeCount != beforeCount, let grabbed = pb.string(forType: .string), !grabbed.isEmpty {
                applyAndRestore(grabbed)
                return
            }

            // Nothing selected yet: select all in the active text field (Cmd+A), then copy (Cmd+C).
            let count2 = pb.changeCount
            KeySynthesizer.sendKeyCode(0x00, flags: [.maskCommand])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                KeySynthesizer.sendKeyCode(0x08, flags: [.maskCommand])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    if pb.changeCount != count2, let grabbed = pb.string(forType: .string), !grabbed.isEmpty {
                        applyAndRestore(grabbed)
                    } else if let saved = savedText {
                        pb.clearContents()
                        pb.setString(saved, forType: .string)
                    }
                }
            }
        }
    }

    static func perform(_ action: ToolPillAction) {
        switch action {
        case .selectAll:
            KeySynthesizer.sendKeyCode(0x00, flags: [.maskCommand]) // Cmd+A
        case .paste:
            KeySynthesizer.sendKeyCode(0x09, flags: [.maskCommand]) // Cmd+V
        case .undo:
            KeySynthesizer.sendKeyCode(0x06, flags: [.maskCommand]) // Cmd+Z
        case .caseCycle:
            runLocalClipboardTransform(mode: .caseCycle)
        case .writingTools:
            if !triggerNativeMenu(subKeywords: []) {
                runLocalClipboardTransform(mode: .proofread)
            }
        case .proofread:
            if !triggerNativeMenu(subKeywords: ["proofread"]) {
                runLocalClipboardTransform(mode: .proofread)
            }
        case .rewrite:
            if !triggerNativeMenu(subKeywords: ["rewrite"]) {
                runLocalClipboardTransform(mode: .rewrite)
            }
        case .friendly:
            if !triggerNativeMenu(subKeywords: ["friendly"]) {
                runLocalClipboardTransform(mode: .friendly)
            }
        case .professional:
            if !triggerNativeMenu(subKeywords: ["professional"]) {
                runLocalClipboardTransform(mode: .professional)
            }
        case .concise:
            if !triggerNativeMenu(subKeywords: ["concise"]) {
                runLocalClipboardTransform(mode: .concise)
            }
        }
    }
}

// MARK: - Main Application Controller

final class TouchKeyboardController: NSObject, NSApplicationDelegate {
    private enum PrefKeys {
        static let autoPopup = "AutoPopupEnabled"
        static let hideWithPhysicalKeyboard = "HideWhenPhysicalKeyboardAttached"
        static let autoRotate = "AutoRotateEnabled"
        static let rotationLocked = "RotationLocked"
        static let showFloatingPill = "ShowFloatingKeyboardPill"
    }

    private var statusItem: NSStatusItem!
    private var rotationStatusItem: NSStatusItem!
    private var rotationContextMenu: NSMenu!
    private var statusInfoItem: NSMenuItem!
    private var togglePanelItem: NSMenuItem!
    private var autoPopupItem: NSMenuItem!
    private var floatingPillItem: NSMenuItem!
    private var hideWithPhysicalItem: NSMenuItem!
    private var autoRotateItem: NSMenuItem!
    private var rotationLockItem: NSMenuItem!
    private var quickRotateItem: NSMenuItem!
    private var rotationItems: [Int: NSMenuItem] = [:]
    private var rotMenuLockItem: NSMenuItem!
    private var rotMenuAutoItem: NSMenuItem!
    private var rotMenuSensorItem: NSMenuItem!
    private var rotMenuAngles: [Int: NSMenuItem] = [:]

    private var panel: TouchKeyboardPanel!
    private var edgeCapsule: KeyboardEdgeCapsulePanel!
    private var edgePillOrigin: NSPoint?
    private var glassView: NSVisualEffectView!
    private var dragBar: DragBarView!
    private var toolsBar: WritingToolsBarView!
    private var rowsContainer: NSView!
    private var keyButtons: [KeyButtonView] = []

    private var currentPage: Int = 0
    private var shiftMode: ShiftMode = .off
    private var lastShiftTapTime: TimeInterval = 0
    private var commandHeld: Bool = false

    private var panelShown: Bool = false
    private var manualShowOverride: Bool = false
    private var manualDismissed: Bool = false
    private var openedByIBeam: Bool = false
    private var mouseDownWasIBeam: Bool = false
    private var customOrigin: NSPoint?
    private var nonEditableSince: TimeInterval?

    private var pollTimer: Timer?
    private var orientTimer: Timer?
    private var globalMouseMonitor: Any?
    private var globalKeyMonitor: Any?
    private var displayAsleep: Bool = false
    private var screenLocked: Bool = false
    private var savedRotationBeforeLock: Int = 0
    private var pendingAutoDeg: Int?
    private var pendingAutoSince: TimeInterval = 0
    private var lastOrientSeq: Int = -1
    private var cachedPhysAttached: Bool = false
    private var lastPhysCheckUptime: TimeInterval = -100

    private var autoPopupEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: PrefKeys.autoPopup) == nil { return true }
            return UserDefaults.standard.bool(forKey: PrefKeys.autoPopup)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: PrefKeys.autoPopup)
        }
    }

    private var showFloatingPill: Bool {
        get {
            if UserDefaults.standard.object(forKey: PrefKeys.showFloatingPill) == nil { return true }
            return UserDefaults.standard.bool(forKey: PrefKeys.showFloatingPill)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: PrefKeys.showFloatingPill)
        }
    }

    private var hideWhenPhysicalKeyboardAttached: Bool {
        get {
            if UserDefaults.standard.object(forKey: PrefKeys.hideWithPhysicalKeyboard) == nil { return true }
            return UserDefaults.standard.bool(forKey: PrefKeys.hideWithPhysicalKeyboard)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: PrefKeys.hideWithPhysicalKeyboard)
        }
    }

    private var autoRotateEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: PrefKeys.autoRotate) == nil { return true }
            return UserDefaults.standard.bool(forKey: PrefKeys.autoRotate)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: PrefKeys.autoRotate)
        }
    }

    private var rotationLocked: Bool {
        get {
            if UserDefaults.standard.object(forKey: PrefKeys.rotationLocked) == nil { return false }
            return UserDefaults.standard.bool(forKey: PrefKeys.rotationLocked)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: PrefKeys.rotationLocked)
        }
    }

    private func isPhysicalKeyboardAttachedCached(forceRefresh: Bool = false) -> Bool {
        guard hideWhenPhysicalKeyboardAttached else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        if forceRefresh || (now - lastPhysCheckUptime) >= 4.0 {
            cachedPhysAttached = SystemInspector.isPhysicalKeyboardAttached()
            lastPhysCheckUptime = now
        }
        return cachedPhysAttached
    }

    private func defaultEdgePillFrame() -> NSRect {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        return NSRect(x: visible.maxX - 62, y: visible.minY + 18, width: 48, height: 36)
    }

    private func buildEdgeCapsule() {
        let frame = defaultEdgePillFrame()
        edgeCapsule = KeyboardEdgeCapsulePanel(frame: frame)
        let pill = EdgePillView(frame: NSRect(origin: .zero, size: frame.size))
        pill.autoresizingMask = [.width, .height]
        pill.onTap = { [weak self] in
            self?.togglePanelManual()
        }
        pill.onDragDelta = { [weak self] delta in
            guard let self = self else { return }
            var origin = self.edgeCapsule.frame.origin
            origin.x += delta.x
            origin.y += delta.y
            self.edgeCapsule.setFrameOrigin(origin)
            self.edgePillOrigin = origin
        }
        edgeCapsule.contentView = pill
    }

    private func updateEdgeCapsuleVisibility(physicalAttached: Bool? = nil) {
        guard edgeCapsule != nil else { return }
        let phys = physicalAttached ?? isPhysicalKeyboardAttachedCached()
        let shouldShow = showFloatingPill && !panelShown && !displayAsleep && !screenLocked && !phys
        if shouldShow {
            if !edgeCapsule.isVisible {
                if let custom = edgePillOrigin {
                    edgeCapsule.setFrameOrigin(custom)
                } else {
                    edgeCapsule.setFrame(defaultEdgePillFrame(), display: false)
                }
                edgeCapsule.orderFrontRegardless()
            }
        } else if edgeCapsule.isVisible {
            edgeCapsule.orderOut(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildStatusMenu()
        buildRotationStatusItem()
        buildPanel()
        buildEdgeCapsule()
        installObservers()

        // Never show a macOS Accessibility permission prompt on boot:
        // kernel HID typing, I-beam text-box click auto-popup, and the floating pill all work zero-TCC.
        let trusted = SystemInspector.isAccessibilityTrusted(prompt: false)
        let physAttached = isPhysicalKeyboardAttachedCached(forceRefresh: true)
        updateStatusMenu(trusted: trusted, physicalAttached: physAttached)
        updateEdgeCapsuleVisibility(physicalAttached: physAttached)
        startPollTimer()
        syncAutoRotateState()
    }

    func applicationWillTerminate(_ notification: Notification) {
        VkbdHidClient.shared.releaseAll()
        stopOrientTimer()
        HardwareOrientationSensor.setStreamEnabled(false)
    }

    private func startPollTimer() {
        guard pollTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.evaluateFocusState()
        }
        timer.tolerance = 0.5
        pollTimer = timer
    }

    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func startOrientTimer() {
        guard orientTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            self?.pollHardwareOrientation()
        }
        timer.tolerance = 0.10
        orientTimer = timer
    }

    private func stopOrientTimer() {
        orientTimer?.invalidate()
        orientTimer = nil
        pendingAutoDeg = nil
    }

    private func syncAutoRotateState() {
        let shouldRun = autoRotateEnabled && !rotationLocked && !displayAsleep && !screenLocked
        HardwareOrientationSensor.setStreamEnabled(shouldRun)
        if shouldRun {
            startOrientTimer()
        } else {
            stopOrientTimer()
        }
        updateRotationUI()
    }

    private func pollHardwareOrientation() {
        guard autoRotateEnabled, !rotationLocked, !displayAsleep, !screenLocked else { return }

        // Primary path: hardware-verified ShengAls.c -> ShengVkbdDevice IORegistry orientation (already dwelled & filtered).
        if let vkbd = HardwareOrientationSensor.readVkbdOrient() {
            if let item = rotMenuSensorItem {
                if vkbd.degrees >= 0 {
                    item.title = "Sensor Live (\(vkbd.degrees)°, \(vkbd.samples) samples)"
                } else if vkbd.stage >= 21 {
                    item.title = "Sensor Armed (\(vkbd.samples) samples)"
                } else {
                    item.title = "Sensor Initializing (st=\(vkbd.stage))"
                }
            }
            if vkbd.degrees >= 0 && vkbd.seq != lastOrientSeq {
                lastOrientSeq = vkbd.seq
                if [0, 90, 180, 270].contains(vkbd.degrees) && DisplayRotator.currentRotation() != vkbd.degrees {
                    savedRotationBeforeLock = 0
                    DisplayRotator.setRotation(vkbd.degrees)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                        self?.screenChanged()
                    }
                }
            }
            return
        }

        // Fallback path: kern.unixnu_orient sysctl
        guard let sample = HardwareOrientationSensor.readSample() else { return }
        updateRotationSensorLabel(sample: sample)
        guard let target = HardwareOrientationSensor.targetRotation(from: sample) else {
            pendingAutoDeg = nil
            return
        }
        let current = DisplayRotator.currentRotation()
        if target == current {
            pendingAutoDeg = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if pendingAutoDeg != target {
            pendingAutoDeg = target
            pendingAutoSince = now
            return
        }
        if (now - pendingAutoSince) >= 0.45 {
            pendingAutoDeg = nil
            savedRotationBeforeLock = 0
            DisplayRotator.setRotation(target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.screenChanged()
            }
        }
    }

    private func buildRotationStatusItem() {
        rotationStatusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = rotationStatusItem.button {
            btn.target = self
            btn.action = #selector(rotationStatusButtonClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let menu = NSMenu(title: "Display Rotation")
        rotMenuSensorItem = NSMenuItem(title: "Auto-Rotate Ready", action: nil, keyEquivalent: "")
        rotMenuSensorItem.isEnabled = false
        menu.addItem(rotMenuSensorItem)
        menu.addItem(.separator())

        rotMenuLockItem = NSMenuItem(title: "Lock Display Rotation", action: #selector(toggleRotationLock), keyEquivalent: "")
        rotMenuLockItem.target = self
        menu.addItem(rotMenuLockItem)

        rotMenuAutoItem = NSMenuItem(title: "Auto-Rotate (Hardware Sensor)", action: #selector(toggleAutoRotate), keyEquivalent: "")
        rotMenuAutoItem.target = self
        menu.addItem(rotMenuAutoItem)

        menu.addItem(.separator())
        for deg in [0, 90, 180, 270] {
            let item = NSMenuItem(title: DisplayRotator.label(for: deg), action: #selector(selectOrientation(_:)), keyEquivalent: "")
            item.target = self
            item.tag = deg
            menu.addItem(item)
            rotMenuAngles[deg] = item
        }
        rotationContextMenu = menu
        updateRotationUI()
    }

    private func updateRotationSensorLabel(sample: HardwareOrientationSensor.Sample?) {
        guard let item = rotMenuSensorItem else { return }
        if rotationLocked {
            item.title = "Rotation Locked (Sensor Off)"
        } else if !autoRotateEnabled {
            item.title = "Auto-Rotate Off (Manual)"
        } else if let s = sample {
            if s.samples > 0 {
                item.title = "Sensor Live (do=\(s.deviceOrient), \(s.samples) samples)"
            } else if s.stage >= 4 {
                item.title = "Sensor Armed (Tilt Tablet)"
            } else {
                item.title = "Sensor Initializing (st=\(s.stage))"
            }
        } else {
            item.title = "Auto-Rotate Active"
        }
    }

    private func updateRotationUI() {
        let locked = rotationLocked || !autoRotateEnabled
        dragBar?.rotationLocked = locked
        if let btn = rotationStatusItem?.button {
            let symName = locked ? "lock.rotation" : "lock.rotation.open"
            let img = NSImage(systemSymbolName: symName, accessibilityDescription: locked ? "Rotation Locked" : "Auto-Rotate Unlocked")
            img?.isTemplate = true
            btn.image = img
            if img == nil { btn.title = locked ? "RL" : "AR" }
            btn.toolTip = locked
                ? "Display Rotation Locked (Click to Unlock, Right-Click for Menu)"
                : "Auto-Rotate Unlocked (Click to Lock Rotation, Right-Click for Menu)"
        }
        rotMenuLockItem?.state = rotationLocked ? .on : .off
        rotMenuAutoItem?.state = autoRotateEnabled ? .on : .off
        rotationLockItem?.state = rotationLocked ? .on : .off
        autoRotateItem?.state = autoRotateEnabled ? .on : .off
        let rot = DisplayRotator.currentRotation()
        for (deg, item) in rotMenuAngles {
            item.state = (deg == rot) ? .on : .off
        }
        updateRotationSensorLabel(sample: nil)
    }

    @objc private func rotationStatusButtonClicked(_ sender: NSStatusBarButton) {
        let isRightClick = NSApp.currentEvent?.type == .rightMouseUp
            || (NSApp.currentEvent?.modifierFlags.contains(.control) ?? false)
        if isRightClick {
            updateRotationUI()
            rotationStatusItem.menu = rotationContextMenu
            rotationStatusItem.button?.performClick(nil)
            rotationStatusItem.menu = nil
        } else {
            toggleRotationLock()
        }
    }

    private func buildStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Touch Keyboard")
            if btn.image == nil { btn.title = "KB" }
            btn.toolTip = "Touch Keyboard & Screen Rotation"
        }

        let menu = NSMenu(title: "Touch Keyboard")
        statusInfoItem = NSMenuItem(title: "Touch Keyboard Ready", action: nil, keyEquivalent: "")
        statusInfoItem.isEnabled = false
        menu.addItem(statusInfoItem)
        menu.addItem(.separator())

        togglePanelItem = NSMenuItem(title: "Show Keyboard", action: #selector(togglePanelManual), keyEquivalent: "")
        togglePanelItem.target = self
        menu.addItem(togglePanelItem)

        autoPopupItem = NSMenuItem(title: "Auto-Popup on Text Boxes", action: #selector(toggleAutoPopup), keyEquivalent: "")
        autoPopupItem.target = self
        menu.addItem(autoPopupItem)

        floatingPillItem = NSMenuItem(title: "Show Floating Keyboard Pill", action: #selector(toggleFloatingPill), keyEquivalent: "")
        floatingPillItem.target = self
        menu.addItem(floatingPillItem)

        hideWithPhysicalItem = NSMenuItem(title: "Hide When Physical Keyboard Attached", action: #selector(toggleHideWithPhysical), keyEquivalent: "")
        hideWithPhysicalItem.target = self
        menu.addItem(hideWithPhysicalItem)

        let resetPosItem = NSMenuItem(title: "Reset Keyboard Position", action: #selector(resetPosition), keyEquivalent: "")
        resetPosItem.target = self
        menu.addItem(resetPosItem)

        menu.addItem(.separator())

        rotationLockItem = NSMenuItem(title: "Lock Display Rotation", action: #selector(toggleRotationLock), keyEquivalent: "")
        rotationLockItem.target = self
        menu.addItem(rotationLockItem)

        autoRotateItem = NSMenuItem(title: "Auto-Rotate (Hardware Sensor)", action: #selector(toggleAutoRotate), keyEquivalent: "")
        autoRotateItem.target = self
        menu.addItem(autoRotateItem)

        quickRotateItem = NSMenuItem(title: "Rotate to Portrait (90°)", action: #selector(togglePortraitLandscape), keyEquivalent: "")
        quickRotateItem.target = self
        menu.addItem(quickRotateItem)

        let orientationParent = NSMenuItem(title: "Screen Orientation", action: nil, keyEquivalent: "")
        let orientationMenu = NSMenu(title: "Screen Orientation")
        for deg in [0, 90, 180, 270] {
            let item = NSMenuItem(title: DisplayRotator.label(for: deg), action: #selector(selectOrientation(_:)), keyEquivalent: "")
            item.target = self
            item.tag = deg
            orientationMenu.addItem(item)
            rotationItems[deg] = item
        }
        orientationParent.submenu = orientationMenu
        menu.addItem(orientationParent)

        menu.addItem(.separator())

        let lockKbItem = NSMenuItem(title: "Lock Screen Keyboard Settings…", action: #selector(openLockScreenSettings), keyEquivalent: "")
        lockKbItem.target = self
        menu.addItem(lockKbItem)

        let axItem = NSMenuItem(title: "Open Accessibility Settings…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        axItem.target = self
        menu.addItem(axItem)

        let quitItem = NSMenuItem(title: "Quit Touch Keyboard", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func defaultPanelFrame() -> NSRect {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let isPortrait = visible.height > visible.width
        let maxW = max(360, visible.width - (isPortrait ? 16 : 24))
        let width: CGFloat
        let height: CGFloat
        if isPortrait {
            width = min(maxW, 920)
            height = 316
        } else {
            width = min(max(visible.width * 0.84, min(720, maxW)), min(1080, maxW))
            height = 328
        }
        let x = visible.midX - width * 0.5
        let y = visible.minY + 12
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func buildPanel() {
        let frame = defaultPanelFrame()
        panel = TouchKeyboardPanel(frame: frame)

        glassView = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        glassView.autoresizingMask = [.width, .height]
        glassView.material = .hudWindow
        glassView.blendingMode = .behindWindow
        glassView.state = .active
        glassView.wantsLayer = true
        glassView.layer?.cornerRadius = 18
        glassView.layer?.masksToBounds = true
        glassView.layer?.borderWidth = 0.75
        glassView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        dragBar = DragBarView(frame: NSRect(x: 0, y: frame.height - 20, width: frame.width, height: 20))
        dragBar.autoresizingMask = [.width, .minYMargin]
        dragBar.rotationLocked = rotationLocked || !autoRotateEnabled
        dragBar.onDragDelta = { [weak self] delta in
            guard let self = self else { return }
            var origin = self.panel.frame.origin
            origin.x += delta.x
            origin.y += delta.y
            self.panel.setFrameOrigin(origin)
            self.customOrigin = origin
        }
        dragBar.onDoubleClick = { [weak self] in
            self?.resetPosition()
        }
        dragBar.onRotateTap = { [weak self] in
            self?.togglePortraitLandscape()
        }
        dragBar.onRotationLockTap = { [weak self] in
            self?.toggleRotationLock()
        }
        glassView.addSubview(dragBar)

        toolsBar = WritingToolsBarView(frame: NSRect(x: 10, y: frame.height - 50, width: frame.width - 20, height: 28))
        toolsBar.autoresizingMask = [.width, .minYMargin]
        toolsBar.onAction = { action in
            WritingToolsEngine.perform(action)
        }
        glassView.addSubview(toolsBar)

        rowsContainer = NSView(frame: NSRect(x: 10, y: 10, width: frame.width - 20, height: frame.height - 64))
        rowsContainer.autoresizingMask = [.width, .height]
        glassView.addSubview(rowsContainer)

        panel.contentView = glassView
        rebuildKeys()
    }

    private func rebuildKeys() {
        rowsContainer.subviews.forEach { $0.removeFromSuperview() }
        keyButtons.removeAll()

        let rows = KeyboardLayouts.pages[currentPage]
        let totalW = rowsContainer.bounds.width
        let totalH = rowsContainer.bounds.height
        let rowGap: CGFloat = 6
        let keyGap: CGFloat = 5.5

        // Row 0 is slightly shorter (compact number & arrow strip)
        let rowWeights: [CGFloat] = [0.78, 1.0, 1.0, 1.0, 1.0]
        let sumRowWeights = rowWeights.reduce(0, +)
        let usableH = totalH - rowGap * CGFloat(rows.count - 1)

        var yCursor = totalH
        for (rowIdx, row) in rows.enumerated() {
            let rh = usableH * (rowWeights[rowIdx] / sumRowWeights)
            yCursor -= rh
            let totalKeyWeight = row.reduce(CGFloat(0)) { $0 + $1.weight }
            let usableW = totalW - keyGap * CGFloat(row.count - 1)
            var xCursor: CGFloat = 0

            for spec in row {
                let kw = usableW * (spec.weight / totalKeyWeight)
                let btn = KeyButtonView(spec: spec)
                btn.frame = NSRect(x: xCursor, y: yCursor, width: kw, height: rh)
                btn.onPress = { [weak self] pressedSpec in
                    self?.handleKeyPress(pressedSpec)
                }
                rowsContainer.addSubview(btn)
                keyButtons.append(btn)
                xCursor += kw + keyGap
            }
            yCursor -= rowGap
        }
        refreshKeyLabels()
    }

    private func refreshKeyLabels() {
        let shifted = (shiftMode != .off)
        for btn in keyButtons {
            switch btn.spec.action {
            case .char(let lower, let upper, _):
                btn.displayTitle = shifted ? upper : lower
                btn.isActiveHighlight = false
                btn.isAccent = false
            case .special(let title, _, _, let accent):
                btn.displayTitle = title
                btn.isActiveHighlight = false
                btn.isAccent = accent
            case .shift:
                btn.displayTitle = (shiftMode == .capsLock) ? "⇪" : "⇧"
                btn.isActiveHighlight = shifted
                btn.isAccent = false
            case .switchPage(let target):
                btn.displayTitle = target == 0 ? "ABC" : (target == 1 ? "123" : "#+=")
                btn.isActiveHighlight = false
                btn.isAccent = false
            case .commandToggle:
                btn.displayTitle = "⌘"
                btn.isActiveHighlight = commandHeld
                btn.isAccent = false
            case .dismiss:
                btn.displayTitle = "⌨︎▾"
                btn.isActiveHighlight = false
                btn.isAccent = false
            }
        }
    }

    private func handleKeyPress(_ spec: KeySpec) {
        switch spec.action {
        case .char(let lower, let upper, let keyCode):
            let text = (shiftMode != .off) ? upper : lower
            KeySynthesizer.sendText(text, keyCode: keyCode, commandHeld: commandHeld)
            if shiftMode == .once {
                shiftMode = .off
            }
            if commandHeld {
                commandHeld = false
            }
            refreshKeyLabels()

        case .special(_, let code, _, _):
            var flags: CGEventFlags = []
            if commandHeld { flags.insert(.maskCommand) }
            if shiftMode != .off { flags.insert(.maskShift) }
            KeySynthesizer.sendKeyCode(code, flags: flags)
            if shiftMode == .once { shiftMode = .off }
            if commandHeld { commandHeld = false }
            refreshKeyLabels()

        case .shift:
            let now = ProcessInfo.processInfo.systemUptime
            if shiftMode == .off {
                shiftMode = .once
            } else if shiftMode == .once && (now - lastShiftTapTime) < 0.45 {
                shiftMode = .capsLock
            } else {
                shiftMode = .off
            }
            lastShiftTapTime = now
            refreshKeyLabels()

        case .switchPage(let target):
            currentPage = max(0, min(KeyboardLayouts.pages.count - 1, target))
            if currentPage != 0 && shiftMode == .once { shiftMode = .off }
            rebuildKeys()

        case .commandToggle:
            commandHeld.toggle()
            refreshKeyLabels()

        case .dismiss:
            manualShowOverride = false
            manualDismissed = true
            hidePanel()
        }
    }

    private func installObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            self,
            selector: #selector(appChanged),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleDisplaySleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleDisplaySleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleDisplayWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleDisplayWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        let distCenter = DistributedNotificationCenter.default()
        distCenter.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        distCenter.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        // Zero-TCC text-box click detector: monitor mouseDown + mouseUp globally (works without Accessibility).
        // Pops Touch Keyboard open immediately whenever the user taps/clicks an I-beam text field (or AX editable field).
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self = self, !self.displayAsleep, !self.screenLocked else { return }
            let loc = NSEvent.mouseLocation
            if self.panelShown && self.panel.frame.contains(loc) { return }
            if self.edgeCapsule != nil && self.edgeCapsule.isVisible && self.edgeCapsule.frame.contains(loc) { return }

            if event.type == .leftMouseDown {
                self.mouseDownWasIBeam = SystemInspector.isIBeamCursorActive()
                return
            }

            let downIBeam = self.mouseDownWasIBeam
            self.mouseDownWasIBeam = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self = self, !self.displayAsleep, !self.screenLocked else { return }
                let physAttached = self.isPhysicalKeyboardAttachedCached(forceRefresh: true)
                let trusted = SystemInspector.isAccessibilityTrusted(prompt: false)
                let iBeamNow = downIBeam || SystemInspector.isIBeamCursorActive()
                let axEditable = trusted ? SystemInspector.isEditableTextFocused() : false
                let hitText = iBeamNow || axEditable

                if self.autoPopupEnabled && !physAttached && hitText {
                    self.manualDismissed = false
                    self.openedByIBeam = iBeamNow && !axEditable
                    if !self.panelShown {
                        self.showPanel()
                    }
                } else if !trusted && self.openedByIBeam && !self.manualShowOverride && self.panelShown && !hitText {
                    self.openedByIBeam = false
                    self.hidePanel()
                }
                self.evaluateFocusState()
            }
        }
        // Hide immediately if the user types on any physical keyboard (USB, Bluetooth, or pogo-pin cover).
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self = self, !self.displayAsleep else { return }
            let tag = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
            if tag == KeySynthesizer.syntheticMagic { return }
            if (ProcessInfo.processInfo.systemUptime - KeySynthesizer.lastInjectedUptime) < 0.45 { return }
            if self.hideWhenPhysicalKeyboardAttached {
                self.manualShowOverride = false
                self.openedByIBeam = false
                self.manualDismissed = true
                if self.panelShown { self.hidePanel() }
            }
        }
    }

    @objc private func handleScreenLocked() {
        screenLocked = true
        syncAutoRotateState()
        if panelShown { hidePanel() }
        updateEdgeCapsuleVisibility()
    }

    @objc private func handleScreenUnlocked() {
        screenLocked = false
        savedRotationBeforeLock = 0
        syncAutoRotateState()
        updateEdgeCapsuleVisibility()
        evaluateFocusState()
    }

    @objc private func handleDisplaySleep() {
        displayAsleep = true
        stopPollTimer()
        syncAutoRotateState()
        if panelShown { hidePanel() }
        updateEdgeCapsuleVisibility()
    }

    @objc private func handleDisplayWake() {
        displayAsleep = false
        startPollTimer()
        syncAutoRotateState()
        let phys = isPhysicalKeyboardAttachedCached(forceRefresh: true)
        updateEdgeCapsuleVisibility(physicalAttached: phys)
        evaluateFocusState()
    }

    @objc private func appChanged() {
        guard !displayAsleep else { return }
        manualDismissed = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.evaluateFocusState()
        }
    }

    @objc private func screenChanged() {
        customOrigin = nil
        edgePillOrigin = nil
        let target = defaultPanelFrame()
        panel.setFrame(target, display: true)
        rebuildKeys()
        if edgeCapsule != nil {
            edgeCapsule.setFrame(defaultEdgePillFrame(), display: true)
        }
        let trusted = SystemInspector.isAccessibilityTrusted(prompt: false)
        let physAttached = isPhysicalKeyboardAttachedCached(forceRefresh: true)
        updateStatusMenu(trusted: trusted, physicalAttached: physAttached)
        updateEdgeCapsuleVisibility(physicalAttached: physAttached)
    }

    private func evaluateFocusState() {
        guard !displayAsleep, !screenLocked else { return }
        let trusted = SystemInspector.isAccessibilityTrusted(prompt: false)
        let physAttached = isPhysicalKeyboardAttachedCached()
        updateStatusMenu(trusted: trusted, physicalAttached: physAttached)
        updateEdgeCapsuleVisibility(physicalAttached: physAttached)

        if hideWhenPhysicalKeyboardAttached && physAttached {
            openedByIBeam = false
            if panelShown { hidePanel() }
            return
        }

        if manualShowOverride {
            if !panelShown { showPanel() }
            return
        }

        guard autoPopupEnabled else {
            if panelShown { hidePanel() }
            return
        }

        // Without Accessibility permission, zero-TCC I-beam click detection & floating pill manage open/close cleanly.
        if !trusted {
            return
        }

        let editable = SystemInspector.isEditableTextFocused()
        if editable {
            nonEditableSince = nil
            if !manualDismissed && !panelShown {
                showPanel()
            }
        } else if !openedByIBeam {
            manualDismissed = false
            let now = ProcessInfo.processInfo.systemUptime
            if nonEditableSince == nil {
                nonEditableSince = now
            } else if panelShown && (now - (nonEditableSince ?? now)) >= 0.25 {
                hidePanel()
            }
        }
    }

    private func showPanel() {
        var target = defaultPanelFrame()
        if let custom = customOrigin {
            target.origin = custom
        }
        let start = NSRect(x: target.origin.x, y: target.origin.y - 26, width: target.width, height: target.height)
        panel.alphaValue = 0
        panel.setFrame(start, display: false)
        panel.orderFrontRegardless()
        panelShown = true
        togglePanelItem.title = "Hide Keyboard"
        updateEdgeCapsuleVisibility()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
    }

    private func hidePanel() {
        guard panelShown else { return }
        panelShown = false
        openedByIBeam = false
        togglePanelItem.title = "Show Keyboard"
        let current = panel.frame
        let end = NSRect(x: current.origin.x, y: current.origin.y - 22, width: current.width, height: current.height)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.13
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(end, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, !self.panelShown else { return }
                self.panel.orderOut(nil)
                self.updateEdgeCapsuleVisibility()
            }
        })
    }

    private func updateStatusMenu(trusted: Bool, physicalAttached: Bool = false) {
        autoPopupItem.state = autoPopupEnabled ? .on : .off
        floatingPillItem?.state = showFloatingPill ? .on : .off
        hideWithPhysicalItem.state = hideWhenPhysicalKeyboardAttached ? .on : .off
        updateRotationUI()

        let rot = DisplayRotator.currentRotation()
        for (deg, item) in rotationItems {
            item.state = (deg == rot) ? .on : .off
        }
        quickRotateItem.title = (rot == 90 || rot == 270)
            ? "Rotate to Landscape (0°)"
            : "Rotate to Portrait (90°)"

        let rotShort = (rot == 90 || rot == 270) ? "Portrait \(rot)°" : "Landscape \(rot)°"
        let lockTag = (rotationLocked || !autoRotateEnabled) ? "Locked" : "Auto"
        let vkbdReady = VkbdHidClient.shared.isAvailable
        if !autoPopupEnabled {
            statusInfoItem.title = "Auto-Popup Off · \(rotShort) (\(lockTag))"
        } else if hideWhenPhysicalKeyboardAttached && physicalAttached {
            statusInfoItem.title = "Paused (Physical Keyboard) · \(rotShort) (\(lockTag))"
        } else if !trusted {
            let prefix = vkbdReady ? "Kernel HID + Click-to-Type Ready" : "Click-to-Type Ready"
            statusInfoItem.title = "\(prefix) · \(rotShort) (\(lockTag))"
        } else {
            let prefix = vkbdReady ? "Kernel HID + Auto-Popup Active" : "Auto-Popup Active"
            statusInfoItem.title = "\(prefix) · \(rotShort) (\(lockTag))"
        }
    }

    @objc private func togglePanelManual() {
        if panelShown {
            manualShowOverride = false
            openedByIBeam = false
            manualDismissed = true
            hidePanel()
        } else {
            manualShowOverride = true
            openedByIBeam = false
            manualDismissed = false
            showPanel()
        }
    }

    @objc private func toggleAutoPopup() {
        autoPopupEnabled.toggle()
        manualShowOverride = false
        openedByIBeam = false
        manualDismissed = false
        evaluateFocusState()
    }

    @objc private func toggleFloatingPill() {
        showFloatingPill.toggle()
        updateEdgeCapsuleVisibility()
        evaluateFocusState()
    }

    @objc private func toggleHideWithPhysical() {
        hideWhenPhysicalKeyboardAttached.toggle()
        _ = isPhysicalKeyboardAttachedCached(forceRefresh: true)
        evaluateFocusState()
    }

    @objc private func toggleRotationLock() {
        rotationLocked.toggle()
        if !rotationLocked && !autoRotateEnabled {
            autoRotateEnabled = true
        }
        syncAutoRotateState()
        evaluateFocusState()
    }

    @objc private func toggleAutoRotate() {
        autoRotateEnabled.toggle()
        if autoRotateEnabled {
            rotationLocked = false
        }
        syncAutoRotateState()
        evaluateFocusState()
    }

    @objc private func togglePortraitLandscape() {
        let cur = DisplayRotator.currentRotation()
        let next = (cur == 90 || cur == 270) ? 0 : 90
        savedRotationBeforeLock = 0
        rotationLocked = true
        syncAutoRotateState()
        DisplayRotator.setRotation(next)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.screenChanged()
        }
    }

    @objc private func selectOrientation(_ sender: NSMenuItem) {
        savedRotationBeforeLock = 0
        rotationLocked = true
        syncAutoRotateState()
        DisplayRotator.setRotation(sender.tag)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.screenChanged()
        }
    }

    @objc private func resetPosition() {
        customOrigin = nil
        let target = defaultPanelFrame()
        panel.setFrame(target, display: true)
    }

    @objc private func openLockScreenSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = TouchKeyboardController()
    app.delegate = controller
    _ = app.setActivationPolicy(.accessory)
    withExtendedLifetime(controller) {
        app.run()
    }
}
