import AppKit

enum FrameQuality: String {
    case thumbnail, preview, original
}

struct CanvasFrame {
    let serial: Int
    let file: PhotoFile
    let loaded: LoadedImage
    let quality: FrameQuality
    let portrait: PortraitAdjustment?
}

struct PaintedFrame {
    let frame: CanvasFrame
    let displaySize: CGSize
    let backingScale: CGFloat
}

final class PhotoCanvas: NSView {
    static let centered = CGPoint(x: 0.5, y: 0.5)
    static let defaultFitInset: CGFloat = 18
    var fitInset = defaultFitInset { didSet { refreshViewport() } }

    var onPaint: ((PaintedFrame) -> Void)?
    var onToggleZoom: ((CGPoint?) -> Void)?
    var onMagnify: (() -> Void)?
    var onPan: (() -> Void)?
    var onClick: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    var onDrop: (([URL]) -> Void)?
    var onResize: (() -> Void)?
    private(set) var frameImage: CanvasFrame?
    // Screen pixels per source pixel. A nil value fits the image to the window.
    private(set) var zoomScale: CGFloat?
    var usesLinkedCenter = false
    private let message = NSTextField(wrappingLabelWithString: "")
    private var lastDrawnSerial: Int?
    private(set) var center = PhotoCanvas.centered
    private var dragStart: (point: CGPoint, origin: CGPoint)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        message.alignment = .center
        message.font = .systemFont(ofSize: 15, weight: .medium)
        message.textColor = .secondaryLabelColor
        message.translatesAutoresizingMaskIntoConstraints = false
        addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.centerYAnchor.constraint(equalTo: centerYAnchor),
            message.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 32),
            message.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),
            message.widthAnchor.constraint(lessThanOrEqualToConstant: 520)
        ])
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { nil }

    var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    var previewLimit: Int {
        let requested = Int(max(bounds.width, bounds.height) * backingScale)
        return [1280, 1920, 2560, 3200, 4096].first(where: { $0 >= requested }) ?? 4096
    }

    var visibleCenter: CGPoint {
        normalizedPoint(CGPoint(x: bounds.midX, y: bounds.midY))
    }

    var displayedImageRect: CGRect? { frameImage.map(imageRect(for:)) }

    func preservingZoomedPosition(during layout: () -> Void) {
        let originInWindow = zoomScale == nil ? nil : displayedImageRect.map { convert($0.origin, to: nil) }
        layout()
        if let originInWindow, let rect = displayedImageRect {
            moveImage(to: convert(originInWindow, from: nil), imageSize: rect.size)
        }
    }

    func setZoom(_ scale: CGFloat?, center: CGPoint = PhotoCanvas.centered) {
        let scaleChanged = zoomScale != scale
        guard scaleChanged || self.center != center else { return }
        zoomScale = scale
        self.center = center
        if scaleChanged { refreshViewport() } else { needsDisplay = true }
    }

    func panInsets(at scale: CGFloat) -> CGPoint? {
        guard let frameImage else { return nil }
        let size = referenceSize(for: frameImage)
        return CGPoint(x: min(0.5, bounds.width * backingScale / (2 * size.width * scale)),
                       y: min(0.5, bounds.height * backingScale / (2 * size.height * scale)))
    }

    func show(_ frame: CanvasFrame?, message text: String = "") {
        frameImage = frame
        dragStart = nil
        message.stringValue = text
        message.isHidden = text.isEmpty
        setAccessibilityLabel(frame?.file.url.lastPathComponent ?? text)
        refreshViewport()
    }

    override func layout() {
        super.layout()
        onResize?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
        onResize?()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.051, green: 0.055, blue: 0.064, alpha: 1).setFill()
        dirtyRect.fill()
        guard let frame = frameImage, let context = NSGraphicsContext.current?.cgContext else { return }
        let bitmap = frame.loaded.bitmap
        let rect = imageRect(for: frame)
        guard rect.width > 0, rect.height > 0 else { return }
        let rawWidth = CGFloat(bitmap.image.width)
        let rawHeight = CGFloat(bitmap.image.height)

        context.saveGState()
        context.clip(to: bounds)
        context.interpolationQuality = frame.quality == .original && (zoomScale ?? 0) >= 1 ? .none : .high
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / CGFloat(bitmap.pixelWidth), y: rect.height / CGFloat(bitmap.pixelHeight))
        context.concatenate(bitmap.orientation.transform(width: rawWidth, height: rawHeight))
        context.translateBy(x: 0, y: rawHeight)
        context.scaleBy(x: 1, y: -1)
        context.draw(bitmap.image, in: CGRect(x: 0, y: 0, width: rawWidth, height: rawHeight))
        context.restoreGState()

        if lastDrawnSerial != frame.serial {
            lastDrawnSerial = frame.serial
            onPaint?(PaintedFrame(frame: frame, displaySize: rect.size, backingScale: backingScale))
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onClick?()
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            if frameImage != nil {
                onToggleZoom?(normalizedPoint(point))
            } else {
                onOpenFolder?()
            }
        } else if let rect = displayedImageRect, canPan(rect) {
            dragStart = (event.locationInWindow, convert(rect.origin, to: nil))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let rect = displayedImageRect, canPan(rect) else { return }
        let point = event.locationInWindow
        let origin = CGPoint(
            x: dragStart.origin.x + point.x - dragStart.point.x,
            y: dragStart.origin.y + point.y - dragStart.point.y
        )
        moveImage(to: convert(origin, from: nil), imageSize: rect.size)
        onPan?()
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard let rect = displayedImageRect, canPan(rect) else { return }
        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        moveImage(to: CGPoint(
            x: rect.minX + event.scrollingDeltaX * multiplier,
            y: rect.minY + event.scrollingDeltaY * multiplier
        ), imageSize: rect.size)
        onPan?()
    }

    override func magnify(with event: NSEvent) {
        guard event.phase != .cancelled else { return }
        magnify(by: 1 + event.magnification, around: convert(event.locationInWindow, from: nil))
    }

    override func smartMagnify(with event: NSEvent) {
        guard frameImage != nil else { return }
        onToggleZoom?(normalizedPoint(convert(event.locationInWindow, from: nil)))
    }

    private func magnify(by factor: CGFloat, around point: CGPoint) {
        guard let frame = frameImage, factor.isFinite, factor > 0, factor != 1 else { return }
        let minimum = fitScale(for: frame)
        let current = zoomScale ?? minimum
        let scaled = max(minimum, min(4, current * factor))
        let nextScale = scaled == minimum ? nil : scaled
        guard nextScale != zoomScale else { return }
        if let nextScale {
            let anchor = normalizedPoint(point)
            zoomScale = nextScale
            let size = imageSize(for: frame)
            moveImage(to: CGPoint(x: point.x - anchor.x * size.width, y: point.y - anchor.y * size.height), imageSize: size)
            refreshViewport()
        } else {
            setZoom(nil)
        }
        onMagnify?()
    }

    override func resetCursorRects() {
        if let rect = displayedImageRect, canPan(rect) {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = dropURLs(sender)
        guard !urls.isEmpty, let onDrop else { return false }
        onDrop(urls)
        return true
    }

    private func dropURLs(_ sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    private func imageRect(for frame: CanvasFrame) -> CGRect {
        let size = imageSize(for: frame)
        let x = imageOrigin(viewport: bounds.width, image: size.width, relativeCenter: center.x)
        let y = imageOrigin(viewport: bounds.height, image: size.height, relativeCenter: center.y)
        let deviceOrigin = convertToBacking(CGPoint(x: x, y: y))
        let alignedOrigin = convertFromBacking(CGPoint(x: deviceOrigin.x.rounded(), y: deviceOrigin.y.rounded()))
        return CGRect(origin: alignedOrigin, size: size)
    }

    private func referenceSize(for frame: CanvasFrame) -> CGSize {
        let bitmap = frame.loaded.bitmap
        let width = CGFloat(bitmap.pixelWidth)
        let height = CGFloat(bitmap.pixelHeight)
        guard frame.quality != .original else { return CGSize(width: width, height: height) }
        let scale = max(1, CGFloat(max(bitmap.metadata.width, bitmap.metadata.height)) / max(width, height))
        return CGSize(width: width * scale, height: height * scale)
    }

    private func fitScale(for frame: CanvasFrame) -> CGFloat {
        let size = referenceSize(for: frame)
        let inset = fitInset * 2
        let fit = min(max(1, bounds.width - inset) / size.width, max(1, bounds.height - inset) / size.height) * backingScale
        let limit = frame.quality == .thumbnail ? 3 * CGFloat(frame.loaded.bitmap.pixelWidth) * backingScale / size.width : 1
        return min(fit, limit, 1)
    }

    private func imageSize(for frame: CanvasFrame) -> CGSize {
        let size = referenceSize(for: frame)
        let scale = (zoomScale ?? fitScale(for: frame)) / backingScale
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private func imageOrigin(viewport: CGFloat, image: CGFloat, relativeCenter: CGFloat) -> CGFloat {
        if usesLinkedCenter && zoomScale != nil { return viewport / 2 - relativeCenter * image }
        guard image > viewport else { return (viewport - image) / 2 }
        return min(0, max(viewport - image, viewport / 2 - relativeCenter * image))
    }

    private func normalizedPoint(_ point: CGPoint) -> CGPoint {
        guard let rect = displayedImageRect else { return Self.centered }
        return CGPoint(
            x: min(1, max(0, (point.x - rect.minX) / rect.width)),
            y: min(1, max(0, (point.y - rect.minY) / rect.height))
        )
    }

    private func canPan(_ rect: CGRect) -> Bool {
        zoomScale != nil && (usesLinkedCenter || rect.width > bounds.width || rect.height > bounds.height)
    }

    private func moveImage(to origin: CGPoint, imageSize: CGSize) {
        func clampedCenter(viewport: CGFloat, length: CGFloat, start: CGFloat) -> CGFloat {
            let inset = usesLinkedCenter ? 0 : min(0.5, viewport / (2 * length))
            return min(1 - inset, max(inset, (viewport / 2 - start) / length))
        }
        center = CGPoint(
            x: clampedCenter(viewport: bounds.width, length: imageSize.width, start: origin.x),
            y: clampedCenter(viewport: bounds.height, length: imageSize.height, start: origin.y)
        )
        needsDisplay = true
    }

    private func refreshViewport() {
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }
}
