import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

final class JPEGExportJob {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    var isCancelled: Bool { cancelled.withLock { $0 } }
    func cancel() { cancelled.withLock { $0 = true } }
}

struct JPEGExportReport {
    struct Failure {
        let file: URL
        let message: String
    }

    let directory: URL
    let total: Int
    var written: [URL] = []
    var failures: [Failure] = []
    var cancelled = false
}

final class PhotoJPEGExporter {
    private struct ChangedSource: LocalizedError {
        var errorDescription: String? { "源文件已变更，请重新选择照片后再导出。" }
    }
    private let renderer: PortraitRenderer
    private let queue = DispatchQueue(label: "OriginalPhotoViewer JPEG export", qos: .utility)

    init(renderer: PortraitRenderer) {
        self.renderer = renderer
    }

    func start(
        _ photos: [PhotoFile], adjustment: PortraitAdjustment?, in directory: URL,
        progress: ((Int, Int) -> Void)? = nil, completion: @escaping (JPEGExportReport) -> Void
    ) -> JPEGExportJob {
        let job = JPEGExportJob()
        queue.async {
            var report = JPEGExportReport(directory: directory, total: photos.count)
            for (index, photo) in photos.enumerated() {
                guard !job.isCancelled else { break }
                do {
                    if let output = try autoreleasepool(invoking: {
                        try self.export(photo, adjustment: adjustment, in: directory, job: job)
                    }) {
                        report.written.append(output)
                    }
                } catch {
                    report.failures.append(.init(file: photo.url, message: error.localizedDescription))
                }
                if let progress, !job.isCancelled { DispatchQueue.main.async { progress(index + 1, photos.count) } }
            }
            report.cancelled = job.isCancelled && report.written.count + report.failures.count < photos.count
            let finished = report
            DispatchQueue.main.async { completion(finished) }
        }
        return job
    }

    private func export(_ photo: PhotoFile, adjustment: PortraitAdjustment?, in directory: URL, job: JPEGExportJob) throws -> URL? {
        guard try photo.matchesFile(at: photo.url) else { throw ChangedSource() }
        let bitmap = try PhotoDecoder.decode(photo, variant: .original)
        guard !job.isCancelled else { return nil }
        let image = try renderer.jpegImage(bitmap, adjustment: adjustment)
        guard !job.isCancelled else { return nil }
        let temporary = directory.appendingPathComponent(".photo-viewer-\(UUID().uuidString).jpg")
        let manager = FileManager.default
        defer { try? manager.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: directory])
        }
        CGImageDestinationAddImage(destination, image, jpegProperties(for: photo) as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: directory])
        }
        let base = photo.url.deletingPathExtension().lastPathComponent
        var suffix = 1
        while !job.isCancelled {
            let name = suffix == 1 ? base : "\(base)-\(suffix)"
            let output = directory.appendingPathComponent(name).appendingPathExtension("jpg")
            do {
                try manager.moveItem(at: temporary, to: output)
                return output
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                suffix += 1
            }
        }
        return nil
    }

    private func jpegProperties(for photo: PhotoFile) -> [CFString: Any] {
        var result: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyOrientation: CGImagePropertyOrientation.up.rawValue
        ]
        guard let source = CGImageSourceCreateWithURL(photo.url as CFURL, nil) else { return result }
        let index = photo.isRaw ? 0 : CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else { return result }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            result[kCGImagePropertyTIFFDictionary] = tiff.filter { [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel].contains($0.key) }
        }
        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            let keys: Set<CFString> = [kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal,
                kCGImagePropertyExifLensModel, kCGImagePropertyExifExposureTime, kCGImagePropertyExifFNumber,
                kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifFocalLength,
                kCGImagePropertyExifFocalLenIn35mmFilm, kCGImagePropertyExifExposureBiasValue]
            result[kCGImagePropertyExifDictionary] = exif.filter { keys.contains($0.key) }
        }
        return result
    }
}
