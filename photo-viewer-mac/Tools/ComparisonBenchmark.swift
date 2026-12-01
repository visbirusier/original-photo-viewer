import AppKit

struct ComparisonBenchmarkResult: Encodable {
    let files: [String]
    let bytes: [Int]
    let previewMilliseconds: Double
    let originals: [Measurement]
    let cachedOriginalMilliseconds: Double
    let maximumCenterDifference: Double
    let matchedPanFromEitherSide: Bool
    let matchedPinch: Bool
    let returnedToPreviousViewWithChecks: Bool
}

extension BenchmarkDelegate {
    func runComparison(rawDirectory: URL, lutDirectory: URL) async throws -> [ComparisonBenchmarkResult] {
        let raws = try PhotoLibrary.scan(rawDirectory, recursive: false, stop: { false }).filter(\.isRaw)
        guard raws.count >= 2 else { throw BenchmarkFailure("The comparison benchmark needs two camera RAW files") }
        let sony = raws.filter { $0.url.pathExtension.lowercased() == "arw" }
        let firstPair = sony.count >= 2 ? [sony[0], sony[sony.count - 1]] : Array(raws.prefix(2))
        var results = [try await verifyComparison(firstPair, folder: rawDirectory, luts: lutDirectory, fromGrid: true)]
        if let dng = raws.first(where: { $0.url.pathExtension.lowercased() == "dng" }),
           let nef = raws.first(where: { $0.url.pathExtension.lowercased() == "nef" }),
           !firstPair.contains(nef) {
            results.append(try await verifyComparison([dng, nef], folder: rawDirectory, luts: lutDirectory, fromGrid: false))
        }
        return results
    }

