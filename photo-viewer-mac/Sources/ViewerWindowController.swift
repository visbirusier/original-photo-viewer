import AppKit

private final class ViewerWindow: NSWindow {
    var handleKey: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }
}

struct JPEGExportSelection {
    let files: [PhotoFile]
    let adjustment: PortraitAdjustment?
}

enum PhotoTrashScope {
    case current, checked
}

final class ViewerWindowController: NSWindowController, NSWindowDelegate, NSPopoverDelegate, NSMenuItemValidation {
    private static let welcome = "把照片文件夹拖到这里，或按 ⌘O 选择文件夹"
    private static let controlsAnimationDuration: TimeInterval = 0.22
    private static let headerHeight: CGFloat = 52
    private static let footerHeight: CGFloat = 32

    var onOpen: (([URL], Bool) -> Void)?
    var onClose: ((ViewerWindowController) -> Void)?
    var onFrameReady: ((PhotoCanvas) -> Void)?
    var onPaint: ((PaintedFrame) -> Void)?
    var onError: ((String) -> Void)?
    private(set) var folder: URL?
    private(set) var includesSubfolders = false
    private var libraryPhotos: [PhotoFile] = []
    private var arrangement = PhotoArrangement()
    private var photoOrder: PhotoOrder = .fileName
    private var combinesRawJPEG = false
    private var captureStamps: [PhotoFile: PhotoCaptureStamp?] = [:]
    private var captureRequest: Operation?
    private var keptPhotoCount = 0
    private(set) var photos: [PhotoFile] = []
    private(set) var decisionFilter: PhotoDecision?
    private(set) var index: Int?
    private(set) var portraitAdjustment: PortraitAdjustment?
    var currentPhoto: PhotoFile? { index.map { photos[$0] } }
    var hasFolderPhotos: Bool { !libraryPhotos.isEmpty }
    var visibleThumbnails: (total: Int, ready: Int) { strip.visibleThumbnails }

    private let pipeline: ImagePipeline
    private let culling: PhotoCullingStore
    private let scanQueue = OperationQueue()
    private let canvas = PhotoCanvas()
    private let strip: PhotoCollection
    private let heading = NSTextField(labelWithString: "")
    private let position = NSTextField(labelWithString: "")
    private let fileName = NSTextField(labelWithString: "")
    private let metadata = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let zoom = NSSegmentedControl()
    private let back = NSButton()
    private let forward = NSButton()
    private let referenceButton = NSButton()
    private let panLinkButton = NSButton()
    private let fullComparisonButton = NSButton()
    private let comparisonSide = NSSegmentedControl(labels: ["A", "B"], trackingMode: .selectOne, target: nil, action: nil)
    private let gridButton = NSButton()
    private let informationButton = NSButton()
    private let filtersButton = NSButton()
    private let filtersPanel = PortraitFilterPanel()
    private let filtersPopover = NSPopover()
    private let cullingFilter = NSPopUpButton(frame: .zero, pullsDown: false)
    private let decisionControl = NSPopUpButton(frame: .zero, pullsDown: false)
    private let trashButton = NSButton()
    private let compareButton = NSButton()
    private let exportSelection = NSButton()
    private let exportStatus = NSButton()
    private let informationPane = PhotoInformationView()
    private var header: NSStackView!
    private var footer: NSStackView!
    private var stripHeight: NSLayoutConstraint!
    private var gridCanvasHeight: NSLayoutConstraint!
    private var fullCanvasTrailing: NSLayoutConstraint!
    private var inspectedCanvasTrailing: NSLayoutConstraint!
    private var canvasTopEdge: NSLayoutConstraint!
    private var canvasBottomEdge: NSLayoutConstraint!
    private var controlsHidden = false
    private var controlsAnimation: Timer?
    private var controlsOpacity: CGFloat = 1
    private var isInFullScreen = false
    private var fullScreenTransition = false

    private var selectionGeneration = 0
    private var frameSerial = 0
    private var activePreview: LoadedImage?
    private var activeDetail: LoadedImage?
    private var portraitDetail: (adjustment: PortraitAdjustment, loaded: LoadedImage)?
    private var fitImage: LoadedImage? {
        if currentPhoto?.isRaw == true, let activeDetail, activePreview?.bitmap.source != .rawDevelopment {
            return LoadedImage(bitmap: activeDetail.bitmap, origin: .memory)
        }
        return activePreview
    }
    private var detailError: String?
    private var portraitError: String?
    private var scanRequest: Operation?
    private var preferredPhoto: URL?
    private var previewRequest: Operation?
    private var developedPreviewTask: DispatchWorkItem?
    private var developedPreviewRequest: Operation?
    private var detailRequest: Operation?
    private var informationRequest: Operation?
    private var resizeTask: DispatchWorkItem?
    private var prefetches: [URL: Operation] = [:]
    private var portraitPrefetches: [URL: Operation] = [:]
    private var portraitRequest: Operation?
    private var pendingPortrait: (bitmap: UUID, quality: FrameQuality, adjustment: PortraitAdjustment)?
    private var exportJob: JPEGExportJob?
    private var exportReport: JPEGExportReport?
    private var failedExport: JPEGExportSelection?
    private var requestedLimit = 0
    private var direction = 1
    private var grid = false
    private var comparison: PhotoComparisonView?
    private var returnToGrid = false
    private var candidateDirection = 1
    private var comparisonPrefetch: DispatchWorkItem?

    private var viewingScale: CGFloat? {
        if let comparison { return comparison.zoomScale }
        return canvas.zoomScale
    }

    convenience init(cacheDirectory: URL?) {
        self.init(pipeline: ImagePipeline(cacheDirectory: cacheDirectory))
    }

    init(pipeline: ImagePipeline, culling: PhotoCullingStore = PhotoCullingStore()) {
        self.pipeline = pipeline
        self.culling = culling
        strip = PhotoCollection(pipeline: pipeline, culling: culling)
        let size = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let window = ViewerWindow(
            contentRect: NSRect(x: 0, y: 0, width: min(size.width - 60, 1160), height: min(size.height - 64, 756)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        shouldCascadeWindows = false
        window.delegate = self
        window.title = "原片快览"
        window.minSize = NSSize(width: 660, height: 440)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.center()
        window.handleKey = { [weak self] in self?.handleKey($0) ?? false }
        scanQueue.maxConcurrentOperationCount = 1
        scanQueue.qualityOfService = .userInitiated
        configureLayout(in: window)
        canvas.onPaint = { [weak self] frame in self?.didPaint(frame) }
        canvas.onToggleZoom = { [weak self] center in self?.toggleDetail(center: center) }
        canvas.onMagnify = { [weak self] in self?.zoomChanged() }
        canvas.onOpenFolder = { [weak self] in self?.chooseFolder(nil) }
        canvas.onDrop = { [weak self] urls in
            guard let self else { return }
            self.onOpen?(urls, self.includesSubfolders)
        }
        canvas.onResize = { [weak self] in self?.canvasResized() }
        strip.onSelect = { [weak self] index in self?.select(index) }
        strip.onActivate = { [weak self] index in
            self?.select(index)
            if self?.grid == true { self?.toggleGrid(nil) }
        }
        strip.onSelectionChange = { [weak self] in self?.checkedPhotosChanged() }
        filtersPopover.behavior = .transient
        filtersPopover.delegate = self
        filtersPopover.contentViewController = filtersPanel
        filtersPanel.onChange = { [weak self] adjustment in self?.setPortraitAdjustment(adjustment) }
        filtersPanel.onExport = { [weak self] in self?.chooseJPEGDestination(nil) }
        NotificationCenter.default.addObserver(self, selector: #selector(decisionsChanged(_:)),
                                               name: PhotoCullingStore.decisionDidChange, object: culling)
        NotificationCenter.default.addObserver(self, selector: #selector(filesChanged(_:)),
                                               name: PhotoCullingStore.filesDidChange, object: culling)
        canvas.show(nil, message: Self.welcome)
        updateControls()
    }

    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: PhotoCullingStore.decisionDidChange, object: culling)
        NotificationCenter.default.removeObserver(self, name: PhotoCullingStore.filesDidChange, object: culling)
        filtersPopover.close()
        exportJob?.cancel()
        onClose?(self)
        removeComparison()
        cancelFolderWork()
        controlsAnimation?.invalidate()
        controlsAnimation = nil
        strip.show([])
        canvas.show(nil)
    }

    func windowWillEnterFullScreen(_ notification: Notification) { beginFullScreenTransition() }
    func windowWillExitFullScreen(_ notification: Notification) { beginFullScreenTransition() }
    func windowDidEnterFullScreen(_ notification: Notification) { endFullScreenTransition(isFullScreen: true) }
    func windowDidExitFullScreen(_ notification: Notification) { endFullScreenTransition(isFullScreen: false) }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { endFullScreenTransition(isFullScreen: false) }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { endFullScreenTransition(isFullScreen: true) }

