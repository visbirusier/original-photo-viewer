import CoreImage
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct FolderRequest {
    let folder: URL
    let recursive: Bool
    let preferred: URL?

    init(_ url: URL, recursive: Bool) {
        let url = url.resolvingSymlinksInPath().standardizedFileURL
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        folder = isDirectory ? url : url.deletingLastPathComponent()
        self.recursive = isDirectory && recursive
        preferred = isDirectory ? nil : url
    }
}

struct PhotoFile: Hashable, Sendable {
    static let rawExtensions: Set<String> = [
        "3fr", "arw", "cr2", "cr3", "dng", "erf", "iiq", "nef", "nrw", "orf", "pef",
        "raf", "raw", "rwl", "rw2", "srw", "x3f"
    ]
    static let extensions = rawExtensions.union(["heic", "heif", "hif", "jpeg", "jpg", "png", "psb", "psd", "tif", "tiff"])

    let url: URL
    let size: Int
    let modified: Date
    let fileIdentifier: Data?

    var isRaw: Bool { Self.rawExtensions.contains(url.pathExtension.lowercased()) }
    var isJPEG: Bool { ["jpeg", "jpg"].contains(url.pathExtension.lowercased()) }
    var isPhotoshop: Bool { ["psd", "psb"].contains(url.pathExtension.lowercased()) }

    func matchesFile(at location: URL) throws -> Bool {
        let url = URL(fileURLWithPath: location.path)
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey
        ])
        return values.isRegularFile == true && values.isSymbolicLink != true
            && (values.fileResourceIdentifier as? Data) == fileIdentifier
            && values.fileSize == size && values.contentModificationDate == modified
    }

    func cacheKey(_ variant: ImageVariant) -> String {
        let version: String
        if isRaw, case .preview = variant { version = "4" } else { version = "3" }
        let components = [version, url.path, String(size), String(modified.timeIntervalSinceReferenceDate), variant.key]
        return SHA256.hash(data: Data(components.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

enum PhotoLibrary {
    static func scan(_ folder: URL, recursive: Bool, stop: () -> Bool) throws -> [PhotoFile] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey
        ]
        let children = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        let urls: AnySequence<URL>
        if recursive, let entries = manager.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            urls = AnySequence(entries.lazy.compactMap { $0 as? URL })
        } else {
            urls = AnySequence(children)
        }

        var photos: [PhotoFile] = []
        for url in urls {
            if stop() { break }
            guard PhotoFile.extensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            photos.append(PhotoFile(
                url: url.standardizedFileURL,
                size: values.fileSize ?? 0,
                modified: values.contentModificationDate ?? .distantPast,
                fileIdentifier: values.fileResourceIdentifier as? Data
            ))
        }
        return photos.sorted(by: areInOrder)
    }

    static func areInOrder(_ lhs: PhotoFile, _ rhs: PhotoFile) -> Bool {
        let order = lhs.url.path.localizedStandardCompare(rhs.url.path)
        return order == .orderedSame ? lhs.url.path < rhs.url.path : order == .orderedAscending
    }
}

enum ImageVariant: Equatable, Sendable {
    case thumbnail
    case preview(Int)
    case developedPreview
    case original

    var limit: Int? {
        switch self {
        case .thumbnail: return 240
        case let .preview(maximum): return maximum
        case .developedPreview: return 2560
        case .original: return nil
        }
    }

    var key: String {
        switch self {
        case .thumbnail: return "thumb"
        case let .preview(maximum): return "preview-\(maximum)"
        case .developedPreview: return "developed-preview-2560"
        case .original: return "original"
        }
    }
}

struct PhotoMetadata: Codable {
    let width: Int
    let height: Int
    let camera: String?
    let exposure: String?

    init(properties: [CFString: Any], orientation: CGImagePropertyOrientation, imageSize: CGSize? = nil,
         capture: PhotoCaptureParameters? = nil) {
        let width = imageSize.map { Int($0.width) } ?? properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = imageSize.map { Int($0.height) } ?? properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        self.width = orientation.swapsAxes ? height : width
        self.height = orientation.swapsAxes ? width : height
        let capture = capture ?? PhotoCaptureParameters(properties: properties)
        camera = capture.camera
        let settings = [capture.focalLength, capture.aperture, capture.shutter, capture.iso.map { "ISO \($0)" }].compactMap { $0 }
        exposure = settings.isEmpty ? nil : settings.joined(separator: "  ·  ")
    }
}

