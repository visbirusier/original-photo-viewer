import AppKit
import CoreImage
import Darwin

private struct Fixture: Decodable {
    let format: String
    let path: String
}

private struct BenchmarkInput: Decodable {
    let samples: [Fixture]
    let switchingFolders: [SwitchingFixture]
    let burstFolder: String?
    let cacheDirectory: String
    let largeFolder: String?
}

private struct SwitchingFixture: Decodable {
    let name: String
    let path: String
    let firstPassPauseMilliseconds: Int
}

struct Measurement: Codable {
    let milliseconds: Double
    let origin: String
    let source: String
    let pixelsWide: Int
    let pixelsHigh: Int
    let backingScale: Double
    let displayPixelRatio: Double
}

private struct SampleResult: Encodable {
    let format: String
    let file: String
    let bytes: Int
    let preview: [Measurement]
    let original: [Measurement]
}

private struct BenchmarkResult: Encodable {
    let samples: [SampleResult]
    let missingComposite: [CompositeResult]
    let switching: [SwitchingResult]
    let burst: BurstResult?
    let largeFolder: LargeFolderResult?
    let peakResidentBytes: Int
}

private struct SwitchingResult: Encodable {
    let name: String
    let files: Int
    let firstPassPauseMilliseconds: Int
    let firstPassSwitches: [Measurement]
    let repeatedSwitches: [Measurement]
    let repeatOpen: Measurement
}

private struct BurstResult: Encodable {
    let keyEvents: Int
    let finalFrame: Measurement
}

private struct CompositeResult: Encodable {
    let format: String
    let bytes: Int
    let noticeMilliseconds: Double
}

private struct LargeFolderResult: Encodable {
    let files: Int
    let firstPreview: Measurement
    let visibleThumbnails: Int
    let thumbnailsReadyMilliseconds: Double
}

struct BenchmarkFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class PinchEvent: NSEvent {
    private let point: CGPoint
    private let delta: CGFloat
    private let gesturePhase: NSEvent.Phase

    init(at point: CGPoint, factor: CGFloat, phase: NSEvent.Phase = .changed) {
        self.point = point
        delta = factor - 1
        gesturePhase = phase
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    override var type: NSEvent.EventType { .magnify }
    override var locationInWindow: NSPoint { point }
    override var magnification: CGFloat { delta }
    override var phase: NSEvent.Phase { gesturePhase }
}

@main
private enum BenchmarkApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = BenchmarkDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class BenchmarkDelegate: NSObject, NSApplicationDelegate {
    private var becameActive = false

