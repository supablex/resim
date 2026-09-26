import AppKit
import ImageIO
import UniformTypeIdentifiers

let backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1)

struct DecodedImage {
    let image: CGImage
    let pixelSize: CGSize
    let animated: Bool
    let modified: Date?
}

enum ImageDecoder {
    static let supportedTypes: Set<String> = {
        var types = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])
        types.remove("com.adobe.pdf")
        return types
    }()
    static let animatableTypes: Set<String> = ["com.compuserve.gif", "public.png", "org.webmproject.webp", "public.heics"]

    static func canOpen(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return supportedTypes.contains(type.identifier)
    }

    static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    static func decode(_ url: URL, maxPixel: Int) -> DecodedImage? {
        let modified = modificationDate(url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation >= 5 { swap(&width, &height) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if width == 0 || height == 0 { width = image.width; height = image.height }
        let type = (CGImageSourceGetType(source) as String?) ?? ""
        let animated = CGImageSourceGetCount(source) > 1 && animatableTypes.contains(type)
        return DecodedImage(image: image, pixelSize: CGSize(width: width, height: height), animated: animated, modified: modified)
    }
}

// MARK: - Canvas

final class ImageCanvas: NSView {
    var onKey: ((NSEvent) -> Bool)?
    var onSwipe: ((Int) -> Void)?
    var onDrop: (([URL]) -> Void)?
    var onNeedsFullResolution: (() -> Void)?

    private let host = NSView()
    private let imageLayer = CALayer()
    private let messageLabel = NSTextField(labelWithString: "")
    private let hud = NSView()
    private let hudLabel = NSTextField(labelWithString: "")
    private var hudHide: DispatchWorkItem?

    private var pixelSize = CGSize.zero
    private var contentsPixelWidth = 0
    private var scale: CGFloat = 1
    private var origin = CGPoint.zero
    private var fitMode = true
    private var isPanning = false
    private var swipeDistance: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = backgroundColor.cgColor

        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        host.layer = CALayer()
        host.wantsLayer = true
        let noAnimation: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull()]
        imageLayer.actions = noAnimation
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        host.layer?.addSublayer(imageLayer)
        addSubview(host)

        messageLabel.textColor = NSColor(white: 1, alpha: 0.5)
        messageLabel.font = .systemFont(ofSize: 15)
        messageLabel.alignment = .center
        messageLabel.isHidden = true
        addSubview(messageLabel)

        hud.wantsLayer = true
        hud.layer?.backgroundColor = NSColor(white: 0, alpha: 0.65).cgColor
        hud.layer?.cornerRadius = 8
        hud.alphaValue = 0
        hudLabel.textColor = .white
        hudLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        hud.addSubview(hudLabel)
        addSubview(hud)

        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    private var backing: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    private var actualScale: CGFloat { 1 / backing }
    private var fitScale: CGFloat {
        guard hasImage, bounds.width > 0, bounds.height > 0 else { return actualScale }
        return min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
    }
    private var minScale: CGFloat { min(fitScale, actualScale) }
    private var maxScale: CGFloat { max(actualScale * 32, fitScale) }
    private var hasImage: Bool { pixelSize.width > 0 && pixelSize.height > 0 }
    private var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
    private var canPan: Bool { imageLayer.frame.width > bounds.width + 0.5 || imageLayer.frame.height > bounds.height + 0.5 }

    // MARK: Content

    func show(_ image: CGImage, pixelSize: CGSize) {
        self.pixelSize = pixelSize
        messageLabel.isHidden = true
        fitMode = true
        setContents(image)
        relayoutImage()
    }

    func setContents(_ image: CGImage) {
        imageLayer.contents = image
        contentsPixelWidth = image.width
        updateFilter()
    }

    func showMessage(_ text: String) {
        imageLayer.contents = nil
        pixelSize = .zero
        contentsPixelWidth = 0
        messageLabel.stringValue = text
        messageLabel.isHidden = false
        needsLayout = true
    }

    func fitToWindow() {
        guard hasImage else { return }
        fitMode = true
        relayoutImage()
        showZoomHUD()
    }

    func actualSize() { zoom(to: actualScale, at: center) }
    func zoomCentered(by factor: CGFloat) { zoom(to: scale * factor, at: center) }

    private func zoom(to target: CGFloat, at point: CGPoint) {
        guard hasImage else { return }
        let newScale = min(max(target, minScale), maxScale)
        let anchor = CGPoint(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale)
        scale = newScale
        origin = CGPoint(x: point.x - anchor.x * scale, y: point.y - anchor.y * scale)
        fitMode = scale <= minScale * 1.0001
        applyGeometry()
        showZoomHUD()
    }

    private func toggleZoom(at point: CGPoint) {
        guard hasImage else { return }
        if fitMode {
            zoom(to: actualScale > minScale * 1.01 ? actualScale : minScale * 2, at: point)
        } else {
            fitToWindow()
        }
    }

    private func relayoutImage() {
        guard hasImage else { return }
        scale = fitMode ? minScale : min(max(scale, minScale), maxScale)
        applyGeometry()
    }

    private func applyGeometry() {
        let width = pixelSize.width * scale
        let height = pixelSize.height * scale
        origin.x = width <= bounds.width ? (bounds.width - width) / 2 : min(0, max(bounds.width - width, origin.x))
        origin.y = height <= bounds.height ? (bounds.height - height) / 2 : min(0, max(bounds.height - height, origin.y))
        let b = backing
        func snap(_ value: CGFloat) -> CGFloat { (value * b).rounded() / b }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = CGRect(x: snap(origin.x), y: snap(origin.y), width: snap(width), height: snap(height))
        CATransaction.commit()
        updateFilter()
        if width * b > CGFloat(contentsPixelWidth) * 1.02 { onNeedsFullResolution?() }
    }

    private func updateFilter() {
        guard contentsPixelWidth > 0 else { return }
        let ratio = pixelSize.width * scale * backing / CGFloat(contentsPixelWidth)
        imageLayer.magnificationFilter = ratio >= 3 ? .nearest : .linear
    }

    private func showZoomHUD() {
        hudLabel.stringValue = "\(Int((scale * backing * 100).rounded()))%"
        needsLayout = true
        hudHide?.cancel()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            hud.animator().alphaValue = 1
        }
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                self?.hud.animator().alphaValue = 0
            }
        }
        hudHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }

    // MARK: Layout

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayoutImage()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        relayoutImage()
    }

    override func layout() {
        super.layout()
        messageLabel.sizeToFit()
        messageLabel.setFrameOrigin(NSPoint(x: (bounds.width - messageLabel.frame.width) / 2,
                                            y: (bounds.height - messageLabel.frame.height) / 2))
        hudLabel.sizeToFit()
        let size = NSSize(width: hudLabel.frame.width + 20, height: hudLabel.frame.height + 10)
        hud.frame = NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: 24, width: size.width, height: size.height)
        hudLabel.setFrameOrigin(NSPoint(x: 10, y: 5))
    }

    // MARK: Events

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard hasImage else { return }
        // Mouse wheel: no gesture phases -> zoom. Trackpad / Magic Mouse: pan or swipe.
        if event.phase.isEmpty && event.momentumPhase.isEmpty {
            var delta = event.scrollingDeltaY
            if event.isDirectionInvertedFromDevice { delta = -delta }
            guard delta != 0 else { return }
            let factor: CGFloat
            if event.hasPreciseScrollingDeltas {
                factor = pow(1.004, max(-60, min(60, delta)))
            } else {
                factor = pow(1.2, (delta > 0 ? 1 : -1) * min(max(abs(delta), 1), 3))
            }
            zoom(to: scale * factor, at: convert(event.locationInWindow, from: nil))
            return
        }
        if fitMode {
            guard event.momentumPhase.isEmpty else { return }
            if event.phase == .began { swipeDistance = 0 }
            swipeDistance += event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
            if event.phase == .ended, abs(swipeDistance) > 80 {
                onSwipe?(swipeDistance < 0 ? 1 : -1)
                swipeDistance = 0
            }
            return
        }
        origin.x += event.scrollingDeltaX
        origin.y -= event.scrollingDeltaY
        applyGeometry()
    }

    override func magnify(with event: NSEvent) {
        zoom(to: scale * (1 + event.magnification), at: convert(event.locationInWindow, from: nil))
    }

    override func smartMagnify(with event: NSEvent) {
        toggleZoom(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            toggleZoom(at: convert(event.locationInWindow, from: nil))
            return
        }
        isPanning = canPan
        if isPanning { NSCursor.closedHand.push() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPanning else { return }
        origin.x += event.deltaX
        origin.y -= event.deltaY
        applyGeometry()
    }

    override func mouseUp(with event: NSEvent) {
        if isPanning {
            NSCursor.pop()
            isPanning = false
        }
    }

    private func imageURLs(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter(ImageDecoder.canOpen)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        imageURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = imageURLs(sender)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }
}

