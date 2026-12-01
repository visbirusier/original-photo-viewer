import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

enum ImageOrigin: String {
    case memory, disk, decoded
}

struct LoadedImage {
    let bitmap: PhotoBitmap
    let origin: ImageOrigin
}

final class ImagePipeline {
    private struct PreparedOriginal {
        let owner: UUID
        let file: PhotoFile
        let request: Operation
        var bitmap: PhotoBitmap?
    }

    enum Lane {
        case visible, adjacent, thumbnail, developedPreview, detail
    }

    private let memory = NSCache<NSString, PhotoBitmap>()
    private let visible = OperationQueue()
    private let background = OperationQueue()
    private let thumbnails = OperationQueue()
    private let developedPreviews = OperationQueue()
    private let detail = OperationQueue()
    private let preparedOriginal = OSAllocatedUnfairLock<PreparedOriginal?>(initialState: nil)
    private let preparationBudget = min(192 * 1_048_576, Int(ProcessInfo.processInfo.physicalMemory / 48))
    private let information = OperationQueue()
    private let disk: PreviewDiskCache?
    private let portraits: PortraitRenderer
    private let portraitPreviews = NSCache<NSString, PhotoBitmap>()
    private let portrait = OperationQueue()
    private let portraitAhead = OperationQueue()
    let jpegExporter: PhotoJPEGExporter

    init(cacheDirectory: URL?, portraitDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("PortraitLUTs")) {
        memory.totalCostLimit = 256 * 1_048_576
        memory.countLimit = 240
        visible.maxConcurrentOperationCount = 2
        visible.qualityOfService = .userInitiated
        background.maxConcurrentOperationCount = 1
        background.qualityOfService = .utility
        thumbnails.maxConcurrentOperationCount = 2
        thumbnails.qualityOfService = .userInitiated
        developedPreviews.maxConcurrentOperationCount = 1
        developedPreviews.qualityOfService = .utility
        detail.maxConcurrentOperationCount = 1
        detail.qualityOfService = .userInitiated
        information.maxConcurrentOperationCount = 1
        information.qualityOfService = .utility
        disk = cacheDirectory.map(PreviewDiskCache.init)
        portraits = PortraitRenderer(directory: portraitDirectory)
        jpegExporter = PhotoJPEGExporter(renderer: portraits)
        portraitPreviews.totalCostLimit = 128 * 1_048_576
        portraitPreviews.countLimit = 32
        portrait.maxConcurrentOperationCount = 1
        portrait.qualityOfService = .userInitiated
        portraitAhead.maxConcurrentOperationCount = 1
        portraitAhead.qualityOfService = .utility
    }

    func cached(_ file: PhotoFile, variant: ImageVariant) -> LoadedImage? {
        guard variant != .original else { return nil }
        return lookup(file, variant: variant, readingDisk: false)
    }

    func prepareOriginal(_ file: PhotoFile, owner: UUID) {
        guard file.isRaw, detail.operationCount == 0 else { return }
        let request = BlockOperation()
        request.queuePriority = .low
        request.qualityOfService = .utility
        request.addExecutionBlock { [weak self, weak request] in
            guard let self, let request, !request.isCancelled else { return }
            let bitmap = autoreleasepool { try? PhotoDecoder.prepareRawOriginal(file, budget: self.preparationBudget) }
            self.preparedOriginal.withLock { slot in
                if slot?.request === request, !request.isCancelled, let bitmap, bitmap.cost <= self.preparationBudget {
                    slot?.bitmap = bitmap
                }
            }
        }
        let scheduled = preparedOriginal.withLock { slot in
            guard slot?.file != file else { return false }
            slot?.request.cancel()
            slot = PreparedOriginal(owner: owner, file: file, request: request)
            return true
        }
        if scheduled { detail.addOperation(request) }
    }

    func cancelPreparedOriginal(owner: UUID) {
        preparedOriginal.withLock { slot in
            guard slot?.owner == owner else { return }
            slot?.request.cancel()
            slot = nil
        }
    }