    func applicationDidBecomeActive(_ notification: Notification) {
        becameActive = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                let arguments = CommandLine.arguments
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data: Data
                if arguments.count == 6, ["--portraits", "--browsing", "--culling", "--compare", "--workflow"].contains(arguments[1]) {
                    let raws = URL(fileURLWithPath: arguments[2])
                    let luts = URL(fileURLWithPath: arguments[3])
                    let scratch = URL(fileURLWithPath: arguments[4])
                    switch arguments[1] {
                    case "--workflow":
                        data = try encoder.encode(await runWorkflow(rawDirectory: raws, lutDirectory: luts, scratch: scratch))
                    case "--compare":
                        data = try encoder.encode(await runComparison(rawDirectory: raws, lutDirectory: luts))
                    case "--culling":
                        data = try encoder.encode(await runCulling(rawDirectory: raws, lutDirectory: luts, scratch: scratch))
                    case "--browsing":
                        data = try encoder.encode(await runBrowsing(rawDirectory: raws, lutDirectory: luts, scratch: scratch))
                    default:
                        data = try encoder.encode(await runPortraits(rawDirectory: raws, lutDirectory: luts, scratch: scratch))
                    }
                } else {
                    guard arguments.count == 3 else { throw BenchmarkFailure("Usage: benchmark input.json output.json") }
                    let input = try JSONDecoder().decode(BenchmarkInput.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
                    data = try encoder.encode(await run(input))
                }
                guard !becameActive, !NSApp.isActive, NSApp.windows.allSatisfy({ !$0.isVisible }) else {
                    throw BenchmarkFailure("The benchmark must stay in the background")
                }
                try data.write(to: URL(fileURLWithPath: arguments.last!), options: .atomic)
                print("Verified offscreen rendering without taking application focus")
                exit(0)
            } catch {
                fputs("Benchmark failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
    }

    private func run(_ input: BenchmarkInput) async throws -> BenchmarkResult {
        let cache = URL(fileURLWithPath: input.cacheDirectory, isDirectory: true)
        var samples: [SampleResult] = []
        var missingComposite: [CompositeResult] = []
        for fixture in input.samples {
            let url = URL(fileURLWithPath: fixture.path)
            let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let isRaw = PhotoFile.rawExtensions.contains(url.pathExtension.lowercased())
            if ["PSD", "PSB"].contains(fixture.format), PhotoshopComposite.isSaved(in: url, size: bytes) == false {
                let viewer = makeViewer()
                defer { viewer.close() }
                let elapsed = try await measureMissingComposite(viewer, url: url)
                missingComposite.append(CompositeResult(format: fixture.format, bytes: bytes, noticeMilliseconds: elapsed))
                print("Verified missing Photoshop composite for \(fixture.format) (\(bytes) bytes)")
                continue
            }
            var previews: [Measurement] = []
            var originals: [Measurement] = []
            for pass in 0..<3 {
                let viewer = makeViewer()
                defer { viewer.close() }
                let preview = try await measure(viewer, url: url, quality: .preview, verifyPixels: true) { viewer.openURL(url) }
                let original = try await measure(viewer, url: url, quality: .original, verifyPixels: true) { sendKey(18, "1", to: viewer) }
                if pass == 0 {
                    if isRaw { try verifyRawDetail(original, url: url) }
                    if fixture.format == "TIFF" || isRaw { try verifyPan(in: viewer) }
                }
                let fit = try await measure(viewer, url: url, quality: .preview) { sendKey(29, "0", to: viewer) }
                let restoredFit = isRaw ? fit.source == original.source : fit.origin == preview.origin
                guard preview.origin == "decoded", original.displayPixelRatio == 1, restoredFit else {
                    throw BenchmarkFailure("Unexpected first open or pixel mapping for \(fixture.format)")
                }
                if fixture.format == "HEIC", pass == 0 { try await verifyPinch(in: viewer, url: url) }
                previews.append(preview)
                originals.append(original)
            }
            samples.append(SampleResult(format: fixture.format, file: url.lastPathComponent, bytes: bytes, preview: previews, original: originals))
            print("Measured \(fixture.format) \(url.lastPathComponent) (\(bytes) bytes)")
            fflush(stdout)
        }

        if let fixture = input.samples.first(where: { PhotoFile.rawExtensions.contains(URL(fileURLWithPath: $0.path).pathExtension.lowercased()) }) {
            let raw = URL(fileURLWithPath: fixture.path)
            try await verifySettledRawPreview(url: raw)
            try await verifyRawPinch(url: raw)
            if let heic = input.samples.first(where: { $0.format == "HEIC" }) {
                try await verifyWindowIsolation(closing: URL(fileURLWithPath: heic.path), remaining: raw)
            }
        }
        var switching: [SwitchingResult] = []
        for (index, fixture) in input.switchingFolders.enumerated() {
            switching.append(try await measureSwitching(fixture, cache: cache.appendingPathComponent(String(index))))
        }
        var burst: BurstResult?
        if let folder = input.burstFolder { burst = try await measureBurst(URL(fileURLWithPath: folder, isDirectory: true)) }
        var largeFolder: LargeFolderResult?
        if let folder = input.largeFolder { largeFolder = try await measureLargeFolder(URL(fileURLWithPath: folder, isDirectory: true)) }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return BenchmarkResult(
            samples: samples, missingComposite: missingComposite, switching: switching, burst: burst,
            largeFolder: largeFolder, peakResidentBytes: usage.ru_maxrss
        )
    }

    private func measureSwitching(_ fixture: SwitchingFixture, cache: URL) async throws -> SwitchingResult {
        let switchingFolder = URL(fileURLWithPath: fixture.path, isDirectory: true)
        let files = try PhotoLibrary.scan(switchingFolder, recursive: true, stop: { false })
        guard files.count > 1, let first = files.first?.url else { throw BenchmarkFailure("Switching folder needs two or more photos") }
        let browser = makeViewer(cache: cache)
        defer { browser.close() }
        _ = try await measure(browser, url: first, quality: .preview) { browser.openFolder(switchingFolder, recursive: true) }
        var firstPass: [Measurement] = []
        for index in 1..<files.count {
            if fixture.firstPassPauseMilliseconds > 0 {
                try await Task.sleep(for: .milliseconds(fixture.firstPassPauseMilliseconds))
            }
            let sample = try await measure(browser, url: files[index].url, quality: .preview) {
                sendKey(124, "\u{F703}", to: browser)
            }
            firstPass.append(sample)
        }
        var repeated: [Measurement] = []
        var index = files.count - 1
        var direction = -1
        for _ in 0..<200 {
            index += direction
            let sample = try await measure(browser, url: files[index].url, quality: .preview) {
                sendKey(direction == 1 ? 124 : 123, direction == 1 ? "\u{F703}" : "\u{F702}", to: browser)
            }
            repeated.append(sample)
            if index == 0 || index == files.count - 1 { direction *= -1 }
        }
        try await Task.sleep(for: .milliseconds(600))
        print("Measured \(firstPass.count + repeated.count) switching events across \(files.count) \(fixture.name) photos")
        fflush(stdout)

        let reopened = makeViewer(cache: cache)
        defer { reopened.close() }
        let repeatOpen = try await measure(reopened, url: first, quality: .preview) {
            reopened.openFolder(switchingFolder, recursive: true)
        }
        guard repeatOpen.origin == "disk" else { throw BenchmarkFailure("Re-open did not hit the disk preview cache") }
        return SwitchingResult(
            name: fixture.name, files: files.count, firstPassPauseMilliseconds: fixture.firstPassPauseMilliseconds,
            firstPassSwitches: firstPass, repeatedSwitches: repeated, repeatOpen: repeatOpen
        )
    }

    private func measureBurst(_ burstFolder: URL) async throws -> BurstResult {
        let burstFiles = try PhotoLibrary.scan(burstFolder, recursive: true, stop: { false })
        let count = min(18, burstFiles.count - 1)
        guard count > 0 else { throw BenchmarkFailure("Burst folder needs two or more photos") }
        let burst = makeViewer()
        defer { burst.close() }
        _ = try await measure(burst, url: burstFiles[0].url, quality: .preview) {
            burst.openFolder(burstFolder, recursive: true)
        }
        let final = try await measure(burst, url: burstFiles[count].url, quality: .preview) {
            for _ in 0..<count { sendKey(124, "\u{F703}", to: burst) }
        }
        return BurstResult(keyEvents: count, finalFrame: final)
    }

    private func measureLargeFolder(_ url: URL) async throws -> LargeFolderResult {
        let files = try PhotoLibrary.scan(url, recursive: false, stop: { false })
        guard files.count == 1000, let first = files.first?.url else { throw BenchmarkFailure("Expected a 1,000-photo fixture") }
        let viewer = makeViewer()
        defer { viewer.close() }
        let start = DispatchTime.now().uptimeNanoseconds
        let preview = try await measure(viewer, url: first, quality: .preview) {
            viewer.openFolder(url, recursive: false)
        }
        let deadline = start + 12_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let visible = viewer.visibleThumbnails
            if visible.total > 0, visible.ready == visible.total {
                return LargeFolderResult(
                    files: files.count, firstPreview: preview, visibleThumbnails: visible.total,
                    thumbnailsReadyMilliseconds: Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                )
            }
            try await Task.sleep(for: .milliseconds(12))
        }
        throw BenchmarkFailure("Timed out waiting for visible thumbnails")
    }

    private func makeViewer(cache: URL? = nil) -> ViewerWindowController {
        makeViewer(pipeline: ImagePipeline(cacheDirectory: cache))
    }

    func makeViewer(pipeline: ImagePipeline, culling: PhotoCullingStore = PhotoCullingStore()) -> ViewerWindowController {
        let viewer = ViewerWindowController(pipeline: pipeline, culling: culling)
        var surface: NSBitmapImageRep?
        viewer.window?.contentView?.layoutSubtreeIfNeeded()
        viewer.onFrameReady = { [weak viewer] canvas in
            viewer?.window?.contentView?.layoutSubtreeIfNeeded()
            if surface?.size != canvas.bounds.size {
                surface = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)
            }
            if let surface { canvas.cacheDisplay(in: canvas.bounds, to: surface) }
        }
        return viewer
    }

