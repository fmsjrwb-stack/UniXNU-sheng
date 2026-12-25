// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native iOS/Android-style floating popup touch keyboard for macOS on Xiaomi Pad 6S Pro (sheng).
// Automatically appears when focusing/tapping any editable text box (via Accessibility) and
// hides when dismissed or when focus leaves text inputs, without stealing window focus.

import AppKit
import ApplicationServices
import Foundation
import IOKit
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
    private var dragStartScreen: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
    }

    override func mouseDown(with event: NSEvent) {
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

// MARK: - Key Synthesis

private enum KeySynthesizer {
    static func sendKeyCode(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    static func sendText(_ text: String, keyCode: CGKeyCode?, commandHeld: Bool) {
        if commandHeld, let code = keyCode {
            sendKeyCode(code, flags: [.maskCommand])
            return
        }
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }
        let vk = keyCode ?? 0
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: false) else {
            return
        }
        down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - Accessibility & Cover Inspection

private enum SystemInspector {
    private static let editableRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
    ]

    static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    static func isPhysicalKeyboardCoverAttached() -> Bool {
        guard let matching = IOServiceMatching("ShengKeyboardCover") else { return false }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        if service != 0 {
            IOObjectRelease(service)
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

// MARK: - Main Application Controller

final class TouchKeyboardController: NSObject, NSApplicationDelegate {
    private enum PrefKeys {
        static let autoPopup = "AutoPopupEnabled"
        static let hideWithCover = "HideWhenCoverAttached"
    }

    private var statusItem: NSStatusItem!
    private var statusInfoItem: NSMenuItem!
    private var togglePanelItem: NSMenuItem!
    private var autoPopupItem: NSMenuItem!
    private var hideWithCoverItem: NSMenuItem!

    private var panel: TouchKeyboardPanel!
    private var glassView: NSVisualEffectView!
    private var rowsContainer: NSView!
    private var keyButtons: [KeyButtonView] = []

    private var currentPage: Int = 0
    private var shiftMode: ShiftMode = .off
    private var lastShiftTapTime: TimeInterval = 0
    private var commandHeld: Bool = false

    private var panelShown: Bool = false
    private var manualShowOverride: Bool = false
    private var manualDismissed: Bool = false
    private var customOrigin: NSPoint?
    private var nonEditableSince: TimeInterval?

    private var pollTimer: Timer?
    private var globalMouseMonitor: Any?
    private var displayAsleep: Bool = false

    private var autoPopupEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: PrefKeys.autoPopup) == nil { return true }
            return UserDefaults.standard.bool(forKey: PrefKeys.autoPopup)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: PrefKeys.autoPopup)
        }
    }

    private var hideWhenCoverAttached: Bool {
        get { UserDefaults.standard.bool(forKey: PrefKeys.hideWithCover) }
        set { UserDefaults.standard.set(newValue, forKey: PrefKeys.hideWithCover) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildStatusMenu()
        buildPanel()
        installObservers()

        // Prompt once on first launch if Accessibility isn't granted yet so auto-popup works out of the box.
        let trusted = SystemInspector.isAccessibilityTrusted(prompt: true)
        updateStatusMenu(trusted: trusted)
        startPollTimer()
    }

    private func startPollTimer() {
        guard pollTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.85, repeats: true) { [weak self] _ in
            self?.evaluateFocusState()
        }
        timer.tolerance = 0.25
        pollTimer = timer
    }

    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func buildStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Touch Keyboard")
            if btn.image == nil { btn.title = "KB" }
            btn.toolTip = "Touch Keyboard"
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

        hideWithCoverItem = NSMenuItem(title: "Hide When Keyboard Cover Attached", action: #selector(toggleHideWithCover), keyEquivalent: "")
        hideWithCoverItem.target = self
        menu.addItem(hideWithCoverItem)

        let resetPosItem = NSMenuItem(title: "Reset Keyboard Position", action: #selector(resetPosition), keyEquivalent: "")
        resetPosItem.target = self
        menu.addItem(resetPosItem)

        menu.addItem(.separator())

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
        let width = min(max(visible.width * 0.84, 720), 1080)
        let height: CGFloat = 296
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

        let dragBar = DragBarView(frame: NSRect(x: 0, y: frame.height - 20, width: frame.width, height: 20))
        dragBar.autoresizingMask = [.width, .minYMargin]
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
        glassView.addSubview(dragBar)

        rowsContainer = NSView(frame: NSRect(x: 10, y: 10, width: frame.width - 20, height: frame.height - 32))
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
        // Re-check focus right after any tap/click outside our keyboard so re-tapping a text box pops it back up.
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            guard let self = self, !self.displayAsleep else { return }
            let loc = NSEvent.mouseLocation
            if self.panelShown && self.panel.frame.contains(loc) { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) { [weak self] in
                guard let self = self, !self.displayAsleep else { return }
                if self.autoPopupEnabled && SystemInspector.isEditableTextFocused() {
                    self.manualDismissed = false
                }
                self.evaluateFocusState()
            }
        }
    }

    @objc private func handleDisplaySleep() {
        displayAsleep = true
        stopPollTimer()
        if panelShown { hidePanel() }
    }

    @objc private func handleDisplayWake() {
        displayAsleep = false
        startPollTimer()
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
        let target = defaultPanelFrame()
        panel.setFrame(target, display: true)
        rebuildKeys()
    }

    private func evaluateFocusState() {
        guard !displayAsleep else { return }
        let trusted = SystemInspector.isAccessibilityTrusted(prompt: false)
        let coverAttached = hideWhenCoverAttached ? SystemInspector.isPhysicalKeyboardCoverAttached() : false
        updateStatusMenu(trusted: trusted, coverAttached: coverAttached)

        if manualShowOverride {
            if !panelShown { showPanel() }
            return
        }

        guard autoPopupEnabled, trusted else {
            if panelShown { hidePanel() }
            return
        }

        if hideWhenCoverAttached && coverAttached {
            if panelShown { hidePanel() }
            return
        }

        let editable = SystemInspector.isEditableTextFocused()
        if editable {
            nonEditableSince = nil
            if !manualDismissed && !panelShown {
                showPanel()
            }
        } else {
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
            }
        })
    }

    private func updateStatusMenu(trusted: Bool, coverAttached: Bool = false) {
        autoPopupItem.state = autoPopupEnabled ? .on : .off
        hideWithCoverItem.state = hideWhenCoverAttached ? .on : .off
        if !trusted {
            statusInfoItem.title = "Grant Accessibility Permission to Auto-Popup"
        } else if !autoPopupEnabled {
            statusInfoItem.title = "Auto-Popup Off (Manual Mode)"
        } else if hideWhenCoverAttached && coverAttached {
            statusInfoItem.title = "Paused (Keyboard Cover Attached)"
        } else {
            statusInfoItem.title = "Auto-Popup Active"
        }
    }

    @objc private func togglePanelManual() {
        if panelShown {
            manualShowOverride = false
            manualDismissed = true
            hidePanel()
        } else {
            manualShowOverride = true
            manualDismissed = false
            showPanel()
        }
    }

    @objc private func toggleAutoPopup() {
        autoPopupEnabled.toggle()
        manualShowOverride = false
        manualDismissed = false
        evaluateFocusState()
    }

    @objc private func toggleHideWithCover() {
        hideWhenCoverAttached.toggle()
        evaluateFocusState()
    }

    @objc private func resetPosition() {
        customOrigin = nil
        let target = defaultPanelFrame()
        panel.setFrame(target, display: true)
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
