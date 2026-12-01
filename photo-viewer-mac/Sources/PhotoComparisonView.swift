import AppKit

final class PhotoComparisonView: NSView {
    let prefetchOwner = UUID()
    private(set) var panes: [PhotoComparisonPane]
    private(set) var activeIndex: Int
    private(set) var zoomScale: CGFloat?
    private(set) var isFullWindow = false
    private(set) var isPanLinked = true
    private var centers = [PhotoCanvas.centered, PhotoCanvas.centered]
    private let divider = NSView()
    private var layoutConstraints: [NSLayoutConstraint] = []
    var activePane: PhotoComparisonPane { panes[activeIndex] }
    var photos: [PhotoFile] { panes.map(\.photo) }
    var onActivate: ((PhotoFile) -> Void)?
    var onZoom: (() -> Void)?
    var onFrameReady: ((PhotoCanvas) -> Void)?

    init(left: PhotoFile, right: PhotoFile, active: PhotoFile?, pipeline: ImagePipeline) {
        panes = [left, right].map { PhotoComparisonPane(photo: $0, pipeline: pipeline) }
        activeIndex = right == active ? 1 : 0
        super.init(frame: .zero)
        setAccessibilityLabel("原片并排对比")
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        for view in [panes[0], divider, panes[1]] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.topAnchor.constraint(equalTo: topAnchor).isActive = true
            view.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        }
        updateLayout()
        for (index, pane) in panes.enumerated() {
            let canvas = pane.canvas
            pane.isActive = index == activeIndex
            canvas.onClick = { [weak self, weak pane] in
                guard let self, let index = self.panes.firstIndex(where: { $0 === pane }) else { return }
                self.activate(index)
            }
            canvas.onToggleZoom = { [weak self, weak pane] center in
                guard let self, let index = self.panes.firstIndex(where: { $0 === pane }) else { return }
                self.updateZoom(self.zoomScale == nil ? 1 : nil, around: center, in: index)
            }
            canvas.onPan = { [weak self, weak pane] in
                guard let self, let index = self.panes.firstIndex(where: { $0 === pane }) else { return }
                let canvas = self.panes[index].canvas
                self.updateZoom(canvas.zoomScale, around: canvas.center, in: index)
            }
            canvas.onMagnify = canvas.onPan
            pane.onFrameReady = { [weak self] canvas in self?.onFrameReady?(canvas) }
        }
    }

    required init?(coder: NSCoder) { nil }

    func start(reusing photo: PhotoFile?, preview: LoadedImage?, original: LoadedImage?) {
        for pane in panes {
            let reuse = pane.photo == photo
            pane.start(pane.photo, preview: reuse ? preview : nil, original: reuse ? original : nil)
        }
    }

    func cancel() {
        for pane in panes { pane.cancel() }
    }

    func replaceCandidate(with photo: PhotoFile) {
        centers[1] = centers[0]
        positionCanvases()
        panes[1].start(photo, preview: nil, original: nil)
        activate(1, notifyEvenIfCurrent: true)
    }

    func makeActiveReference() {
        guard activeIndex == 1 else { return }
        panes.swapAt(0, 1)
        centers.swapAt(0, 1)
        activeIndex = 0
        updateLayout()
        onActivate?(activePane.photo)
    }

    func activate(_ index: Int, notifyEvenIfCurrent: Bool = false) {
        guard panes.indices.contains(index), activeIndex != index || notifyEvenIfCurrent else { return }
        activePane.isActive = false
        activeIndex = index
        activePane.isActive = true
        showActivePane()
        window?.makeFirstResponder(activePane.canvas)
        onActivate?(activePane.photo)
    }

    func toggleFullWindow() {
        isFullWindow.toggle()
        updateLayout()
        window?.makeFirstResponder(activePane.canvas)
    }

    func togglePanLink() { isPanLinked.toggle() }

    func setZoom(_ scale: CGFloat?, center: CGPoint? = nil) {
        updateZoom(scale, around: center, in: activeIndex)
    }

    private func updateZoom(_ scale: CGFloat?, around center: CGPoint?, in index: Int) {
        let previous = zoomScale
        zoomScale = scale
        if let scale, let center { moveCenter(in: index, to: center, at: scale) }
        positionCanvases()
        if (previous == nil) != (scale == nil) {
            for pane in panes { pane.updateResolution() }
        }
        if previous != scale { onZoom?() }
    }

    private func moveCenter(in index: Int, to point: CGPoint, at scale: CGFloat) {
        let insets = panes.compactMap { $0.canvas.panInsets(at: scale) }
        // The smaller insets let both photos follow one point when their dimensions differ.
        let inset = CGPoint(x: insets.map(\.x).min() ?? 0, y: insets.map(\.y).min() ?? 0)
        func bounded(_ value: CGFloat, _ inset: CGFloat) -> CGFloat { min(1 - inset, max(inset, value)) }
        if !isPanLinked {
            centers[index] = CGPoint(x: bounded(point.x, inset.x), y: bounded(point.y, inset.y))
            return
        }
        func translation(_ target: CGFloat, axis: KeyPath<CGPoint, CGFloat>, inset: CGFloat) -> CGFloat {
            let values = centers.map { $0[keyPath: axis] }
            let first = min(values[0], values[1])
            let last = max(values[0], values[1])
            // A wider A/B viewport can retain an aligned point near the edge from side-by-side mode.
            let margin = min(inset, first, 1 - last)
            return min(1 - margin - last, max(margin - first, target - values[index]))
        }
        let dx = translation(point.x, axis: \.x, inset: inset.x)
        let dy = translation(point.y, axis: \.y, inset: inset.y)
        centers = centers.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
    }

    private func positionCanvases() {
        for (index, pane) in panes.enumerated() {
            pane.canvas.setZoom(zoomScale, center: zoomScale == nil ? PhotoCanvas.centered : centers[index])
        }
    }

    private func updateLayout() {
        NSLayoutConstraint.deactivate(layoutConstraints)
        let left = panes[0]
        let right = panes[1]
        if isFullWindow {
            layoutConstraints = panes.flatMap { pane in
                [pane.leadingAnchor.constraint(equalTo: leadingAnchor), pane.trailingAnchor.constraint(equalTo: trailingAnchor)]
            }
        } else {
            layoutConstraints = [
                left.leadingAnchor.constraint(equalTo: leadingAnchor),
                left.trailingAnchor.constraint(equalTo: divider.leadingAnchor),
                divider.widthAnchor.constraint(equalToConstant: 1),
                divider.trailingAnchor.constraint(equalTo: right.leadingAnchor),
                right.trailingAnchor.constraint(equalTo: trailingAnchor),
                left.widthAnchor.constraint(equalTo: right.widthAnchor)
            ]
        }
        NSLayoutConstraint.activate(layoutConstraints)
        divider.isHidden = isFullWindow
        for (index, pane) in panes.enumerated() { pane.role = index == 0 ? "A · 参考" : "B · 候选" }
        showActivePane()
    }

    private func showActivePane() {
        for (index, pane) in panes.enumerated() { pane.isHidden = isFullWindow && index != activeIndex }
    }
}

