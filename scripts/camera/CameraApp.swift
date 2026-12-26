// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native Apple-style Camera app for macOS on Xiaomi Pad 6S Pro (sheng).
// Uses AVFoundation to discover Sheng Rear/Front UVC cameras (and external webcams),
// capture still photos and videos into ~/Pictures/Camera, and switch cameras smoothly.

import AppKit
import AVFoundation
import CoreMedia
import Foundation
import QuartzCore

private enum CaptureMode {
    case photo
    case video
}

private final class ShutterButtonView: NSView {
    var mode: CaptureMode = .photo { didSet { needsDisplay = true } }
    var isRecording: Bool = false { didSet { needsDisplay = true } }
    var onTap: (() -> Void)?
    private var pressed: Bool = false

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let ringRect = bounds.insetBy(dx: 3, dy: 3)
        let ring = NSBezierPath(ovalIn: ringRect)
        NSColor.white.withAlphaComponent(0.95).setStroke()
        ring.lineWidth = 3.5
        ring.stroke()

        if mode == .photo {
            let inset: CGFloat = pressed ? 11 : 8.5
            let inner = NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset))
            NSColor.white.withAlphaComponent(pressed ? 0.78 : 0.98).setFill()
            inner.fill()
        } else if isRecording {
            let side: CGFloat = pressed ? 24 : 26
            let sq = NSRect(x: (bounds.width - side) * 0.5, y: (bounds.height - side) * 0.5, width: side, height: side)
            let stopPath = NSBezierPath(roundedRect: sq, xRadius: 6, yRadius: 6)
            NSColor.systemRed.setFill()
            stopPath.fill()
        } else {
            let inset: CGFloat = pressed ? 11 : 8.5
            let inner = NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset))
            NSColor.systemRed.setFill()
            inner.fill()
        }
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
            if bounds.insetBy(dx: -6, dy: -6).contains(pt) {
                onTap?()
            }
        }
    }
}

