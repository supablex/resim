import AppKit
import ImageIO
import UniformTypeIdentifiers

let backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1)

struct DecodedImage {
    let image: CGImage
    let pixelSize: CGSize
    let animated: Bool
    let imageCount: Int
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
        return DecodedImage(image: image, pixelSize: CGSize(width: width, height: height), animated: animated,
                            imageCount: CGImageSourceGetCount(source), modified: modified)
    }
}

// MARK: - Editing

enum EditOp {
    case rotate(Int)    // clockwise quarter turns
    case crop(CGRect)   // normalized (0...1), top-left origin
}

enum ImageEditor {
    static let fullRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// EXIF orientation that rotates an upright image clockwise by the given quarter turns.
    static func orientation(quarterTurns: Int) -> Int { [1, 6, 3, 8][(quarterTurns % 4 + 4) % 4] }

    static func pixelRect(_ normalized: CGRect, in size: CGSize) -> CGRect {
        func span(_ start: CGFloat, _ end: CGFloat, _ length: CGFloat) -> (CGFloat, CGFloat) {
            let lower = min(max((start * length).rounded(), 0), max(length - 1, 0))
            let upper = min(max((end * length).rounded(), lower + 1), length)
            return (lower, upper)
        }
        let (x0, x1) = span(normalized.minX, normalized.maxX, size.width)
        let (y0, y1) = span(normalized.minY, normalized.maxY, size.height)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    static func size(after edits: [EditOp], from size: CGSize) -> CGSize {
        edits.reduce(size) { size, edit in
            switch edit {
            case .rotate(let turns): return turns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
            case .crop(let rect): return pixelRect(rect, in: size).size
            }
        }
    }

    static func apply(_ edits: [EditOp], to image: CGImage) -> CGImage? {
        var result = image
        var turns = 0
        func flushRotation() -> Bool {
            let pending = turns
            turns = 0
            guard pending % 4 != 0, let rotated = oriented(result, orientation(quarterTurns: pending)) else { return pending % 4 == 0 }
            result = rotated
            return true
        }
        for edit in edits {
            switch edit {
            case .rotate(let quarterTurns):
                turns += quarterTurns
            case .crop(let rect):
                guard flushRotation(),
                      let cropped = result.cropping(to: pixelRect(rect, in: CGSize(width: result.width, height: result.height)))
                else { return nil }
                result = cropped
            }
        }
        return flushRotation() ? result : nil
    }

    /// Redraws the image so that the given EXIF orientation (1...8) becomes upright.
    static func oriented(_ image: CGImage, _ orientation: Int) -> CGImage? {
        guard (2...8).contains(orientation) else { return image }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let transform: CGAffineTransform
        switch orientation {
        case 2: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case 3: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 4: transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case 5: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case 6: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 7: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        default: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        }
        let swapped = orientation >= 5
        guard let context = makeContext(like: image, width: swapped ? image.height : image.width,
                                        height: swapped ? image.width : image.height) else { return nil }
        context.interpolationQuality = .none
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    private static func makeContext(like image: CGImage, width: Int, height: Int) -> CGContext? {
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let bits = image.bitsPerComponent > 8 ? 16 : 8
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        if opaque, let gray = image.colorSpace, gray.model == .monochrome,
           let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0,
                                   space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            return context
        }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? sRGB
        let info = (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space, bitmapInfo: info)
            ?? CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: info)
    }
}

enum ImageWriter {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static let writableTypes = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    /// Formats where a pure rotation can be stored by rewriting the orientation tag instead of recompressing.
    private static let losslessRotationTypes: Set<String> = ["public.jpeg", "public.heic"]