final class PhotoComparisonPane: NSView {
    private(set) var photo: PhotoFile
    let canvas = PhotoCanvas()
    var onFrameReady: ((PhotoCanvas) -> Void)?
    private(set) var preview: LoadedImage?
    private(set) var original: LoadedImage?
    var decision: PhotoDecision = .pending { didSet { updateCaption() } }
    var isActive = false { didSet { updateCaption() } }
    var role = "" { didSet { updateCaption() } }

    private let pipeline: ImagePipeline
    private let title = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let highlight = NSView()
    private var previewRequest: Operation?
    private var developedRequest: Operation?
    private var detailRequest: Operation?
    private var previewError: String?
    private var detailError: String?
    private var developmentFailed = false
    private var serial = 0

    init(photo: PhotoFile, pipeline: ImagePipeline) {
        self.photo = photo
        self.pipeline = pipeline
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.setContentHuggingPriority(.required, for: .horizontal)
        let caption = NSStackView(views: [title, NSView(), status])
        caption.alignment = .centerY
        caption.spacing = 6
        caption.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        caption.wantsLayer = true
        caption.layer?.backgroundColor = NSColor(srgbRed: 0.091, green: 0.100, blue: 0.115, alpha: 1).cgColor
        highlight.wantsLayer = true
        canvas.fitInset = 12
        canvas.usesLinkedCenter = true
        canvas.unregisterDraggedTypes()
        for view in [caption, canvas, highlight] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            caption.topAnchor.constraint(equalTo: topAnchor),
            caption.heightAnchor.constraint(equalToConstant: 28),
            highlight.bottomAnchor.constraint(equalTo: caption.bottomAnchor),
            highlight.heightAnchor.constraint(equalToConstant: 1),
            canvas.topAnchor.constraint(equalTo: caption.bottomAnchor),
            canvas.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        updateCaption()
    }

