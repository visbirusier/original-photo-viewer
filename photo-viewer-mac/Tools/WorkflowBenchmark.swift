import AppKit
import Darwin
import ImageIO

struct WorkflowBenchmarkResult: Encodable {
    let comparedFiles: [String]
    let initialOriginalMilliseconds: Double
    let threePhotoSequenceMilliseconds: Double
    let unpreparedCandidate: Measurement
    let preparedCandidate: Measurement
    let waitedForPreparationMilliseconds: Int
    let browserDuringExport: Measurement
    let peakResidentBytes: Int
    let burstMembers: Int
    let pairedTrashFiles: [String]
    let keptJPEG: ExportedJPEG
    let retriedJPEG: String
}

extension BenchmarkDelegate {
    func runWorkflow(rawDirectory: URL, lutDirectory: URL, scratch: URL) async throws -> WorkflowBenchmarkResult {
        let raws = try PhotoLibrary.scan(rawDirectory, recursive: false, stop: { false }).filter(\.isRaw)
        let sony = raws.filter { $0.url.pathExtension.lowercased() == "arw" }
        let sample = Array((sony.count >= 3 ? sony : raws).prefix(3))
        try verifyWorkflow(sample.count == 3, "The workflow benchmark needs three camera RAWs")
        let directory = try workflowFolder("Continuous RAW", in: scratch)
        for photo in sample {
            try FileManager.default.copyItem(at: photo.url, to: directory.appendingPathComponent(photo.url.lastPathComponent))
        }
        let files = try PhotoLibrary.scan(directory, recursive: false, stop: { false })
        let cold = try await verifyContinuousComparison(files, folder: directory, luts: lutDirectory, pause: 0)
        let pause = 2_000
        let export = try workflowFolder("Concurrent JPEGs", in: scratch)
        let warm = try await verifyContinuousComparison(files, folder: directory, luts: lutDirectory, pause: pause, export: export)
        guard let duringExport = warm.browsing else { throw BenchmarkFailure("No concurrent browsing sample") }
        let organization = try await verifyOrganization(sample[0], luts: lutDirectory, scratch: scratch)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return WorkflowBenchmarkResult(comparedFiles: files.map(\.url.lastPathComponent), initialOriginalMilliseconds: cold.initial,
                                       threePhotoSequenceMilliseconds: cold.sequence,
                                       unpreparedCandidate: cold.candidate, preparedCandidate: warm.candidate,
                                       waitedForPreparationMilliseconds: pause, browserDuringExport: duringExport,
                                       peakResidentBytes: usage.ru_maxrss, burstMembers: organization.members,
                                       pairedTrashFiles: organization.trash, keptJPEG: organization.jpeg, retriedJPEG: organization.retried)
    }