extension CGImagePropertyOrientation {
    var swapsAxes: Bool { rawValue >= 5 }

    func transform(width: CGFloat, height: CGFloat) -> CGAffineTransform {
        switch self {
        case .up: return .identity
        case .upMirrored: return CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0)
        case .down: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case .downMirrored: return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        case .leftMirrored: return CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .right: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
        case .rightMirrored: return CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: height, ty: width)
        case .left: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
        @unknown default: return .identity
        }
    }
}

final class PhotoBitmap {
    enum Source: String, Codable {
        case imageIO, embeddedPreview, rawDevelopment
    }

    let id = UUID()
    let image: CGImage
    let orientation: CGImagePropertyOrientation
    let metadata: PhotoMetadata
    let source: Source

    init(_ image: CGImage, orientation: CGImagePropertyOrientation, metadata: PhotoMetadata, source: Source = .imageIO) {
        self.image = image
        self.orientation = orientation
        self.metadata = metadata
        self.source = source
    }

    var pixelWidth: Int { orientation.swapsAxes ? image.height : image.width }
    var pixelHeight: Int { orientation.swapsAxes ? image.width : image.height }
    var cost: Int { image.bytesPerRow * image.height }
}

enum PhotoReadError: LocalizedError {
    case photoshopCompositeMissing
    case previewUnavailable(photoshop: Bool)
    case originalUnavailable
    case rawUnavailable
    case originalTooLarge
    case informationUnavailable

    var errorDescription: String? {
        switch self {
        case .photoshopCompositeMissing:
            return "此文件没有保存预览合成图。\n请在 Photoshop 中打开，或保存启用兼容性的副本。"
        case .previewUnavailable(photoshop: true):
            return "无法读取合成图，请在 Photoshop 中检查文件的兼容性设置。"
        case .previewUnavailable(photoshop: false):
            return "无法读取这张照片，请检查文件或相机格式。"
        case .originalUnavailable:
            return "无法读取全分辨率图像。"
        case .rawUnavailable:
            return "macOS 无法解码这张相机 RAW。相机型号或 RAW 压缩方式可能不受支持。"
        case .originalTooLarge:
            return "全分辨率解码超出内存预算，可以继续查看适屏预览。"
        case .informationUnavailable:
            return "无法读取照片参数。"
        }
    }
}

enum PhotoDecoder {
    private static let rawContext = CIContext(options: [.cacheIntermediates: false, .name: "OriginalPhotoViewer RAW"])

