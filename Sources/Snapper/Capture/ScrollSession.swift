import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit
import Stitcher

/// Grabs frames of one region repeatedly. The content filter is built once, which keeps each grab fast.
final class RegionGrabber {
    private let filter: SCContentFilter
    private let config: SCStreamConfiguration

    /// `rect` is in points, top-left origin, relative to the display. Snapper's own windows are left out.
    init(rect: CGRect, screen: NSScreen) async throws {
        guard CaptureEngine.hasPermission else { throw CaptureError.noPermission }
        // The scrolling bar has just been put on screen. Wait until the system lists Snapper as an app
        // with windows, otherwise there is nothing to exclude and the bar ends up in the picture.
        let pid = ProcessInfo.processInfo.processIdentifier
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var tries = 0
        while !content.applications.contains(where: { $0.processID == pid }), tries < 10 {
            try? await Task.sleep(nanoseconds: 40_000_000)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            tries += 1
        }
        guard let id = screen.displayID,
              let display = content.displays.first(where: { $0.displayID == id }) else { throw CaptureError.noDisplay }
        let mine = content.windows.filter { $0.owningApplication?.processID == pid }
        Log.write("scrolling: leaving out Snapper (\(mine.count) windows listed, waited \(tries * 40) ms)")
        filter = CaptureEngine.ownWindowFilter(display: display, content: content, includeOwn: false)
        config = SCStreamConfiguration()
        let scale = screen.backingScaleFactor
        config.sourceRect = rect
        config.width = Int((rect.width * scale).rounded())
        config.height = Int((rect.height * scale).rounded())
        config.showsCursor = false
        config.captureResolution = .best
    }