    func sendKey(_ code: UInt16, _ text: String, to viewer: ViewerWindowController, modifiers: NSEvent.ModifierFlags = []) {
        guard let window = viewer.window, let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
        ) else { return }
        window.sendEvent(event)
    }

    func verifyRawDetail(_ rendered: Measurement, url: URL) throws {
        guard let raw = CIRAWFilter(imageURL: url), rendered.source == PhotoBitmap.Source.rawDevelopment.rawValue else {
            throw BenchmarkFailure("No developed RAW pixels for \(url.lastPathComponent)")
        }
        let size = raw.nativeSize
        let oriented = raw.orientation.swapsAxes ? CGSize(width: size.height, height: size.width) : size
        guard CGSize(width: rendered.pixelsWide, height: rendered.pixelsHigh) == oriented else {
            throw BenchmarkFailure("RAW dimensions \(rendered.pixelsWide)×\(rendered.pixelsHigh), expected \(oriented) for \(url.lastPathComponent)")
        }
    }

    private func verifyPinch(in viewer: ViewerWindowController, url: URL) async throws {
        guard let canvas = viewer.window?.contentView?.subviews.compactMap({ $0 as? PhotoCanvas }).first,
              let fitted = canvas.displayedImageRect, canvas.zoomScale == nil,
              let originalHeight = canvas.frameImage?.loaded.bitmap.metadata.height, originalHeight > 0, fitted.height > 0 else {
            throw BenchmarkFailure("Could not find the fitted photo canvas")
        }
        let fittedScale = fitted.height * canvas.backingScale / CGFloat(originalHeight)
        let anchor = CGPoint(x: fitted.midX + fitted.width * 0.06, y: fitted.midY + fitted.height * 0.06)
        let pointInWindow = canvas.convert(anchor, to: nil)
        func verifyAnchor() throws {
            guard let rect = canvas.displayedImageRect,
                  abs((anchor.x - rect.minX) / rect.width - 0.56) < 0.002,
                  abs((anchor.y - rect.minY) / rect.height - 0.56) < 0.002 else {
                throw BenchmarkFailure("Trackpad zoom moved the pixel under the pointer")
            }
        }

        canvas.magnify(with: PinchEvent(at: pointInWindow, factor: 2, phase: .cancelled))
        guard canvas.zoomScale == nil else { throw BenchmarkFailure("A cancelled pinch changed the viewport") }
        let enlarged = try await measure(viewer, url: url, quality: .original) {
            canvas.magnify(with: PinchEvent(at: pointInWindow, factor: 8 / fittedScale))
        }
        guard canvas.zoomScale == 4, enlarged.origin == "memory", enlarged.displayPixelRatio == 4 else {
            throw BenchmarkFailure("Pinch at fit \(fittedScale) showed \(enlarged.displayPixelRatio)× from \(enlarged.origin), expected 4× from memory")
        }
        try verifyAnchor()
        canvas.magnify(with: PinchEvent(at: pointInWindow, factor: 0.5))
        guard canvas.zoomScale == 2 else { throw BenchmarkFailure("The next pinch did not update the zoom scale") }
        try verifyAnchor()
        _ = try await measure(viewer, url: url, quality: .preview) {
            canvas.magnify(with: PinchEvent(at: pointInWindow, factor: 0.01))
        }
        guard canvas.zoomScale == nil, canvas.displayedImageRect == fitted else {
            throw BenchmarkFailure("Pinching in did not return to the fitted viewport")
        }
        print("Verified anchored AppKit pinch, original reuse, and return to fit")
    }