    private func verifyComparison(
        _ files: [PhotoFile], folder: URL, luts: URL, fromGrid: Bool
    ) async throws -> ComparisonBenchmarkResult {
        let pipeline = ImagePipeline(cacheDirectory: nil, portraitDirectory: luts)
        let viewer = makeViewer(pipeline: pipeline)
        defer { viewer.close() }
        guard let window = viewer.window, let root = window.contentView,
              let strip = root.subviews.compactMap({ $0 as? PhotoCollection }).first,
              let gallery = strip.documentView as? NSCollectionView,
              let single = root.subviews.compactMap({ $0 as? PhotoCanvas }).first,
              let compare = root.subviews.compactMap({ $0 as? NSStackView }).flatMap(\.arrangedSubviews)
                .compactMap({ $0 as? NSButton }).first(where: { $0.action == #selector(ViewerWindowController.toggleComparison(_:)) }) else {
            throw BenchmarkFailure("Missing comparison controls")
        }

        window.setContentSize(NSSize(width: 980, height: 620))
        _ = try await captureFrame(viewer, url: files[0].url, quality: .preview) {
            viewer.openFolder(folder, recursive: false, preferred: files[0].url)
        }
        if fromGrid { viewer.toggleGrid(nil) }
        let adjustment = PortraitAdjustment(.astia100F, strength: 55)
        viewer.setPortraitAdjustment(adjustment)
        guard let firstIndex = viewer.photos.firstIndex(of: files[0]), let secondIndex = viewer.photos.firstIndex(of: files[1]) else {
            throw BenchmarkFailure("The comparison pair was not listed in the photo folder")
        }
        try clickThumbnail(firstIndex, in: gallery)
        guard compare.isHidden else { throw BenchmarkFailure("Comparison appeared for a single checked photo") }
        try clickThumbnail(secondIndex, in: gallery, modifiers: .command)
        root.layoutSubtreeIfNeeded()
        let checked = strip.selectedPhotos
        guard checked.count == 2, Set(checked.map(\.url)) == Set(files.map(\.url)), !compare.isHidden,
              compare.frame.width >= compare.intrinsicContentSize.width else {
            throw BenchmarkFailure("Two thumbnail checks did not expose a usable comparison button")
        }
        let preview = try await capturePair(viewer, files: checked, quality: .preview) {
            if fromGrid { compare.sendAction(compare.action, to: compare.target) } else { sendKey(8, "c", to: viewer) }
        }
        guard let view = comparisonView(in: viewer), view.photos == checked, single.isHidden,
              strip.hasHorizontalScroller, !strip.isHidden, viewer.selectedJPEGExport()?.adjustment == adjustment else {
            throw BenchmarkFailure("Comparison did not use the checked pair or disrupted filtered export")
        }

        window.setContentSize(NSSize(width: 660, height: 460))
        root.layoutSubtreeIfNeeded()
        let left = view.panes[0].canvas
        let right = view.panes[1].canvas
        guard abs(left.bounds.width - right.bounds.width) <= 1, left.bounds.height == right.bounds.height,
              view.panes[0].frame.maxX < view.panes[1].frame.minX,
              left.bounds.width > 280, left.bounds.height > 200 else {
            throw BenchmarkFailure("Comparison layout at minimum width: left \(left.bounds) \(view.panes[0].frame), right \(right.bounds) \(view.panes[1].frame)")
        }
        let details = try await capturePair(viewer, files: checked, quality: .original) { sendKey(18, "1", to: viewer) }
        let measurements = details.map(\.measurement)
        for (index, detail) in details.enumerated() {
            let bitmap = detail.painted.frame.loaded.bitmap
            try verifyRawDetail(detail.measurement, url: checked[index].url)
            guard hasVisiblePixels(bitmap.image), detail.painted.frame.portrait == nil,
                  detail.measurement.displayPixelRatio == 1,
                  detail.painted.displaySize.height * detail.painted.backingScale == CGFloat(bitmap.pixelHeight) else {
                throw BenchmarkFailure("Comparison did not paint the native RAW pixels at 100%")
            }
        }
        var difference = try requireLinkedCenter(left, right)
        try dragPhoto(left, by: CGPoint(x: 72, y: 42))
        difference = max(difference, try requireLinkedCenter(left, right))
        try dragPhoto(right, by: CGPoint(x: -54, y: -28))
        difference = max(difference, try requireLinkedCenter(left, right))
        let beforeScroll = left.center
        guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -30, wheel2: 45, wheel3: 0),
              let scroll = NSEvent(cgEvent: wheel) else { throw BenchmarkFailure("Could not construct the scrolling event") }
        right.scrollWheel(with: scroll)
        guard left.center.x != beforeScroll.x, left.center.y != beforeScroll.y else {
            throw BenchmarkFailure("Trackpad scrolling did not move the linked panes")
        }
        difference = max(difference, try requireLinkedCenter(left, right))

        let cursor = CGPoint(x: right.bounds.midX + 25, y: right.bounds.midY - 18)
        guard let before = right.displayedImageRect else { throw BenchmarkFailure("Missing the right RAW viewport") }
        right.magnify(with: PinchEvent(at: right.convert(cursor, to: nil), factor: 1.5))
        guard left.zoomScale == 1.5, right.zoomScale == 1.5, let after = right.displayedImageRect,
              abs((cursor.x - before.minX) / before.width - (cursor.x - after.minX) / after.width) < 0.001,
              abs((cursor.y - before.minY) / before.height - (cursor.y - after.minY) / after.height) < 0.001 else {
            throw BenchmarkFailure("Pinch did not magnify both sides around the source pointer")
        }
        difference = max(difference, try requireLinkedCenter(left, right))
        try dragPhoto(left, by: CGPoint(x: 18_000, y: 18_000), expectClamping: true)
        difference = max(difference, try requireLinkedCenter(left, right))
        window.setContentSize(NSSize(width: 820, height: 520))
        root.layoutSubtreeIfNeeded()
        difference = max(difference, try requireLinkedCenter(left, right))
        guard left.zoomScale == 1.5, right.zoomScale == 1.5 else { throw BenchmarkFailure("Dragging changed the magnification") }
        sendKey(124, "→", to: viewer)
        sendKey(35, "p", to: viewer)
        guard viewer.currentPhoto == view.panes[1].photo, view.panes[1].decision == .keep, view.panes[0].decision == .pending,
              strip.selectedPhotos == checked else {
            throw BenchmarkFailure("The keep mark was not applied only to the active comparison photo")
        }

        sendKey(29, "0", to: viewer)
        guard left.zoomScale == nil, right.zoomScale == nil,
              [left, right].allSatisfy({ $0.displayedImageRect.map($0.bounds.contains) ?? false }) else {
            throw BenchmarkFailure("Fit did not restore both complete pictures")
        }
        let repeated = try await capturePair(viewer, files: checked, quality: .original) { sendKey(18, "1", to: viewer) }
        guard zip(details, repeated).allSatisfy({ $0.painted.frame.loaded.bitmap.id == $1.painted.frame.loaded.bitmap.id }) else {
            throw BenchmarkFailure("Returning to 100% did not reuse the two RAW originals")
        }
        sendKey(53, "\u{1b}", to: viewer)
        guard comparisonView(in: viewer) == nil, single.isHidden == fromGrid, strip.hasVerticalScroller == fromGrid,
              strip.selectedPhotos == checked else {
            throw BenchmarkFailure("Escape did not restore the previous view and two checks")
        }
        sendKey(8, "c", to: viewer)
        guard comparisonView(in: viewer) != nil else { throw BenchmarkFailure("The keyboard could not reopen comparison") }
        sendKey(18, "1", to: viewer)
        viewer.clearChecks(nil)
        guard comparisonView(in: viewer) == nil, compare.isHidden, strip.hasVerticalScroller == fromGrid else {
            throw BenchmarkFailure("Changing the checks left an outdated comparison on screen")
        }
        print("Verified linked RAW comparison for \(checked.map { $0.url.lastPathComponent }.joined(separator: " + "))")
        return ComparisonBenchmarkResult(files: checked.map { $0.url.lastPathComponent }, bytes: checked.map(\.size),
                                         previewMilliseconds: preview.map(\.measurement.milliseconds).max()!, originals: measurements,
                                         cachedOriginalMilliseconds: repeated.map(\.measurement.milliseconds).max()!,
                                         maximumCenterDifference: difference, matchedPanFromEitherSide: true,
                                         matchedPinch: true, returnedToPreviousViewWithChecks: true)
    }