    required init?(coder: NSCoder) { nil }

    private var zoomed: Bool { canvas.zoomScale != nil }

    func start(_ photo: PhotoFile, preview: LoadedImage?, original: LoadedImage?) {
        cancel()
        self.photo = photo
        previewError = nil
        detailError = nil
        developmentFailed = false
        self.original = original ?? pipeline.takePreparedOriginal(photo)
        let variant = ImageVariant.preview(canvas.previewLimit)
        self.preview = preview ?? pipeline.cached(photo, variant: variant)
        updateResolution()
        if zoomed, self.preview == nil, self.original == nil { loadPreview(photo, variant: variant) }
    }

    private func loadPreview(_ photo: PhotoFile, variant: ImageVariant) {
        guard previewRequest == nil else { return }
        previewRequest = pipeline.load(photo, variant: variant, lane: .visible) { [weak self] result in
            guard let self else { return }
            self.previewRequest = nil
            switch result {
            case let .success(loaded): self.preview = loaded
            case let .failure(error): self.previewError = error.localizedDescription
            }
            self.updateResolution()
        }
    }

    func cancel() {
        previewRequest?.cancel()
        developedRequest?.cancel()
        detailRequest?.cancel()
        previewRequest = nil
        developedRequest = nil
        detailRequest = nil
    }

    func updateResolution() {
        if zoomed {
            developedRequest?.cancel()
            developedRequest = nil
            if original == nil, detailRequest == nil, detailError == nil {
                detailRequest = pipeline.load(photo, variant: .original, lane: .detail) { [weak self] result in
                    guard let self else { return }
                    self.detailRequest = nil
                    switch result {
                    case let .success(loaded): self.original = loaded
                    case let .failure(error):
                        self.detailError = error.localizedDescription
                        if self.preview == nil { self.loadPreview(photo, variant: .preview(self.canvas.previewLimit)) }
                    }
                    self.present()
                }
            }
        } else {
            detailRequest?.cancel()
            detailRequest = nil
            detailError = nil
            if preview == nil, original == nil, previewError == nil {
                loadPreview(photo, variant: .preview(canvas.previewLimit))
            }
            if original == nil, preview?.bitmap.source == .embeddedPreview, developedRequest == nil, !developmentFailed {
                developedRequest = pipeline.load(photo, variant: .developedPreview, lane: .developedPreview) { [weak self] result in
                    guard let self else { return }
                    self.developedRequest = nil
                    if let loaded = try? result.get() { self.preview = loaded } else { self.developmentFailed = true }
                    self.present()
                }
            }
        }
        present()
    }

    private func present() {
        let useOriginal = zoomed && original != nil
        let quality: FrameQuality = useOriginal ? .original : .preview
        let loaded = useOriginal || preview?.bitmap.source == .embeddedPreview ? (original ?? preview) : (preview ?? original)
        updateCaption()
        guard let loaded else {
            let fallback = zoomed ? "正在载入原图…" : "正在载入照片…"
            canvas.show(nil, message: detailError ?? previewError ?? fallback)
            return
        }
        guard canvas.frameImage?.loaded.bitmap.id != loaded.bitmap.id || canvas.frameImage?.quality != quality else { return }
        serial += 1
        canvas.show(CanvasFrame(serial: serial, file: photo, loaded: loaded, quality: quality, portrait: nil))
        onFrameReady?(canvas)
    }

    private func updateCaption() {
        title.stringValue = "\(role)   \(photo.url.lastPathComponent)"
        title.toolTip = photo.url.path
        let resolution: String
        if zoomed {
            if original != nil {
                resolution = "原图"
            } else {
                resolution = detailError == nil ? "载入原图…" : "原图不可用"
            }
        } else if developedRequest != nil {
            resolution = "显影中…"
        } else if preview?.bitmap.source == .embeddedPreview, original == nil {
            resolution = "机内预览"
        } else {
            resolution = previewError == nil ? "" : "预览不可用"
        }
        status.stringValue = [decision.title, resolution].filter { !$0.isEmpty }.joined(separator: " · ")
        status.toolTip = detailError ?? previewError
        title.textColor = isActive ? .labelColor : .secondaryLabelColor
        highlight.layer?.backgroundColor = isActive ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
    }
}
