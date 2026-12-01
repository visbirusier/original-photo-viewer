import Foundation
import ImageIO

struct PhotoInformation {
    let metadata: PhotoMetadata
    let capture: PhotoCaptureParameters
}

struct PhotoCaptureParameters {
    private static let localCaptureDate = captureDateFormatter("yyyy:MM:dd HH:mm:ss")
    private static let zonedCaptureDate = captureDateFormatter("yyyy:MM:dd HH:mm:ss xxx")
    private let tiff: [CFString: Any]
    private let exif: [CFString: Any]
    private let auxiliary: [CFString: Any]

    init(properties: [CFString: Any]) {
        tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        auxiliary = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
    }

    var camera: String? {
        let make = text(tiff[kCGImagePropertyTIFFMake])
        let model = text(tiff[kCGImagePropertyTIFFModel])
        guard let make, let model else { return model ?? make }
        return model.lowercased().hasPrefix(make.lowercased()) ? model : "\(make) \(model)"
    }

    var lens: String? {
        text(exif[kCGImagePropertyExifLensModel]) ?? text(auxiliary[kCGImagePropertyExifAuxLensModel])
    }

    var dateTaken: String? {
        guard let date = text(exif[kCGImagePropertyExifDateTimeOriginal]) else { return nil }
        let calendarDate = date.prefix(10).replacingOccurrences(of: ":", with: "-")
        let localTime = calendarDate + date.dropFirst(10)
        return [localTime, text(exif[kCGImagePropertyExifOffsetTimeOriginal])].compactMap { $0 }.joined(separator: " ")
    }

    var captureStamp: PhotoCaptureStamp? {
        guard let value = text(exif[kCGImagePropertyExifDateTimeOriginal]) else { return nil }
        let offset = text(exif[kCGImagePropertyExifOffsetTimeOriginal])
        let zoned = offset.flatMap { Self.zonedCaptureDate.date(from: "\(value) \($0)") }
        guard let second = zoned ?? Self.localCaptureDate.date(from: value) else { return nil }
        let fraction = text(exif[kCGImagePropertyExifSubsecTimeOriginal]).flatMap { Double("0.\($0)") }
        return PhotoCaptureStamp(second: second, fraction: fraction, camera: camera, serialNumber: text(exif[kCGImagePropertyExifBodySerialNumber]))
    }

    var aperture: String? {
        guard let value = positiveNumber(kCGImagePropertyExifFNumber) else { return nil }
        return String(format: "ƒ/%g", value)
    }

    var shutter: String? {
        guard let seconds = positiveNumber(kCGImagePropertyExifExposureTime) else { return nil }
        let denominator = 1 / seconds
        if seconds <= 0.5, denominator.isFinite, abs(denominator - denominator.rounded()) <= denominator * 0.005 {
            return String(format: "1/%.0f 秒", denominator)
        }
        return String(format: "%g 秒", seconds)
    }

    var iso: Int? {
        if let rating = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first, (1..<65_535).contains(rating) {
            return rating
        }
        guard let speed = exif[kCGImagePropertyExifISOSpeed] as? Int, speed > 0 else { return nil }
        return speed
    }

    var focalLength: String? {
        guard let length = positiveNumber(kCGImagePropertyExifFocalLength) else { return nil }
        return String(format: "%g mm", length)
    }

    var equivalentFocalLength: String? {
        guard let length = positiveNumber(kCGImagePropertyExifFocalLenIn35mmFilm) else { return nil }
        return String(format: "%g mm", length)
    }

    var exposureBias: String? {
        guard let bias = exif[kCGImagePropertyExifExposureBiasValue] as? Double, bias.isFinite else { return nil }
        return bias == 0 ? "0 EV" : String(format: "%+.2f EV", bias)
    }

    private func positiveNumber(_ key: CFString) -> Double? {
        guard let number = exif[key] as? Double, number.isFinite, number > 0 else { return nil }
        return number
    }

    private static func captureDateFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        formatter.timeZone = .current
        return formatter
    }

    private func text(_ value: Any?) -> String? {
        guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}