    private func verifyRawPinch(url: URL) async throws {
        let viewer = makeViewer()
        defer { viewer.close() }
        _ = try await measure(viewer, url: url, quality: .preview) { viewer.openURL(url) }
        guard let canvas = viewer.window?.contentView?.subviews.compactMap({ $0 as? PhotoCanvas }).first,
              let fitted = canvas.displayedImageRect else { throw BenchmarkFailure("Could not find the RAW canvas") }
        let point = canvas.convert(CGPoint(x: fitted.midX, y: fitted.midY), to: nil)
        let developed = try await measure(viewer, url: url, quality: .original) {
            canvas.magnify(with: PinchEvent(at: point, factor: 3))
        }
        try verifyRawDetail(developed, url: url)
        guard let scale = canvas.zoomScale, developed.origin == "decoded", abs(developed.displayPixelRatio - scale) < 0.00001 else {
            throw BenchmarkFailure("Decoding the RAW altered the requested pinch magnification")
        }
        print("Verified AppKit pinch develops RAW at the requested magnification")
    }

    private func verifySettledRawPreview(url: URL) async throws {
        let viewer = makeViewer()
        defer { viewer.close() }
        let fit = try await measure(viewer, url: url, quality: .preview, source: .rawDevelopment, verifyPixels: true) {
            viewer.openURL(url)
        }
        let detail = try await measure(viewer, url: url, quality: .original, source: .rawDevelopment) { sendKey(18, "1", to: viewer) }
        try verifyRawDetail(detail, url: url)
        guard max(fit.pixelsWide, fit.pixelsHigh) <= 2561, detail.displayPixelRatio == 1 else {
            throw BenchmarkFailure("RAW fit preview and detail used unexpected pixel dimensions")
        }
        print("Verified developed RAW fit preview and 1:1 original detail")
    }