    func takePreparedOriginal(_ file: PhotoFile) -> LoadedImage? {
        preparedOriginal.withLock { slot in
            guard slot?.file == file, let bitmap = slot?.bitmap else { return nil }
            slot = nil
            return LoadedImage(bitmap: bitmap, origin: .memory)
        }
    }

    @discardableResult
    func load(
        _ file: PhotoFile,
        variant: ImageVariant,
        lane: Lane,
        completion: ((Result<LoadedImage, Error>) -> Void)? = nil
    ) -> Operation {
        let queue: OperationQueue
        switch lane {
        case .visible: queue = visible
        case .detail:
            queue = detail
            preparedOriginal.withLock { slot in
                if slot?.file != file, slot?.bitmap == nil {
                    slot?.request.cancel()
                    slot = nil
                }
            }
        case .developedPreview: queue = developedPreviews
        case .adjacent: queue = background
        case .thumbnail: queue = thumbnails
        }
        return schedule(on: queue, completion: completion) { pipeline, operation in
            try pipeline.loadImage(file, variant: variant, operation: operation)
        }
    }

    func loadInformation(_ file: PhotoFile, completion: @escaping (Result<PhotoInformation, Error>) -> Void) -> Operation {
        schedule(on: information, completion: completion) { _, _ in try PhotoDecoder.readInformation(file) }
    }

    func cachedPortrait(_ loaded: LoadedImage, adjustment: PortraitAdjustment) -> LoadedImage? {
        if adjustment.strength == 0 { return loaded }
        let key = portraitKey(loaded.bitmap, adjustment: adjustment)
        return portraitPreviews.object(forKey: key).map { LoadedImage(bitmap: $0, origin: .memory) }
    }

    func renderPortrait(
        _ loaded: LoadedImage, adjustment: PortraitAdjustment, cachePreview: Bool,
        completion: @escaping (Result<LoadedImage, Error>) -> Void
    ) -> Operation {
        schedule(on: portrait, completion: completion) { pipeline, operation in
            try pipeline.renderPortrait(loaded, adjustment: adjustment, cachePreview: cachePreview, operation: operation)
        }
    }

    func prefetchPortrait(_ photo: PhotoFile, variant: ImageVariant, adjustment: PortraitAdjustment) -> Operation {
        schedule(on: portraitAhead, completion: nil) { pipeline, operation in
            let loaded = try pipeline.loadImage(photo, variant: variant, operation: operation)
            guard !operation.isCancelled else { return }
            _ = try pipeline.renderPortrait(loaded, adjustment: adjustment, cachePreview: true, operation: operation)
        }
    }

    private func renderPortrait(
        _ loaded: LoadedImage, adjustment: PortraitAdjustment, cachePreview: Bool, operation: Operation
    ) throws -> LoadedImage {
        if let cached = cachedPortrait(loaded, adjustment: adjustment) { return cached }
        let bitmap = try portraits.apply(adjustment, to: loaded.bitmap)
        if cachePreview, !operation.isCancelled {
            portraitPreviews.setObject(bitmap, forKey: portraitKey(loaded.bitmap, adjustment: adjustment), cost: bitmap.cost)
        }
        return LoadedImage(bitmap: bitmap, origin: loaded.origin)
    }

    private func portraitKey(_ bitmap: PhotoBitmap, adjustment: PortraitAdjustment) -> NSString {
        "\(bitmap.id.uuidString)-\(adjustment.preset.rawValue)-\(adjustment.strength)" as NSString
    }

