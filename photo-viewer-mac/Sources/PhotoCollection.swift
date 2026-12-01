import AppKit

private final class ThumbnailCollectionView: NSCollectionView {
    var onClick: ((IndexPath?, NSEvent) -> Void)?

    override func mouseDown(with event: NSEvent) {
        guard let onClick, !event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        let item = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        window?.makeFirstResponder(self)
        onClick(item, event)
    }
}

final class PhotoCollection: NSScrollView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private static let filmstripItemSize = NSSize(width: 98, height: 68)
    private static let filmstripVerticalInset: CGFloat = 9
    static let filmstripHeight = NSScrollView.frameSize(
        forContentSize: NSSize(width: 0, height: filmstripItemSize.height + 2 * filmstripVerticalInset + 2),
        horizontalScrollerClass: NSScroller.self, verticalScrollerClass: nil,
        borderType: .noBorder, controlSize: .regular, scrollerStyle: .legacy
    ).height

    var onSelect: ((Int) -> Void)?
    var onActivate: ((Int) -> Void)?
    var onSelectionChange: (() -> Void)?

    private let collection = ThumbnailCollectionView()
    private let flow = NSCollectionViewFlowLayout()
    private let pipeline: ImagePipeline
    private let culling: PhotoCullingStore
    private var photos: [PhotoFile] = []
    private var jpegPartners: [URL: PhotoFile] = [:]
    private var bursts: [URL: PhotoBurst] = [:]
    private var grid = false
    private var viewingIndex: Int?
    private var selectionAnchor: Int?
    private var needsScrollToCurrent = false
    private var reloading = false
    private var selectionObserver: NSKeyValueObservation?
    private static let itemID = NSUserInterfaceItemIdentifier("PhotoThumbnail")

    init(pipeline: ImagePipeline, culling: PhotoCullingStore) {
        self.pipeline = pipeline
        self.culling = culling
        super.init(frame: .zero)
        let background = NSColor(srgbRed: 0.091, green: 0.100, blue: 0.115, alpha: 1)
        backgroundColor = background
        collection.backgroundColors = [background]
        documentView = collection
        collection.collectionViewLayout = flow
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.register(PhotoThumbnail.self, forItemWithIdentifier: Self.itemID)
        collection.dataSource = self
        collection.delegate = self
        scrollerStyle = .overlay
        autohidesScrollers = true
        borderType = .noBorder
        collection.onClick = { [weak self] item, event in self?.selectItem(item, with: event) }
        selectionObserver = collection.observe(\.selectionIndexPaths, options: [.old, .new]) { [weak self] _, change in
            if let self, !self.reloading, change.oldValue != change.newValue { self.onSelectionChange?() }
        }
        setGrid(false)
    }

    required init?(coder: NSCoder) { nil }

    var visibleThumbnails: (total: Int, ready: Int) {
        let cells = collection.visibleItems().compactMap { $0 as? PhotoThumbnail }
        return (cells.count, cells.filter(\.hasImage).count)
    }

    var selectionCount: Int { collection.selectionIndexPaths.count }

    var selectedPhotos: [PhotoFile] {
        collection.selectionIndexPaths.map(\.item).sorted().compactMap { photos.indices.contains($0) ? photos[$0] : nil }
    }

    func show(_ photos: [PhotoFile], keeping checked: Set<URL> = []) {
        reloading = true
        defer {
            reloading = false
            onSelectionChange?()
        }
        for case let item as PhotoThumbnail in collection.visibleItems() { item.cancelLoad() }
        collection.selectionIndexPaths = []
        viewingIndex = nil
        selectionAnchor = nil
        needsScrollToCurrent = false
        self.photos = photos
        collection.reloadData()
        if !checked.isEmpty {
            collection.selectionIndexPaths = Set(photos.indices.filter { checked.contains(photos[$0].url) }
                .map { IndexPath(item: $0, section: 0) })
        }
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }

    func checkAll() {
        collection.selectionIndexPaths = Set(photos.indices.map { IndexPath(item: $0, section: 0) })
    }

    func clearChecks() {
        collection.selectionIndexPaths = []
        selectionAnchor = nil
    }

    func checkComparisonPair(_ urls: Set<URL>) {
        reloading = true
        collection.selectionIndexPaths = Set(photos.indices.compactMap { index in
            urls.contains(photos[index].url) ? IndexPath(item: index, section: 0) : nil
        })
        selectionAnchor = viewingIndex
        reloading = false
    }

    func updateArrangement(_ arrangement: PhotoArrangement) {
        jpegPartners = arrangement.jpegPartners
        bursts = arrangement.bursts
        refreshDecisions()
    }

    func refreshDecisions() {
        for case let item as PhotoThumbnail in collection.visibleItems() {
            if let path = collection.indexPath(for: item), photos.indices.contains(path.item) {
                updateLabels(on: item, for: photos[path.item])
            }
        }
    }

    func setGrid(_ enabled: Bool) {
        grid = enabled
        hasHorizontalScroller = !enabled
        hasVerticalScroller = enabled
        flow.scrollDirection = enabled ? .vertical : .horizontal
        flow.itemSize = enabled ? NSSize(width: 166, height: 124) : Self.filmstripItemSize
        let verticalInset = enabled ? 14 : Self.filmstripVerticalInset
        flow.sectionInset = NSEdgeInsets(top: verticalInset, left: 14, bottom: verticalInset, right: 14)
        flow.minimumLineSpacing = enabled ? 14 : 8
        flow.minimumInteritemSpacing = enabled ? 14 : 8
        flow.invalidateLayout()
        setAccessibilityLabel(enabled ? "缩略图网格" : "照片胶卷条")
    }

    func follow(_ index: Int) {
        guard photos.indices.contains(index) else { return }
        if let viewingIndex {
            let previous = collection.item(at: IndexPath(item: viewingIndex, section: 0)) as? PhotoThumbnail
            previous?.isCurrent = false
        }
        viewingIndex = index
        let current = collection.item(at: IndexPath(item: index, section: 0)) as? PhotoThumbnail
        current?.isCurrent = true
        needsScrollToCurrent = true
        scrollToCurrentIfNeeded()
    }

    func scrollToCurrentIfNeeded() {
        guard needsScrollToCurrent, !isHidden, let index = viewingIndex else { return }
        needsScrollToCurrent = false
        let indexPath = IndexPath(item: index, section: 0)
        collection.scrollToItems(at: [indexPath], scrollPosition: grid ? .nearestHorizontalEdge : .nearestVerticalEdge)
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        photos.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.itemID, for: indexPath)
        if let thumbnail = item as? PhotoThumbnail {
            thumbnail.isCurrent = indexPath.item == viewingIndex
            let photo = photos[indexPath.item]
            thumbnail.show(photo, pipeline: pipeline)
            updateLabels(on: thumbnail, for: photo)
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if !reloading, collectionView.selectionIndexPaths.count == 1, let index = indexPaths.first?.item {
            onSelect?(index)
        }
    }

    private func selectItem(_ item: IndexPath?, with event: NSEvent) {
        let extend = event.modifierFlags.contains(.shift)
        let toggle = event.modifierFlags.contains(.command)
        guard let item else {
            if !extend && !toggle {
                collection.selectionIndexPaths = []
                selectionAnchor = nil
            }
            return
        }
        if extend {
            let anchor = selectionAnchor ?? viewingIndex ?? item.item
            selectionAnchor = anchor
            let range = min(anchor, item.item)...max(anchor, item.item)
            let paths = Set(range.map { IndexPath(item: $0, section: 0) })
            collection.selectionIndexPaths = toggle ? collection.selectionIndexPaths.union(paths) : paths
        } else if toggle {
            selectionAnchor = item.item
            collection.selectionIndexPaths = collection.selectionIndexPaths.symmetricDifference([item])
        } else {
            selectionAnchor = item.item
            collection.selectionIndexPaths = [item]
            if event.clickCount == 2 {
                onActivate?(item.item)
            } else {
                onSelect?(item.item)
            }
        }
    }

    private func updateLabels(on thumbnail: PhotoThumbnail, for photo: PhotoFile) {
        let partner = jpegPartners[photo.url]
        thumbnail.showDecision(culling.decision(for: photo, pairedWith: partner))
        thumbnail.showOrganization(paired: partner != nil, burst: bursts[photo.url])
    }
}