    static func readInformation(_ file: PhotoFile) throws -> PhotoInformation {
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { throw PhotoReadError.informationUnavailable }
        let index = file.isRaw ? 0 : CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            throw PhotoReadError.informationUnavailable
        }
        let orientation = CGImagePropertyOrientation(rawValue: properties[kCGImagePropertyOrientation] as? UInt32 ?? 1) ?? .up
        let capture = PhotoCaptureParameters(properties: properties)
        let metadata = PhotoMetadata(properties: properties, orientation: orientation, capture: capture)
        return PhotoInformation(metadata: metadata, capture: capture)
    }

    static func decode(_ file: PhotoFile, variant: ImageVariant) throws -> PhotoBitmap {
        if file.isPhotoshop, PhotoshopComposite.isSaved(in: file.url, size: file.size) == false {
            throw PhotoReadError.photoshopCompositeMissing
        }
        if file.isRaw { return try decodeRaw(file, variant: variant) }

        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { throw readError(file, variant: variant) }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let rawOrientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: rawOrientation) ?? .up
        let metadata = PhotoMetadata(properties: properties, orientation: orientation)

        if let limit = variant.limit {
            var options = previewOptions(limit: limit)
            if variant == .thumbnail {
                options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
            } else {
                options[kCGImageSourceCreateThumbnailFromImageAlways] = true
            }
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
                throw readError(file, variant: variant)
            }
            return PhotoBitmap(image, orientation: .up, metadata: metadata)
        }

        let depth = properties[kCGImagePropertyDepth] as? Int ?? 8
        let bytesPerPixel = max(4, ceil(Double(depth) / 8) * 4)
        try checkOriginalBudget(width: Double(metadata.width), height: Double(metadata.height), bytesPerPixel: bytesPerPixel)
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldAllowFloat: true
        ]
        guard let image = CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary),
              image.width == (orientation.swapsAxes ? metadata.height : metadata.width) || metadata.width == 0,
              image.height == (orientation.swapsAxes ? metadata.width : metadata.height) || metadata.height == 0 else {
            throw PhotoReadError.originalUnavailable
        }
        return PhotoBitmap(image, orientation: orientation, metadata: metadata)
    }

    private static func decodeRaw(_ file: PhotoFile, variant: ImageVariant) throws -> PhotoBitmap {
        guard let limit = variant.limit else { return try developRaw(file, limit: nil) }
        if variant != .developedPreview, let embedded = embeddedRawPreview(file, limit: limit) {
            if variant != .thumbnail || max(embedded.pixelWidth, embedded.pixelHeight) >= limit { return embedded }
            return (try? developRaw(file, limit: limit, draft: true)) ?? embedded
        }
        return try developRaw(file, limit: limit, draft: variant == .thumbnail)
    }

    private static func embeddedRawPreview(_ file: PhotoFile, limit: Int) -> PhotoBitmap? {
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, previewOptions(limit: limit) as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let orientation = CGImagePropertyOrientation(rawValue: properties[kCGImagePropertyOrientation] as? UInt32 ?? 1) ?? .up
        let metadata = PhotoMetadata(properties: properties, orientation: orientation)
        return PhotoBitmap(image, orientation: .up, metadata: metadata, source: .embeddedPreview)
    }

    static func prepareRawOriginal(_ file: PhotoFile, budget: Int) throws -> PhotoBitmap {
        try developRaw(file, limit: nil, preparationBudget: budget)
    }

    private static func developRaw(_ file: PhotoFile, limit: Int?, draft: Bool = false, preparationBudget: Int? = nil) throws -> PhotoBitmap {
        guard let raw = CIRAWFilter(imageURL: file.url) else { throw PhotoReadError.rawUnavailable }
        let size = raw.nativeSize
        let longest = max(size.width, size.height)
        guard size.width > 0, size.height > 0, longest.isFinite else { throw PhotoReadError.rawUnavailable }
        if let limit {
            raw.scaleFactor = Float(min(1, CGFloat(limit) / longest))
        } else {
            try checkOriginalBudget(width: size.width, height: size.height, preparationBudget: preparationBudget)
            raw.scaleFactor = 1
        }
        raw.isDraftModeEnabled = draft
        guard let image = raw.outputImage, !image.extent.isEmpty, !image.extent.isInfinite else {
            throw PhotoReadError.rawUnavailable
        }
        let extent = image.extent.integral
        if limit == nil {
            try checkOriginalBudget(width: extent.width, height: extent.height, preparationBudget: preparationBudget)
        }
        guard let bitmap = rawContext.createCGImage(image, from: extent, format: .RGBA8,
                                                    colorSpace: CGColorSpace(name: CGColorSpace.displayP3), deferred: false) else {
            throw PhotoReadError.rawUnavailable
        }
        let properties = raw.properties as? [CFString: Any] ?? [:]
        let metadata = limit == nil
            ? PhotoMetadata(properties: properties, orientation: .up, imageSize: extent.size)
            : PhotoMetadata(properties: properties, orientation: raw.orientation, imageSize: size)
        return PhotoBitmap(bitmap, orientation: .up, metadata: metadata, source: .rawDevelopment)
    }

    private static func checkOriginalBudget(width: Double, height: Double, bytesPerPixel: Double = 4, preparationBudget: Int? = nil) throws {
        let budget = preparationBudget.map(Double.init) ?? min(Double(ProcessInfo.processInfo.physicalMemory) / 8, 768 * 1_048_576)
        guard width * height * bytesPerPixel <= budget else { throw PhotoReadError.originalTooLarge }
    }

    private static func previewOptions(limit: Int) -> [CFString: Any] {
        [
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
    }

    private static func readError(_ file: PhotoFile, variant: ImageVariant) -> PhotoReadError {
        variant == .original ? .originalUnavailable : .previewUnavailable(photoshop: file.isPhotoshop)
    }
}