    static func writableType(for url: URL) -> UTType? {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()), writableTypes.contains(type.identifier) else { return nil }
        return type
    }

    /// Writes the edited image to `destination`. `type == nil` keeps the source format.
    static func write(source url: URL, edits: [EditOp], to destination: URL, type: String?) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let sourceType = CGImageSourceGetType(source) as String? else { throw Failure("Resim okunamadı.") }
        let type = type ?? sourceType
        guard writableTypes.contains(type) else { throw Failure("Bu dosya biçimi kaydedilemiyor. “Farklı Kaydet” ile JPEG veya PNG olarak kaydedin.") }
        if CGImageSourceGetCount(source) > 1, url.resolvingSymlinksInPath() == destination.resolvingSymlinksInPath() {
            throw Failure("Bu dosya birden fazla sayfa/resim içeriyor; üzerine yazılırsa diğerleri kaybolur. “Farklı Kaydet” kullanın.")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1

        let fileManager = FileManager.default
        let directory = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                            appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? fileManager.removeItem(at: directory) }
        let temporary = directory.appendingPathComponent(destination.lastPathComponent)

        var written = false
        if type == sourceType, losslessRotationTypes.contains(type), let currentTurns = [1: 0, 6: 1, 3: 2, 8: 3][orientation],
           let turns = rotationOnly(edits),
           let target = CGImageDestinationCreateWithURL(temporary as CFURL, type as CFString, 1, nil) {
            let options = [kCGImageDestinationOrientation: ImageEditor.orientation(quarterTurns: currentTurns + turns)] as CFDictionary
            written = CGImageDestinationCopyImageSource(target, source, options, nil)
        }
        if !written {
            try? fileManager.removeItem(at: temporary)
            try reencode(source, properties: properties, orientation: orientation, edits: edits, type: type, to: temporary)
        }
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: destination)
        }
    }

    private static func rotationOnly(_ edits: [EditOp]) -> Int? {
        var turns = 0
        for edit in edits {
            guard case .rotate(let quarterTurns) = edit else { return nil }
            turns += quarterTurns
        }
        return turns
    }

    private static func reencode(_ source: CGImageSource, properties: [CFString: Any], orientation: Int,
                                 edits: [EditOp], type: String, to url: URL) throws {
        guard let raw = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              let upright = ImageEditor.oriented(raw, orientation),
              let image = ImageEditor.apply(edits, to: upright) else { throw Failure("Resim işlenemedi.") }
        guard let target = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw Failure("Dosya oluşturulamadı.")
        }
        var output = properties
        for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth, kCGImagePropertyFileSize] {
            output[key] = nil
        }
        output[kCGImagePropertyOrientation] = 1
        if var tiff = output[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            output[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = output[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = image.width
            exif[kCGImagePropertyExifPixelYDimension] = image.height
            output[kCGImagePropertyExifDictionary] = exif
        }
        output[kCGImageDestinationLossyCompressionQuality] = 0.95
        CGImageDestinationAddImage(target, image, output as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw Failure("Dosya yazılamadı.") }
    }
}

// MARK: - Canvas

final class CropOverlay: NSView {
    var cropRect = CGRect.zero { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let r = cropRect
        let dim = NSBezierPath(rect: bounds)
        dim.append(NSBezierPath(rect: r))
        dim.windingRule = .evenOdd
        NSColor(white: 0, alpha: 0.6).setFill()
        dim.fill()

        let grid = NSBezierPath()
        grid.lineWidth = 0.5
        for i in 1...2 {
            let x = r.minX + r.width * CGFloat(i) / 3
            let y = r.minY + r.height * CGFloat(i) / 3
            grid.move(to: NSPoint(x: x, y: r.minY)); grid.line(to: NSPoint(x: x, y: r.maxY))
            grid.move(to: NSPoint(x: r.minX, y: y)); grid.line(to: NSPoint(x: r.maxX, y: y))
        }
        NSColor(white: 1, alpha: 0.4).setStroke()
        grid.stroke()

        NSColor.white.setStroke()
        NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5)).stroke()

        let length = min(20, r.width / 2, r.height / 2), thickness: CGFloat = 3
        func box(_ a: NSPoint, _ b: NSPoint) -> NSRect {
            NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        }
        NSColor.white.setFill()
        for (x, y, sx, sy) in [(r.minX, r.minY, 1.0, 1.0), (r.maxX, r.minY, -1.0, 1.0), (r.minX, r.maxY, 1.0, -1.0), (r.maxX, r.maxY, -1.0, -1.0)] {
            box(NSPoint(x: x - sx * thickness, y: y - sy * thickness), NSPoint(x: x + sx * length, y: y)).fill()
            box(NSPoint(x: x - sx * thickness, y: y - sy * thickness), NSPoint(x: x, y: y + sy * length)).fill()
        }
    }
}

final class ImageCanvas: NSView {
    var onKey: ((NSEvent) -> Bool)?
    var onSwipe: ((Int) -> Void)?
    var onDrop: (([URL]) -> Void)?
    var onNeedsFullResolution: (() -> Void)?
    /// Called when crop mode ends: the normalized crop rect, or nil if cancelled / unchanged.
    var onCropFinished: ((CGRect?) -> Void)?