private final class PhotoThumbnail: NSCollectionViewItem {
    private var currentURL: URL?
    private var pending: Operation?
    private let preview = NSImageView()
    private let groupLabel = NSTextField(labelWithString: "")
    private let selectionMark = NSImageView()
    private let decisionMark = NSImageView()
    private var decision: PhotoDecision = .pending
    private static let keptMark = NSImage(systemSymbolName: "flag.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [.white, .systemGreen]))
    private static let rejectedMark = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [.white, .systemRed]))
    var isCurrent = false { didSet { if oldValue != isCurrent { updateBorder() } } }
    private(set) var hasImage = false

    deinit { pending?.cancel() }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 5
        view.layer?.backgroundColor = NSColor(srgbRed: 0.052, green: 0.057, blue: 0.068, alpha: 1).cgColor
        view.layer?.borderWidth = 1
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(preview)
        groupLabel.font = .monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
        groupLabel.textColor = .white
        groupLabel.drawsBackground = true
        groupLabel.backgroundColor = NSColor.black.withAlphaComponent(0.78)
        groupLabel.maximumNumberOfLines = 2
        groupLabel.setAccessibilityElement(false)
        groupLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(groupLabel)
        selectionMark.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white, .controlAccentColor]))
        for mark in [selectionMark, decisionMark] {
            mark.imageScaling = .scaleProportionallyUpOrDown
            mark.translatesAutoresizingMaskIntoConstraints = false
            mark.setAccessibilityElement(false)
            view.addSubview(mark)
        }
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 3),
            preview.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3),
            preview.topAnchor.constraint(equalTo: view.topAnchor, constant: 3),
            preview.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3),
            groupLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            groupLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 5),
            groupLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -26),
            selectionMark.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            selectionMark.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
            selectionMark.widthAnchor.constraint(equalToConstant: 19),
            selectionMark.heightAnchor.constraint(equalToConstant: 19),
            decisionMark.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5),
            decisionMark.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 5),
            decisionMark.widthAnchor.constraint(equalToConstant: 19),
            decisionMark.heightAnchor.constraint(equalToConstant: 19)
        ])
        updateBorder()
    }

    override var isSelected: Bool {
        didSet { updateBorder() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelLoad()
        isCurrent = false
        currentURL = nil
        preview.image = nil
        hasImage = false
        showDecision(.pending)
        showOrganization(paired: false, burst: nil)
    }

    func cancelLoad() {
        pending?.cancel()
        pending = nil
    }

    func show(_ photo: PhotoFile, pipeline: ImagePipeline) {
        cancelLoad()
        currentURL = photo.url
        view.toolTip = photo.url.lastPathComponent
        view.setAccessibilityLabel(photo.url.lastPathComponent)
        preview.image = nil
        preview.imageScaling = .scaleProportionallyUpOrDown
        hasImage = false
        if let cached = pipeline.cached(photo, variant: .thumbnail) {
            apply(cached)
            return
        }
        pending = pipeline.load(photo, variant: .thumbnail, lane: .thumbnail) { [weak self] result in
            guard let self, self.currentURL == photo.url else { return }
            self.pending = nil
            switch result {
            case let .success(image):
                self.apply(image)
            case let .failure(error):
                self.preview.imageScaling = .scaleNone
                self.preview.image = NSImage(systemSymbolName: "doc", accessibilityDescription: "预览不可用")
                self.view.toolTip = "\(photo.url.lastPathComponent)\n\(error.localizedDescription)"
            }
        }
    }

    func showDecision(_ decision: PhotoDecision) {
        self.decision = decision
        switch decision {
        case .pending: decisionMark.image = nil
        case .keep: decisionMark.image = Self.keptMark
        case .reject: decisionMark.image = Self.rejectedMark
        }
        updateAccessibilityValue()
    }

    func showOrganization(paired: Bool, burst: PhotoBurst?) {
        let labels = [paired ? "RAW+JPEG" : nil, burst.map { "连拍 \($0.position)/\($0.count)" }].compactMap { $0 }
        groupLabel.stringValue = labels.joined(separator: "\n")
        groupLabel.isHidden = labels.isEmpty
        updateAccessibilityValue()
    }

    private func apply(_ loaded: LoadedImage) {
        let bitmap = loaded.bitmap
        hasImage = true
        preview.image = NSImage(cgImage: bitmap.image, size: NSSize(width: bitmap.pixelWidth, height: bitmap.pixelHeight))
    }

    private func updateBorder() {
        guard isViewLoaded else { return }
        let color: NSColor = isSelected ? .controlAccentColor : (isCurrent ? .secondaryLabelColor : .separatorColor)
        view.layer?.borderColor = color.cgColor
        view.layer?.borderWidth = isSelected || isCurrent ? 2 : 1
        selectionMark.isHidden = !isSelected
        updateAccessibilityValue()
    }

    private func updateAccessibilityValue() {
        guard isViewLoaded else { return }
        var labels = [decision.title]
        if !groupLabel.isHidden { labels.append(groupLabel.stringValue) }
        if isSelected { labels.append("已勾选") }
        if isCurrent { labels.append("正在查看") }
        view.setAccessibilityValue(labels.joined(separator: "，"))
    }
}