    func popoverDidClose(_ notification: Notification) { updateFullScreenControls() }

    @objc func chooseFolder(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = "打开照片文件夹"
        panel.prompt = "打开"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.directoryURL = folder
        let include = NSButton(checkboxWithTitle: "包含子文件夹", target: nil, action: nil)
        include.state = includesSubfolders ? .on : .off
        include.sizeToFit()
        panel.accessoryView = include
        panel.isAccessoryViewDisclosed = true
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard response == .OK, let urls = panel?.urls else { return }
            self?.onOpen?(urls, include.state == .on)
        }
    }

    func openURL(_ url: URL) {
        let request = FolderRequest(url, recursive: includesSubfolders)
        openFolder(request.folder, recursive: request.recursive, preferred: request.preferred)
    }

    func showPhoto(_ url: URL) {
        endComparison()
        let url = arrangement.representative(for: url)
        if let position = photos.firstIndex(where: { $0.url == url }) {
            select(position)
        } else if libraryPhotos.contains(where: { $0.url == url }) {
            decisionFilter = nil
            rebuildVisiblePhotos(preferred: url)
        } else if scanRequest != nil {
            preferredPhoto = url
        } else if let folder {
            openFolder(folder, recursive: includesSubfolders, preferred: url)
        }
    }

    func openFolder(_ url: URL, recursive: Bool, preferred: URL? = nil) {
        removeComparison()
        cancelFolderWork()
        let url = url.standardizedFileURL
        folder = url
        window?.setTitleWithRepresentedFilename(url.path)
        includesSubfolders = recursive
        preferredPhoto = preferred?.standardizedFileURL
        libraryPhotos = []
        arrangement = PhotoArrangement()
        captureStamps.removeAll()
        keptPhotoCount = 0
        decisionFilter = nil
        photos = []
        index = nil
        canvas.setZoom(nil)
        direction = 1
        strip.show([])
        strip.updateArrangement(arrangement)
        changeGrid(false)
        canvas.show(nil, message: "正在读取文件夹…")
        updateControls()
        loadInformation()
        let work = BlockOperation()
        work.addExecutionBlock { [weak self, weak work] in
            guard let work, !work.isCancelled else { return }
            let result = Result { try PhotoLibrary.scan(url, recursive: recursive, stop: { work.isCancelled }) }
            guard !work.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !work.isCancelled else { return }
                self.scanRequest = nil
                let preferred = self.preferredPhoto
                self.preferredPhoto = nil
                switch result {
                case let .success(photos):
                    self.libraryPhotos = photos
                    self.arrangePhotos(preferred: preferred)
                    if !self.hasFolderPhotos { self.onError?("这个文件夹没有可查看的照片。") }
                case let .failure(error):
                    let text = "无法打开文件夹。\(error.localizedDescription)"
                    self.canvas.show(nil, message: text)
                    self.onError?(text)
                }
            }
        }
        scanRequest = work
        scanQueue.addOperation(work)
    }

    @objc func previous(_ sender: Any?) { comparison == nil ? move(-1) : stepCandidate(-1) }
    @objc func next(_ sender: Any?) { comparison == nil ? move(1) : stepCandidate(1) }
    @objc func toggleGrid(_ sender: Any?) {
        if comparison != nil { endComparison(inGrid: true) } else { changeGrid(!grid) }
    }
    @objc func viewFit(_ sender: Any?) { setZoom(nil) }
    @objc func viewPixels(_ sender: Any?) { setZoom(1) }

    @objc func toggleComparison(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        if comparison != nil {
            endComparison()
            return
        }
        let checked = strip.selectedPhotos
        guard checked.count == 2, let window, window.attachedSheet == nil, let root = window.contentView else { return }
        let previous = currentPhoto
        let preview = activePreview
        let original = activeDetail
        let view = PhotoComparisonView(left: checked[0], right: checked[1], active: previous, pipeline: pipeline)
        returnToGrid = grid
        candidateDirection = 1
        comparison = view
        filtersPopover.close()
        resetSelection()
        prefetches.values.forEach { $0.cancel() }
        prefetches.removeAll()
        cancelPortraitPrefetches()
        canvas.show(nil)

        view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            view.topAnchor.constraint(equalTo: canvas.topAnchor),
            view.bottomAnchor.constraint(equalTo: canvas.bottomAnchor)
        ])
        view.onActivate = { [weak self] in self?.selectComparisonPhoto($0) }
        view.onZoom = { [weak self] in
            self?.updateZoomControls()
            self?.scheduleComparisonPrefetch()
        }
        view.onFrameReady = { [weak self] canvas in
            self?.onFrameReady?(canvas)
            if canvas.frameImage?.quality == .original { self?.scheduleComparisonPrefetch() }
        }
        changeGrid(false)
        selectComparisonPhoto(view.activePane.photo)
        refreshComparisonDecisions()
        view.start(reusing: previous, preview: preview, original: original)
        window.makeFirstResponder(view.activePane.canvas)
    }

    @objc func changeCandidate(_ sender: NSMenuItem) { stepCandidate(sender.tag) }

    @objc func pinComparisonReference(_ sender: Any?) {
        guard let comparison, comparison.activeIndex == 1 else { return }
        comparison.makeActiveReference()
        updateControls()
        scheduleComparisonPrefetch()
    }

    @objc func toggleComparisonPanLink(_ sender: Any?) {
        comparison?.togglePanLink()
        updateControls()
    }

    @objc func toggleFullComparison(_ sender: Any?) {
        comparison?.toggleFullWindow()
        updateControls()
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    @objc private func changeComparisonSide(_ sender: NSSegmentedControl) { comparison?.activate(sender.selectedSegment) }

    private func candidate(in direction: Int, for view: PhotoComparisonView) -> PhotoFile? {
        let reference = view.panes[0].photo
        guard direction != 0, let position = photos.firstIndex(of: view.panes[1].photo) else { return nil }
        let next = direction > 0 ? AnySequence(photos.dropFirst(position + 1)) : AnySequence(photos.prefix(position).reversed())
        return next.first { photo in
            photo != reference && (decisionFilter == nil || decision(for: photo) == decisionFilter)
                && canCompareInSameBurst(photo, as: reference)
        }
    }

    private func stepCandidate(_ direction: Int) {
        guard let comparison, let photo = candidate(in: direction, for: comparison) else { return }
        comparisonPrefetch?.cancel()
        candidateDirection = direction
        comparison.replaceCandidate(with: photo)
        strip.checkComparisonPair(Set(comparison.photos.map(\.url)))
        rebuildVisiblePhotos()
        refreshComparisonDecisions()
        updateControls()
        scheduleComparisonPrefetch()
    }

    private func scheduleComparisonPrefetch() {
        comparisonPrefetch?.cancel()
        comparisonPrefetch = nil
        guard let view = comparison else { return }
        guard view.zoomScale != nil, !culling.isExporting, !culling.isMovingFiles else {
            pipeline.cancelPreparedOriginal(owner: view.prefetchOwner)
            return
        }
        guard view.panes.allSatisfy({ $0.original != nil }) else { return }
        let task = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, self.comparison === view else { return }
            if let photo = self.candidate(in: self.candidateDirection, for: view) {
                self.pipeline.prepareOriginal(photo, owner: view.prefetchOwner)
            } else {
                self.pipeline.cancelPreparedOriginal(owner: view.prefetchOwner)
            }
        }
        comparisonPrefetch = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: task)
    }

    private func selectComparisonPhoto(_ photo: PhotoFile) {
        if let nextIndex = photos.firstIndex(of: photo), nextIndex != index {
            select(nextIndex)
        } else {
            loadInformation()
            updateControls()
        }
    }

    @discardableResult
    private func removeComparison() -> PhotoComparisonView? {
        guard let comparison else { return nil }
        self.comparison = nil
        comparisonPrefetch?.cancel()
        comparisonPrefetch = nil
        pipeline.cancelPreparedOriginal(owner: comparison.prefetchOwner)
        comparison.cancel()
        comparison.removeFromSuperview()
        return comparison
    }

    private func endComparison(inGrid: Bool? = nil) {
        guard let view = removeComparison() else { return }
        if currentPhoto == view.activePane.photo {
            activePreview = view.activePane.preview
            activeDetail = view.activePane.original
        }
        arrangePhotos()
        changeGrid((inGrid ?? returnToGrid) && !photos.isEmpty)
        if !grid { zoomChanged() }
    }

    private func checkedPhotosChanged() {
        if let comparison, Set(comparison.photos.map(\.url)) != Set(strip.selectedPhotos.map(\.url)) { endComparison() }
        updateSelectionControls()
    }

    private func refreshComparisonDecisions() {
        guard let comparison else { return }
        for pane in comparison.panes { pane.decision = decision(for: pane.photo) }
    }

    @objc func checkAll(_ sender: Any?) { strip.checkAll() }
    @objc func clearChecks(_ sender: Any?) { strip.clearChecks() }

    func filterPhotos(_ decision: PhotoDecision?) {
        guard decision != decisionFilter else { return }
        decisionFilter = decision
        rebuildVisiblePhotos()
        scheduleComparisonPrefetch()
    }

    @objc private func changeCullingFilter(_ sender: NSPopUpButton) {
        filterPhotos(menuDecision(sender.selectedItem))
    }

    @objc private func changeDecision(_ sender: NSPopUpButton) {
        if let decision = menuDecision(sender.selectedItem), let currentPhoto { setDecision(decision, for: [currentPhoto]) }
    }

    @objc func markCurrent(_ sender: NSMenuItem) {
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        if let decision = menuDecision(sender), let currentPhoto { setDecision(decision, for: [currentPhoto]) }
    }

    @objc func markChecked(_ sender: NSMenuItem) {
        if let decision = menuDecision(sender) { setDecision(decision, for: strip.selectedPhotos) }
    }

    @objc func undoPhotoDecision(_ sender: Any?) {
        guard window?.attachedSheet == nil else { return }
        do {
            try culling.undoLastDecision()
        } catch {
            showCullingAlert("无法撤销选片标记", message: error.localizedDescription)
        }
    }

    @objc func changePhotoOrder(_ sender: NSMenuItem) {
        if let order = photoOrder(from: sender) { setPhotoOrder(order) }
    }

    func setPhotoOrder(_ order: PhotoOrder) {
        guard order != photoOrder else { return }
        photoOrder = order
        if comparison == nil { arrangePhotos() } else { endComparison() }
    }

    @objc func toggleRawJPEG(_ sender: Any?) {
        combinesRawJPEG.toggle()
        if comparison == nil { arrangePhotos() } else { endComparison() }
    }

    private func photoOrder(from item: NSMenuItem) -> PhotoOrder? {
        (item.representedObject as? String).flatMap(PhotoOrder.init(rawValue:))
    }

    private func menuDecision(_ item: NSMenuItem?) -> PhotoDecision? {
        guard let value = item?.representedObject as? String else { return nil }
        return PhotoDecision(rawValue: value)
    }

    private func setDecision(_ decision: PhotoDecision, for photos: [PhotoFile]) {
        do {
            try culling.setDecision(decision, for: arrangement.includingPartners(of: photos))
        } catch {
            updateDecisionControls()
            showCullingAlert("无法保存选片标记", message: error.localizedDescription)
        }
    }

    @objc private func decisionsChanged(_ notification: Notification) {
        updateKeptCount()
        if decisionFilter != nil { rebuildVisiblePhotos() }
        strip.refreshDecisions()
        refreshComparisonDecisions()
        updateDecisionControls()
        updateSelectionControls()
        scheduleComparisonPrefetch()
    }

    private func decision(for photo: PhotoFile) -> PhotoDecision {
        culling.decision(for: photo, pairedWith: arrangement.jpegPartners[photo.url])
    }

    private func updateKeptCount() { keptPhotoCount = arrangement.photos.count(where: { decision(for: $0) == .keep }) }

    private func canCompareInSameBurst(_ photo: PhotoFile, as reference: PhotoFile) -> Bool {
        guard let burst = arrangement.bursts[reference.url] else { return true }
        return arrangement.bursts[photo.url]?.first == burst.first
    }

    private func arrangePhotos(preferred: URL? = nil) {
        arrangement = PhotoArrangement(files: libraryPhotos, order: photoOrder, combinesRawJPEG: combinesRawJPEG, stamps: captureStamps)
        if let comparison, comparison.photos.contains(where: { !arrangement.photos.contains($0) }) {
            endComparison()
            return
        }
        updateKeptCount()
        strip.updateArrangement(arrangement)
        let desired = (preferred ?? currentPhoto?.url).map(arrangement.representative(for:))
        rebuildVisiblePhotos(preferred: preferred != nil || desired != currentPhoto?.url ? desired : nil)
        indexCaptureStamps()
    }

    private func indexCaptureStamps() {
        guard photoOrder != .fileName || combinesRawJPEG else {
            captureRequest?.cancel()
            captureRequest = nil
            return
        }
        guard captureRequest == nil else { return }
        let missing = libraryPhotos.filter { captureStamps[$0] == nil }
        guard !missing.isEmpty else { return }
        let request = BlockOperation()
        request.qualityOfService = .utility
        request.addExecutionBlock { [weak self, weak request] in
            guard let request else { return }
            var stamps: [PhotoFile: PhotoCaptureStamp?] = [:]
            for photo in missing {
                guard !request.isCancelled else { return }
                let stamp = autoreleasepool { (try? PhotoDecoder.readInformation(photo))?.capture.captureStamp }
                stamps.updateValue(stamp, forKey: photo)
            }
            let found = stamps
            DispatchQueue.main.async { [weak self] in
                guard let self, !request.isCancelled else { return }
                self.captureRequest = nil
                self.captureStamps.merge(found) { _, stamp in stamp }
                if self.comparison == nil { self.arrangePhotos() }
            }
        }
        captureRequest = request
        scanQueue.addOperation(request)
    }

    private func rebuildVisiblePhotos(preferred: URL? = nil) {
        let visible: [PhotoFile]
        if let decisionFilter {
            let compared = Set(comparison?.photos.map(\.url) ?? [])
            visible = arrangement.photos.filter { compared.contains($0.url) || decision(for: $0) == decisionFilter }
        } else {
            visible = arrangement.photos
        }
        if visible == photos, currentPhoto != nil, preferred == nil {
            updateDecisionControls()
            return
        }

        let previous = currentPhoto
        let kept = Set(strip.selectedPhotos.map { arrangement.representative(for: $0.url) })
        let positions = Dictionary(uniqueKeysWithValues: visible.enumerated().map { ($0.element.url, $0.offset) })
        var target = (preferred ?? previous?.url).flatMap { positions[$0] }
        if target == nil, let index {
            // Continue in the original order when the current photo leaves the list.
            target = photos.dropFirst(index + 1).lazy.compactMap { positions[$0.url] }.first
                ?? photos.prefix(index).reversed().lazy.compactMap { positions[$0.url] }.first
        }
        let retainFrame = target.map { visible[$0] == previous } ?? false
        photos = visible
        index = retainFrame ? target : nil
        updateStripHeight()
        strip.isHidden = controlsOpacity == 0 || photos.isEmpty
        strip.show(photos, keeping: kept)
        window?.contentView?.layoutSubtreeIfNeeded()

        if photos.isEmpty {
            resetSelection()
            if grid { changeGrid(false) }
            canvas.setZoom(nil)
            let message: String
            if let decisionFilter, hasFolderPhotos {
                message = "没有标为「\(decisionFilter.title)」的照片。"
            } else {
                message = "这个文件夹没有可查看的照片。"
            }
            canvas.show(nil, message: message)
            loadInformation()
        } else if retainFrame, let target {
            strip.follow(target)
            warmNeighbors()
        } else {
            direction = 1
            select(target ?? 0)
        }
        updateControls()
    }

    @objc func toggleFullScreen(_ sender: Any?) {
        guard !fullScreenTransition, let window, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView) else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        window.toggleFullScreen(sender)
    }

    @objc func toggleFilters(_ sender: Any?) {
        guard currentPhoto != nil, comparison == nil else { return }
        if filtersPopover.isShown {
            filtersPopover.close()
        } else {
            setControlsHidden(false, animated: false)
            filtersPanel.update(portraitAdjustment, canExport: canExportSelection)
            filtersPopover.show(relativeTo: filtersButton.bounds, of: filtersButton, preferredEdge: .minY)
        }
    }

    func setPortraitAdjustment(_ adjustment: PortraitAdjustment?) {
        guard adjustment != portraitAdjustment else { return }
        portraitAdjustment = adjustment
        portraitError = nil
        portraitDetail = nil
        cancelPortraitPrefetches()
        cancelPortrait()
        if !grid, comparison == nil {
            if canvas.zoomScale != nil, let activeDetail {
                show(activeDetail, quality: .original)
            } else if let fitImage {
                show(fitImage, quality: .preview)
                scheduleDevelopedPreview()
            }
        }
        updateControls()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleComparison(_:)):
            menuItem.title = comparison == nil ? "并排对比勾选的两张照片" : "退出并排对比"
            return comparison != nil || strip.selectionCount == 2
        case #selector(changeCandidate(_:)):
            return comparison.map { candidate(in: menuItem.tag, for: $0) != nil } == true
        case #selector(pinComparisonReference(_:)): return comparison?.activeIndex == 1
        case #selector(toggleComparisonPanLink(_:)):
            menuItem.state = comparison?.isPanLinked == true ? .on : .off
            return comparison != nil
        case #selector(toggleFullComparison(_:)):
            menuItem.state = comparison?.isFullWindow == true ? .on : .off
            return comparison != nil
        case #selector(changePhotoOrder(_:)):
            menuItem.state = photoOrder(from: menuItem) == photoOrder ? .on : .off
            return hasFolderPhotos
        case #selector(toggleRawJPEG(_:)):
            menuItem.state = combinesRawJPEG ? .on : .off
            return hasFolderPhotos
        case #selector(undoPhotoDecision(_:)): return culling.canUndoDecision
        case #selector(markCurrent(_:)):
            menuItem.state = currentPhoto.map { decision(for: $0) == menuDecision(menuItem) } == true ? .on : .off
            return currentPhoto != nil
        case #selector(markChecked(_:)), #selector(clearChecks(_:)): return strip.selectionCount > 0
        case #selector(checkAll(_:)): return !photos.isEmpty
        case #selector(trashCurrent(_:)): return currentPhoto != nil && culling.canTrash
        case #selector(trashChecked(_:)): return strip.selectionCount > 0 && culling.canTrash
        case #selector(restoreLastTrashed(_:)): return culling.canRestore
        case #selector(toggleFilters(_:)): return currentPhoto != nil && comparison == nil
        case #selector(chooseJPEGDestination(_:)): return canExportSelection
        case #selector(chooseKeptJPEGDestination(_:)): return canExportKept
        case #selector(retryLastJPEGExport(_:)): return failedExport != nil && canStartExport
        case #selector(toggleFullScreen(_:)):
            menuItem.title = isInFullScreen ? "退出全屏" : "进入全屏"
            return !fullScreenTransition && window?.attachedSheet == nil
        default: return true
        }
    }

    @objc func toggleInformation(_ sender: Any?) {
        let show = informationPane.isHidden
        informationPane.isHidden = !show
        informationButton.state = show ? .on : .off
        (show ? fullCanvasTrailing : inspectedCanvasTrailing).isActive = false
        (show ? inspectedCanvasTrailing : fullCanvasTrailing).isActive = true
        updateFullScreenControls(animated: false)
        window?.contentView?.layoutSubtreeIfNeeded()
        informationRequest?.cancel()
        informationRequest = nil
        loadInformation()
    }

    @objc func revealFile(_ sender: Any?) {
        if let url = currentPhoto?.url {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc func openInDefaultApp(_ sender: Any?) {
        if let url = currentPhoto?.url {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func trashCurrent(_ sender: Any?) { confirmTrash(trashTargets(.current)) }

    @objc func trashChecked(_ sender: Any?) { confirmTrash(trashTargets(.checked)) }

    func trashTargets(_ scope: PhotoTrashScope) -> [PhotoFile] {
        switch scope {
        case .current: return arrangement.includingPartners(of: currentPhoto.map { [$0] } ?? [])
        case .checked: return arrangement.includingPartners(of: strip.selectedPhotos)
        }
    }

    private func confirmTrash(_ photos: [PhotoFile]) {
        guard let window, window.attachedSheet == nil, !photos.isEmpty else { return }
        filtersPopover.close()
        guard culling.canTrash else {
            showCullingAlert("正在处理照片", message: "请在导出或废纸篓操作完成后再试。")
            return
        }
        let alert = NSAlert()
        alert.messageText = "将以下 \(photos.count) 个文件移到废纸篓？"
        alert.informativeText = "可用「选片 → 放回上次移到废纸篓的照片」恢复。"
        let list = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: min(8, photos.count) * 17 + 14))
        list.hasVerticalScroller = true
        list.borderType = .bezelBorder
        let names = NSTextView(frame: list.contentView.bounds)
        names.isEditable = false
        names.isVerticallyResizable = true
        names.isHorizontallyResizable = false
        names.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        names.textContainer?.widthTracksTextView = true
        names.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        names.textContainerInset = NSSize(width: 5, height: 5)
        names.autoresizingMask = [.width]
        let prefix = folder?.path.appending("/")
        names.string = photos.map { photo in
            if let prefix, photo.url.path.hasPrefix(prefix) { return String(photo.url.path.dropFirst(prefix.count)) }
            return photo.url.lastPathComponent
        }.joined(separator: "\n")
        list.documentView = names
        alert.accessoryView = list
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "移到废纸篓").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            let started = self.startTrash(photos) { [weak self] report in
                self?.showFileMoveFailures(report, result: "已移到废纸篓")
            }
            if !started { self.showCullingAlert("正在处理照片", message: "请在导出或废纸篓操作完成后再试。") }
        }
    }

    @discardableResult
    func startTrash(_ photos: [PhotoFile], completion: @escaping (PhotoFileMoveReport) -> Void) -> Bool {
        culling.trash(photos, completion: completion)
    }

    @objc func restoreLastTrashed(_ sender: Any?) {
        guard window?.attachedSheet == nil else { return }
        filtersPopover.close()
        culling.restoreLastTrashed { [weak self] report in self?.showFileMoveFailures(report, result: "已放回") }
    }

    @objc private func filesChanged(_ notification: Notification) {
        let removed = Set(notification.userInfo?["trashed"] as? [URL] ?? [])
        let restored = (notification.userInfo?["restored"] as? [PhotoFile] ?? []).filter { containsFolderPath($0.url) }
        if let folder, scanRequest != nil, !restored.isEmpty || removed.contains(where: containsFolderPath) {
            openFolder(folder, recursive: includesSubfolders, preferred: preferredPhoto)
        } else if !restored.isEmpty || libraryPhotos.contains(where: { removed.contains($0.url) }) {
            let restoredURLs = Set(restored.map(\.url))
            libraryPhotos.removeAll { removed.contains($0.url) || restoredURLs.contains($0.url) }
            if !restored.isEmpty {
                libraryPhotos.append(contentsOf: restored)
                libraryPhotos.sort(by: PhotoLibrary.areInOrder)
            }
            for url in removed {
                prefetches.removeValue(forKey: url)?.cancel()
                portraitPrefetches.removeValue(forKey: url)?.cancel()
            }
            for photo in captureStamps.keys where removed.contains(photo.url) { captureStamps.removeValue(forKey: photo) }
            arrangePhotos()
        }
        trashButton.isEnabled = currentPhoto != nil && culling.canTrash
        updateSelectionControls()
        scheduleComparisonPrefetch()
    }

    private func containsFolderPath(_ url: URL) -> Bool {
        guard let folder else { return false }
        let path = folder.path
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return url.deletingLastPathComponent().path == path || (includesSubfolders && url.path.hasPrefix(prefix))
    }

    private func showFileMoveFailures(_ report: PhotoFileMoveReport, result: String) {
        guard !report.failures.isEmpty else { return }
        var failures = report.failures.prefix(5).map { "\($0.file.lastPathComponent)  \($0.message)" }
        if report.failures.count > failures.count { failures.append("另有 \(report.failures.count - failures.count) 张") }
        showCullingAlert("\(result) \(report.moved.count) 张，失败 \(report.failures.count) 张", message: failures.joined(separator: "\n"))
    }

    private func showCullingAlert(_ title: String, message: String) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    private var canStartExport: Bool { exportJob == nil && !culling.isMovingFiles }
    private var canExportSelection: Bool { strip.selectionCount > 0 && canStartExport }
    private var canExportKept: Bool { keptPhotoCount > 0 && canStartExport }

    func selectedJPEGExport() -> JPEGExportSelection? {
        guard canExportSelection else { return nil }
        return JPEGExportSelection(files: strip.selectedPhotos, adjustment: portraitAdjustment)
    }

    func keptJPEGExport() -> JPEGExportSelection? {
        guard canExportKept else { return nil }
        return JPEGExportSelection(files: arrangement.photos.filter { decision(for: $0) == .keep }, adjustment: portraitAdjustment)
    }

    @objc func chooseJPEGDestination(_ sender: Any?) {
        if let selection = selectedJPEGExport() { chooseJPEGDestination(for: selection, scope: "所选照片") }
    }

    @objc func chooseKeptJPEGDestination(_ sender: Any?) {
        if let selection = keptJPEGExport() { chooseJPEGDestination(for: selection, scope: "保留照片") }
    }

    private func chooseJPEGDestination(for selection: JPEGExportSelection, scope: String) {
        guard let window, window.attachedSheet == nil else { return }
        filtersPopover.close()
        let panel = NSOpenPanel()
        panel.title = "将\(scope)导出为全尺寸 JPEG"
        panel.message = "选择或新建一个导出文件夹。"
        panel.prompt = "导出"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        let count = NSTextField(labelWithString: "\(scope)（\(selection.files.count) 张）")
        let style = NSTextField(labelWithString: selection.adjustment?.title ?? "原始色彩")
        let options = NSStackView(views: [count, style])
        options.orientation = .vertical
        options.alignment = .leading
        options.spacing = 6
        options.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        options.frame = NSRect(origin: .zero, size: options.fittingSize)
        panel.accessoryView = options
        panel.isAccessoryViewDisclosed = true
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard response == .OK, let directory = panel?.url else { return }
            self?.startJPEGExport(to: directory, selection: selection)
        }
    }

    @discardableResult
    func startJPEGExport(
        to directory: URL, selection: JPEGExportSelection, completion: ((JPEGExportReport) -> Void)? = nil
    ) -> JPEGExportJob? {
        let files = selection.files
        guard !files.isEmpty, exportJob == nil, culling.beginExport() else { return nil }
        exportReport = nil
        failedExport = nil
        exportStatus.isHidden = false
        exportStatus.isEnabled = true
        exportStatus.title = "导出 0/\(files.count) · 取消"
        exportStatus.toolTip = "取消导出"
        let job = pipeline.jpegExporter.start(files, adjustment: selection.adjustment, in: directory, progress: { [weak self] done, total in
            if self?.exportJob?.isCancelled == false { self?.exportStatus.title = "导出 \(done)/\(total) · 取消" }
        }, completion: { [weak self, culling] report in
            culling.endExport()
            self?.finishJPEGExport(report, selection: selection)
            completion?(report)
        })
        exportJob = job
        updateControls()
        return job
    }

    private func finishJPEGExport(_ report: JPEGExportReport, selection: JPEGExportSelection) {
        exportJob = nil
        exportReport = report
        let failedURLs = Set(report.failures.map(\.file))
        if !failedURLs.isEmpty {
            failedExport = JPEGExportSelection(files: selection.files.filter { failedURLs.contains($0.url) }, adjustment: selection.adjustment)
        }
        let result = report.cancelled ? "已停止" : "已导出"
        let failures = report.failures.isEmpty ? "" : " · 失败 \(report.failures.count)"
        exportStatus.title = "\(result) \(report.written.count)/\(report.total)\(failures)"
        exportStatus.toolTip = "查看导出结果"
        exportStatus.isEnabled = true
        updateControls()
    }

    @objc func retryLastJPEGExport(_ sender: Any?) {
        guard window?.attachedSheet == nil else { return }
        retryFailedJPEGExport()
    }

    @discardableResult
    func retryFailedJPEGExport(completion: ((JPEGExportReport) -> Void)? = nil) -> JPEGExportJob? {
        guard let directory = exportReport?.directory, let failedExport else { return nil }
        return startJPEGExport(to: directory, selection: failedExport, completion: completion)
    }

    @objc private func handleExportStatus(_ sender: Any?) {
        if let exportJob {
            exportJob.cancel()
            exportStatus.title = "正在停止导出…"
            exportStatus.isEnabled = false
        } else if let report = exportReport, let window, window.attachedSheet == nil {
            let alert = NSAlert()
            alert.messageText = exportStatus.title
            let failures = report.failures.prefix(5).map { "\($0.file.lastPathComponent)  \($0.message)" }
            alert.informativeText = ([report.directory.path] + failures).joined(separator: "\n")
            alert.addButton(withTitle: "好")
            let canRetry = failedExport != nil
            if canRetry { alert.addButton(withTitle: "重试失败项").isEnabled = canStartExport }
            if !report.written.isEmpty { alert.addButton(withTitle: "显示导出文件夹") }
            alert.beginSheetModal(for: window) { [weak self] response in
                if canRetry, response == .alertSecondButtonReturn { self?.retryFailedJPEGExport() }
                if !report.written.isEmpty, response == (canRetry ? .alertThirdButtonReturn : .alertSecondButtonReturn) {
                    NSWorkspace.shared.open(report.directory)
                }
            }
        }
    }

    @objc private func changeZoom(_ sender: NSSegmentedControl) {
        setZoom(sender.selectedSegment == 1 ? 1 : nil)
    }

    private func toggleDetail(center: CGPoint?) {
        setZoom(viewingScale == nil ? 1 : nil, center: center)
    }

    private func select(_ nextIndex: Int) {
        guard photos.indices.contains(nextIndex), index != nextIndex else { return }
        if let previousIndex = index { direction = nextIndex > previousIndex ? 1 : -1 }
        resetSelection()
        index = nextIndex
        strip.follow(nextIndex)
        if !grid, comparison == nil {
            loadPreview()
            if canvas.zoomScale != nil { loadDetail() }
        }
        updateControls()
        loadInformation()
    }

    private func cancelFolderWork() {
        scanRequest?.cancel()
        scanRequest = nil
        captureRequest?.cancel()
        captureRequest = nil
        preferredPhoto = nil
        prefetches.values.forEach { $0.cancel() }
        prefetches.removeAll()
        cancelPortraitPrefetches()
        resetSelection()
    }

    private func resetSelection() {
        selectionGeneration += 1
        previewRequest?.cancel()
        cancelDevelopedPreview()
        detailRequest?.cancel()
        informationRequest?.cancel()
        resizeTask?.cancel()
        cancelPortrait()
        previewRequest = nil
        detailRequest = nil
        informationRequest = nil
        resizeTask = nil
        activePreview = nil
        activeDetail = nil
        portraitDetail = nil
        detailError = nil
        portraitError = nil
        requestedLimit = 0
    }

    private func move(_ delta: Int) {
        if let comparison {
            comparison.activate(delta < 0 ? 0 : 1)
            return
        }
        guard let index else { return }
        select(index + delta)
    }

    private func changeGrid(_ showGrid: Bool) {
        guard !showGrid || !photos.isEmpty else { return }
        grid = showGrid
        stripHeight.isActive = !grid
        gridCanvasHeight.isActive = grid
        updateStripHeight()
        canvas.isHidden = grid || comparison != nil
        updateFullScreenControls(animated: false)
        strip.isHidden = controlsOpacity == 0 || photos.isEmpty
        strip.setGrid(grid)
        window?.contentView?.layoutSubtreeIfNeeded()
        if let index { strip.follow(index) }
        if grid {
            canvas.setZoom(nil)
            cancelDevelopedPreview()
            cancelPortrait()
            cancelPortraitPrefetches()
            detailRequest?.cancel()
            detailRequest = nil
            activeDetail = nil
            portraitDetail = nil
            canvas.show(nil)
        } else if comparison == nil, currentPhoto != nil {
            if let preview = fitImage {
                show(preview, quality: .preview)
                scheduleDevelopedPreview()
            } else {
                loadPreview()
            }
            window?.makeFirstResponder(canvas)
        }
        updateControls()
    }

    private func setZoom(_ scale: CGFloat?, center: CGPoint? = nil) {
        if let comparison {
            comparison.setZoom(scale, center: center)
            return
        }
        if grid {
            changeGrid(false)
        }
        guard currentPhoto != nil, canvas.zoomScale != scale else { return }
        if scale != nil { detailError = nil }
        canvas.setZoom(scale, center: scale == nil ? PhotoCanvas.centered : (center ?? canvas.visibleCenter))
        zoomChanged()
    }

    private func zoomChanged() {
        if canvas.zoomScale != nil {
            cancelDevelopedPreview()
            if let detail = activeDetail {
                if canvas.frameImage?.quality != .original {
                    show(LoadedImage(bitmap: detail.bitmap, origin: .memory), quality: .original)
                }
            } else if detailRequest == nil, detailError == nil {
                loadDetail()
            }
        } else {
            detailRequest?.cancel()
            detailRequest = nil
            if let preview = fitImage {
                if canvas.frameImage?.quality == .original || pendingPortrait?.quality == .original {
                    show(preview, quality: .preview)
                }
                scheduleDevelopedPreview()
            } else if previewRequest == nil {
                loadPreview()
            }
        }
        updateZoomControls()
    }

    private func loadPreview() {
        guard let photo = currentPhoto, !grid, comparison == nil else { return }
        let limit = canvas.previewLimit
        let variant = ImageVariant.preview(limit)
        let generation = selectionGeneration
        requestedLimit = limit
        previewRequest?.cancel()
        cancelDevelopedPreview()
        previewRequest = nil
        if let cached = pipeline.cached(photo, variant: variant) {
            acceptPreview(cached)
            return
        }
        prefetches.removeValue(forKey: photo.url)?.cancel()
        if activePreview == nil, activeDetail == nil {
            if let thumbnail = pipeline.cached(photo, variant: .thumbnail) {
                show(thumbnail, quality: .thumbnail)
            } else {
                canvas.show(nil, message: "正在载入照片…")
            }
        }
        previewRequest = pipeline.load(photo, variant: variant, lane: .visible) { [weak self] result in
            guard let self, self.selectionGeneration == generation, self.requestedLimit == limit else { return }
            self.previewRequest = nil
            switch result {
            case let .success(loaded):
                self.acceptPreview(loaded)
            case let .failure(error):
                if self.activePreview == nil, self.activeDetail == nil, self.canvas.zoomScale == nil {
                    self.canvas.show(nil, message: error.localizedDescription)
                    self.status.stringValue = "预览不可用"
                    self.onError?(error.localizedDescription)
                }
            }
        }
    }

    private func loadInformation() {
        guard !informationPane.isHidden else { return }
        guard let photo = currentPhoto else { informationPane.show(nil); return }
        let generation = selectionGeneration
        informationPane.show(photo, loading: true)
        informationRequest = pipeline.loadInformation(photo) { [weak self] result in
            guard let self, self.selectionGeneration == generation, !self.informationPane.isHidden else { return }
            self.informationRequest = nil
            self.informationPane.show(photo, information: try? result.get())
        }
    }

    private func acceptPreview(_ preview: LoadedImage) {
        if preview.bitmap.source != .embeddedPreview || activePreview?.bitmap.source != .rawDevelopment {
            activePreview = preview
        }
        if !grid, let fitImage, canvas.zoomScale == nil || activeDetail == nil {
            show(fitImage, quality: .preview)
        }
        scheduleDevelopedPreview()
        updateControls()
    }

    private func scheduleDevelopedPreview() {
        guard !grid, canvas.zoomScale == nil, let photo = currentPhoto, photo.isRaw,
              fitImage?.bitmap.source == .embeddedPreview,
              developedPreviewTask == nil, developedPreviewRequest == nil else { return }
        let generation = selectionGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.selectionGeneration == generation else { return }
            self.developedPreviewTask = nil
            self.developedPreviewRequest = self.pipeline.load(photo, variant: .developedPreview, lane: .developedPreview) { [weak self] result in
                guard let self, self.selectionGeneration == generation else { return }
                self.developedPreviewRequest = nil
                switch result {
                case let .success(preview): self.acceptPreview(preview)
                case let .failure(error):
                    if self.portraitAdjustment != nil {
                        self.portraitError = error.localizedDescription
                        self.updateZoomControls()
                        self.onError?(error.localizedDescription)
                    }
                }
            }
        }
        developedPreviewTask = task
        // Wait for browsing to pause before starting the RAW decode.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: task)
    }

    private func cancelDevelopedPreview() {
        developedPreviewTask?.cancel()
        developedPreviewTask = nil
        developedPreviewRequest?.cancel()
        developedPreviewRequest = nil
    }

    private func loadDetail() {
        guard let photo = currentPhoto else { return }
        detailRequest?.cancel()
        let generation = selectionGeneration
        detailRequest = pipeline.load(photo, variant: .original, lane: .detail) { [weak self] result in
            guard let self, self.selectionGeneration == generation, self.canvas.zoomScale != nil else { return }
            self.detailRequest = nil
            switch result {
            case let .success(image):
                self.activeDetail = image
                self.portraitDetail = nil
                self.show(image, quality: .original)
                self.updateControls()
            case let .failure(error):
                self.detailError = error.localizedDescription
                self.canvas.setZoom(nil)
                if let preview = self.fitImage {
                    self.show(preview, quality: .preview)
                    self.scheduleDevelopedPreview()
                } else if self.previewRequest == nil {
                    self.canvas.show(nil, message: error.localizedDescription)
                }
                self.updateControls()
                self.onError?(error.localizedDescription)
            }
        }
    }

    private func show(_ loaded: LoadedImage, quality: FrameQuality) {
        guard let file = currentPhoto else { return }
        // Embedded RAW JPEGs stay available for quick culling. Only developed RAW is graded.
        let canGrade = quality != .thumbnail && (!file.isRaw || loaded.bitmap.source == .rawDevelopment)
        guard let adjustment = portraitAdjustment, canGrade else {
            cancelPortrait()
            present(loaded, file: file, quality: quality, adjustment: nil)
            return
        }
        if let pendingPortrait, pendingPortrait.bitmap == loaded.bitmap.id,
           pendingPortrait.quality == quality, pendingPortrait.adjustment == adjustment { return }
        cancelPortrait()
        if quality == .original, let portraitDetail, portraitDetail.adjustment == adjustment {
            present(portraitDetail.loaded, file: file, quality: quality, adjustment: adjustment)
            return
        }
        if let cached = pipeline.cachedPortrait(loaded, adjustment: adjustment) {
            present(cached, file: file, quality: quality, adjustment: adjustment)
            return
        }

        if canvas.frameImage?.file.url != file.url {
            canvas.show(nil, message: "正在应用滤镜…")
        }
        pendingPortrait = (loaded.bitmap.id, quality, adjustment)
        let generation = selectionGeneration
        portraitRequest = pipeline.renderPortrait(loaded, adjustment: adjustment, cachePreview: quality == .preview) { [weak self] result in
            guard let self, self.selectionGeneration == generation else { return }
            self.portraitRequest = nil
            self.pendingPortrait = nil
            switch result {
            case let .success(graded):
                if quality == .original { self.portraitDetail = (adjustment, graded) }
                self.present(graded, file: file, quality: quality, adjustment: adjustment)
            case let .failure(error):
                self.portraitError = error.localizedDescription
                self.present(loaded, file: file, quality: quality, adjustment: nil)
                self.onError?(error.localizedDescription)
            }
        }
        updateZoomControls()
    }

    private func present(_ loaded: LoadedImage, file: PhotoFile, quality: FrameQuality, adjustment: PortraitAdjustment?) {
        if adjustment != nil { portraitError = nil }
        frameSerial += 1
        canvas.show(CanvasFrame(serial: frameSerial, file: file, loaded: loaded, quality: quality, portrait: adjustment))
        updateZoomControls()
        onFrameReady?(canvas)
    }

    private func cancelPortrait() {
        portraitRequest?.cancel()
        portraitRequest = nil
        pendingPortrait = nil
    }

    private func cancelPortraitPrefetches() {
        portraitPrefetches.values.forEach { $0.cancel() }
        portraitPrefetches.removeAll()
    }

    private func didPaint(_ painted: PaintedFrame) {
        onPaint?(painted)
        if painted.frame.quality == .preview {
            DispatchQueue.main.async { [weak self] in self?.warmNeighbors() }
        }
    }

    private func warmNeighbors() {
        guard let index, !grid, comparison == nil, activePreview != nil else { return }
        let variant = ImageVariant.preview(requestedLimit)
        let neighbors = [index + direction, index - direction, index + direction * 2, index + direction * 3]
            .filter { photos.indices.contains($0) }
            .map { photos[$0] }
        let keep = Set(neighbors.map(\.url))
        for (url, operation) in prefetches where !keep.contains(url) { operation.cancel() }
        prefetches = prefetches.filter { keep.contains($0.key) && !$0.value.isFinished }
        for photo in neighbors where prefetches[photo.url] == nil && pipeline.cached(photo, variant: variant) == nil {
            prefetches[photo.url] = pipeline.load(photo, variant: variant, lane: .adjacent)
        }
        if let adjustment = portraitAdjustment, canvas.frameImage?.portrait == adjustment {
            warmPortraitNeighbors(Array(neighbors.prefix(3)), previewVariant: variant, adjustment: adjustment)
        }
    }

    private func warmPortraitNeighbors(_ photos: [PhotoFile], previewVariant: ImageVariant, adjustment: PortraitAdjustment) {
        let keep = Set(photos.map(\.url))
        for (url, operation) in portraitPrefetches where !keep.contains(url) { operation.cancel() }
        portraitPrefetches = portraitPrefetches.filter { keep.contains($0.key) && !$0.value.isFinished }
        for photo in photos where portraitPrefetches[photo.url] == nil {
            let variant: ImageVariant = photo.isRaw ? .developedPreview : previewVariant
            if let loaded = pipeline.cached(photo, variant: variant), pipeline.cachedPortrait(loaded, adjustment: adjustment) != nil {
                continue
            }
            portraitPrefetches[photo.url] = pipeline.prefetchPortrait(photo, variant: variant, adjustment: adjustment)
        }
    }

    private func canvasResized() {
        guard !grid, comparison == nil, controlsAnimation == nil, !fullScreenTransition,
              currentPhoto != nil, canvas.previewLimit > requestedLimit else { return }
        resizeTask?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.comparison == nil, self.controlsAnimation == nil, !self.fullScreenTransition,
                  self.canvas.previewLimit > self.requestedLimit else { return }
            self.prefetches.values.forEach { $0.cancel() }
            self.prefetches.removeAll()
            self.cancelPortraitPrefetches()
            self.loadPreview()
        }
        resizeTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(160), execute: work)
    }

    private func updateStripHeight() {
        let height = photos.isEmpty ? 0 : PhotoCollection.filmstripHeight
        guard stripHeight.constant != height else { return }
        stripHeight.constant = height
        if controlsOpacity < 1 { applyControlsOpacity(controlsOpacity) }
    }

    private func beginFullScreenTransition() {
        fullScreenTransition = true
        controlsAnimation?.invalidate()
        controlsAnimation = nil
        resizeTask?.cancel()
        resizeTask = nil
    }

    private func endFullScreenTransition(isFullScreen: Bool) {
        isInFullScreen = isFullScreen
        fullScreenTransition = false
        updateFullScreenControls()
        canvasResized()
    }

    private func updateFullScreenControls(animated: Bool = true) {
        guard !fullScreenTransition else { return }
        let hidden = isInFullScreen && !grid && comparison == nil && informationPane.isHidden && !filtersPopover.isShown
        setControlsHidden(hidden, animated: animated)
    }

    private func setControlsHidden(_ hidden: Bool, animated: Bool) {
        let end: CGFloat = hidden ? 0 : 1
        if controlsHidden == hidden, controlsOpacity == end || (animated && controlsAnimation != nil) { return }
        controlsHidden = hidden
        controlsAnimation?.invalidate()
        controlsAnimation = nil
        let start = controlsOpacity
        guard animated, start != end, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            applyControlsOpacity(end)
            canvasResized()
            return
        }
        let startTime = ProcessInfo.processInfo.systemUptime
        let duration = Self.controlsAnimationDuration * max(0.35, abs(end - start))
        let animation = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let progress = min(1, (ProcessInfo.processInfo.systemUptime - startTime) / duration)
            let eased = progress * progress * (3 - 2 * progress)
            self.applyControlsOpacity(start + (end - start) * eased)
            if progress == 1 {
                timer.invalidate()
                self.controlsAnimation = nil
                self.canvasResized()
            }
        }
        controlsAnimation = animation
        RunLoop.main.add(animation, forMode: .common)
    }

    private func applyControlsOpacity(_ opacity: CGFloat) {
        controlsOpacity = opacity
        let restoreStrip = strip.isHidden && opacity > 0 && !photos.isEmpty
        header.alphaValue = opacity
        footer.alphaValue = opacity
        strip.alphaValue = opacity
        header.isHidden = opacity == 0
        footer.isHidden = opacity == 0
        strip.isHidden = opacity == 0 || photos.isEmpty
        canvas.preservingZoomedPosition {
            canvasTopEdge.constant = -Self.headerHeight * (1 - opacity)
            canvasBottomEdge.constant = (Self.footerHeight + stripHeight.constant) * (1 - opacity)
            canvas.fitInset = PhotoCanvas.defaultFitInset * opacity
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        if restoreStrip { strip.scrollToCurrentIfNeeded() }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let chords: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let modifiers = event.modifierFlags.intersection(chords)
        guard window?.attachedSheet == nil, !(window?.firstResponder is NSTextView) else { return false }
        if modifiers == .command, event.keyCode == 51 {
            if !event.isARepeat { trashCurrent(nil) }
            return true
        }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "z", culling.canUndoDecision {
            if !event.isARepeat { undoPhotoDecision(nil) }
            return true
        }
        if comparison != nil, modifiers == .option, event.keyCode == 123 || event.keyCode == 124 {
            stepCandidate(event.keyCode == 123 ? -1 : 1)
            return true
        }
        guard modifiers.isEmpty else { return false }
        switch event.keyCode {
        case 123: move(-1)
        case 124: move(1)
        case 125 where grid: move(max(1, Int(strip.bounds.width / 180)))
        case 126 where grid: move(-max(1, Int(strip.bounds.width / 180)))
        case 36 where grid: changeGrid(false)
        case 49:
            if !event.isARepeat { grid ? changeGrid(false) : toggleDetail(center: nil) }
        case 29: viewFit(nil)
        case 18: viewPixels(nil)
        case 53 where isInFullScreen || fullScreenTransition:
            if !event.isARepeat { toggleFullScreen(nil) }
        case 53 where comparison != nil: endComparison()
        case 53 where grid || canvas.zoomScale != nil: viewFit(nil)
        default:
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "f" {
                if !event.isARepeat { toggleFullScreen(nil) }
                return true
            }
            if !filtersPopover.isShown, key == "c", comparison != nil || strip.selectionCount == 2 {
                if !event.isARepeat { toggleComparison(nil) }
                return true
            }
            if comparison != nil, ["b", "l", "r"].contains(key ?? "") {
                if !event.isARepeat {
                    switch key {
                    case "b": toggleFullComparison(nil)
                    case "l": toggleComparisonPanLink(nil)
                    case "r": pinComparisonReference(nil)
                    default: break
                    }
                }
                return true
            }
            guard !filtersPopover.isShown, let currentPhoto,
                  let decision = PhotoDecision.allCases.first(where: { $0.shortcut == key }) else { return false }
            if !event.isARepeat { setDecision(decision, for: [currentPhoto]) }
        }
        return true
    }

    private func updateControls() {
        let photo = currentPhoto
        position.stringValue = index.map { "\($0 + 1) / \(photos.count)" } ?? ""
        position.isHidden = comparison != nil
        heading.stringValue = folder?.lastPathComponent ?? "照片文件夹"
        heading.toolTip = folder?.path
        if let comparison {
            back.isEnabled = candidate(in: -1, for: comparison) != nil
            forward.isEnabled = candidate(in: 1, for: comparison) != nil
            referenceButton.isEnabled = comparison.activeIndex == 1
            panLinkButton.state = comparison.isPanLinked ? .on : .off
            panLinkButton.contentTintColor = comparison.isPanLinked ? .controlAccentColor : nil
            panLinkButton.toolTip = comparison.isPanLinked ? "暂停位置联动以微调对齐（L）" : "按当前构图重新联动（L）"
            fullComparisonButton.state = comparison.isFullWindow ? .on : .off
            comparisonSide.selectedSegment = comparison.activeIndex
        } else {
            back.isEnabled = (index ?? 0) > 0
            forward.isEnabled = index.map { $0 + 1 < photos.count } ?? false
        }
        back.toolTip = comparison == nil ? "上一张（←）" : "上一候选（⌥←）"
        forward.toolTip = comparison == nil ? "下一张（→）" : "下一候选（⌥→）"
        back.setAccessibilityLabel(back.toolTip)
        forward.setAccessibilityLabel(forward.toolTip)
        for button in [referenceButton, panLinkButton, fullComparisonButton] { button.isHidden = comparison == nil }
        comparisonSide.isHidden = comparison?.isFullWindow != true
        gridButton.isEnabled = photo != nil
        gridButton.state = grid ? .on : .off
        filtersButton.isHidden = comparison != nil
        filtersButton.isEnabled = photo != nil && comparison == nil
        filtersButton.title = portraitAdjustment.map { "滤镜 \($0.strength)%" } ?? "滤镜"
        filtersButton.contentTintColor = portraitAdjustment == nil ? nil : .controlAccentColor
        filtersButton.toolTip = portraitAdjustment?.title ?? "照片滤镜"
        filtersButton.setAccessibilityValue(portraitAdjustment?.title ?? "原始")
        updateDecisionControls()
        updateSelectionControls()
        zoom.isEnabled = photo != nil && !grid
        fileName.isHidden = comparison != nil
        metadata.isHidden = comparison != nil
        fileName.stringValue = photo?.url.lastPathComponent ?? ""
        fileName.toolTip = photo?.url.path
        metadata.stringValue = ""
        metadata.toolTip = nil
        if let photo {
            let meta = activeDetail?.bitmap.metadata ?? activePreview?.bitmap.metadata
            var values = [photo.url.pathExtension.uppercased(), ByteCountFormatter.string(fromByteCount: Int64(photo.size), countStyle: .file)]
            if let meta, meta.width > 0, meta.height > 0 {
                values.insert("\(meta.width) × \(meta.height) px", at: 0)
                metadata.toolTip = [meta.camera, meta.exposure].compactMap { $0 }.joined(separator: "\n")
            }
            metadata.stringValue = values.joined(separator: "  ·  ")
        }
        updateZoomControls()
    }

    private func updateDecisionControls() {
        let photo = currentPhoto
        let decision = photo.map { self.decision(for: $0) }
        cullingFilter.isEnabled = hasFolderPhotos
        cullingFilter.selectItem(withTitle: decisionFilter.map { "仅看\($0.title)" } ?? "全部照片")
        decisionControl.isEnabled = photo != nil
        decisionControl.selectItem(withTitle: decision?.title ?? PhotoDecision.pending.title)
        decisionControl.toolTip = "当前照片的选片标记（P 保留 · U 待定 · X 淘汰）"
        decisionControl.setAccessibilityValue(decision?.title)
        trashButton.isEnabled = photo != nil && culling.canTrash
    }

    private func updateSelectionControls() {
        let count = strip.selectionCount
        compareButton.isHidden = count != 2 && comparison == nil
        compareButton.title = comparison == nil ? "对比两张" : "退出对比"
        exportSelection.isHidden = count == 0 && keptPhotoCount == 0
        exportSelection.isEnabled = count > 0 ? canExportSelection : canExportKept
        exportSelection.title = count > 0 ? "导出所选 \(count) 张…" : "导出保留 \(keptPhotoCount) 张…"
        exportSelection.action = count > 0 ? #selector(chooseJPEGDestination(_:)) : #selector(chooseKeptJPEGDestination(_:))
        exportSelection.toolTip = "按当前滤镜导出全尺寸 JPEG"
        if filtersPopover.isShown { filtersPanel.update(portraitAdjustment, canExport: canExportSelection) }
    }

    private func updateZoomControls() {
        let segment: Int
        switch viewingScale {
        case nil: segment = 0
        case 1: segment = 1
        default: segment = -1
        }
        if zoom.selectedSegment != segment { zoom.selectedSegment = segment }
        let text: String
        if let comparison {
            let link = comparison.isPanLinked ? "已联动" : "独立位置"
            text = comparison.zoomScale.map { "\(Int(($0 * 100).rounded()))% · \(link)" } ?? "原片对比"
        } else if grid {
            text = "缩略图网格"
        } else if detailError != nil {
            text = "原图不可用"
        } else if portraitError != nil {
            text = "滤镜不可用"
        } else if let scale = canvas.zoomScale {
            let percentage = "\(Int((scale * 100).rounded()))%"
            if activeDetail == nil {
                text = "\(percentage) · 正在载入原图…"
            } else if pendingPortrait?.quality == .original {
                text = "\(percentage) · 正在应用滤镜…"
            } else {
                text = percentage
            }
        } else if let portraitAdjustment, canvas.frameImage?.portrait != portraitAdjustment {
            text = fitImage?.bitmap.source == .embeddedPreview ? "机内快览 · 正在应用滤镜…" : "正在应用滤镜…"
        } else if fitImage?.bitmap.source == .embeddedPreview {
            text = "适屏 · 机内预览"
        } else {
            text = currentPhoto == nil ? "" : (fitImage == nil ? "正在载入预览…" : "适屏")
        }
        if status.stringValue != text { status.stringValue = text }
        let tooltip = comparison != nil ? "⌥←/→ 换候选 · L 位置联动 · B 全窗 A/B" : (detailError ?? portraitError ?? portraitAdjustment?.title)
        if status.toolTip != tooltip { status.toolTip = tooltip }
    }

    private func configureLayout(in window: NSWindow) {
        let root = NSView()
        root.wantsLayer = true
        window.contentView = root
        let open = NSButton(title: "打开文件夹…", target: self, action: #selector(chooseFolder(_:)))
        open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        open.imagePosition = .imageLeading
        open.bezelStyle = .rounded
        open.contentTintColor = .controlAccentColor
        configureButton(back, symbol: "chevron.left", title: "上一张", action: #selector(previous(_:)))
        configureButton(forward, symbol: "chevron.right", title: "下一张", action: #selector(next(_:)))
        configureButton(referenceButton, symbol: "pin", title: "将当前照片设为参考（R）", action: #selector(pinComparisonReference(_:)))
        configureButton(panLinkButton, symbol: "link", title: "联动查看位置（L）", action: #selector(toggleComparisonPanLink(_:)))
        panLinkButton.setButtonType(.toggle)
        configureButton(fullComparisonButton, symbol: "rectangle.on.rectangle", title: "全窗 A/B（B）", action: #selector(toggleFullComparison(_:)))
        fullComparisonButton.setButtonType(.toggle)
        comparisonSide.controlSize = .small
        comparisonSide.target = self
        comparisonSide.action = #selector(changeComparisonSide(_:))
        comparisonSide.setAccessibilityLabel("全窗显示对比照片")
        configureButton(gridButton, symbol: "square.grid.2x2", title: "缩略图网格", action: #selector(toggleGrid(_:)))
        gridButton.setButtonType(.toggle)
        configureButton(informationButton, symbol: "info.circle", title: "照片信息", action: #selector(toggleInformation(_:)))
        informationButton.setButtonType(.toggle)
        informationButton.alternateImage = NSImage(systemSymbolName: "info.circle.fill", accessibilityDescription: "照片信息")
        informationButton.toolTip = "照片信息（⌘I）"
        filtersButton.title = "滤镜"
        filtersButton.image = NSImage(systemSymbolName: "camera.filters", accessibilityDescription: nil)
        filtersButton.imagePosition = .imageLeading
        filtersButton.bezelStyle = .rounded
        filtersButton.target = self
        filtersButton.action = #selector(toggleFilters(_:))
        filtersButton.setAccessibilityLabel("照片滤镜")
        informationPane.isHidden = true
        zoom.segmentCount = 2
        zoom.setLabel("适屏", forSegment: 0)
        zoom.setLabel("100%", forSegment: 1)
        zoom.setWidth(52, forSegment: 0)
        zoom.setWidth(56, forSegment: 1)
        zoom.trackingMode = .selectOne
        zoom.target = self
        zoom.action = #selector(changeZoom(_:))
        zoom.setAccessibilityLabel("查看倍率")

        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.lineBreakMode = .byTruncatingMiddle
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        position.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        position.textColor = .secondaryLabelColor
        position.alignment = .right
        position.widthAnchor.constraint(greaterThanOrEqualToConstant: 62).isActive = true
        cullingFilter.addItem(withTitle: "全部照片")
        for decision in [PhotoDecision.keep, .pending, .reject] {
            cullingFilter.addItem(withTitle: "仅看\(decision.title)")
            cullingFilter.lastItem?.representedObject = decision.rawValue
        }
        cullingFilter.controlSize = .small
        cullingFilter.target = self
        cullingFilter.action = #selector(changeCullingFilter(_:))
        cullingFilter.toolTip = "按选片标记筛选"
        cullingFilter.setAccessibilityLabel("选片筛选")
        let header = bar([open, heading, NSView(), cullingFilter, position, back, forward, gridButton, zoom,
                          filtersButton, referenceButton, panLinkButton, fullComparisonButton, comparisonSide, informationButton])
        self.header = header
        header.setCustomSpacing(14, after: open)
        for button in [back, referenceButton, panLinkButton, fullComparisonButton] { header.setCustomSpacing(4, after: button) }
        fileName.font = .systemFont(ofSize: 12, weight: .medium)
        fileName.lineBreakMode = .byTruncatingMiddle
        fileName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for label in [metadata, status] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for decision in PhotoDecision.allCases {
            decisionControl.addItem(withTitle: decision.title)
            decisionControl.lastItem?.representedObject = decision.rawValue
        }
        decisionControl.controlSize = .small
        decisionControl.target = self
        decisionControl.action = #selector(changeDecision(_:))
        decisionControl.setAccessibilityLabel("当前照片的选片标记")
        configureButton(trashButton, symbol: "trash", title: "将当前照片移到废纸篓", action: #selector(trashCurrent(_:)))
        trashButton.controlSize = .small
        trashButton.toolTip = "将当前照片移到废纸篓（⌘⌫）"
        compareButton.bezelStyle = .rounded
        compareButton.controlSize = .small
        compareButton.target = self
        compareButton.action = #selector(toggleComparison(_:))
        compareButton.toolTip = "并排对比勾选的两张原片（C）"
        compareButton.isHidden = true
        exportSelection.bezelStyle = .rounded
        exportSelection.controlSize = .small
        exportSelection.target = self
        exportSelection.action = #selector(chooseJPEGDestination(_:))
        exportSelection.toolTip = "按当前滤镜导出所选照片为全尺寸 JPEG"
        exportSelection.isHidden = true
        exportStatus.bezelStyle = .rounded
        exportStatus.controlSize = .small
        exportStatus.target = self
        exportStatus.action = #selector(handleExportStatus(_:))
        exportStatus.isHidden = true
        let footer = bar([decisionControl, trashButton, fileName, NSView(), compareButton, exportSelection, exportStatus, metadata, status])
        self.footer = footer
        footer.setCustomSpacing(16, after: metadata)

        stripHeight = strip.heightAnchor.constraint(equalToConstant: 0)
        gridCanvasHeight = canvas.heightAnchor.constraint(equalToConstant: 0)
        stripHeight.isActive = true
        strip.isHidden = true

        for view in [canvas, strip, header, footer, informationPane] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        fullCanvasTrailing = canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        inspectedCanvasTrailing = canvas.trailingAnchor.constraint(equalTo: informationPane.leadingAnchor)
        canvasTopEdge = canvas.topAnchor.constraint(equalTo: header.bottomAnchor)
        canvasBottomEdge = canvas.bottomAnchor.constraint(equalTo: strip.topAnchor)
        NSLayoutConstraint.activate([
            canvasTopEdge,
            canvasBottomEdge,
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            fullCanvasTrailing,
            strip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: Self.footerHeight),
            informationPane.topAnchor.constraint(equalTo: header.bottomAnchor),
            informationPane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            informationPane.bottomAnchor.constraint(equalTo: footer.topAnchor),
            informationPane.widthAnchor.constraint(equalToConstant: PhotoInformationView.width)
        ])
    }

    private func bar(_ views: [NSView]) -> NSStackView {
        let bar = NSStackView(views: views)
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(srgbRed: 0.113, green: 0.122, blue: 0.139, alpha: 1).cgColor
        return bar
    }

    private func configureButton(_ button: NSButton, symbol: String, title: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageOnly
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.widthAnchor.constraint(equalToConstant: 30).isActive = true
    }
}