    func comparisonView(in viewer: ViewerWindowController) -> PhotoComparisonView? {
        viewer.window?.contentView?.subviews.compactMap { $0 as? PhotoComparisonView }.first
    }

    func capturePair(
        _ viewer: ViewerWindowController, files: [PhotoFile], quality: FrameQuality, action: () -> Void
    ) async throws -> [(painted: PaintedFrame, measurement: Measurement)] {
        let previous = viewer.onFrameReady
        let start = ProcessInfo.processInfo.systemUptime
        let targets = Set(files.map(\.url))
        var frames: [URL: (PaintedFrame, Measurement)] = [:]
        viewer.onFrameReady = { canvas in
            if canvas.usesLinkedCenter {
                canvas.onPaint = { frame in
                    let url = frame.frame.file.url
                    guard frame.frame.quality == quality, targets.contains(url), frames[url] == nil else { return }
                    let bitmap = frame.frame.loaded.bitmap
                    frames[url] = (frame, Measurement(milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000,
                                                      origin: frame.frame.loaded.origin.rawValue, source: bitmap.source.rawValue,
                                                      pixelsWide: bitmap.pixelWidth, pixelsHigh: bitmap.pixelHeight, backingScale: frame.backingScale,
                                                      displayPixelRatio: frame.displaySize.width * frame.backingScale / CGFloat(bitmap.pixelWidth)))
                }
            }
            previous?(canvas)
        }
        defer {
            viewer.onFrameReady = previous
            for pane in comparisonView(in: viewer)?.panes ?? [] { pane.canvas.onPaint = nil }
        }
        action()
        while frames.count < files.count, ProcessInfo.processInfo.systemUptime - start < 12 {
            try await Task.sleep(for: .milliseconds(8))
        }
        return try files.map { file in
            guard let frame = frames[file.url] else { throw BenchmarkFailure("No \(quality.rawValue) frame for \(file.url.lastPathComponent)") }
            return frame
        }
    }

    func dragPhoto(_ canvas: PhotoCanvas, by delta: CGPoint, expectClamping: Bool = false) throws {
        guard let window = canvas.window, let rect = canvas.displayedImageRect else { throw BenchmarkFailure("Missing canvas for drag") }
        let location = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        let next = CGPoint(x: location.x + delta.x, y: location.y + delta.y)
        let before = canvas.visibleCenter
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw BenchmarkFailure("Could not create the comparison drag event")
            }
            return event
        }
        canvas.mouseDown(with: try event(.leftMouseDown, location))
        canvas.mouseDragged(with: try event(.leftMouseDragged, next))
        canvas.mouseUp(with: try event(.leftMouseUp, next))
        let after = canvas.visibleCenter
        if expectClamping {
            guard after.x < 0.2, after.y < 0.2, after.x > 0, after.y > 0 else {
                throw BenchmarkFailure("Linked dragging did not stop at the image edges")
            }
        } else if abs(after.x - (before.x - delta.x / rect.width)) > 0.001 || abs(after.y - (before.y - delta.y / rect.height)) > 0.001 {
            throw BenchmarkFailure("Dragging did not move both image axes by the expected amount")
        }
    }

    private func requireLinkedCenter(_ left: PhotoCanvas, _ right: PhotoCanvas) throws -> Double {
        let difference = max(abs(left.visibleCenter.x - right.visibleCenter.x), abs(left.visibleCenter.y - right.visibleCenter.y))
        guard left.center == right.center, difference < 0.0005 else {
            throw BenchmarkFailure("Comparison positions drifted by \(difference) of the image")
        }
        return difference
    }
}