    func grab() async throws -> CGImage {
        try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

extension PixelFrame {
    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        self.init(width: width, height: height, data: data)
    }

    func cgImage(colorSpace: CGColorSpace?) -> CGImage? {
        let space = colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Scrolling capture: the user scrolls, or Snapper does (Auto-scroll), and frames of the chosen region
/// are stitched as they arrive.
@MainActor
final class ScrollSession {
    private static var current: ScrollSession?
    static var isActive: Bool { current != nil }

    /// Stop before the image becomes unusably tall.
    private static let maxHeight = 40_000

    private let rect: CGRect
    private let screen: NSScreen
    private let completion: (CGImage, CGFloat) -> Void
    private let stitcher = ScrollStitcher()
    private var colorSpace: CGColorSpace?
    private var loop: Task<Void, Never>?
    private var border: NSWindow?
    private var hud: NSPanel?
    private var label: NSTextField?
    private var misses = 0
    private var failures = 0
    private var grabber: RegionGrabber?
    private var frames = 0
    private var lost = 0
    private var busy: TimeInterval = 0

    // Auto-scroll: Snapper turns the wheel itself until the content stops moving.
    private var auto = false
    private var autoButton: PillButton?
    /// Frames in a row in which nothing moved.
    private var quiet = 0
    private var movedSincePost = true
    private var lastPost: Date?
    /// Turns of the wheel in a row that moved nothing.
    private var stalls = 0
    private var everMoved = false
    private var lastMove = Date.distantPast
    /// Longest time the content took to start moving after a turn of the wheel.
    private var reaction: TimeInterval = 0
    private var turns = 0
    private var debugGood: CGImage?
    private var debugBad: CGImage?
    /// Wheel lines sent per turn, and how far the content went on the current turn (pixels).
    private var lines = 3
    private var movedThisTurn = 0

    /// `auto` starts auto-scroll straight away (test hook); normally the bar's button does.
    static func start(rect: CGRect, screen: NSScreen, auto: Bool = false,
                      completion: @escaping (CGImage, CGFloat) -> Void) {
        guard current == nil else { return }
        let session = ScrollSession(rect: rect, screen: screen, completion: completion)
        current = session
        session.begin()
        if auto { session.autoClicked() }
    }

    /// Test hook and safety net.
    static func finishCurrent() { current?.finish(deliver: true) }
    /// Test hook: presses Auto-scroll on the running session, as a click on the bar would.
    static func pressAutoOnCurrent() { current?.autoClicked() }
    static func cancelCurrent() { current?.finish(deliver: false) }

    private init(rect: CGRect, screen: NSScreen, completion: @escaping (CGImage, CGFloat) -> Void) {
        self.rect = rect
        self.screen = screen
        self.completion = completion
    }

    private func begin() {
        showChrome()
        HotKeyCenter.shared.register(id: 101, keyCode: UInt32(kVK_Return), modifiers: 0) { ScrollSession.finishCurrent() }
        HotKeyCenter.shared.register(id: 102, keyCode: UInt32(kVK_Escape), modifiers: 0) { ScrollSession.cancelCurrent() }
        Log.write("scrolling: started \(Int(rect.width))x\(Int(rect.height)) pt")

        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.step()
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
        }
    }

    private func step() async {
        let image: CGImage
        let began = Date()
        do {
            if grabber == nil { grabber = try await RegionGrabber(rect: rect, screen: screen) }
            image = try await grabber!.grab()
        } catch {
            failures += 1
            if failures == 1 { Log.write("scrolling: frame capture failed: \(error.localizedDescription)") }
            if failures >= 3 { setStatus("Cannot capture this area", warn: true) }
            return
        }
        failures = 0
        if colorSpace == nil { colorSpace = image.colorSpace }
        let stitcher = self.stitcher
        let outcome = await Task.detached(priority: .userInitiated) { () -> ScrollStitcher.Outcome? in
            guard let frame = PixelFrame(image) else { return nil }
            return stitcher.add(frame)
        }.value
        guard !Task.isCancelled, let outcome else { return }
        frames += 1
        if case .noMatch = outcome { lost += 1 }
        // Debug aid: keep the last frame that lined up and the newest one that did not.
        if case .noMatch = outcome { debugBad = image } else { debugGood = image }
        busy += Date().timeIntervalSince(began)

        switch outcome {
        case .noMatch:
            misses += 1
            if misses % 15 == 1 { Log.write("scrolling: no match (\(misses)): \(stitcher.diagnostic)") }
            if misses >= (auto ? 60 : 12) {
                if auto {
                    stopAuto("Auto-scroll lost its place. Press Done to keep what it has")
                } else {
                    setStatus("Lost my place. Scroll back up a little, then continue slowly", warn: true)
                }
            }
        case .first, .appended, .moved:
            misses = 0
            showProgress()
        case .unchanged, .updated:
            if misses == 0 { showProgress() }
        }
        if stitcher.totalHeight >= Self.maxHeight { finish(deliver: true); return }
        if auto { driveAuto(after: outcome) }
    }

    /// A warning stays up for a few seconds; without this the next frame's progress text replaces it at once.
    private var noticeUntil = Date.distantPast

    private func showNotice(_ text: String) {
        noticeUntil = Date().addingTimeInterval(8)
        setStatus(text, warn: true)
    }

    private func showProgress() {
        guard Date() >= noticeUntil else { return }
        let lead = auto ? "Scrolling automatically" : "Scroll down slowly, or press Auto-scroll"
        setStatus("\(lead) · \(stitcher.totalHeight) px tall", warn: false)
    }

    // MARK: Auto-scroll

    /// The rectangle in global coordinates, top-left origin of the primary display (what Quartz events use).
    private var globalRect: CGRect { rect.offsetBy(dx: screen.quartzOrigin.x, dy: screen.quartzOrigin.y) }

    private func startAuto() {
        // The wheel goes to whatever is under the pointer, so the pointer has to sit on the content.
        var target = CGPoint(x: globalRect.midX, y: globalRect.midY)
        if let hud, let primary = NSScreen.screens.first {
            let bar = CGRect(x: hud.frame.minX, y: primary.frame.height - hud.frame.maxY,
                             width: hud.frame.width, height: hud.frame.height).insetBy(dx: -8, dy: -8)
            if bar.contains(target) { target.y = globalRect.minY + globalRect.height * 0.25 }
        }
        CGWarpMouseCursorPosition(target)
        CGAssociateMouseAndMouseCursorPosition(1)
        auto = true
        noticeUntil = .distantPast
        quiet = 0
        stalls = 0
        movedSincePost = true
        lastPost = nil
        everMoved = false
        reaction = 0
        turns = 0
        lines = 3
        movedThisTurn = 0
        autoButton?.setTitle("Stop auto")
        showProgress()
        Log.write("auto-scroll: started, \(wheelStep) pt a turn")
    }

    private func stopAuto(_ status: String? = nil) {
        guard auto else { return }
        auto = false
        autoButton?.setTitle("Auto-scroll")
        if let status { showNotice(status) } else { showProgress() }
        Log.write("auto-scroll: stopped\(status.map { " (\($0))" } ?? "")")
        if status != nil, FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Library/Logs/Snapper-debug") {
            for (name, image) in [("good", debugGood), ("bad", debugBad)] {
                guard let image else { continue }
                let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Snapper-debug/\(name).png")
                if let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, image, nil); CGImageDestinationFinalize(dest)
                }
            }
        }
    }

    /// A third of the area a turn leaves plenty of overlap for matching.
    private var wheelStep: Int { Int(min(max(rect.height * 0.33, 40), 500)) }

    private func driveAuto(after outcome: ScrollStitcher.Outcome) {
        switch outcome {
        case .appended(let rows): movedThisTurn += rows
        case .moved(let offset): movedThisTurn += abs(offset)
        default: break
        }
        switch outcome {
        case .appended, .moved:
            if !movedSincePost, let lastPost {
                // How long this app takes to react to the wheel. A mirrored iPhone takes far longer than a browser.
                reaction = max(reaction, Date().timeIntervalSince(lastPost))
            }
            quiet = 0
            movedSincePost = true
            everMoved = true
            stalls = 0
            lastMove = Date()
        case .unchanged:
            quiet += 1
        case .updated:
            // Still loading: wait, so the next turn starts from a finished picture.
            quiet = 0
            lastMove = Date()
        case .first, .noMatch:
            break
        }
        // While frames are not lining up, turning the wheel again would only move further from the last good one.
        if case .noMatch = outcome { return }
        let sincePost = lastPost.map { Date().timeIntervalSince($0) } ?? .infinity
        if movedSincePost {
            // The content is moving, or has moved: wait until it has been still for a moment.
            let still = Date().timeIntervalSince(lastMove)
            guard lastPost == nil || (quiet >= 2 && still > min(max(reaction, 0.06), 0.4)) || sincePost > 2.5 else { return }
            // Aim each turn at about a third of the area.
            if movedThisTurn > 0 {
                let target = Double(wheelStep) * Double(screen.backingScaleFactor)
                lines = Int(min(max((Double(lines) * target / Double(movedThisTurn)).rounded(), 1), 80))
            }
        } else {
            // Nothing has moved since the last turn. Give the app time to react before counting it.
            let patience = everMoved ? min(max(reaction * 3, 0.5), 1.5) : 1.5
            guard sincePost > patience else { return }
            stalls += 1
            if stalls >= (everMoved ? 2 : 3) {
                if everMoved {
                    Log.write("auto-scroll: reached the end at \(stitcher.totalHeight) px after \(turns) turns, \(lines) lines a turn")
                    finish(deliver: true)
                } else {
                    stopAuto("Auto-scroll could not move this. Scroll it yourself, then press Done")
                }
                return
            }
        }
        turnWheel()
    }

    private func turnWheel() {
        guard let location = CGEvent(source: nil)?.location, globalRect.contains(location) else {
            stopAuto("Stopped: the pointer left the area. Press Auto-scroll to go on")
            return
        }
        // Line units, as an ordinary mouse wheel sends. Safari ignored pixel-unit turns altogether.
        // How far a line moves differs from app to app, so the count is tuned as it goes.
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                  wheel1: Int32(-lines), wheel2: 0, wheel3: 0) else { return }
        event.location = location
        event.post(tap: .cghidEventTap)
        movedThisTurn = 0
        turns += 1
        lastPost = Date()
        quiet = 0
        movedSincePost = false
    }

    /// macOS 27 moved ordinary apps out of the Accessibility list into a new one.
    static var permissionPlace: String {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
            ? "System & App Protection Override" : "Accessibility"
    }

    static var mayScroll: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }

    @objc fileprivate func autoClicked() {
        if auto { stopAuto(); return }
        // Turning the wheel for the user needs the Accessibility permission.
        guard Self.mayScroll else {
            // This is the call that puts Snapper in the Accessibility list and shows the system prompt.
            // CGRequestPostEventAccess alone did neither.
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
            Log.write("auto-scroll: no permission to scroll")
            showNotice("Allow Snapper under \(Self.permissionPlace) in Privacy & Security")
            return
        }
        startAuto()
    }

    private func finish(deliver: Bool) {
        guard Self.current === self else { return }
        Self.current = nil
        loop?.cancel()
        HotKeyCenter.shared.unregister(id: 101)
        HotKeyCenter.shared.unregister(id: 102)
        border?.orderOut(nil)
        hud?.orderOut(nil)

        guard deliver else {
            Log.write("scrolling: cancelled")
            return
        }
        let stitcher = self.stitcher, space = colorSpace, rect = self.rect, completion = self.completion
        Task {
            // Let an in-flight frame finish before reading the result.
            _ = await loop?.value
            guard let frame = stitcher.result(), let image = frame.cgImage(colorSpace: space) else {
                Log.write("scrolling: nothing captured")
                return
            }
            Log.write("scrolling: \(self.frames) frames, \(self.lost) not matched, \(Int(self.busy / Double(max(self.frames, 1)) * 1000)) ms per frame")
            completion(image, CGFloat(frame.width) / rect.width)
        }
    }

    // MARK: On-screen chrome (left out of the capture because it belongs to Snapper)

    private func showChrome() {
        // rect is top-left based; AppKit windows are bottom-left based.
        let frame = CGRect(x: screen.frame.minX + rect.minX, y: screen.frame.maxY - rect.maxY,
                           width: rect.width, height: rect.height)

        let border = NSWindow(contentRect: frame.insetBy(dx: -3, dy: -3), styleMask: .borderless,
                              backing: .buffered, defer: false)
        border.isOpaque = false
        border.backgroundColor = .clear
        border.hasShadow = false
        border.ignoresMouseEvents = true
        border.level = .statusBar
        border.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        border.isReleasedWhenClosed = false
        border.contentView = BorderView(frame: NSRect(origin: .zero, size: border.frame.size))
        border.orderFrontRegardless()
        self.border = border

        let size = NSSize(width: 862, height: 68)
        var origin = NSPoint(x: frame.midX - size.width / 2, y: frame.minY - size.height - 12)
        if origin.y < screen.visibleFrame.minY + 4 { origin.y = frame.maxY + 10 }
        if origin.y + size.height > screen.frame.maxY - 4 { origin.y = frame.minY + 10 }
        origin.x = min(max(origin.x, screen.frame.minX + 4), screen.frame.maxX - size.width - 4)

        let hud = NSPanel(contentRect: NSRect(origin: origin, size: size),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = true
        hud.level = .statusBar
        hud.hidesOnDeactivate = false
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hud.isReleasedWhenClosed = false

        let background = NSView(frame: NSRect(origin: .zero, size: size))
        background.wantsLayer = true
        background.layer?.cornerRadius = 16
        background.layer?.backgroundColor = NSColor(white: 0.1, alpha: 1).cgColor
        background.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        background.layer?.borderWidth = 1

        let label = NSTextField(wrappingLabelWithString: "Scroll down slowly, or press Auto-scroll")
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.maximumNumberOfLines = 2
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: size.width - 20 - 12 - 170 - 150 - 140 - 36).isActive = true
        let autoScroll = PillButton(title: "Auto-scroll", fill: .systemBlue, width: 170,
                                    target: self, action: #selector(autoClicked))
        let done = PillButton(title: "Done  ⏎", fill: .systemGreen, width: 150,
                              target: self, action: #selector(doneClicked))
        let cancel = PillButton(title: "Cancel  esc", fill: NSColor(white: 0.38, alpha: 1), width: 140,
                                target: self, action: #selector(cancelClicked))

        let stack = NSStackView(views: [label, autoScroll, done, cancel])
        stack.orientation = .horizontal
        stack.spacing = 12
        stack.distribution = .fill
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 12)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            autoScroll.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            done.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            cancel.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            label.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])
        hud.contentView = background
        hud.orderFrontRegardless()
        self.hud = hud
        self.label = label
        self.autoButton = autoScroll
    }

    private func setStatus(_ text: String, warn: Bool) {
        label?.stringValue = text
        label?.textColor = warn ? .systemYellow : .white
    }

    @objc private func doneClicked() { finish(deliver: true) }
    @objc private func cancelClicked() { finish(deliver: false) }
}

/// A large, solid, clearly clickable button for the scrolling bar.
private final class PillButton: NSButton {
    private let fill: NSColor

    init(title: String, fill: NSColor, width: CGFloat, target: AnyObject, action: Selector) {
        self.fill = fill
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = fill.cgColor
        setTitle(title)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: 46).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setTitle(_ title: String) {
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 17, weight: .bold),
            .foregroundColor: NSColor.white,
        ])
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = (fill.blended(withFraction: 0.18, of: .white) ?? fill).cgColor
    }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = fill.cgColor }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

private final class BorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()
    }
}