    private func schedule<Value>(
        on queue: OperationQueue,
        completion: ((Result<Value, Error>) -> Void)?,
        read: @escaping (ImagePipeline, Operation) throws -> Value
    ) -> Operation {
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled else { return }
            let result = autoreleasepool { Result { try read(self, operation) } }
            if let completion, !operation.isCancelled {
                DispatchQueue.main.async {
                    guard !operation.isCancelled else { return }
                    completion(result)
                }
            }
        }
        queue.addOperation(operation)
        return operation
    }

    private func loadImage(_ file: PhotoFile, variant: ImageVariant, operation: Operation) throws -> LoadedImage {
        if variant == .original {
            if let original = takePreparedOriginal(file) { return original }
            return LoadedImage(bitmap: try PhotoDecoder.decode(file, variant: variant), origin: .decoded)
        }

        if let cached = lookup(file, variant: variant, readingDisk: true) { return cached }
        let bitmap = try PhotoDecoder.decode(file, variant: variant)
        if !operation.isCancelled {
            let key = file.cacheKey(variant)
            memory.setObject(bitmap, forKey: key as NSString, cost: bitmap.cost)
            disk?.scheduleWrite(bitmap, key: key)
        }
        return LoadedImage(bitmap: bitmap, origin: .decoded)
    }

    private func lookup(_ file: PhotoFile, variant: ImageVariant, readingDisk: Bool) -> LoadedImage? {
        if file.isRaw, case .preview = variant,
           let developed = lookup(key: file.cacheKey(.developedPreview), readingDisk: readingDisk) {
            return developed
        }
        return lookup(key: file.cacheKey(variant), readingDisk: readingDisk)
    }

    private func lookup(key: String, readingDisk: Bool) -> LoadedImage? {
        if let bitmap = memory.object(forKey: key as NSString) {
            return LoadedImage(bitmap: bitmap, origin: .memory)
        }
        if readingDisk, let bitmap = disk?.read(key: key) {
            memory.setObject(bitmap, forKey: key as NSString, cost: bitmap.cost)
            return LoadedImage(bitmap: bitmap, origin: .disk)
        }
        return nil
    }
}

private final class PreviewDiskCache {
    private struct Entry: Codable {
        let metadata: PhotoMetadata
        let source: PhotoBitmap.Source
        let imageData: Data
    }

    private let root: URL
    private let writer = OperationQueue()
    private let capacity = 512 * 1_048_576
    private var lastTrim: Date?

    init(root: URL) {
        self.root = root
        writer.maxConcurrentOperationCount = 1
        writer.qualityOfService = .background
    }

    func read(key: String) -> PhotoBitmap? {
        guard let data = try? Data(contentsOf: fileURL(key)),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              let source = CGImageSourceCreateWithData(entry.imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        return PhotoBitmap(image, orientation: .up, metadata: entry.metadata, source: entry.source)
    }

    func scheduleWrite(_ bitmap: PhotoBitmap, key: String) {
        guard writer.operationCount < 4 else { return }
        writer.addOperation { [weak self] in
            self?.write(bitmap, key: key)
        }
    }

    private func fileURL(_ key: String) -> URL {
        root.appendingPathComponent(key).appendingPathExtension("preview")
    }

    private func write(_ bitmap: PhotoBitmap, key: String) {
        let output = fileURL(key)
        let manager = FileManager.default
        guard !manager.fileExists(atPath: output.path) else { return }
        let image = bitmap.image
        let opaque: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: opaque = true
        default: opaque = false
        }
        let useJPEG = bitmap.source != .rawDevelopment && opaque && image.bitsPerComponent == 8 && image.colorSpace?.model == .rgb
        let type = useJPEG ? UTType.jpeg : UTType.png
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return }
        let options: CFDictionary? = useJPEG ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary : nil
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return }
        let writer = PropertyListEncoder()
        writer.outputFormat = .binary
        guard let entry = try? writer.encode(Entry(metadata: bitmap.metadata, source: bitmap.source, imageData: data as Data)) else { return }
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            try entry.write(to: output, options: .atomic)
            trimIfNeeded()
        } catch {
            // Cache writes are optional when the volume is full or unavailable.
        }
    }

    private func trimIfNeeded() {
        let now = Date()
        if let lastTrim, now.timeIntervalSince(lastTrim) < 20 { return }
        lastTrim = now
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        let entries = files.compactMap { url -> (url: URL, bytes: Int, date: Date)? in
            guard url.pathExtension == "preview", let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.bytes }
        guard total > capacity else { return }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if (try? manager.removeItem(at: entry.url)) != nil { total -= entry.bytes }
            if total <= capacity * 3 / 4 { break }
        }
    }
}