    private func verifyWindowIsolation(closing heic: URL, remaining raw: URL) async throws {
        let pipeline = ImagePipeline(cacheDirectory: nil)
        let closing = makeViewer(pipeline: pipeline)
        var didClose = false
        closing.onClose = { _ in didClose = true }
        defer { if !didClose { closing.close() } }
        _ = try await measure(closing, url: heic, quality: .preview) { closing.openURL(heic) }

        let remaining = makeViewer(pipeline: pipeline)
        defer { remaining.close() }
        _ = try await measure(remaining, url: raw, quality: .preview) { remaining.openURL(raw) }
        let detail = try await measure(remaining, url: raw, quality: .original, verifyPixels: true) {
            sendKey(18, "1", to: remaining)
            closing.close()
        }
        try verifyRawDetail(detail, url: raw)
        guard didClose, detail.displayPixelRatio == 1 else {
            throw BenchmarkFailure("Closing a window affected the other window's 100% detail")
        }
        print("Verified one window can close while another develops full-resolution RAW")
    }

    private func verifyPan(in viewer: ViewerWindowController) throws {
        guard let window = viewer.window,
              let canvas = window.contentView?.subviews.compactMap({ $0 as? PhotoCanvas }).first else {
            throw BenchmarkFailure("Could not find the photo canvas")
        }
        let center = canvas.visibleCenter
        let point = canvas.convert(CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY), to: nil)
        let end = CGPoint(x: point.x + 80, y: point.y - 64)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )
        }
        guard let down = event(.leftMouseDown, point), let drag = event(.leftMouseDragged, end),
              let up = event(.leftMouseUp, end) else { throw BenchmarkFailure("Could not construct a drag event") }
        canvas.mouseDown(with: down)
        canvas.mouseDragged(with: drag)
        canvas.mouseUp(with: up)
        guard canvas.visibleCenter.x < center.x, canvas.visibleCenter.y < center.y else {
            throw BenchmarkFailure("Dragging did not move the 100% viewport")
        }
    }

    private func measure(
        _ viewer: ViewerWindowController, url: URL, quality: FrameQuality, source: PhotoBitmap.Source? = nil,
        verifyPixels: Bool = false, action: () -> Void
    ) async throws -> Measurement {
        try await captureFrame(viewer, url: url, quality: quality, source: source, verifyPixels: verifyPixels, action: action).measurement
    }

    func captureFrame(
        _ viewer: ViewerWindowController, url: URL, quality: FrameQuality, source: PhotoBitmap.Source? = nil,
        verifyPixels: Bool = false, accept: @escaping (PaintedFrame, Double) -> Bool = { _, _ in true }, action: () -> Void
    ) async throws -> (frame: PaintedFrame, measurement: Measurement) {
        try await withCheckedThrowingContinuation { continuation in
            var finished = false
            var timeout: DispatchWorkItem?
            @MainActor func finish(_ result: Result<(frame: PaintedFrame, measurement: Measurement), Error>) {
                guard !finished else { return }
                finished = true
                viewer.onPaint = nil
                viewer.onError = nil
                timeout?.cancel()
                timeout = nil
                continuation.resume(with: result)
            }
            let start = DispatchTime.now().uptimeNanoseconds
            viewer.onPaint = { painted in
                let bitmap = painted.frame.loaded.bitmap
                guard painted.frame.quality == quality, source == nil || bitmap.source == source else { return }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                guard painted.frame.file.url == url.standardizedFileURL else {
                    finish(.failure(BenchmarkFailure("Displayed \(painted.frame.file.url.lastPathComponent), expected \(url.lastPathComponent)")))
                    return
                }
                guard accept(painted, elapsed) else { return }
                if verifyPixels, !self.hasVisiblePixels(bitmap.image) {
                    finish(.failure(BenchmarkFailure("Blank bitmap for \(url.lastPathComponent)")))
                    return
                }
                finish(.success((painted, Measurement(
                    milliseconds: elapsed,
                    origin: painted.frame.loaded.origin.rawValue,
                    source: bitmap.source.rawValue,
                    pixelsWide: bitmap.pixelWidth,
                    pixelsHigh: bitmap.pixelHeight,
                    backingScale: painted.backingScale,
                    displayPixelRatio: Double(painted.displaySize.width * painted.backingScale) / Double(bitmap.pixelWidth)
                ))))
            }
            viewer.onError = { finish(.failure(BenchmarkFailure($0))) }
            let watchdog = DispatchWorkItem {
                finish(.failure(BenchmarkFailure("Timed out waiting for \(quality.rawValue) for \(url.lastPathComponent)")))
            }
            timeout = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(12), execute: watchdog)
            action()
        }
    }

    private func measureMissingComposite(_ viewer: ViewerWindowController, url: URL) async throws -> Double {
        try await withCheckedThrowingContinuation { continuation in
            var timeout: DispatchWorkItem?
            let start = DispatchTime.now().uptimeNanoseconds
            @MainActor func finish(_ result: Result<Double, Error>) {
                guard timeout != nil else { return }
                timeout?.cancel()
                timeout = nil
                viewer.onError = nil
                viewer.onPaint = nil
                continuation.resume(with: result)
            }
            let watchdog = DispatchWorkItem {
                finish(.failure(BenchmarkFailure("Timed out waiting for the missing composite notice")))
            }
            timeout = watchdog
            viewer.onError = { message in
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                if message == PhotoReadError.photoshopCompositeMissing.localizedDescription {
                    finish(.success(elapsed))
                } else {
                    finish(.failure(BenchmarkFailure("Expected missing composite notice, got \(message)")))
                }
            }
            viewer.onPaint = { _ in finish(.failure(BenchmarkFailure("A recovery file produced a photo frame"))) }
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(12), execute: watchdog)
            viewer.openURL(url)
        }
    }

    func hasVisiblePixels(_ image: CGImage) -> Bool {
        let size = 32
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let buffer = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                     space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = buffer.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        buffer.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        let visible = (0..<(size * size)).filter { bytes[$0 * 4 + 3] > 0 }
        guard let first = visible.first else { return false }
        return visible.contains { sample in
            (0..<3).contains { channel in abs(Int(bytes[sample * 4 + channel]) - Int(bytes[first * 4 + channel])) > 4 }
        }
    }
}