    private func verifyContinuousComparison(
        _ files: [PhotoFile], folder: URL, luts: URL, pause: Int, export: URL? = nil
    ) async throws -> (initial: Double, sequence: Double, candidate: Measurement, browsing: Measurement?) {
        let store = PhotoCullingStore()
        let pipeline = ImagePipeline(cacheDirectory: nil, portraitDirectory: luts)
        let viewer = makeViewer(pipeline: pipeline, culling: store)
        defer { viewer.close() }
        guard let window = viewer.window, let root = window.contentView,
              let strip = root.subviews.compactMap({ $0 as? PhotoCollection }).first,
              let gallery = strip.documentView as? NSCollectionView else { throw BenchmarkFailure("Missing continuous comparison controls") }
        window.setContentSize(NSSize(width: 660, height: 460))
        _ = try await captureFrame(viewer, url: files[0].url, quality: .preview) { viewer.openFolder(folder, recursive: false) }
        viewer.filterPhotos(.pending)
        try clickThumbnail(0, in: gallery)
        try clickThumbnail(1, in: gallery, modifiers: .command)
        let pair = Array(files.prefix(2))
        _ = try await capturePair(viewer, files: pair, quality: .preview) { sendKey(8, "c", to: viewer) }
        guard let view = comparisonView(in: viewer) else { throw BenchmarkFailure("Missing comparison after checking two RAWs") }
        let started = ProcessInfo.processInfo.systemUptime
        let initial = try await capturePair(viewer, files: pair, quality: .original) { sendKey(18, "1", to: viewer) }
            .map(\.measurement.milliseconds).max()!
        let left = view.panes[0].canvas
        let right = view.panes[1].canvas
        let fixedBitmap = view.panes[0].original?.bitmap.id
        try dragPhoto(left, by: CGPoint(x: 50, y: 28))
        let leftCenter = left.center
        sendKey(35, "p", to: viewer)
        try verifyWorkflow(comparisonView(in: viewer) === view && view.panes[0].decision == .keep && strip.selectionCount == 2,
                           "Keep dismissed comparison in the pending filter")
        sendKey(124, "→", to: viewer)
        sendKey(7, "x", to: viewer)
        try verifyWorkflow(comparisonView(in: viewer) === view && view.panes[1].decision == .reject,
                           "Reject dismissed comparison in the pending filter")
        sendKey(6, "z", to: viewer, modifiers: .command)
        try verifyWorkflow(view.panes[1].decision == .pending && !store.canUndoDecision && left.center == leftCenter,
                           "Undo did not restore the decision and preserve the comparison viewport")
        sendKey(7, "x", to: viewer)

        sendKey(37, "l", to: viewer)
        try dragPhoto(right, by: CGPoint(x: 40, y: -32))
        try verifyWorkflow(!view.isPanLinked && left.center == leftCenter && right.center != leftCenter, "Unlinked drag moved both RAWs")
        let delta = CGPoint(x: right.center.x - left.center.x, y: right.center.y - left.center.y)
        sendKey(37, "l", to: viewer)
        try dragPhoto(left, by: CGPoint(x: -30, y: 10))
        try verifyWorkflow(view.isPanLinked && abs((right.center.x - left.center.x) - delta.x) < 0.000001 &&
                           abs((right.center.y - left.center.y) - delta.y) < 0.000001, "Relinking discarded the manual alignment")
        let alignedCenter = left.center
        let alignedCandidate = right.center
        sendKey(11, "b", to: viewer)
        sendKey(123, "←", to: viewer)
        let fullWidth = left.bounds.width
        try verifyWorkflow(view.isFullWindow && fullWidth > 600 && !view.panes[0].isHidden && view.panes[1].isHidden,
                           "Full-window A/B did not show only the reference at full canvas width")
        sendKey(124, "→", to: viewer)
        try verifyWorkflow(!view.panes[1].isHidden && view.panes[0].isHidden && right.bounds.width == fullWidth
                           && right.center == alignedCandidate && left.zoomScale == 1 && right.zoomScale == 1,
                           "A/B switch did not retain window geometry, position and native zoom")
        sendKey(11, "b", to: viewer)
        if pause > 0 { try await Task.sleep(for: .milliseconds(pause)) }

        let candidate = try await capturePair(viewer, files: [files[2]], quality: .original) {
            sendKey(124, "→", to: viewer, modifiers: .option)
        }.first!.measurement
        try verifyRawDetail(candidate, url: files[2].url)
        try verifyWorkflow(candidate.displayPixelRatio == 1 && view.panes[0].original?.bitmap.id == fixedBitmap
                           && left.center == alignedCenter && right.center == alignedCenter && viewer.currentPhoto == files[2]
                           && strip.selectedPhotos == [files[0], files[2]] && !viewer.photos.contains(files[1]),
                           "Candidate replacement changed the reference, missed the 100% crop or kept the rejected candidate selected")
        let expectedOrigin = pause == 0 ? ImageOrigin.decoded : .memory
        try verifyWorkflow(candidate.origin == expectedOrigin.rawValue, "Candidate used \(candidate.origin), expected \(expectedOrigin.rawValue)")
        sendKey(35, "p", to: viewer)
        let sequence = 1_000 * (ProcessInfo.processInfo.systemUptime - started)
        try verifyWorkflow(comparisonView(in: viewer) === view && files.map { store.decision(for: $0) } == [.keep, .reject, .keep],
                           "Could not classify the entire sequence without leaving comparison")
        let browsing: Measurement?
        if let export {
            let other = makeViewer(pipeline: pipeline, culling: store)
            defer { other.close() }
            _ = try await captureFrame(other, url: files[0].url, quality: .preview) { other.openFolder(folder, recursive: false) }
            var report: JPEGExportReport?
            let selection = JPEGExportSelection(files: files, adjustment: PortraitAdjustment(.astia100F, strength: 55))
            let job = viewer.startJPEGExport(to: export, selection: selection) { report = $0 }
            try verifyWorkflow(job != nil && store.isExporting, "Background export did not start")
            browsing = try await captureFrame(other, url: files[1].url, quality: .preview) {
                sendKey(124, "→", to: other)
            }.measurement
            try verifyWorkflow(store.isExporting && view.panes[1].original != nil && view.panes[0].original?.bitmap.id == fixedBitmap,
                               "Parallel folder browsing disrupted comparison or missed the active export")
            try await waitForWorkflow("background JPEG export") { report != nil }
            try verifyWorkflow(report?.written.count == files.count && report?.failures.isEmpty == true, "Background export missed RAWs")
        } else { browsing = nil }
        sendKey(15, "r", to: viewer)
        try verifyWorkflow(view.panes[0].photo == files[2] && view.panes[1].original?.bitmap.id == fixedBitmap,
                           "Pinning the candidate lost its reference or decoded it again")
        sendKey(53, "\u{1b}", to: viewer)
        try verifyWorkflow(comparisonView(in: viewer) == nil && viewer.photos.isEmpty && strip.selectedPhotos.isEmpty,
                           "Exiting comparison did not reapply the pending filter")
        print("Verified continuous 100% RAW review (\(candidate.origin), \(candidate.milliseconds) ms)")
        return (initial, sequence, candidate, browsing)
    }

