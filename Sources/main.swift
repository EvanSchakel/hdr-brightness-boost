import Cocoa
import MetalKit

// MARK: - Kill switch: `HDRBrightnessBoost --kill` terminates any running instance
if CommandLine.arguments.contains("--kill") || CommandLine.arguments.contains("-k") {
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    proc.arguments = ["-f", "HDRBrightnessBoost"]
    proc.standardOutput = pipe
    proc.standardError = pipe
    try? proc.run()
    proc.waitUntilExit()
    fputs("All HDRBrightnessBoost instances killed\n", stderr)
    exit(0)
}

// MARK: - Renderer

class Renderer: NSObject, MTKViewDelegate {
    var commandQueue: MTLCommandQueue

    init(device: MTLDevice) {
        self.commandQueue = device.makeCommandQueue()!
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        // The clear pass fills the uniform HDR texture without a shader.
        guard let desc = view.currentRenderPassDescriptor,
              let buf = commandQueue.makeCommandBuffer(),
              let drawable = view.currentDrawable,
              let encoder = buf.makeRenderCommandEncoder(descriptor: desc) else { return }

        encoder.endEncoding()
        buf.present(drawable)
        buf.commit()
    }
}

// MARK: - Application Delegate

class XDRApp: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    private let brightnessPopover = NSPopover()
    var device: MTLDevice!
    var boostRenderer: Renderer?
    var overlayWindows: [NSWindow] = []
    var boostViews: [MTKView] = []
    var watchdogTimer: Timer?

    private let boostPerPercent = 2.25 / 100.0
    private let defaultPercent = 150.0
    private let minimumPercent = 100.0
    private let maximumPercent = 200.0
    var boostLevel: Double = 1.0
    var activeLevel: Double = 1.0
    var percentLabel: NSTextField?
    private var pendingSliderChange: DispatchWorkItem?
    private struct ScreenConfiguration: Equatable {
        let id: UInt32?
        let frame: NSRect
        let scale: CGFloat

        init(_ screen: NSScreen) {
            id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            frame = screen.frame
            scale = screen.backingScaleFactor
        }
    }

    private var lastScreenConfiguration: [ScreenConfiguration] = []

    /// Guards against the watchdog racing with handleDisplayChange's delayed recreation.
    /// When true, the watchdog will not attempt to recreate overlay windows.
    var isReconfiguring: Bool = false

    // MARK: - Logging

    private let logURL = URL(fileURLWithPath: "/tmp/hdr-boost.log")

    func log(_ msg: String) {
        let text = "\(Date()): \(msg)\n"
        guard let data = text.data(using: .utf8) else { return }

        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: logURL)
        }
        fputs(text, stderr)
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            fputs("Metal is not supported on this device\n", stderr)
            exit(1)
        }
        self.device = dev

        // Read persisted boost level BEFORE setting up the status bar
        // so the slider initializes with the correct value.
        boostLevel = multiplier(for: defaultPercent)
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "boostLevel") != nil {
            let savedLevel = defaults.double(forKey: "boostLevel")
            if savedLevel.isFinite {
                boostLevel = min(max(savedLevel, multiplier(for: minimumPercent)), multiplier(for: maximumPercent))
            }
        }

        setupStatusBar()
        setupOverlayWindows()
        observeSleepWake()
    }

    // MARK: - HDR Level Management

    /// Tolerance for floating-point comparison to avoid micro-update spam
    /// when the slider produces near-identical values.
    private let levelTolerance: Double = 0.001

    func updateClearColor(force: Bool = false) {
        let isHDROn = NSScreen.screens.contains {
            $0.maximumExtendedDynamicRangeColorComponentValue > 1.0
        }
        let targetLevel = isHDROn ? boostLevel : 1.0

        // Use tolerance-based comparison to avoid updating on
        // insignificant floating-point differences.
        guard force || abs(activeLevel - targetLevel) > levelTolerance else { return }

        activeLevel = targetLevel
        log("System HDR Status: \(isHDROn ? "ON" : "OFF"), applying multiplier: \(activeLevel)x")
        for view in boostViews {
            view.clearColor = MTLClearColor(
                red: activeLevel, green: activeLevel,
                blue: activeLevel, alpha: 1.0
            )
        }
    }

    // MARK: - Status Bar

    func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "[HDR]"
        statusItem.button?.setAccessibilityLabel("HDR Brightness Boost")

        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggleBrightnessPopover(_:))

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 172, height: 66))
        let sliderRowFrame = NSRect(x: 8, y: 30, width: 156, height: 30)
        let sliderRow = NSView(frame: NSRect(origin: .zero, size: sliderRowFrame.size))

        let initialPercent = minimumPercent + (boostLevel - 1.0) / boostPerPercent

        let label = NSTextField(labelWithString: String(format: "%.0f%%", initialPercent))
        label.frame = NSRect(x: 108, y: 7, width: 38, height: 16)
        label.alignment = .right
        label.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        sliderRow.addSubview(label)
        self.percentLabel = label

        let slider = NSSlider(
            value: initialPercent, minValue: minimumPercent, maxValue: maximumPercent,
            target: self, action: #selector(sliderChanged(_:))
        )
        slider.frame = NSRect(x: 9, y: 6, width: 96, height: 18)
        slider.isContinuous = true
        slider.setAccessibilityLabel("Brightness Scale")
        sliderRow.addSubview(slider)

        var sliderContainer = sliderRow
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: sliderRowFrame)
            glass.style = .regular
            glass.cornerRadius = sliderRowFrame.height / 2
            glass.contentView = sliderRow
            sliderContainer = glass
        }
        #endif
        sliderContainer.frame = sliderRowFrame
        view.addSubview(sliderContainer)

        let quitButton = NSButton(title: "Quit", target: self, action: #selector(quit))
        quitButton.frame = NSRect(x: 110, y: 4, width: 54, height: 22)
        quitButton.controlSize = .small
        quitButton.bezelStyle = .rounded
        quitButton.keyEquivalent = "q"
        quitButton.keyEquivalentModifierMask = .command
        view.addSubview(quitButton)

        let controller = NSViewController()
        controller.view = view
        brightnessPopover.contentViewController = controller
        brightnessPopover.contentSize = view.frame.size
        brightnessPopover.behavior = .transient
    }

    @objc private func toggleBrightnessPopover(_ sender: NSStatusBarButton) {
        if brightnessPopover.isShown {
            brightnessPopover.performClose(sender)
        } else {
            brightnessPopover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    // MARK: - Watchdog & Display Changes

    func observeSleepWake() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleDisplayChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleScreenWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)

        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, !self.isReconfiguring, self.boostLevel > 1.0 else { return }

            if self.overlayWindows.isEmpty {
                self.setupOverlayWindows()
                return
            }

            for window in self.overlayWindows where !window.isVisible {
                window.orderFrontRegardless()
            }
            self.updateClearColor()
        }
        watchdogTimer?.tolerance = 0.2
    }

    @objc func handleScreenWake() {
        handleDisplayChange()
        guard !isReconfiguring, !boostViews.isEmpty else { return }
        updateClearColor(force: true)
    }

    @objc func handleDisplayChange() {
        guard !isReconfiguring else { return }
        let configuration = NSScreen.screens.map(ScreenConfiguration.init)
        if configuration != lastScreenConfiguration {
            isReconfiguring = true
            teardownOverlayWindows()

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.isReconfiguring = false
                self.setupOverlayWindows()
            }
        } else if !boostViews.isEmpty {
            updateClearColor()
        }
    }

    private func multiplier(for percent: Double) -> Double {
        1.0 + (percent - minimumPercent) * boostPerPercent
    }

    @objc func sliderChanged(_ sender: NSSlider) {
        let percent = sender.doubleValue
        percentLabel?.stringValue = String(format: "%.0f%%", percent)

        // Keep the label live while the slider moves. Apply only the settled value
        // so rapid dragging cannot churn the HDR overlays or preference writes.
        pendingSliderChange?.cancel()
        let change = DispatchWorkItem { [weak self] in
            self?.applySliderLevel(percent)
        }
        pendingSliderChange = change
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: change)
    }

    private func applySliderLevel(_ percent: Double) {
        pendingSliderChange = nil
        boostLevel = multiplier(for: percent)
        UserDefaults.standard.set(boostLevel, forKey: "boostLevel")

        guard !isReconfiguring else { return }
        if boostLevel == 1.0 {
            teardownOverlayWindows()
            activeLevel = 1.0
        } else if overlayWindows.isEmpty {
            setupOverlayWindows()
        } else {
            updateClearColor()
        }
    }

    // MARK: - XDR Overlay

    func setupOverlayWindows() {
        let screens = NSScreen.screens
        lastScreenConfiguration = screens.map(ScreenConfiguration.init)
        guard boostLevel > 1.0, !screens.isEmpty else { return }

        boostRenderer = Renderer(device: device)

        for screen in screens {
            let maxEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
            fputs("Screen \(screen.localizedName) Max EDR: \(maxEDR)\n", stderr)

            let frame = screen.frame
            let window = NSWindow(
                contentRect: frame, styleMask: .borderless,
                backing: .buffered, defer: false
            )
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.hidesOnDeactivate = false
            window.sharingType = .none
            window.collectionBehavior = [
                .canJoinAllSpaces, .stationary,
                .fullScreenAuxiliary, .ignoresCycle
            ]

            let boostView = MTKView(frame: NSRect(origin: .zero, size: frame.size), device: device)

            // Enable layer-backing FIRST, before any layer configuration.
            boostView.wantsLayer = true

            boostView.colorPixelFormat = .rgba16Float
            boostView.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            boostView.layer?.isOpaque = false
            // Keep presenting the HDR surface while the boost is active.
            boostView.preferredFramesPerSecond = 10
            // The clear color is spatially uniform. Keep the window full size
            // while rendering one quarter as many pixels in each dimension.
            boostView.autoResizeDrawable = false
            let backingSize = screen.convertRectToBacking(frame).size
            boostView.drawableSize = CGSize(
                width: ceil(backingSize.width / 4),
                height: ceil(backingSize.height / 4)
            )

            if let layer = boostView.layer as? CAMetalLayer {
                layer.wantsExtendedDynamicRangeContent = true
            }
            boostView.delegate = boostRenderer

            window.contentView = boostView
            window.contentView?.layer?.compositingFilter = "multiply"

            overlayWindows.append(window)
            boostViews.append(boostView)
        }

        updateClearColor(force: true)
        for window in overlayWindows {
            window.orderFrontRegardless()
        }
    }

    func teardownOverlayWindows() {
        for window in overlayWindows {
            window.orderOut(nil)
            window.contentView = nil
        }
        overlayWindows.removeAll()
        boostViews.removeAll()
        boostRenderer = nil
    }

    @objc func quit() {
        teardownOverlayWindows()
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let del = XDRApp()
app.delegate = del

// Clean shutdown on signals — use NSApp.terminate so teardown runs properly.
signal(SIGINT) { _ in
    DispatchQueue.main.async { NSApp.terminate(nil) }
}
signal(SIGTERM) { _ in
    DispatchQueue.main.async { NSApp.terminate(nil) }
}

app.run()
