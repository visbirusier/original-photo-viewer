import AppKit
import CoreImage
import ImageIO

struct BrowsingBenchmarkResult: Encodable {
    let folderPhotoCount: Int
    let selectedJPEGs: [ExportedJPEG]
    let filter: String
    let strength: Int
    let exportMilliseconds: Double
    let jpegRGBMeanAbsoluteError: Double
    let visibleCanvasHeight: Double
    let expandedCanvasHeight: Double
    let visiblePhotoHeight: Double
    let expandedPhotoHeight: Double
    let controlsHideMilliseconds: Double
    let hideIntermediateFrames: Int
    let revealIntermediateFrames: Int
    let zoomedImageDriftPoints: Double
    let fadeReversedWithoutJump: Bool
    let windowedControlsStayVisible: Bool
    let fullscreenControlsStayHidden: Bool
    let nativePixelsRetained: Bool
}

private struct ControlsTransitionFrame {
    let opacity: CGFloat
    let photoRect: CGRect
}

extension BenchmarkDelegate {
    func runBrowsing(rawDirectory: URL, lutDirectory: URL, scratch: URL) async throws -> BrowsingBenchmarkResult {
        let photos = try PhotoLibrary.scan(rawDirectory, recursive: false, stop: { false })
        guard photos.count >= 4, photos.allSatisfy(\.isRaw) else {
            throw BenchmarkFailure("The browsing benchmark needs at least four RAW files in a RAW-only folder")
        }
        let adjustment = PortraitAdjustment(.astia100F, strength: 67)
        let viewer = makeViewer(pipeline: ImagePipeline(cacheDirectory: nil, portraitDirectory: lutDirectory))
        defer { viewer.close() }
        guard let window = viewer.window, let root = window.contentView,
              let strip = root.subviews.compactMap({ $0 as? PhotoCollection }).first,
              let gallery = strip.documentView as? NSCollectionView,
              let canvas = root.subviews.compactMap({ $0 as? PhotoCanvas }).first else {
            throw BenchmarkFailure("The photo viewer controls are unavailable")
        }
        window.setContentSize(NSSize(width: 660, height: 460))
        viewer.setPortraitAdjustment(adjustment)
        _ = try await captureFrame(viewer, url: photos[0].url, quality: .preview) { viewer.openURL(photos[0].url) }
        let exportAction = #selector(ViewerWindowController.chooseJPEGDestination(_:))
        let exportMenuItem = NSMenuItem(title: "导出所选 JPEG…", action: exportAction, keyEquivalent: "e")
        guard strip.selectionCount == 0, !viewer.validateMenuItem(exportMenuItem), viewer.selectedJPEGExport() == nil else {
            throw BenchmarkFailure("Opening a folder enabled export without selected photos")
        }

        try clickThumbnail(1, in: gallery)
        try clickThumbnail(3, in: gallery, modifiers: .command)
        try requireSelection(strip, photos: photos, indices: [1, 3])
        try clickThumbnail(3, in: gallery, modifiers: .command)
        try clickThumbnail(1, in: gallery)
        viewer.toggleGrid(nil)
        try clickThumbnail(3, in: gallery, modifiers: .shift)
        try requireSelection(strip, photos: photos, indices: [1, 2, 3])
        try clickThumbnail(2, in: gallery, modifiers: .command)
        try requireSelection(strip, photos: photos, indices: [1, 3])
        root.layoutSubtreeIfNeeded()
        guard canvas.isHidden, !strip.isHidden else { throw BenchmarkFailure("The thumbnail grid was not visible") }
        guard root.subviews.compactMap({ $0 as? NSStackView }).flatMap(\.arrangedSubviews).contains(where: {
            guard let button = $0 as? NSButton else { return false }
            return button.title == "导出所选 2 张…" && button.action == exportAction && button.isEnabled && !button.isHidden
                && button.frame.width >= button.intrinsicContentSize.width
        }) else { throw BenchmarkFailure("There was no visible export button with the selected count") }

        _ = try await captureFrame(viewer, url: photos[1].url, quality: .preview) { viewer.toggleGrid(nil) }
        let detail = try await captureFrame(viewer, url: photos[1].url, quality: .original, verifyPixels: true,
                                            accept: { frame, _ in frame.frame.portrait == adjustment }) {
            sendKey(18, "1", to: viewer)
        }
        try verifyRawDetail(detail.measurement, url: photos[1].url)
        let fullPixels = detail.frame.frame.loaded.bitmap.image
        guard let detailRect = canvas.displayedImageRect else { throw BenchmarkFailure("Missing the 100% viewport") }
        let detailInWindow = canvas.convert(detailRect, to: nil)
        simulateFullScreen(true, in: viewer, window: window)
        let zoomedHide = try await waitForControls(strip: strip, canvas: canvas, hidden: true, timeout: 0.6)
        simulateFullScreen(false, in: viewer, window: window)
        let zoomedReveal = try await waitForControls(strip: strip, canvas: canvas, hidden: false, timeout: 0.6)
        guard let finalDetail = canvas.displayedImageRect else { throw BenchmarkFailure("Lost the 100% viewport") }
        let zoomedRects = (zoomedHide + zoomedReveal).map(\.photoRect) + [canvas.convert(finalDetail, to: nil)]
        let zoomedDrift = zoomedRects.map { hypot($0.minX - detailInWindow.minX, $0.minY - detailInWindow.minY) }.max() ?? 0
        guard zoomedRects.allSatisfy({ abs($0.width * canvas.backingScale - CGFloat(fullPixels.width)) < 0.01 }),
              zoomedDrift <= 1 / canvas.backingScale else {
            throw BenchmarkFailure("The controls transition shifted the 100% photo or changed its pixel mapping")
        }
        _ = try await captureFrame(viewer, url: photos[1].url, quality: .preview) { sendKey(29, "0", to: viewer) }
        _ = try await captureFrame(viewer, url: photos[2].url, quality: .preview, source: .rawDevelopment,
                                   accept: { frame, _ in frame.frame.portrait == adjustment }) { sendKey(124, "→", to: viewer) }
        try requireSelection(strip, photos: photos, indices: [1, 3])
        let fullScreenMenuItem = NSMenuItem(title: "", action: #selector(ViewerWindowController.toggleFullScreen(_:)), keyEquivalent: "f")
        try await Task.sleep(for: .milliseconds(3300))
        guard !strip.isHidden, strip.alphaValue == 1,
              viewer.validateMenuItem(fullScreenMenuItem), fullScreenMenuItem.title == "进入全屏" else {
            throw BenchmarkFailure("The window controls did not stay visible while idle")
        }
        let visibleHeight = canvas.bounds.height
        let visiblePhotoHeight = canvas.displayedImageRect?.height ?? 0
        let collapseStart = ProcessInfo.processInfo.systemUptime
        simulateFullScreen(true, in: viewer, window: window)
        let fadeOut = try await waitForControls(strip: strip, canvas: canvas, hidden: true, timeout: 0.6)
        let hideMilliseconds = (ProcessInfo.processInfo.systemUptime - collapseStart) * 1000
        let expandedHeight = canvas.bounds.height
        let expandedPhotoHeight = canvas.displayedImageRect?.height ?? 0
        guard canvas.frame == root.bounds, canvas.fitInset == 0, expandedHeight > visibleHeight,
              expandedPhotoHeight > visiblePhotoHeight,
              root.subviews.compactMap({ $0 as? NSStackView }).allSatisfy(\.isHidden) else {
            throw BenchmarkFailure("The hidden controls did not give the full content area to the photo")
        }
        guard viewer.validateMenuItem(fullScreenMenuItem), fullScreenMenuItem.title == "退出全屏" else {
            throw BenchmarkFailure("The full-screen menu did not update")
        }
        try movePointer(in: window)
        try await Task.sleep(for: .milliseconds(300))
        guard strip.isHidden, strip.alphaValue == 0 else { throw BenchmarkFailure("Pointer movement revealed the full-screen controls") }
        try await Task.sleep(for: .milliseconds(3100))
        guard strip.isHidden, strip.alphaValue == 0 else { throw BenchmarkFailure("The full-screen controls did not stay hidden while idle") }
        simulateFullScreen(false, in: viewer, window: window)
        let fadeIn = try await waitForControls(strip: strip, canvas: canvas, hidden: false, timeout: 0.6)
        guard !strip.isHidden, canvas.bounds.height == visibleHeight, canvas.fitInset == PhotoCanvas.defaultFitInset else {
            throw BenchmarkFailure("Exiting full screen did not restore the original layout")
        }
        let reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reducedMotion {
            try verifyFitTransition(fadeOut, from: visiblePhotoHeight, to: expandedPhotoHeight)
            try verifyFitTransition(fadeIn, from: expandedPhotoHeight, to: visiblePhotoHeight)
            try await verifyInterruptedFade(viewer: viewer, strip: strip, canvas: canvas, window: window)
        }
        try requireSelection(strip, photos: photos, indices: [1, 3])

        let destination = scratch.appendingPathComponent("Selected-JPEGs", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let selected = [photos[1], photos[3]]
        guard viewer.currentPhoto?.url == photos[2].url, viewer.validateMenuItem(exportMenuItem),
              let selection = viewer.selectedJPEGExport(), selection.files.map(\.url) == selected.map(\.url),
              selection.adjustment == adjustment else {
            throw BenchmarkFailure("The selected export did not capture the active filter and checked photos")
        }
        let start = ProcessInfo.processInfo.systemUptime
        let report: JPEGExportReport = try await withCheckedThrowingContinuation { continuation in
            guard viewer.startJPEGExport(to: destination, selection: selection, completion: { continuation.resume(returning: $0) }) != nil else {
                continuation.resume(throwing: BenchmarkFailure("The selected export did not start"))
                return
            }
            gallery.selectionIndexPaths = []
            viewer.setPortraitAdjustment(PortraitAdjustment(.monoClassic))
        }
        let exportTime = (ProcessInfo.processInfo.systemUptime - start) * 1000
        let outputNames = selected.map { $0.url.deletingPathExtension().lastPathComponent + ".jpg" }
        let directoryEntries = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        guard report.written.map(\.lastPathComponent) == outputNames, Set(directoryEntries) == Set(outputNames),
              report.total == 2, report.failures.isEmpty, !report.cancelled else {
            throw BenchmarkFailure("The export did not contain exactly the selected photos")
        }
        let jpegResults = try zip(report.written, selected).map { try inspectJPEG($0.0, raw: $0.1) }
        guard let jpeg = CGImageSourceCreateWithURL(report.written[0] as CFURL, nil),
              let preview = CGImageSourceCreateThumbnailAtIndex(jpeg, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: 1024] as CFDictionary) else {
            throw BenchmarkFailure("The exported JPEG could not be compared to the displayed photo")
        }
        let delta = try colorDifference(fullPixels, preview)
        guard delta < 3 else { throw BenchmarkFailure("Selected JPEG did not preserve the current filter: RGB error \(delta)") }
        guard viewer.selectedJPEGExport() == nil, !viewer.validateMenuItem(exportMenuItem) else {
            throw BenchmarkFailure("An empty selection enabled batch export")
        }
        print("Verified thumbnail gestures, selected full-size JPEGs, and the full-screen viewing transition")
        return BrowsingBenchmarkResult(folderPhotoCount: photos.count, selectedJPEGs: jpegResults,
                                       filter: adjustment.preset.rawValue, strength: adjustment.strength,
                                       exportMilliseconds: exportTime, jpegRGBMeanAbsoluteError: delta,
                                       visibleCanvasHeight: visibleHeight, expandedCanvasHeight: expandedHeight,
                                       visiblePhotoHeight: visiblePhotoHeight, expandedPhotoHeight: expandedPhotoHeight,
                                       controlsHideMilliseconds: hideMilliseconds, hideIntermediateFrames: fadeOut.count,
                                       revealIntermediateFrames: fadeIn.count, zoomedImageDriftPoints: zoomedDrift,
                                       fadeReversedWithoutJump: !reducedMotion, windowedControlsStayVisible: true,
                                       fullscreenControlsStayHidden: true, nativePixelsRetained: true)
    }

    func clickThumbnail(_ index: Int, in gallery: NSCollectionView, modifiers: NSEvent.ModifierFlags = []) throws {
        let path = IndexPath(item: index, section: 0)
        guard let window = gallery.window, let item = gallery.layoutAttributesForItem(at: path) else {
            throw BenchmarkFailure("Thumbnail \(index) had no layout")
        }
        let location = gallery.convert(NSPoint(x: item.frame.midX, y: item.frame.midY), to: nil)
        guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: modifiers,
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
            throw BenchmarkFailure("Could not construct a thumbnail click")
        }
        gallery.mouseDown(with: event)
    }