    private func verifyOrganization(_ original: PhotoFile, luts: URL, scratch: URL) async throws -> (members: Int, trash: [String], jpeg: ExportedJPEG, retried: String) {
        let directory = try workflowFolder("Organized Photos", in: scratch)
        let output = try workflowFolder("Kept JPEGs", in: scratch)
        let trash = try workflowFolder("Simulated Pair Trash", in: scratch)
        let rawURL = directory.appendingPathComponent("Z-RAW.\(original.url.pathExtension)")
        try FileManager.default.copyItem(at: original.url, to: rawURL)
        let raw = try PhotoLibrary.scan(directory, recursive: false, stop: { false })[0]
        let pipeline = ImagePipeline(cacheDirectory: nil, portraitDirectory: luts)
        let companion = await withCheckedContinuation { continuation in
            _ = pipeline.jpegExporter.start([raw], adjustment: nil, in: directory) { continuation.resume(returning: $0) }
        }
        guard let jpegURL = companion.written.first, let stamp = try PhotoDecoder.readInformation(raw).capture.captureStamp,
              let camera = stamp.camera else { throw BenchmarkFailure("The sample needs capture time and camera EXIF to verify RAW+JPEG pairing") }
        let near = directory.appendingPathComponent("Y-Near.jpg")
        let later = directory.appendingPathComponent("A-Later.jpg")
        let sample = try PhotoDecoder.decode(raw, variant: .preview(960))
        try writeTimedJPEG(sample.image, to: near, time: stamp.time.addingTimeInterval(0.28), camera: camera)
        try writeTimedJPEG(sample.image, to: later, time: stamp.time.addingTimeInterval(40), camera: camera)
        let store = PhotoCullingStore { url in
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let viewer = makeViewer(pipeline: pipeline, culling: store)
        defer { viewer.close() }
        viewer.setPhotoOrder(.bursts)
        viewer.toggleRawJPEG(nil)
        _ = try await captureFrame(viewer, url: rawURL, quality: .preview) { viewer.openFolder(directory, recursive: false, preferred: rawURL) }
        try await waitForWorkflow("capture-time ordering and RAW+JPEG pairing") {
            viewer.photos.map(\.url) == [rawURL, near, later]
        }
        let expected = [rawURL, jpegURL]
        try verifyWorkflow(viewer.trashTargets(.current).map(\.url) == expected, "Collapsed exposure omitted or added physical trash files")
        guard let nearPhoto = viewer.photos.first(where: { $0.url == near }),
              let jpeg = try PhotoLibrary.scan(directory, recursive: false, stop: { false }).first(where: { $0.url == jpegURL }),
              let strip = viewer.window?.contentView?.subviews.compactMap({ $0 as? PhotoCollection }).first,
              let gallery = strip.documentView as? NSCollectionView else { throw BenchmarkFailure("Missing organized views") }
        viewer.toggleGrid(nil)
        viewer.window?.contentView?.layoutSubtreeIfNeeded()
        let label = gallery.item(at: IndexPath(item: 0, section: 0))?.view.subviews.compactMap { $0 as? NSTextField }
            .first(where: { $0.stringValue.contains("连拍 1/2") })
        try verifyWorkflow(label?.stringValue.contains("RAW+JPEG") == true, "Thumbnail did not expose both the burst and RAW+JPEG badge")
        sendKey(35, "p", to: viewer)
        try verifyWorkflow(store.decision(for: jpeg) == .keep, "Selecting the collapsed exposure did not mark the companion JPEG")
        sendKey(6, "z", to: viewer, modifiers: .command)
        try verifyWorkflow(store.decision(for: raw) == .pending && store.decision(for: jpeg) == .pending,
                           "Undo did not reverse both marks in the collapsed exposure")
        sendKey(35, "p", to: viewer)
        try store.setDecision(.keep, for: [nearPhoto])
        viewer.filterPhotos(.reject)
        let style = PortraitAdjustment(.astia100F, strength: 67)
        viewer.setPortraitAdjustment(style)
        guard let kept = viewer.keptJPEGExport(), kept.files.map(\.url) == [rawURL, near], kept.adjustment == style else {
            throw BenchmarkFailure("Keep export did not select the two kept exposures independent of the displayed filter")
        }
        let unavailable = scratch.appendingPathComponent("temporarily unavailable.jpg")
        try FileManager.default.moveItem(at: near, to: unavailable)
        let firstReport: JPEGExportReport = try await withCheckedThrowingContinuation { continuation in
            if viewer.startJPEGExport(to: output, selection: kept, completion: { continuation.resume(returning: $0) }) == nil {
                continuation.resume(throwing: BenchmarkFailure("Keep export did not start"))
            }
        }
        try verifyWorkflow(firstReport.written.count == 1 && firstReport.failures.map(\.file) == [near], "Partial JPEG failure was reported incorrectly")
        let fullJPEG = try inspectJPEG(firstReport.written[0], raw: raw)
        try FileManager.default.moveItem(at: unavailable, to: near)
        viewer.setPortraitAdjustment(PortraitAdjustment(.monoClassic, strength: 100))
        let retried: JPEGExportReport = try await withCheckedThrowingContinuation { continuation in
            if viewer.retryFailedJPEGExport(completion: { continuation.resume(returning: $0) }) == nil {
                continuation.resume(throwing: BenchmarkFailure("JPEG retry was unavailable"))
            }
        }
        guard retried.total == 1, retried.failures.isEmpty, let path = retried.written.first, path.lastPathComponent == near.lastPathComponent,
              let image = CGImageSourceCreateWithURL(path as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else {
            throw BenchmarkFailure("The retry exported more than the failed item or landed in a different folder")
        }
        let verification = try workflowFolder("JPEG Filter Reference", in: scratch)
        let expectedJPEG = await withCheckedContinuation { continuation in
            _ = pipeline.jpegExporter.start([nearPhoto], adjustment: style, in: verification) { continuation.resume(returning: $0) }
        }
        guard let referenceURL = expectedJPEG.written.first,
              let reference = CGImageSourceCreateWithURL(referenceURL as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else {
            throw BenchmarkFailure("Could not build the filter reference JPEG")
        }
        let colorError = try colorDifference(reference, image)
        try verifyWorkflow(colorError < 0.1, "Retry filter differed from the same JPEG export by \(colorError) RGB levels")
        viewer.filterPhotos(nil)
        viewer.showPhoto(rawURL)
        let move: PhotoFileMoveReport = try await withCheckedThrowingContinuation { continuation in
            if !viewer.startTrash(viewer.trashTargets(.current), completion: { continuation.resume(returning: $0) }) {
                continuation.resume(throwing: BenchmarkFailure("Pair trash simulation did not start"))
            }
        }
        try verifyWorkflow(move.moved == expected && move.failures.isEmpty && viewer.photos.map(\.url) == [near, later],
                           "Collapsed RAW+JPEG trash moved the wrong files")
        print("Verified burst badges, paired RAW+JPEG moves, undo, keep export and filtered JPEG retry")
        return (2, move.moved.map(\.lastPathComponent), fullJPEG, path.lastPathComponent)
    }

    private func writeTimedJPEG(_ image: CGImage, to url: URL, time: Date, camera: String) throws {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let subsecond = Int((time.timeIntervalSince1970 - floor(time.timeIntervalSince1970)) * 1_000)
        let exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: format.string(from: time),
                                     kCGImagePropertyExifSubsecTimeOriginal: String(format: "%03d", subsecond),
                                     kCGImagePropertyExifOffsetTimeOriginal: "+00:00"]
        let tiff: [CFString: Any] = [kCGImagePropertyTIFFModel: camera]
        guard let output = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw BenchmarkFailure("Could not create the capture-time test JPEG")
        }
        CGImageDestinationAddImage(output, image, [kCGImagePropertyExifDictionary: exif, kCGImagePropertyTIFFDictionary: tiff] as CFDictionary)
        try verifyWorkflow(CGImageDestinationFinalize(output), "Could not save the capture-time test JPEG")
    }

    private func workflowFolder(_ name: String, in scratch: URL) throws -> URL {
        let folder = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func waitForWorkflow(_ description: String, until matches: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while !matches(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(12)) }
        try verifyWorkflow(matches(), "Timed out waiting for \(description)")
    }

    private func verifyWorkflow(_ condition: Bool, _ message: String) throws {
        if !condition { throw BenchmarkFailure(message) }
    }
}
