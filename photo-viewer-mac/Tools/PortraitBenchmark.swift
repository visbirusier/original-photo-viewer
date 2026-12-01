import AppKit
import ImageIO

struct PortraitBenchmarkResult: Encodable {
    let samples: [PortraitSampleResult]
    let navigation: [PortraitNavigationResult]
    let exports: [PortraitExportResult]
}

struct PortraitNavigationResult: Encodable {
    let preset: String
    let strength: Int
    let rapidFirstPass: [Measurement]
    let repeatedFilteredSwitches: [Measurement]
}

struct PortraitSampleResult: Encodable {
    let file: String
    let bytes: Int
    let preset: String
    let strength: Int
    let firstPreviewMilliseconds: Double
    let filteredFit: Measurement
    let filteredOriginal: Measurement
    let fitToOriginalRGBMeanAbsoluteError: Double
}

struct PortraitExportResult: Encodable {
    let preset: String
    let strength: Int
    let folderPhotoCount: Int
    let files: [ExportedJPEG]
    let milliseconds: Double
    let originalToJPEGMeanAbsoluteError: Double
    let collisionPreserved: Bool
    let snapshotVerified: Bool
    let cancellationVerified: Bool
}

struct ExportedJPEG: Encodable {
    let name: String
    let width: Int
    let height: Int
    let profile: String
}

extension BenchmarkDelegate {
    func runPortraits(rawDirectory: URL, lutDirectory: URL, scratch: URL) async throws -> PortraitBenchmarkResult {
        let photos = try PhotoLibrary.scan(rawDirectory, recursive: false, stop: { false })
        guard photos.count >= 3, photos.allSatisfy(\.isRaw) else {
            throw BenchmarkFailure("The portrait benchmark needs at least three RAW files in a RAW-only folder")
        }
        let filmPresets: [PortraitPreset] = [.astia100F, .creamNegative, .classicChrome, .grPositive]
        var samples: [PortraitSampleResult] = []
        for (index, preset) in PortraitPreset.allCases.enumerated() {
            let inputs = filmPresets.contains(preset) ? photos : [photos[index % photos.count]]
            for photo in inputs {
                samples.append(try await measurePortrait(photo, adjustment: PortraitAdjustment(preset), lutDirectory: lutDirectory))
            }
        }
        try verifyEncodedStrength(lutDirectory: lutDirectory)
        try verifyFilterPanel()

        var navigation: [PortraitNavigationResult] = []
        var exports: [PortraitExportResult] = []
        for preset in filmPresets {
            let (switching, exported) = try await verifyFilmNavigationAndExport(
                photos: photos, preset: preset, lutDirectory: lutDirectory, scratch: scratch
            )
            navigation.append(switching)
            exports.append(exported)
        }
        return PortraitBenchmarkResult(samples: samples, navigation: navigation, exports: exports)
    }

    private func measurePortrait(_ photo: PhotoFile, adjustment: PortraitAdjustment, lutDirectory: URL) async throws -> PortraitSampleResult {
        let viewer = makeViewer(pipeline: ImagePipeline(cacheDirectory: nil, portraitDirectory: lutDirectory))
        defer { viewer.close() }
        var firstPreview: Double?
        viewer.setPortraitAdjustment(adjustment)
        let fit = try await captureFrame(viewer, url: photo.url, quality: .preview, verifyPixels: true, accept: { painted, time in
            if firstPreview == nil { firstPreview = time }
            return painted.frame.portrait == adjustment
        }) { viewer.openURL(photo.url) }
        let original = try await captureFrame(viewer, url: photo.url, quality: .original, verifyPixels: true,
                                              accept: { painted, _ in painted.frame.portrait == adjustment }) {
            sendKey(18, "1", to: viewer)
        }
        try verifyRawDetail(original.measurement, url: photo.url)
        guard let firstPreview, fit.measurement.source == "rawDevelopment", original.measurement.displayPixelRatio == 1 else {
            throw BenchmarkFailure("Unexpected RAW rendering source or detail pixel ratio")
        }
        let delta = try colorDifference(fit.frame.frame.loaded.bitmap.image, original.frame.frame.loaded.bitmap.image)
        guard delta < 4 else {
            throw BenchmarkFailure("Fit/detail RGB error \(delta) for \(adjustment.title) on \(photo.url.lastPathComponent)")
        }
        print("Verified \(adjustment.title) RAW fit and native pixels for \(photo.url.lastPathComponent)")
        fflush(stdout)
        return PortraitSampleResult(file: photo.url.lastPathComponent, bytes: photo.size, preset: adjustment.preset.rawValue,
                                    strength: adjustment.strength, firstPreviewMilliseconds: firstPreview,
                                    filteredFit: fit.measurement, filteredOriginal: original.measurement,
                                    fitToOriginalRGBMeanAbsoluteError: delta)
    }