// MARK: - Viewer

final class Viewer: NSObject {
    let window: NSWindow
    let canvas = ImageCanvas(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    private(set) var files: [URL] = []
    private var index = 0
    private var folder: URL?
    private var direction = 1
    private var cache: [URL: DecodedImage] = [:]
    private var failed: Set<URL> = []
    private var pending: [URL: Operation] = [:]
    private var fullResolutionURL: URL?
    private var animationToken = 0
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let previewMaxPixel: Int = {
        let sizes = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }
        return Int(sizes.max() ?? 3000)
    }()

    private var current: URL? { files.indices.contains(index) ? files[index] : nil }

    override init() {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: min(1200, visible.width * 0.85), height: min(820, visible.height * 0.85))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Resim"
        window.minSize = NSSize(width: 360, height: 260)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = backgroundColor
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        window.setFrameAutosaveName("ResimWindow")
        centerOnScreen()
        window.makeFirstResponder(canvas)

        canvas.onKey = { [weak self] in self?.handleKey($0) ?? false }
        canvas.onSwipe = { [weak self] in self?.go($0) }
        canvas.onDrop = { [weak self] in self?.open($0) }
        canvas.onNeedsFullResolution = { [weak self] in self?.requestFullResolution() }
    }

    /// Exact center of the screen under the mouse (NSWindow.center() sits higher than center).
    func centerOnScreen() {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = (visible.midX - frame.width / 2).rounded()
        frame.origin.y = (visible.midY - frame.height / 2).rounded()
        window.setFrame(frame, display: true)
    }

    // MARK: Files

    private static func naturalOrder(_ a: URL, _ b: URL) -> Bool {
        a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
    }

    private static func scan(_ folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return items.filter(ImageDecoder.canOpen).sorted(by: naturalOrder)
    }

    func open(_ urls: [URL]) {
        guard let first = urls.first else { return }
        if urls.count > 1 {
            folder = nil
            let images = urls.filter(ImageDecoder.canOpen).sorted(by: Self.naturalOrder)
            files = images.isEmpty ? urls : images
            index = 0
        } else {
            let dir = first.deletingLastPathComponent().resolvingSymlinksInPath()
            folder = dir
            var list = Self.scan(dir)
            if let i = list.firstIndex(where: { $0.lastPathComponent == first.lastPathComponent }) {
                index = i
            } else {
                list.append(first)
                list.sort(by: Self.naturalOrder)
                index = list.firstIndex(of: first) ?? 0
            }
            files = list
        }
        direction = 1
        cache.removeAll()
        failed.removeAll()
        show()
    }

    /// Picks up folder changes and externally edited files when the app is re-activated.
    func refresh() {
        let before = current
        var currentChanged = false
        for (url, decoded) in cache where ImageDecoder.modificationDate(url) != decoded.modified {
            cache[url] = nil
            if url == before { currentChanged = true }
        }
        failed.removeAll()
        if let folder {
            var list = Self.scan(folder)
            if let before, !list.contains(before), FileManager.default.fileExists(atPath: before.path) {
                list.append(before)
                list.sort(by: Self.naturalOrder)
            }
            if list != files {
                files = list
                if let before, let i = list.firstIndex(of: before) {
                    index = i
                } else {
                    index = min(index, max(0, list.count - 1))
                }
            }
        }
        if current != before || currentChanged {
            show()
        } else if current != nil {
            updateTitle()
            prefetch()
        }
    }

    func showEmptyState() {
        guard files.isEmpty else { return }
        show()
    }

    // MARK: Display

    private func show() {
        animationToken += 1
        fullResolutionURL = nil
        guard let url = current else {
            window.representedURL = nil
            window.title = "Resim"
            window.subtitle = ""
            canvas.showMessage("Bir resmi buraya sürükleyin ya da ⌘O ile açın")
            return
        }
        updateTitle()
        if let decoded = cache[url] {
            display(decoded, for: url)
        } else if failed.contains(url) {
            canvas.showMessage("Bu resim açılamadı")
        }
        prefetch()
    }

    private func display(_ decoded: DecodedImage, for url: URL) {
        canvas.show(decoded.image, pixelSize: decoded.pixelSize)
        updateTitle()
        if decoded.animated { animate(url) }
    }

    private func updateTitle() {
        guard let url = current else { return }
        window.representedURL = url
        window.title = url.lastPathComponent
        var info = "\(index + 1) / \(files.count)"
        if let decoded = cache[url] {
            info += "     \(Int(decoded.pixelSize.width)) × \(Int(decoded.pixelSize.height))"
        }
        window.subtitle = info
    }

    private func animate(_ url: URL) {
        animationToken += 1
        let token = animationToken
        CGAnimateImageAtURLWithBlock(url as CFURL, nil) { [weak self] _, frame, stop in
            guard let self, self.animationToken == token else {
                stop.pointee = true
                return
            }
            self.canvas.setContents(frame)
        }
    }

    // MARK: Loading

    private func prefetch() {
        let count = files.count
        guard count > 0 else { return }
        var wanted: [URL] = []
        for offset in [0, direction, -direction, 2 * direction] {
            let url = files[((index + offset) % count + count) % count]
            if !wanted.contains(url) { wanted.append(url) }
        }
        let wantedSet = Set(wanted)
        for (url, operation) in pending where !wantedSet.contains(url) {
            operation.cancel()
            pending[url] = nil
        }
        cache = cache.filter { wantedSet.contains($0.key) }
        for (position, url) in wanted.enumerated() where cache[url] == nil && pending[url] == nil && !failed.contains(url) {
            load(url, priority: position == 0 ? .veryHigh : .normal)
        }
    }

    private func load(_ url: URL, priority: Operation.QueuePriority) {
        let maxPixel = previewMaxPixel
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let decoded = ImageDecoder.decode(url, maxPixel: maxPixel)
            DispatchQueue.main.async { self?.finished(url, operation, decoded) }
        }
        operation.queuePriority = priority
        pending[url] = operation
        queue.addOperation(operation)
    }

    private func finished(_ url: URL, _ operation: Operation, _ decoded: DecodedImage?) {
        guard pending[url] === operation else { return }
        pending[url] = nil
        if let decoded { cache[url] = decoded } else { failed.insert(url) }
        guard url == current else { return }
        if let decoded {
            display(decoded, for: url)
        } else {
            canvas.showMessage("Bu resim açılamadı")
        }
    }

    private func requestFullResolution() {
        guard let url = current, fullResolutionURL != url, let decoded = cache[url], !decoded.animated,
              decoded.image.width < Int(decoded.pixelSize.width) else { return }
        fullResolutionURL = url
        let maxPixel = min(Int(max(decoded.pixelSize.width, decoded.pixelSize.height)), 16384)
        let operation = BlockOperation { [weak self] in
            let full = ImageDecoder.decode(url, maxPixel: maxPixel)
            DispatchQueue.main.async {
                guard let self, let full, self.fullResolutionURL == url, self.current == url else { return }
                self.canvas.setContents(full.image)
            }
        }
        operation.queuePriority = .veryHigh
        queue.addOperation(operation)
    }

    // MARK: Navigation

    private func go(_ delta: Int) {
        let count = files.count
        guard count > 1 else { return }
        direction = delta >= 0 ? 1 : -1
        index = ((index + delta) % count + count) % count
        show()
    }

    private func goTo(_ newIndex: Int) {
        guard files.indices.contains(newIndex), newIndex != index else { return }
        direction = newIndex > index ? 1 : -1
        index = newIndex
        show()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        switch event.keyCode {
        case 123, 116: go(-1)            // ←, Page Up
        case 124, 121, 49: go(1)         // →, Page Down, Space
        case 115: goTo(0)                // Home
        case 119: goTo(files.count - 1)  // End
        case 53:                         // Esc
            guard window.styleMask.contains(.fullScreen) else { return false }
            window.toggleFullScreen(nil)
        default:
            switch event.charactersIgnoringModifiers {
            case "+", "=": canvas.zoomCentered(by: 1.25)
            case "-": canvas.zoomCentered(by: 0.8)
            case "0": canvas.fitToWindow()
            case "1": canvas.actualSize()
            case "f", "F": window.toggleFullScreen(nil)
            default: return false
            }
        }
        return true
    }

    // MARK: Menu actions

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK { self?.open(panel.urls) }
        }
    }

    @objc func showInFinder(_ sender: Any?) {
        guard let url = current else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc func moveToTrash(_ sender: Any?) {
        guard let url = current else { return }
        NSWorkspace.shared.recycle([url]) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard error == nil else { NSSound.beep(); return }
                self.cache[url] = nil
                if let i = self.files.firstIndex(of: url) {
                    self.files.remove(at: i)
                    if self.index > i { self.index -= 1 }
                    self.index = min(self.index, max(0, self.files.count - 1))
                }
                self.show()
            }
        }
    }

    @objc func zoomIn(_ sender: Any?) { canvas.zoomCentered(by: 1.25) }
    @objc func zoomOut(_ sender: Any?) { canvas.zoomCentered(by: 0.8) }
    @objc func fitWindow(_ sender: Any?) { canvas.fitToWindow() }
    @objc func actualSize(_ sender: Any?) { canvas.actualSize() }
    @objc func previousImage(_ sender: Any?) { go(-1) }
    @objc func nextImage(_ sender: Any?) { go(1) }
    @objc func firstImage(_ sender: Any?) { goTo(0) }
    @objc func lastImage(_ sender: Any?) { goTo(files.count - 1) }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var viewer: Viewer!

    private static let defaultTypes = [
        "public.jpeg", "public.png", "public.heic", "public.heif", "com.compuserve.gif", "public.tiff",
        "com.microsoft.bmp", "org.webmproject.webp", "com.microsoft.ico", "public.jpeg-2000", "public.avif",
        "com.truevision.tga-image",
    ]

    func applicationWillFinishLaunching(_ notification: Notification) {
        viewer = Viewer()
        NSApp.mainMenu = buildMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--make-default") {
            makeDefault { failures in
                print(failures.isEmpty ? "Resim varsayılan görüntüleyici yapıldı." : "Başarısız: \(failures.joined(separator: ", "))")
                exit(failures.isEmpty ? 0 : 1)
            }
            return
        }
        viewer.window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.viewer.showEmptyState()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        viewer.open(urls)
        viewer.centerOnScreen()
        viewer.window.makeKeyAndOrderFront(nil)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        viewer.refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    private func makeDefault(completion: @escaping ([String]) -> Void) {
        let group = DispatchGroup()
        var failures: [String] = []
        for identifier in Self.defaultTypes {
            guard let type = UTType(identifier) else { continue }
            group.enter()
            NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type) { error in
                DispatchQueue.main.async {
                    if let error { failures.append("\(identifier) (\(error.localizedDescription))") }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { completion(failures) }
    }

    @objc private func makeDefaultFromMenu(_ sender: Any?) {
        makeDefault { failures in
            let alert = NSAlert()
            if failures.isEmpty {
                alert.messageText = "Resim artık varsayılan resim görüntüleyici."
                alert.informativeText = "JPEG, PNG, HEIC, GIF, TIFF, BMP, WebP ve diğer resimler Resim ile açılacak."
            } else {
                alert.messageText = "Bazı türler ayarlanamadı"
                alert.informativeText = failures.joined(separator: "\n")
            }
            alert.runModal()
        }
    }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            items.forEach { submenu.addItem($0) }
            top.submenu = submenu
            main.addItem(top)
        }
        func item(_ title: String, _ action: Selector, _ key: String = "",
                  _ modifiers: NSEvent.ModifierFlags = .command, _ target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            return item
        }
        func key(_ code: Int) -> String { String(Character(UnicodeScalar(UInt16(code))!)) }

        menu("Resim", [
            item("Resim Hakkında", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Varsayılan Resim Görüntüleyici Yap", #selector(makeDefaultFromMenu(_:)), "", [], self),
            .separator(),
            item("Resim'i Gizle", #selector(NSApplication.hide(_:)), "h"),
            item("Diğerlerini Gizle", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            .separator(),
            item("Resim'den Çık", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("Dosya", [
            item("Aç…", #selector(Viewer.openDocument(_:)), "o", .command, viewer),
            item("Finder'da Göster", #selector(Viewer.showInFinder(_:)), "r", .command, viewer),
            item("Çöp Sepetine Taşı", #selector(Viewer.moveToTrash(_:)), key(NSBackspaceCharacter), .command, viewer),
            .separator(),
            item("Kapat", #selector(NSWindow.performClose(_:)), "w"),
        ])
        menu("Görüntü", [
            item("Yakınlaştır", #selector(Viewer.zoomIn(_:)), "+", .command, viewer),
            item("Uzaklaştır", #selector(Viewer.zoomOut(_:)), "-", .command, viewer),
            item("Pencereye Sığdır", #selector(Viewer.fitWindow(_:)), "0", .command, viewer),
            item("Gerçek Boyut", #selector(Viewer.actualSize(_:)), "1", .command, viewer),
            .separator(),
            item("Tam Ekran", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        menu("Git", [
            item("Önceki Resim", #selector(Viewer.previousImage(_:)), key(NSLeftArrowFunctionKey), .command, viewer),
            item("Sonraki Resim", #selector(Viewer.nextImage(_:)), key(NSRightArrowFunctionKey), .command, viewer),
            item("İlk Resim", #selector(Viewer.firstImage(_:)), key(NSUpArrowFunctionKey), .command, viewer),
            item("Son Resim", #selector(Viewer.lastImage(_:)), key(NSDownArrowFunctionKey), .command, viewer),
        ])
        menu("Pencere", [
            item("Küçült", #selector(NSWindow.performMiniaturize(_:)), "m"),
        ])
        return main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