final class CameraAppController: NSObject, NSApplicationDelegate, NSWindowDelegate,
                                 AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    private var window: NSWindow!
    private var previewContainer: NSView!
    private var previewLayer: AVCaptureVideoPreviewLayer!
    private var flashOverlay: NSView!
    private var statusLabel: NSTextField!
    private var emptyMessageLabel: NSTextField!
    private var settingsButton: NSButton!
    private var refreshButton: NSButton!
    private var modeControl: NSSegmentedControl!
    private var shutterButton: ShutterButtonView!
    private var flipButton: NSButton!
    private var galleryButton: NSButton!
    private var timerLabel: NSTextField!

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.unixnu.camera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()

    private var videoDevices: [AVCaptureDevice] = []
    private var currentDeviceIndex: Int = 0
    private var currentVideoInput: AVCaptureDeviceInput?
    private var currentAudioInput: AVCaptureDeviceInput?
    private var captureMode: CaptureMode = .photo
    private var isRecording: Bool = false
    private var recordStartUptime: TimeInterval = 0
    private var recordTimer: Timer?
    private var lastSavedURL: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        buildWindow()
        installDeviceObservers()
        requestPermissionsAndStart()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopRecordingTimer()
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Camera")
        appMenu.addItem(NSMenuItem(title: "Open Captures Folder", action: #selector(openCapturesFolder), keyEquivalent: "o"))
        appMenu.addItem(NSMenuItem(title: "Switch Camera", action: #selector(switchCamera), keyEquivalent: "s"))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Camera", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    private func buildWindow() {
        let rect = NSRect(x: 0, y: 0, width: 960, height: 680)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Camera"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .black
        window.minSize = NSSize(width: 560, height: 420)
        window.delegate = self
        window.center()

        let root = NSView(frame: rect)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = root

        // Live video preview layer
        previewContainer = NSView(frame: rect)
        previewContainer.autoresizingMask = [.width, .height]
        previewContainer.wantsLayer = true
        previewContainer.layer?.backgroundColor = NSColor.black.cgColor
        root.addSubview(previewContainer)

        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspectFill
        previewLayer.frame = previewContainer.bounds
        previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        previewContainer.layer?.addSublayer(previewLayer)

        // Shutter flash overlay
        flashOverlay = NSView(frame: rect)
        flashOverlay.autoresizingMask = [.width, .height]
        flashOverlay.wantsLayer = true
        flashOverlay.layer?.backgroundColor = NSColor.white.cgColor
        flashOverlay.alphaValue = 0
        root.addSubview(flashOverlay)

        // Top translucent status capsule
        let topBar = NSVisualEffectView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.material = .hudWindow
        topBar.blendingMode = .withinWindow
        topBar.state = .active
        topBar.wantsLayer = true
        topBar.layer?.cornerRadius = 14
        topBar.layer?.masksToBounds = true
        root.addSubview(topBar)

        statusLabel = NSTextField(labelWithString: "Starting Camera…")
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.textColor = .white
        topBar.addSubview(statusLabel)

        timerLabel = NSTextField(labelWithString: "")
        timerLabel.translatesAutoresizingMaskIntoConstraints = false
        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        timerLabel.textColor = .systemRed
        timerLabel.isHidden = true
        topBar.addSubview(timerLabel)

        // Center empty/permission overlay
        let emptyStack = NSStackView()
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 12
        root.addSubview(emptyStack)

        emptyMessageLabel = NSTextField(wrappingLabelWithString: "")
        emptyMessageLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        emptyMessageLabel.textColor = NSColor.white.withAlphaComponent(0.88)
        emptyMessageLabel.alignment = .center
        emptyMessageLabel.maximumNumberOfLines = 4
        emptyMessageLabel.isHidden = true
        emptyStack.addArrangedSubview(emptyMessageLabel)

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.spacing = 10

        settingsButton = NSButton(title: "Open Camera Privacy Settings", target: self, action: #selector(openCameraPrivacySettings))
        settingsButton.bezelStyle = .rounded
        settingsButton.isHidden = true
        btnRow.addArrangedSubview(settingsButton)

        refreshButton = NSButton(title: "Retry Camera", target: self, action: #selector(retryCameraDiscovery))
        refreshButton.bezelStyle = .rounded
        refreshButton.isHidden = true
        btnRow.addArrangedSubview(refreshButton)

        emptyStack.addArrangedSubview(btnRow)

        // Bottom Apple-style camera control dock
        let bottomDock = NSVisualEffectView()
        bottomDock.translatesAutoresizingMaskIntoConstraints = false
        bottomDock.material = .hudWindow
        bottomDock.blendingMode = .withinWindow
        bottomDock.state = .active
        bottomDock.wantsLayer = true
        bottomDock.layer?.cornerRadius = 24
        bottomDock.layer?.masksToBounds = true
        bottomDock.layer?.borderWidth = 0.75
        bottomDock.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        root.addSubview(bottomDock)

        modeControl = NSSegmentedControl(labels: ["PHOTO", "VIDEO"], trackingMode: .selectOne, target: self, action: #selector(modeChanged(_:)))
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        modeControl.selectedSegment = 0
        modeControl.controlSize = .regular
        bottomDock.addSubview(modeControl)

        galleryButton = NSButton(title: "", target: self, action: #selector(openLastOrFolder))
        galleryButton.translatesAutoresizingMaskIntoConstraints = false
        galleryButton.bezelStyle = .regularSquare
        galleryButton.isBordered = false
        galleryButton.wantsLayer = true
        galleryButton.layer?.cornerRadius = 10
        galleryButton.layer?.masksToBounds = true
        galleryButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        galleryButton.layer?.borderWidth = 1
        galleryButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        galleryButton.image = NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: "Photos")
        galleryButton.contentTintColor = .white
        galleryButton.toolTip = "Open Saved Photos & Videos"
        bottomDock.addSubview(galleryButton)

        shutterButton = ShutterButtonView(frame: NSRect(x: 0, y: 0, width: 68, height: 68))
        shutterButton.translatesAutoresizingMaskIntoConstraints = false
        shutterButton.onTap = { [weak self] in self?.triggerCapture() }
        bottomDock.addSubview(shutterButton)

        flipButton = NSButton(title: "", target: self, action: #selector(switchCamera))
        flipButton.translatesAutoresizingMaskIntoConstraints = false
        flipButton.bezelStyle = .regularSquare
        flipButton.isBordered = false
        flipButton.wantsLayer = true
        flipButton.layer?.cornerRadius = 22
        flipButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        flipButton.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath.camera", accessibilityDescription: "Switch Camera")
        if flipButton.image == nil {
            flipButton.title = "Flip"
        }
        flipButton.contentTintColor = .white
        flipButton.toolTip = "Switch Front / Rear Camera"
        bottomDock.addSubview(flipButton)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            topBar.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 28),

            statusLabel.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 14),
            statusLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            timerLabel.leadingAnchor.constraint(equalTo: statusLabel.trailingAnchor, constant: 10),
            timerLabel.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),
            timerLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            emptyStack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -20),
            emptyMessageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460),

            bottomDock.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bottomDock.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            bottomDock.widthAnchor.constraint(equalToConstant: 360),
            bottomDock.heightAnchor.constraint(equalToConstant: 118),

            modeControl.topAnchor.constraint(equalTo: bottomDock.topAnchor, constant: 10),
            modeControl.centerXAnchor.constraint(equalTo: bottomDock.centerXAnchor),

            shutterButton.bottomAnchor.constraint(equalTo: bottomDock.bottomAnchor, constant: -10),
            shutterButton.centerXAnchor.constraint(equalTo: bottomDock.centerXAnchor),
            shutterButton.widthAnchor.constraint(equalToConstant: 68),
            shutterButton.heightAnchor.constraint(equalToConstant: 68),

            galleryButton.centerYAnchor.constraint(equalTo: shutterButton.centerYAnchor),
            galleryButton.leadingAnchor.constraint(equalTo: bottomDock.leadingAnchor, constant: 34),
            galleryButton.widthAnchor.constraint(equalToConstant: 46),
            galleryButton.heightAnchor.constraint(equalToConstant: 46),

            flipButton.centerYAnchor.constraint(equalTo: shutterButton.centerYAnchor),
            flipButton.trailingAnchor.constraint(equalTo: bottomDock.trailingAnchor, constant: -34),
            flipButton.widthAnchor.constraint(equalToConstant: 44),
            flipButton.heightAnchor.constraint(equalToConstant: 44),
        ])

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func installDeviceObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(deviceListChanged), name: .AVCaptureDeviceWasConnected, object: nil)
        nc.addObserver(self, selector: #selector(deviceListChanged), name: .AVCaptureDeviceWasDisconnected, object: nil)
    }

    @objc private func deviceListChanged() {
        discoverAndConfigure(preferKeepCurrent: true)
    }

    private func requestPermissionsAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            discoverAndConfigure(preferKeepCurrent: false)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.discoverAndConfigure(preferKeepCurrent: false)
                    } else {
                        self?.showOverlay("Camera permission is required.\nEnable Camera in System Settings → Privacy & Security → Camera.", showSettings: true)
                    }
                }
            }
        default:
            showOverlay("Camera access is blocked.\nEnable Camera in System Settings → Privacy & Security → Camera.", showSettings: true)
        }
    }

    private func discoverVideoDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) {
            types.append(.external)
        } else {
            types.append(.externalUnknown)
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        return discovery.devices
    }

    private func discoverAndConfigure(preferKeepCurrent: Bool) {
        let devices = discoverVideoDevices()
        let prevID = (preferKeepCurrent && currentDeviceIndex < videoDevices.count) ? videoDevices[currentDeviceIndex].uniqueID : nil
        videoDevices = devices

        guard !devices.isEmpty else {
            showOverlay("No camera detected yet.\nWait a few seconds for the sensor to initialize, then click Retry Camera.", showSettings: false)
            flipButton.isEnabled = false
            return
        }

        hideOverlay()
        if let prevID = prevID, let idx = devices.firstIndex(where: { $0.uniqueID == prevID }) {
            currentDeviceIndex = idx
        } else {
            currentDeviceIndex = 0
        }
        flipButton.isEnabled = devices.count > 1
        configureSession(for: devices[currentDeviceIndex])
    }

    private func configureSession(for device: AVCaptureDevice) {
        statusLabel.stringValue = device.localizedName
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(.high) {
                self.session.sessionPreset = .high
            }
            if let old = self.currentVideoInput {
                self.session.removeInput(old)
                self.currentVideoInput = nil
            }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.currentVideoInput = input
                }
            } catch {
                DispatchQueue.main.async {
                    self.showOverlay("Could not open \(device.localizedName): \(error.localizedDescription)", showSettings: false)
                }
                self.session.commitConfiguration()
                return
            }

            if self.currentAudioInput == nil,
               AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio),
               let micInput = try? AVCaptureDeviceInput(device: mic),
               self.session.canAddInput(micInput) {
                self.session.addInput(micInput)
                self.currentAudioInput = micInput
            }

            if !self.session.outputs.contains(self.photoOutput), self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
            }
            if !self.session.outputs.contains(self.movieOutput), self.session.canAddOutput(self.movieOutput) {
                self.session.addOutput(self.movieOutput)
            }
            self.session.commitConfiguration()

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func showOverlay(_ text: String, showSettings: Bool) {
        statusLabel.stringValue = "Camera Unavailable"
        emptyMessageLabel.stringValue = text
        emptyMessageLabel.isHidden = false
        settingsButton.isHidden = !showSettings
        refreshButton.isHidden = false
    }

    private func hideOverlay() {
        emptyMessageLabel.isHidden = true
        settingsButton.isHidden = true
        refreshButton.isHidden = true
    }

    private func capturesDirectory() -> URL {
        let base = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
        let dir = base.appendingPathComponent("Camera", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func timestampString() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmmss"
        return df.string(from: Date())
    }

    private func triggerCapture() {
        guard !videoDevices.isEmpty else {
            discoverAndConfigure(preferKeepCurrent: false)
            return
        }
        if captureMode == .photo {
            animateFlash()
            let settings = AVCapturePhotoSettings()
            sessionQueue.async { [weak self] in
                guard let self = self else { return }
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        } else {
            toggleVideoRecording()
        }
    }

    private func animateFlash() {
        flashOverlay.alphaValue = 0.85
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            flashOverlay.animator().alphaValue = 0.0
        }
    }

    private func toggleVideoRecording() {
        if isRecording {
            sessionQueue.async { [weak self] in
                self?.movieOutput.stopRecording()
            }
            return
        }
        let dest = capturesDirectory().appendingPathComponent("VID_\(timestampString()).mov")
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.movieOutput.startRecording(to: dest, recordingDelegate: self)
        }
        isRecording = true
        shutterButton.isRecording = true
        recordStartUptime = ProcessInfo.processInfo.systemUptime
        timerLabel.stringValue = "● 00:00"
        timerLabel.isHidden = false
        startRecordingTimer()
    }

    private func startRecordingTimer() {
        stopRecordingTimer()
        recordTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.isRecording else { return }
            let elapsed = max(0, Int(ProcessInfo.processInfo.systemUptime - self.recordStartUptime))
            let mins = elapsed / 60
            let secs = elapsed % 60
            self.timerLabel.stringValue = String(format: "● %02d:%02d", mins, secs)
        }
    }

    private func stopRecordingTimer() {
        recordTimer?.invalidate()
        recordTimer = nil
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error = error {
            DispatchQueue.main.async {
                self.statusLabel.stringValue = "Photo failed: \(error.localizedDescription)"
            }
            return
        }
        guard let data = photo.fileDataRepresentation() else { return }
        let dest = capturesDirectory().appendingPathComponent("IMG_\(timestampString()).jpg")
        do {
            try data.write(to: dest, options: .atomic)
            DispatchQueue.main.async {
                self.lastSavedURL = dest
                self.updateGalleryThumbnail(from: data)
                let camName = self.currentDeviceIndex < self.videoDevices.count
                    ? self.videoDevices[self.currentDeviceIndex].localizedName
                    : "Camera"
                self.statusLabel.stringValue = "Saved \(dest.lastPathComponent)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.statusLabel.stringValue = camName
                }
            }
        } catch {
            DispatchQueue.main.async {
                self.statusLabel.stringValue = "Save error: \(error.localizedDescription)"
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.isRecording = false
            self.shutterButton.isRecording = false
            self.stopRecordingTimer()
            self.timerLabel.isHidden = true
            let camName = self.currentDeviceIndex < self.videoDevices.count
                ? self.videoDevices[self.currentDeviceIndex].localizedName
                : "Camera"
            if let error = error {
                self.statusLabel.stringValue = "Video error: \(error.localizedDescription)"
            } else {
                self.lastSavedURL = outputFileURL
                self.statusLabel.stringValue = "Saved \(outputFileURL.lastPathComponent)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                    self?.statusLabel.stringValue = camName
                }
            }
        }
    }

    private func updateGalleryThumbnail(from imageData: Data) {
        guard let img = NSImage(data: imageData) else { return }
        img.size = NSSize(width: 46, height: 46)
        galleryButton.image = img
        galleryButton.imageScaling = .scaleProportionallyUpOrDown
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        if isRecording {
            sender.selectedSegment = 1
            return
        }
        captureMode = (sender.selectedSegment == 1) ? .video : .photo
        shutterButton.mode = captureMode
        if captureMode == .video && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                if granted {
                    DispatchQueue.main.async {
                        self?.discoverAndConfigure(preferKeepCurrent: true)
                    }
                }
            }
        }
    }

    @objc private func switchCamera() {
        guard videoDevices.count > 1, !isRecording else { return }
        currentDeviceIndex = (currentDeviceIndex + 1) % videoDevices.count
        configureSession(for: videoDevices[currentDeviceIndex])
    }

    @objc private func retryCameraDiscovery() {
        requestPermissionsAndStart()
    }

    @objc private func openLastOrFolder() {
        if let url = lastSavedURL, FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            openCapturesFolder()
        }
    }

    @objc private func openCapturesFolder() {
        NSWorkspace.shared.open(capturesDirectory())
    }

    @objc private func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = CameraAppController()
    app.delegate = controller
    _ = app.setActivationPolicy(.regular)
    withExtendedLifetime(controller) {
        app.run()
    }
}