    private func verifyFilmNavigationAndExport(
        photos: [PhotoFile], preset: PortraitPreset, lutDirectory: URL, scratch: URL
    ) async throws -> (PortraitNavigationResult, PortraitExportResult) {
        let adjustment = PortraitAdjustment(preset)
        let rapid = try await measureFirstPass(photos: photos, adjustment: adjustment, lutDirectory: lutDirectory)
        let viewer = makeViewer(pipeline: ImagePipeline(cacheDirectory: nil, portraitDirectory: lutDirectory))
        defer { viewer.close() }
        viewer.setPortraitAdjustment(adjustment)
        for (index, photo) in photos.enumerated() {
            _ = try await captureFrame(viewer, url: photo.url, quality: .preview, source: .rawDevelopment,
                                       accept: { painted, _ in painted.frame.portrait == adjustment }) {
                if index == 0 { viewer.openURL(photo.url) } else { sendKey(124, "→", to: viewer) }
            }
        }

        var switches: [Measurement] = []
        var index = photos.count - 1
        var direction = -1
        for _ in 0..<120 {
            if index == 0 { direction = 1 }
            if index == photos.count - 1 { direction = -1 }
            index += direction
            let switchFrame = try await captureFrame(viewer, url: photos[index].url, quality: .preview, source: .rawDevelopment,
                                                     accept: { painted, _ in painted.frame.portrait == adjustment }) {
                sendKey(direction < 0 ? 123 : 124, direction < 0 ? "←" : "→", to: viewer)
            }
            switches.append(switchFrame.measurement)
        }
        let exportAdjustment = PortraitAdjustment(preset, strength: 67)
        try await verifyPresetChanges(viewer, url: photos[index].url, adjustment: exportAdjustment)
        let exported = try await verifyExport(viewer, photos: photos, index: index, adjustment: exportAdjustment,
                                              directory: scratch.appendingPathComponent(preset.rawValue))
        print("Verified \(preset.title) navigation and selected export")
        let navigation = PortraitNavigationResult(preset: preset.rawValue, strength: adjustment.strength,
                                                  rapidFirstPass: rapid, repeatedFilteredSwitches: switches)
        return (navigation, exported)
    }

    private func measureFirstPass(photos: [PhotoFile], adjustment: PortraitAdjustment, lutDirectory: URL) async throws -> [Measurement] {
        let viewer = makeViewer(pipeline: ImagePipeline(cacheDirectory: nil, portraitDirectory: lutDirectory))
        defer { viewer.close() }
        viewer.setPortraitAdjustment(adjustment)
        var measurements: [Measurement] = []
        for (index, photo) in photos.enumerated() {
            let first = try await captureFrame(viewer, url: photo.url, quality: .preview) {
                if index == 0 { viewer.openURL(photo.url) } else { sendKey(124, "→", to: viewer) }
            }
            measurements.append(first.measurement)
        }
        return measurements
    }

    private func verifyPresetChanges(_ viewer: ViewerWindowController, url: URL, adjustment: PortraitAdjustment) async throws {
        let detail = try await captureFrame(viewer, url: url, quality: .original) { sendKey(18, "1", to: viewer) }
        let zero = PortraitAdjustment(adjustment.preset, strength: 0)
        let withoutFilter = try await captureFrame(viewer, url: url, quality: .original) { viewer.setPortraitAdjustment(nil) }
        let zeroFrame = try await captureFrame(viewer, url: url, quality: .original, accept: { painted, _ in painted.frame.portrait == zero }) {
            viewer.setPortraitAdjustment(zero)
        }
        guard zeroFrame.frame.frame.loaded.bitmap.id == withoutFilter.frame.frame.loaded.bitmap.id, detail.measurement.displayPixelRatio == 1 else {
            throw BenchmarkFailure("Zero strength changed source pixels")
        }
        let mono = PortraitAdjustment(.monoClassic)
        let monoFrame = try await captureFrame(viewer, url: url, quality: .original, accept: { painted, _ in painted.frame.portrait == mono }) {
            viewer.setPortraitAdjustment(PortraitAdjustment(.portra160, strength: 25))
            viewer.setPortraitAdjustment(PortraitAdjustment(.pro400H, strength: 95))
            viewer.setPortraitAdjustment(mono)
        }
        let pixels = try rgbPixels(monoFrame.frame.frame.loaded.bitmap.image)
        for offset in stride(from: 0, to: pixels.count, by: 3) {
            let red = Int(pixels[offset])
            let green = Int(pixels[offset + 1])
            let blue = Int(pixels[offset + 2])
            guard abs(red - green) <= 1, abs(red - blue) <= 1 else {
                throw BenchmarkFailure("Mono Classic at full strength was not neutral")
            }
        }
        _ = try await captureFrame(viewer, url: url, quality: .original, accept: { painted, _ in painted.frame.portrait == adjustment }) {
            viewer.setPortraitAdjustment(adjustment)
        }
    }