    private func requireSelection(_ strip: PhotoCollection, photos: [PhotoFile], indices: [Int]) throws {
        guard strip.selectedPhotos.map(\.url) == indices.map({ photos[$0].url }) else {
            throw BenchmarkFailure("Wrong thumbnail selection. Expected \(indices), got \(strip.selectedPhotos.map { $0.url.lastPathComponent })")
        }
    }

    private func movePointer(in window: NSWindow) throws {
        guard let moved = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 320, y: 220), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else {
            throw BenchmarkFailure("Could not construct pointer movement")
        }
        window.sendEvent(moved)
    }

    private func simulateFullScreen(_ entering: Bool, in viewer: ViewerWindowController, window: NSWindow) {
        // Exercise the window delegate without creating a Space or showing the window.
        if entering {
            viewer.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: window))
            viewer.windowDidEnterFullScreen(Notification(name: NSWindow.didEnterFullScreenNotification, object: window))
        } else {
            viewer.windowWillExitFullScreen(Notification(name: NSWindow.willExitFullScreenNotification, object: window))
            viewer.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))
        }
    }

    private func waitForControls(
        strip: PhotoCollection, canvas: PhotoCanvas, hidden: Bool, timeout: TimeInterval
    ) async throws -> [ControlsTransitionFrame] {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var samples: [ControlsTransitionFrame] = []
        while ProcessInfo.processInfo.systemUptime < deadline {
            let opacity = strip.alphaValue
            if hidden ? strip.isHidden : (!strip.isHidden && opacity == 1) { return samples }
            if 0 < opacity, opacity < 1, opacity != samples.last?.opacity, let rect = canvas.displayedImageRect {
                samples.append(.init(opacity: opacity, photoRect: canvas.convert(rect, to: nil)))
            }
            try await Task.sleep(for: .milliseconds(8))
        }
        throw BenchmarkFailure("The operation bars did not finish their transition")
    }

    private func verifyFitTransition(_ samples: [ControlsTransitionFrame], from start: CGFloat, to end: CGFloat) throws {
        let sizes = [start] + samples.map { $0.photoRect.height } + [end]
        let grows = end > start
        guard samples.count >= 3,
              zip(sizes, sizes.dropFirst()).allSatisfy({ grows ? $0 <= $1 : $0 >= $1 }),
              samples.allSatisfy({ min(start, end) < $0.photoRect.height && $0.photoRect.height < max(start, end) }) else {
            throw BenchmarkFailure("The photo did not resize through intermediate fitted sizes")
        }
    }

    private func verifyInterruptedFade(viewer: ViewerWindowController, strip: PhotoCollection, canvas: PhotoCanvas,
                                       window: NSWindow) async throws {
        simulateFullScreen(true, in: viewer, window: window)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.4
        while strip.alphaValue == 1, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(8))
        }
        let opacity = strip.alphaValue
        let rect = canvas.displayedImageRect
        guard 0 < opacity, opacity < 1 else { throw BenchmarkFailure("Missed the active fade") }
        simulateFullScreen(false, in: viewer, window: window)
        guard strip.alphaValue == opacity, canvas.displayedImageRect == rect else {
            throw BenchmarkFailure("Reversing the fade jumped to a different view")
        }
        _ = try await waitForControls(strip: strip, canvas: canvas, hidden: false, timeout: 0.6)
    }

    func inspectJPEG(_ url: URL, raw photo: PhotoFile) throws -> ExportedJPEG {
        guard let raw = CIRAWFilter(imageURL: photo.url), let image = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              props[kCGImagePropertyOrientation] as? Int ?? 1 == 1,
              let profile = props[kCGImagePropertyProfileName] as? String, profile.lowercased().contains("srgb") else {
            throw BenchmarkFailure("Could not read the full-size sRGB JPEG for \(photo.url.lastPathComponent)")
        }
        let size = raw.nativeSize
        let expected = raw.orientation.swapsAxes ? CGSize(width: size.height, height: size.width) : size
        guard CGSize(width: width, height: height) == expected else {
            throw BenchmarkFailure("The selected JPEG did not preserve the original dimensions")
        }
        return .init(name: url.lastPathComponent, width: width, height: height, profile: profile)
    }
}
