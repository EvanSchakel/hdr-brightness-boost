import Cocoa
import MetalKit
import QuartzCore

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
    private let commandQueue: MTLCommandQueue
    private var startLevel = 1.0
    private var targetLevel = 1.0
    private var transitionStart: CFTimeInterval = 0
    private var transitionDuration: CFTimeInterval = 0

    func setLevel(_ level: Double, duration: CFTimeInterval) {
        let now = CACurrentMediaTime()
        startLevel = self.level(at: now)
        targetLevel = level
        transitionStart = now
        transitionDuration = duration
    }

    private func level(at time: CFTimeInterval) -> Double {
        guard transitionDuration > 0, time < transitionStart + transitionDuration else {
            return targetLevel
        }
        let remaining = 1.0 - (time - transitionStart) / transitionDuration
        return targetLevel + (startLevel - targetLevel) * remaining * remaining
    }

    init(device: MTLDevice) {
        self.commandQueue = device.makeCommandQueue()!
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let level = level(at: CACurrentMediaTime())
        view.clearColor = MTLClearColor(red: level, green: level, blue: level, alpha: 1.0)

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

// MARK: - Brightness Strip

private final class BrightnessPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Application Delegate

class XDRApp: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    private var brightnessPanel: BrightnessPanel!
    private var localPanelMonitor: Any?
    private var globalPanelMonitor: Any?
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
    private let idleFrameRate = 10
    private let adjustmentFrameRate = 30
    private let transitionDuration: CFTimeInterval = 0.09
    private var isHDREnabled = false
    private var sliderSettleTimer: Timer?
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

    func updateClearColor(force: Bool = false, adjusting: Bool = false, refreshHDR: Bool = true) {
        if refreshHDR {
            isHDREnabled = NSScreen.screens.contains {
                $0.maximumExtendedDynamicRangeColorComponentValue > 1.0
            }
        }
        let targetLevel = isHDREnabled ? boostLevel : 1.0
        guard force || abs(activeLevel - targetLevel) > levelTolerance else { return }

        activeLevel = targetLevel
        boostRenderer?.setLevel(targetLevel, duration: adjusting ? transitionDuration : 0)
        if adjusting {
            for view in boostViews where view.preferredFramesPerSecond != adjustmentFrameRate {
                view.preferredFramesPerSecond = adjustmentFrameRate
            }
        } else {
            log("System HDR Status: \(isHDREnabled ? "ON" : "OFF"), applying multiplier: \(activeLevel)x")
        }
    }

    // MARK: - Status Bar

    func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "[HDR]"
        statusItem.button?.setAccessibilityLabel("HDR Brightness Boost")

        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusButtonClicked(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        let frame = NSRect(x: 0, y: 0, width: 156, height: 25)
        let controls = NSView(frame: frame)
        let initialPercent = minimumPercent + (boostLevel - 1.0) / boostPerPercent

        let label = NSTextField(labelWithString: String(format: "%.0f%%", initialPercent))
        label.frame = NSRect(x: 103, y: 4, width: 37, height: 16)
        label.alignment = .right
        label.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        controls.addSubview(label)
        percentLabel = label

        let slider = NSSlider(
            value: initialPercent, minValue: minimumPercent, maxValue: maximumPercent,
            target: self, action: #selector(sliderChanged(_:))
        )
        slider.frame = NSRect(x: 15, y: 3, width: 86, height: 18)
        slider.controlSize = .small
        slider.isContinuous = true
        slider.setAccessibilityLabel("Brightness Scale")
        controls.addSubview(slider)

        let fallback = NSVisualEffectView(frame: frame)
        fallback.material = .menu
        fallback.blendingMode = .behindWindow
        fallback.state = .active
        var surface: NSView = fallback

        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = 0
            glass.contentView = NSView(frame: frame)
            surface = glass
        }
        #endif

        // The wider top edge meets the menu bar. The lower edge has a slight
        // radius so the two diagonal corners do not alias against the desktop.
        let outline = CGMutablePath()
        outline.move(to: CGPoint(x: 0, y: frame.height))
        outline.addLine(to: CGPoint(x: 11, y: 2))
        outline.addQuadCurve(to: CGPoint(x: 15, y: 0), control: CGPoint(x: 12, y: 0))
        outline.addLine(to: CGPoint(x: frame.width - 15, y: 0))
        outline.addQuadCurve(to: CGPoint(x: frame.width - 11, y: 2),
                             control: CGPoint(x: frame.width - 12, y: 0))
        outline.addLine(to: CGPoint(x: frame.width, y: frame.height))
        outline.closeSubpath()
        let shape = CAShapeLayer()
        shape.frame = frame
        shape.path = outline

        // Fade only the material. The slider and percentage sit above the mask.
        let fade = CAGradientLayer()
        fade.frame = frame
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        let opaque = CGColor(gray: 0, alpha: 1)
        let transparent = CGColor(gray: 0, alpha: 0)
        fade.colors = [opaque, opaque, transparent, transparent]
        fade.locations = [0, 0.55, 0.83, 1]
        fade.mask = shape
        surface.wantsLayer = true
        surface.layer?.mask = fade

        let content = NSView(frame: frame)
        content.addSubview(surface)
        content.addSubview(controls)

        let panel = BrightnessPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = content
        brightnessPanel = panel
    }

    @objc private func statusButtonClicked(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            closeBrightnessPanel()
            let menu = NSMenu()
            let quitItem = NSMenuItem(title: "Quit HDR Brightness Boost", action: #selector(quit), keyEquivalent: "q")
            quitItem.target = self
            menu.addItem(quitItem)
            NSMenu.popUpContextMenu(menu, with: event, for: sender)
            return
        }

        if brightnessPanel.isVisible {
            closeBrightnessPanel()
            return
        }

        guard let window = sender.window, let screen = window.screen else { return }
        let anchor = window.convertToScreen(sender.convert(sender.bounds, to: nil))
        let width = brightnessPanel.frame.width
        let originX = min(max(anchor.midX - width / 2, screen.frame.minX), screen.frame.maxX - width)
        brightnessPanel.setFrameOrigin(NSPoint(x: originX, y: anchor.minY - brightnessPanel.frame.height))
        brightnessPanel.makeKeyAndOrderFront(nil)

        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalPanelMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.closeBrightnessPanel()
        }
        localPanelMonitor = NSEvent.addLocalMonitorForEvents(matching: [clicks, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.closeBrightnessPanel()
                    return nil
                }
            } else if event.window !== self.brightnessPanel && event.window !== self.statusItem.button?.window {
                self.closeBrightnessPanel()
            }
            return event
        }
    }

    private func closeBrightnessPanel() {
        brightnessPanel.orderOut(nil)
        if let monitor = localPanelMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = globalPanelMonitor { NSEvent.removeMonitor(monitor) }
        localPanelMonitor = nil
        globalPanelMonitor = nil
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

        boostLevel = multiplier(for: percent)

        if !isReconfiguring {
            if boostLevel > 1.0 && overlayWindows.isEmpty {
                setupOverlayWindows(adjusting: true)
            } else if !overlayWindows.isEmpty {
                updateClearColor(adjusting: true, refreshHDR: false)
            }
        }

        // Let the last transition finish before saving or releasing the overlays.
        sliderSettleTimer?.invalidate()
        let timer = Timer(timeInterval: 0.20, repeats: false) { [weak self] _ in
            self?.finishSliderAdjustment()
        }
        sliderSettleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishSliderAdjustment() {
        sliderSettleTimer = nil
        UserDefaults.standard.set(boostLevel, forKey: "boostLevel")
        if boostLevel == 1.0 {
            teardownOverlayWindows()
        } else {
            for view in boostViews {
                view.preferredFramesPerSecond = idleFrameRate
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if sliderSettleTimer != nil {
            UserDefaults.standard.set(boostLevel, forKey: "boostLevel")
        }
    }

    // MARK: - XDR Overlay

    func setupOverlayWindows(adjusting: Bool = false) {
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
            boostView.preferredFramesPerSecond = adjusting ? adjustmentFrameRate : idleFrameRate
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

        updateClearColor(force: true, adjusting: adjusting)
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