    private func verifyExport(
        _ viewer: ViewerWindowController, photos: [PhotoFile], index: Int,
        adjustment: PortraitAdjustment, directory: URL
    ) async throws -> PortraitExportResult {
        let anchor = photos[index]
        _ = try await captureFrame(viewer, url: anchor.url, quality: .preview) { sendKey(29, "0", to: viewer) }
        let expected = try await captureFrame(viewer, url: anchor.url, quality: .original, accept: { painted, _ in painted.frame.portrait == adjustment }) {
            sendKey(18, "1", to: viewer)
        }
        guard let strip = viewer.window?.contentView?.subviews.compactMap({ $0 as? PhotoCollection }).first,
              let gallery = strip.documentView as? NSCollectionView else {
            throw BenchmarkFailure("The thumbnail view is unavailable")
        }
        let indices = [index, index == 0 ? photos.count - 1 : 0].sorted()
        let selected = indices.map { photos[$0] }
        gallery.selectionIndexPaths = Set(indices.map { IndexPath(item: $0, section: 0) })
        guard let selection = viewer.selectedJPEGExport(), selection.files.map(\.url) == selected.map(\.url),
              selection.adjustment == adjustment else {
            throw BenchmarkFailure("The export request did not capture the selected photos and current filter")
        }
        gallery.selectionIndexPaths = []
        viewer.setPortraitAdjustment(PortraitAdjustment(.monoClassic))
        guard viewer.selectedJPEGExport() == nil else { throw BenchmarkFailure("Export was available without a selection") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let firstName = selected[0].url.deletingPathExtension().lastPathComponent
        let existing = directory.appendingPathComponent(firstName).appendingPathExtension("jpg")
        let marker = Data("Keep this existing file".utf8)
        try marker.write(to: existing)
        let start = DispatchTime.now().uptimeNanoseconds
        let report: JPEGExportReport = try await withCheckedThrowingContinuation { continuation in
            guard viewer.startJPEGExport(to: directory, selection: selection, completion: { continuation.resume(returning: $0) }) != nil else {
                continuation.resume(throwing: BenchmarkFailure("The viewer did not start a JPEG export"))
                return
            }
        }
        let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard report.failures.isEmpty, !report.cancelled, report.total == selected.count, report.written.count == selected.count,
              Set(entries) == Set(report.written.map(\.lastPathComponent) + [existing.lastPathComponent]) else {
            throw BenchmarkFailure("Export failed: \(report.failures.map(\.message))")
        }
        guard try Data(contentsOf: existing) == marker, report.written[0].lastPathComponent == "\(firstName)-2.jpg" else {
            throw BenchmarkFailure("JPEG export replaced an existing file")
        }
        let files = try zip(report.written, selected).map { try inspectJPEG($0.0, raw: $0.1) }
        guard let anchorIndex = indices.firstIndex(of: index),
              let source = CGImageSourceCreateWithURL(report.written[anchorIndex] as CFURL, nil),
              let jpeg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1024
              ] as CFDictionary) else { throw BenchmarkFailure("Could not read the exported JPEG") }
        let jpegError = try colorDifference(expected.frame.frame.loaded.bitmap.image, jpeg)
        guard jpegError <= 3 else { throw BenchmarkFailure("Exported JPEG RGB error \(jpegError)") }
        let cancellationDirectory = directory.appendingPathComponent("Cancelled")
        try FileManager.default.createDirectory(at: cancellationDirectory, withIntermediateDirectories: false)
        gallery.selectionIndexPaths = [IndexPath(item: index, section: 0)]
        guard let singleSelection = viewer.selectedJPEGExport() else { throw BenchmarkFailure("Single selection was unavailable") }
        let cancelled: JPEGExportReport = try await withCheckedThrowingContinuation { continuation in
            guard let job = viewer.startJPEGExport(to: cancellationDirectory, selection: singleSelection, completion: {
                continuation.resume(returning: $0)
            }) else {
                continuation.resume(throwing: BenchmarkFailure("The viewer did not start a single-photo export"))
                return
            }
            job.cancel()
        }
        guard cancelled.cancelled, cancelled.total == 1, cancelled.written.isEmpty,
              try FileManager.default.contentsOfDirectory(atPath: cancellationDirectory.path).isEmpty else {
            throw BenchmarkFailure("Cancelling the export left an output file")
        }
        return .init(preset: adjustment.preset.rawValue, strength: adjustment.strength, folderPhotoCount: photos.count,
                     files: files, milliseconds: milliseconds, originalToJPEGMeanAbsoluteError: jpegError,
                     collisionPreserved: true, snapshotVerified: true, cancellationVerified: true)
    }

    private func verifyFilterPanel() throws {
        let panel = PortraitFilterPanel()
        panel.update(nil, canExport: false)
        guard let stack = panel.view.subviews.first as? NSStackView,
              stack.arrangedSubviews.count == 4,
              let picker = stack.arrangedSubviews.first as? NSPopUpButton,
              let row = stack.arrangedSubviews[1] as? NSStackView,
              row.arrangedSubviews.count >= 2,
              let slider = row.arrangedSubviews[1] as? NSSlider,
              let export = stack.arrangedSubviews.last as? NSButton,
              picker.numberOfItems == PortraitPreset.allCases.count + 1,
              slider.minValue == 0, slider.maxValue == 100, !slider.isEnabled, !export.isEnabled,
              export.title == "导出所选 JPEG…" else { throw BenchmarkFailure("The portrait panel did not offer the expected controls") }
        var selected: PortraitAdjustment?
        panel.onChange = { selected = $0 }
        for (index, preset) in PortraitPreset.allCases.enumerated() {
            picker.selectItem(at: index + 1)
            picker.sendAction(picker.action, to: picker.target)
            guard selected == PortraitAdjustment(preset) else { throw BenchmarkFailure("Wrong default for \(preset.title)") }
            panel.update(selected, canExport: true)
            slider.integerValue = 73
            slider.sendAction(slider.action, to: slider.target)
            guard selected == PortraitAdjustment(preset, strength: 73), slider.isContinuous, export.isEnabled else {
                throw BenchmarkFailure("The portrait slider did not send its current value")
            }
        }
        picker.selectItem(at: 0)
        picker.sendAction(picker.action, to: picker.target)
        guard selected == nil else { throw BenchmarkFailure("The original option did not clear the portrait filter") }
    }

    private func verifyEncodedStrength(lutDirectory: URL) throws {
        let renderer = PortraitRenderer(directory: lutDirectory)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw BenchmarkFailure("Could not create an sRGB test pixel")
        }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let black = context.makeImage() else { throw BenchmarkFailure("Could not read the sRGB test pixel") }
        let bitmap = PhotoBitmap(black, orientation: .up, metadata: PhotoMetadata(properties: [:], orientation: .up))
        for (strength, expected) in [(50, [13, 13, 12]), (100, [27, 25, 23])] {
            let graded = try renderer.apply(PortraitAdjustment(.softVeil, strength: strength), to: bitmap)
            let actual = try rgbPixels(graded.image, side: 1).map(Int.init)
            guard zip(actual, expected).allSatisfy({ abs($0.0 - $0.1) <= 1 }) else {
                throw BenchmarkFailure("Soft Veil \(strength)% expected sRGB \(expected), rendered \(actual)")
            }
        }
    }

    func colorDifference(_ first: CGImage, _ second: CGImage) throws -> Double {
        let a = try rgbPixels(first)
        let b = try rgbPixels(second)
        return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
    }

    private func rgbPixels(_ image: CGImage, side: Int = 192) throws -> [UInt8] {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let surface = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let bytes = surface.data?.assumingMemoryBound(to: UInt8.self) else {
            throw BenchmarkFailure("Could not compare photos in sRGB")
        }
        surface.interpolationQuality = .high
        surface.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return (0..<(side * side * 4)).compactMap { $0 % 4 == 3 ? nil : bytes[$0] }
    }
}