    private let host = NSView()
    private let imageLayer = CALayer()
    private let messageLabel = NSTextField(labelWithString: "")
    private let hud = NSView()
    private let hudLabel = NSTextField(labelWithString: "")
    private var hudHide: DispatchWorkItem?

    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }
    private enum CropDragKind { case move, resize(Edges), create }
    private struct CropDrag { let kind: CropDragKind; let start: CGPoint; let startRect: CGRect }

    private(set) var isCropping = false
    private var cropRect = ImageEditor.fullRect
    private var cropDrag: CropDrag?
    private let cropOverlay = CropOverlay()
    private let cropBar = NSView()
    private let cropButtons = NSStackView()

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

        cropOverlay.frame = bounds
        cropOverlay.autoresizingMask = [.width, .height]
        cropOverlay.isHidden = true
        addSubview(cropOverlay)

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

        cropBar.wantsLayer = true
        cropBar.layer?.backgroundColor = NSColor(white: 0, alpha: 0.65).cgColor
        cropBar.layer?.cornerRadius = 10
        cropBar.isHidden = true
        let cancelButton = NSButton(title: "İptal", target: self, action: #selector(cancelCropClicked(_:)))
        let applyButton = NSButton(title: "Kırp", target: self, action: #selector(applyCropClicked(_:)))
        applyButton.bezelColor = .controlAccentColor
        cancelButton.toolTip = "Esc"
        applyButton.toolTip = "Return"
        cropButtons.setViews([cancelButton, applyButton], in: .leading)
        cropButtons.spacing = 8
        cropButtons.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        cropBar.addSubview(cropButtons)
        addSubview(cropBar)

        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))

        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    private var backing: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    private var actualScale: CGFloat { 1 / backing }
    /// Area the image is fitted into; leaves room for crop handles and the crop bar while cropping.
    private var layoutArea: CGRect {
        guard isCropping else { return bounds }
        return CGRect(x: 32, y: 76, width: max(bounds.width - 64, 1), height: max(bounds.height - 108, 1))
    }
    private var fitScale: CGFloat {
        let area = layoutArea
        guard hasImage, area.width > 0, area.height > 0 else { return actualScale }
        return min(area.width / pixelSize.width, area.height / pixelSize.height)
    }
    private var minScale: CGFloat { min(fitScale, actualScale) }
    private var maxScale: CGFloat { max(actualScale * 32, fitScale) }
    private var hasImage: Bool { pixelSize.width > 0 && pixelSize.height > 0 }
    private var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
    private var canPan: Bool { imageLayer.frame.width > bounds.width + 0.5 || imageLayer.frame.height > bounds.height + 0.5 }

    // MARK: Content

    func show(_ image: CGImage, pixelSize: CGSize) {
        resetCrop()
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
        resetCrop()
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
        guard hasImage, !isCropping else { return }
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
        let area = layoutArea
        origin.x = width <= area.width ? area.minX + (area.width - width) / 2 : min(0, max(bounds.width - width, origin.x))
        origin.y = height <= area.height ? area.minY + (area.height - height) / 2 : min(0, max(bounds.height - height, origin.y))
        let b = backing
        func snap(_ value: CGFloat) -> CGFloat { (value * b).rounded() / b }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = CGRect(x: snap(origin.x), y: snap(origin.y), width: snap(width), height: snap(height))
        CATransaction.commit()
        updateFilter()
        if isCropping { cropOverlay.cropRect = viewRect(cropRect) }
        if width * b > CGFloat(contentsPixelWidth) * 1.02 { onNeedsFullResolution?() }
    }

    private func updateFilter() {
        guard contentsPixelWidth > 0 else { return }
        let ratio = pixelSize.width * scale * backing / CGFloat(contentsPixelWidth)
        imageLayer.magnificationFilter = ratio >= 3 ? .nearest : .linear
    }

    private func showZoomHUD() {
        showHUD("\(Int((scale * backing * 100).rounded()))%")
    }

    func showHUD(_ text: String, duration: TimeInterval = 0.9) {
        hudLabel.stringValue = text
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
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    // MARK: Crop

    func beginCrop() {
        guard hasImage, !isCropping else { return }
        isCropping = true
        cropRect = ImageEditor.fullRect
        cropDrag = nil
        cropOverlay.isHidden = false
        cropBar.isHidden = false
        fitMode = true
        relayoutImage()
        needsLayout = true
        showHUD("Kırpılacak alanı sürükleyerek seçin", duration: 2)
    }

    func endCrop(apply: Bool) {
        guard isCropping else { return }
        let rect = cropRect
        resetCrop()
        relayoutImage()
        let unchanged = ImageEditor.pixelRect(rect, in: pixelSize) == CGRect(origin: .zero, size: pixelSize)
        onCropFinished?(apply && !unchanged ? rect : nil)
    }

    private func resetCrop() {
        guard isCropping else { return }
        isCropping = false
        cropDrag = nil
        cropOverlay.isHidden = true
        cropBar.isHidden = true
        fitMode = true
        needsLayout = true
        hudHide?.cancel()
        hud.alphaValue = 0
        NSCursor.arrow.set()
    }

    @objc private func cancelCropClicked(_ sender: Any?) { endCrop(apply: false) }
    @objc private func applyCropClicked(_ sender: Any?) { endCrop(apply: true) }

    /// Normalized (top-left origin) rect -> view coordinates.
    private func viewRect(_ rect: CGRect) -> CGRect {
        let frame = imageLayer.frame
        return CGRect(x: frame.minX + rect.minX * frame.width, y: frame.maxY - rect.maxY * frame.height,
                      width: rect.width * frame.width, height: rect.height * frame.height)
    }

    private func normalizedPoint(_ point: CGPoint) -> CGPoint {
        let frame = imageLayer.frame
        return CGPoint(x: (point.x - frame.minX) / frame.width, y: (frame.maxY - point.y) / frame.height)
    }

    /// nil = outside the crop rect, empty = inside (move), otherwise the grabbed edges.
    private func cropEdges(at point: CGPoint) -> Edges? {
        let r = viewRect(cropRect), tolerance: CGFloat = 10
        guard r.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { return nil }
        var edges: Edges = []
        if abs(point.x - r.minX) <= tolerance { edges.insert(.left) } else if abs(point.x - r.maxX) <= tolerance { edges.insert(.right) }
        if abs(point.y - r.maxY) <= tolerance { edges.insert(.top) } else if abs(point.y - r.minY) <= tolerance { edges.insert(.bottom) }
        return edges
    }

    private func cropCursor(at point: CGPoint) -> NSCursor {
        if !cropBar.isHidden, cropBar.frame.contains(point) { return .arrow }
        guard let edges = cropEdges(at: point) else { return .crosshair }
        if edges.isEmpty { return .openHand }
        if edges == .left || edges == .right { return .resizeLeftRight }
        if edges == .top || edges == .bottom { return .resizeUpDown }
        return .crosshair
    }

    private func cropMouseDown(_ point: CGPoint) {
        let p = normalizedPoint(point)
        let start = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
        switch cropEdges(at: point) {
        case let edges? where edges.isEmpty:
            cropDrag = CropDrag(kind: .move, start: start, startRect: cropRect)
            NSCursor.closedHand.set()
        case let edges?:
            cropDrag = CropDrag(kind: .resize(edges), start: p, startRect: cropRect)
        case nil:
            cropDrag = CropDrag(kind: .create, start: start, startRect: cropRect)
        }
    }

    private func cropMouseDragged(_ point: CGPoint) {
        guard let drag = cropDrag else { return }
        let frame = imageLayer.frame
        guard frame.width > 0, frame.height > 0 else { return }
        let p = normalizedPoint(point)
        let s = drag.startRect
        let dx = p.x - drag.start.x, dy = p.y - drag.start.y
        let minWidth = min(1, max(16 / frame.width, 1 / pixelSize.width))
        let minHeight = min(1, max(16 / frame.height, 1 / pixelSize.height))
        switch drag.kind {
        case .move:
            cropRect.origin = CGPoint(x: min(max(s.minX + dx, 0), 1 - s.width), y: min(max(s.minY + dy, 0), 1 - s.height))
        case .resize(let edges):
            var minX = s.minX, maxX = s.maxX, minY = s.minY, maxY = s.maxY
            if edges.contains(.left) { minX = min(max(s.minX + dx, 0), maxX - minWidth) }
            if edges.contains(.right) { maxX = max(min(s.maxX + dx, 1), minX + minWidth) }
            if edges.contains(.top) { minY = min(max(s.minY + dy, 0), maxY - minHeight) }
            if edges.contains(.bottom) { maxY = max(min(s.maxY + dy, 1), minY + minHeight) }
            cropRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        case .create:
            let c = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
            let rect = CGRect(x: min(c.x, drag.start.x), y: min(c.y, drag.start.y),
                              width: abs(c.x - drag.start.x), height: abs(c.y - drag.start.y))
            guard rect.width >= minWidth, rect.height >= minHeight else { return }
            cropRect = rect
        }
        cropOverlay.cropRect = viewRect(cropRect)
        let pixels = ImageEditor.pixelRect(cropRect, in: pixelSize)
        showHUD("\(Int(pixels.width)) × \(Int(pixels.height))")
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
        hud.frame = NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: isCropping ? 72 : 24, width: size.width, height: size.height)
        hudLabel.setFrameOrigin(NSPoint(x: 10, y: 5))
        let barSize = cropButtons.fittingSize
        cropBar.frame = NSRect(x: ((bounds.width - barSize.width) / 2).rounded(), y: 16, width: barSize.width, height: barSize.height)
        cropButtons.frame = cropBar.bounds
    }

    // MARK: Events

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if isCropping, cropBar.frame.contains(local) { return super.hitTest(point) }
        return self
    }

    override func keyDown(with event: NSEvent) {
        if isCropping, event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            switch event.keyCode {
            case 36, 76: endCrop(apply: true); return   // Return, Enter
            case 53: endCrop(apply: false); return      // Esc
            default: break
            }
        }
        if onKey?(event) != true { super.keyDown(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard hasImage, !isCropping else { return }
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
        guard !isCropping else { return }
        toggleZoom(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        guard isCropping, cropDrag == nil else { return }
        cropCursor(at: convert(event.locationInWindow, from: nil)).set()
    }

    override func mouseDown(with event: NSEvent) {
        if isCropping {
            cropMouseDown(convert(event.locationInWindow, from: nil))
            return
        }
        if event.clickCount == 2 {
            toggleZoom(at: convert(event.locationInWindow, from: nil))
            return
        }
        isPanning = canPan
        if isPanning { NSCursor.closedHand.push() }
    }

    override func mouseDragged(with event: NSEvent) {
        if isCropping {
            cropMouseDragged(convert(event.locationInWindow, from: nil))
            return
        }
        guard isPanning else { return }
        origin.x += event.deltaX
        origin.y -= event.deltaY
        applyGeometry()
    }

    override func mouseUp(with event: NSEvent) {
        if isCropping {
            cropDrag = nil
            cropCursor(at: convert(event.locationInWindow, from: nil)).set()
            return
        }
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
        isCropping || imageURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = imageURLs(sender)
        guard !isCropping, !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }
}

// MARK: - Viewer

extension NSToolbarItem.Identifier {
    static let rotateLeft = NSToolbarItem.Identifier("rotateLeft")
    static let rotateRight = NSToolbarItem.Identifier("rotateRight")
    static let crop = NSToolbarItem.Identifier("crop")
    static let undoEdit = NSToolbarItem.Identifier("undoEdit")
    static let save = NSToolbarItem.Identifier("save")
}

final class Viewer: NSObject, NSToolbarDelegate, NSMenuItemValidation, NSWindowDelegate {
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
    /// Unsaved rotate/crop operations; they always belong to `editURL` (the current image).
    private var edits: [EditOp] = []
    private var editURL: URL?
    private var editGeneration = 0
    private var isSaving = false
    private var toolbarItems: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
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
    var hasUnsavedEdits: Bool { !edits.isEmpty }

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
        window.delegate = self
        let toolbar = NSToolbar(identifier: "ResimToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.setFrameAutosaveName("ResimWindow")
        centerOnScreen()
        window.makeFirstResponder(canvas)

        canvas.onKey = { [weak self] in self?.handleKey($0) ?? false }
        canvas.onSwipe = { [weak self] in self?.go($0) }
        canvas.onDrop = { [weak self] in self?.open($0) }
        canvas.onNeedsFullResolution = { [weak self] in self?.requestFullResolution() }
        canvas.onCropFinished = { [weak self] rect in
            guard let self else { return }
            if let rect {
                self.edits.append(.crop(rect))
                self.editsChanged()
            } else {
                self.updateEditingUI()
            }
        }
        updateEditingUI()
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
        guard !urls.isEmpty, !canvas.isCropping, !isSaving else { return }
        confirmUnsaved { [weak self] in self?.openNow(urls) }
    }

    private func openNow(_ urls: [URL]) {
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
        guard edits.isEmpty, !canvas.isCropping, !isSaving else { return }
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
        if editURL != current {
            edits.removeAll()
            editURL = current
            editGeneration += 1
        }
        defer { updateEditingUI() }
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
        if !edits.isEmpty, let edited = ImageEditor.apply(edits, to: decoded.image) {
            canvas.show(edited, pixelSize: ImageEditor.size(after: edits, from: decoded.pixelSize))
        } else {
            canvas.show(decoded.image, pixelSize: decoded.pixelSize)
            if decoded.animated { animate(url) }
        }
        updateTitle()
        updateEditingUI()
    }

    private func updateTitle() {
        guard let url = current else { return }
        window.representedURL = url
        window.title = url.lastPathComponent
        var info = "\(index + 1) / \(files.count)"
        if let decoded = cache[url] {
            let size = ImageEditor.size(after: edits, from: decoded.pixelSize)
            info += "     \(Int(size.width)) × \(Int(size.height))"
        }
        if !edits.isEmpty { info += "     • Düzenlendi" }
        window.subtitle = info
        window.isDocumentEdited = !edits.isEmpty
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
        let edits = edits, generation = editGeneration
        let operation = BlockOperation { [weak self] in
            guard let full = ImageDecoder.decode(url, maxPixel: maxPixel),
                  let image = edits.isEmpty ? full.image : ImageEditor.apply(edits, to: full.image) else { return }
            DispatchQueue.main.async {
                guard let self, self.fullResolutionURL == url, self.current == url, self.editGeneration == generation else { return }
                self.canvas.setContents(image)
            }
        }
        operation.queuePriority = .veryHigh
        queue.addOperation(operation)
    }

    // MARK: Navigation

    private var canNavigate: Bool { !canvas.isCropping && !isSaving }

    private func go(_ delta: Int) {
        guard files.count > 1, canNavigate else { return }
        confirmUnsaved { [weak self] in
            guard let self, self.files.count > 1 else { return }
            let count = self.files.count
            self.direction = delta >= 0 ? 1 : -1
            self.index = ((self.index + delta) % count + count) % count
            self.show()
        }
    }

    private func goTo(_ newIndex: Int) {
        guard files.indices.contains(newIndex), newIndex != index, canNavigate else { return }
        confirmUnsaved { [weak self] in
            guard let self, self.files.indices.contains(newIndex), newIndex != self.index else { return }
            self.direction = newIndex > self.index ? 1 : -1
            self.index = newIndex
            self.show()
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty, !canvas.isCropping else { return false }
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
        guard let url = current, canNavigate else { return }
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

    // MARK: Editing

    private var canEdit: Bool {
        guard let url = current, let decoded = cache[url], !decoded.animated else { return false }
        return !canvas.isCropping && !isSaving
    }
    private var canSaveAs: Bool { !edits.isEmpty && !canvas.isCropping && !isSaving }
    private var canOverwrite: Bool {
        guard let url = current, cache[url]?.imageCount == 1 else { return false }
        return canSaveAs && ImageWriter.writableType(for: url) != nil
    }

    @objc func rotateLeft(_ sender: Any?) { addEdit(.rotate(-1)) }
    @objc func rotateRight(_ sender: Any?) { addEdit(.rotate(1)) }

    @objc func crop(_ sender: Any?) {
        guard canEdit else { NSSound.beep(); return }
        canvas.beginCrop()
        updateEditingUI()
    }

    @objc func undoEdit(_ sender: Any?) {
        guard canEdit, !edits.isEmpty else { NSSound.beep(); return }
        edits.removeLast()
        editsChanged()
    }

    @objc func revertEdits(_ sender: Any?) {
        guard canEdit, !edits.isEmpty else { NSSound.beep(); return }
        edits.removeAll()
        editsChanged()
    }

    @objc func saveOverwrite(_ sender: Any?) { overwrite(then: nil) }

    @objc func saveAs(_ sender: Any?) {
        saveAs { [weak self] saved in
            if let saved { self?.openNow([saved]) }
        }
    }

    private func addEdit(_ edit: EditOp) {
        guard canEdit else { NSSound.beep(); return }
        edits.append(edit)
        editsChanged()
    }

    private func editsChanged() {
        editGeneration += 1
        animationToken += 1
        fullResolutionURL = nil
        if let url = current, let decoded = cache[url] { display(decoded, for: url) }
        updateTitle()
        updateEditingUI()
    }

    private func updateEditingUI() {
        let editable = canEdit
        toolbarItems[.rotateLeft]?.isEnabled = editable
        toolbarItems[.rotateRight]?.isEnabled = editable
        toolbarItems[.crop]?.isEnabled = editable
        toolbarItems[.undoEdit]?.isEnabled = editable && !edits.isEmpty
        toolbarItems[.save]?.isEnabled = canSaveAs
        window.isDocumentEdited = !edits.isEmpty
    }

    /// Asks what to do with unsaved edits, then runs `proceed` unless the user cancels.
    func confirmUnsaved(_ proceed: @escaping () -> Void, cancelled: (() -> Void)? = nil) {
        guard !edits.isEmpty, let url = current else { proceed(); return }
        guard window.attachedSheet == nil, !isSaving else { NSSound.beep(); cancelled?(); return }
        canvas.endCrop(apply: false)
        let alert = NSAlert()
        alert.messageText = "“\(url.lastPathComponent)” üzerindeki değişiklikler kaydedilsin mi?"
        alert.informativeText = "Kaydetmezseniz döndürme ve kırpma işlemleri kaybolacak."
        let overwriteButton = alert.addButton(withTitle: "Üzerine Yaz")
        let saveAsButton = alert.addButton(withTitle: "Farklı Kaydet…")
        let discardButton = alert.addButton(withTitle: "Kaydetme")
        discardButton.keyEquivalent = "d"
        discardButton.keyEquivalentModifierMask = .command
        alert.addButton(withTitle: "İptal").keyEquivalent = "\u{1b}"
        if !canOverwrite {
            overwriteButton.isEnabled = false
            overwriteButton.keyEquivalent = ""
            saveAsButton.keyEquivalent = "\r"
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.overwrite { $0 ? proceed() : cancelled?() }
            case .alertSecondButtonReturn:
                DispatchQueue.main.async {
                    self.saveAs { $0 != nil ? proceed() : cancelled?() }
                }
            case .alertThirdButtonReturn:
                self.edits.removeAll()
                self.editGeneration += 1
                self.updateTitle()
                self.updateEditingUI()
                proceed()
            default:
                cancelled?()
            }
        }
    }

    /// Drops stale decoded data for a file that was just written and adds it to the browsed folder list if needed.
    private func forgetCachedFile(_ url: URL) {
        let target = url.resolvingSymlinksInPath()
        for key in Array(cache.keys) + Array(failed) + Array(pending.keys) where key.resolvingSymlinksInPath() == target {
            cache[key] = nil
            failed.remove(key)
            pending[key]?.cancel()
            pending[key] = nil
        }
        guard let folder, target.deletingLastPathComponent() == folder,
              !files.contains(where: { $0.resolvingSymlinksInPath() == target }), ImageDecoder.canOpen(target) else { return }
        let before = current
        files.append(target)
        files.sort(by: Self.naturalOrder)
        if let before, let i = files.firstIndex(of: before) { index = i }
    }

    private func overwrite(then completion: ((Bool) -> Void)?) {
        guard let url = current, canOverwrite else { NSSound.beep(); completion?(false); return }
        performSave(to: url, type: nil) { [weak self] saved in
            guard let self else { return }
            if saved {
                self.show()
                self.canvas.showHUD("Kaydedildi")
            }
            completion?(saved)
        }
    }

    private func saveAs(then completion: @escaping (URL?) -> Void) {
        guard let url = current, canSaveAs else { NSSound.beep(); completion(nil); return }
        let type = ImageWriter.writableType(for: url) ?? .png
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.allowsOtherFileTypes = true
        panel.isExtensionHidden = false
        panel.directoryURL = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = ImageWriter.writableType(for: url) != nil ? url.pathExtension : (type.preferredFilenameExtension ?? "png")
        panel.nameFieldStringValue = "\(base) (düzenlenmiş).\(ext)"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let destination = panel.url else { completion(nil); return }
            let chosen = ImageWriter.writableType(for: destination) ?? type
            self.performSave(to: destination, type: chosen.identifier) { saved in
                completion(saved ? destination : nil)
            }
        }
    }

    private func performSave(to destination: URL, type: String?, completion: @escaping (Bool) -> Void) {
        guard let source = current else { completion(false); return }
        let edits = edits
        isSaving = true
        updateEditingUI()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try ImageWriter.write(source: source, edits: edits, to: destination, type: type) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSaving = false
                switch result {
                case .success:
                    if self.current == source {
                        self.edits.removeAll()
                        self.editGeneration += 1
                    }
                    self.forgetCachedFile(destination)
                    self.updateTitle()
                    self.updateEditingUI()
                    completion(true)
                case .failure(let error):
                    self.updateEditingUI()
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Resim kaydedilemedi"
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: self.window) { _ in completion(false) }
                }
            }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let free = window.attachedSheet == nil
        switch menuItem.action {
        case #selector(rotateLeft(_:)), #selector(rotateRight(_:)), #selector(crop(_:)):
            return free && canEdit
        case #selector(undoEdit(_:)), #selector(revertEdits(_:)):
            return free && canEdit && !edits.isEmpty
        case #selector(saveOverwrite(_:)):
            return free && canOverwrite
        case #selector(saveAs(_:)):
            return free && canSaveAs
        case #selector(openDocument(_:)), #selector(moveToTrash(_:)), #selector(previousImage(_:)),
             #selector(nextImage(_:)), #selector(firstImage(_:)), #selector(lastImage(_:)):
            return free && canNavigate
        default:
            return true
        }
    }

    // MARK: Window & toolbar

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !edits.isEmpty else { return true }
        confirmUnsaved { [weak self] in self?.window.close() }
        return false
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .rotateLeft, .rotateRight, .crop, .space, .undoEdit, .save]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func button(_ label: String, _ symbol: String, _ action: Selector, _ shortcut: String) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = label
            item.toolTip = "\(label) (\(shortcut))"
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.isBordered = true
            item.target = self
            item.action = action
            return item
        }
        let item: NSToolbarItem
        switch identifier {
        case .rotateLeft: item = button("Sola Döndür", "rotate.left", #selector(rotateLeft(_:)), "⌥⌘←")
        case .rotateRight: item = button("Sağa Döndür", "rotate.right", #selector(rotateRight(_:)), "⌥⌘→")
        case .crop: item = button("Kırp", "crop", #selector(crop(_:)), "⌘K")
        case .undoEdit: item = button("Geri Al", "arrow.uturn.backward", #selector(undoEdit(_:)), "⌘Z")
        case .save:
            let menuItem = NSMenuToolbarItem(itemIdentifier: identifier)
            menuItem.label = "Kaydet"
            menuItem.toolTip = "Kaydet"
            menuItem.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "Kaydet")
            menuItem.showsIndicator = true
            let menu = NSMenu()
            menu.addItem(withTitle: "Üzerine Yaz", action: #selector(saveOverwrite(_:)), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Farklı Kaydet…", action: #selector(saveAs(_:)), keyEquivalent: "").target = self
            menuItem.menu = menu
            item = menuItem
        default:
            return nil
        }
        item.autovalidates = false
        toolbarItems[identifier] = item
        return item
    }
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard viewer.hasUnsavedEdits else { return .terminateNow }
        viewer.window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in
            self?.viewer.confirmUnsaved({ NSApp.reply(toApplicationShouldTerminate: true) },
                                        cancelled: { NSApp.reply(toApplicationShouldTerminate: false) })
        }
        return .terminateLater
    }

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
            .separator(),
            item("Üzerine Yaz", #selector(Viewer.saveOverwrite(_:)), "s", .command, viewer),
            item("Farklı Kaydet…", #selector(Viewer.saveAs(_:)), "s", [.command, .shift], viewer),
            .separator(),
            item("Çöp Sepetine Taşı", #selector(Viewer.moveToTrash(_:)), key(NSBackspaceCharacter), .command, viewer),
            .separator(),
            item("Kapat", #selector(NSWindow.performClose(_:)), "w"),
        ])
        menu("Düzen", [
            item("Geri Al", #selector(Viewer.undoEdit(_:)), "z", .command, viewer),
            item("Tüm Değişiklikleri Geri Al", #selector(Viewer.revertEdits(_:)), "", [], viewer),
            .separator(),
            item("Sola Döndür", #selector(Viewer.rotateLeft(_:)), key(NSLeftArrowFunctionKey), [.command, .option], viewer),
            item("Sağa Döndür", #selector(Viewer.rotateRight(_:)), key(NSRightArrowFunctionKey), [.command, .option], viewer),
            item("Kırp…", #selector(Viewer.crop(_:)), "k", .command, viewer),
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
