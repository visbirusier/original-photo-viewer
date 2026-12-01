import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

enum PortraitPreset: String, CaseIterable {
    case softVeil = "soft-veil"
    case portra160 = "kodak-portra-160"
    case pro400H = "fuji-pro400h"
    case monoClassic = "mono-classic"
    case astia100F = "fuji-astia-100f"
    case creamNegative = "film-cream"
    case classicChrome = "fuji-classic-chrome"
    case grPositive = "ricoh-positive"

    var title: String {
        switch self {
        case .softVeil: return "柔光 Soft Veil"
        case .portra160: return "Portra 160 风格"
        case .pro400H: return "Pro 400H 风格"
        case .monoClassic: return "中性黑白 Mono Classic"
        case .astia100F: return "Astia 100F 风格"
        case .creamNegative: return "奶油负片 Cream Negative"
        case .classicChrome: return "Classic Chrome 风格"
        case .grPositive: return "GR 正片风格"
        }
    }

    var defaultStrength: Int {
        switch self {
        case .softVeil, .portra160, .pro400H: return 50
        case .monoClassic: return 100
        case .astia100F: return 55
        case .creamNegative, .classicChrome: return 45
        case .grPositive: return 35
        }
    }
}

struct PortraitAdjustment: Equatable {
    let preset: PortraitPreset
    let strength: Int

    init(_ preset: PortraitPreset, strength: Int? = nil) {
        self.preset = preset
        self.strength = min(100, max(0, strength ?? preset.defaultStrength))
    }

    var title: String { "\(preset.title) · \(strength)%" }
}

enum PortraitFilterError: LocalizedError {
    case unavailable(PortraitPreset)
    case renderFailed

    var errorDescription: String? {
        switch self {
        case let .unavailable(preset): return "无法读取「\(preset.title)」滤镜资源。"
        case .renderFailed: return "无法完成照片的色彩渲染。"
        }
    }
}

final class PortraitRenderer {
    private let directory: URL?
    private let lock = NSLock()
    private var cubes: [PortraitPreset: PortraitCube] = [:]
    private let adjustedData = NSCache<NSString, NSData>()
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    // The archive's cubes are defined in encoded sRGB, so the lookup runs in that space.
    private static let context = CIContext(options: [.workingColorSpace: sRGB, .cacheIntermediates: false,
                                                     .name: "OriginalPhotoViewer Portrait"])

    init(directory: URL?) {
        self.directory = directory
        adjustedData.countLimit = 12
    }

    func apply(_ adjustment: PortraitAdjustment, to bitmap: PhotoBitmap) throws -> PhotoBitmap {
        guard adjustment.strength > 0 else { return bitmap }
        let image = try render(bitmap, adjustment: adjustment, forJPEG: false)
        return PhotoBitmap(image, orientation: bitmap.orientation, metadata: bitmap.metadata, source: bitmap.source)
    }

    func jpegImage(_ bitmap: PhotoBitmap, adjustment: PortraitAdjustment?) throws -> CGImage {
        try render(bitmap, adjustment: adjustment, forJPEG: true)
    }

    private func render(_ bitmap: PhotoBitmap, adjustment: PortraitAdjustment?, forJPEG: Bool) throws -> CGImage {
        var image = CIImage(cgImage: bitmap.image)
        if let adjustment, adjustment.strength > 0 {
            let cube = try cube(for: adjustment.preset)
            let key = "\(adjustment.preset.rawValue)-\(adjustment.strength)" as NSString
            let data: Data
            if let cached = adjustedData.object(forKey: key) {
                data = cached as Data
            } else {
                data = cube.data(strength: adjustment.strength)
                adjustedData.setObject(data as NSData, forKey: key)
            }
            let filter = CIFilter.colorCube()
            filter.inputImage = image
            filter.cubeDimension = Float(cube.dimension)
            filter.cubeData = data
            filter.extrapolate = false
            guard let output = filter.outputImage else { throw PortraitFilterError.renderFailed }
            image = output
        }
        if forJPEG {
            image = image.oriented(bitmap.orientation)
            let background = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: image.extent)
            image = image.composited(over: background)
        }
        guard let output = Self.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                      colorSpace: Self.sRGB, deferred: false) else {
            throw PortraitFilterError.renderFailed
        }
        return output
    }

    private func cube(for preset: PortraitPreset) throws -> PortraitCube {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cubes[preset] { return cached }
        guard let url = directory?.appendingPathComponent(preset.rawValue).appendingPathExtension("cube"),
              let contents = try? String(contentsOf: url, encoding: .utf8),
              let cube = PortraitCube(contents: contents) else { throw PortraitFilterError.unavailable(preset) }
        cubes[preset] = cube
        return cube
    }
}

private struct PortraitCube {
    let dimension: Int
    private let values: [SIMD3<Float>]

    init?(contents: String) {
        var dimension = 0
        var values: [SIMD3<Float>] = []
        for line in contents.split(whereSeparator: \.isNewline) {
            let fields = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            switch first {
            case "TITLE": continue
            case "LUT_3D_SIZE":
                guard fields.count == 2, let size = Int(fields[1]), (2...64).contains(size) else { return nil }
                dimension = size
                values.reserveCapacity(size * size * size)
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let expected: Float = first == "DOMAIN_MIN" ? 0 : 1
                guard fields.count == 4, fields.dropFirst().allSatisfy({ Float($0) == expected }) else { return nil }
            default:
                guard fields.count == 3, let red = Float(fields[0]), let green = Float(fields[1]), let blue = Float(fields[2]),
                      [red, green, blue].allSatisfy({ $0.isFinite }) else { return nil }
                values.append(SIMD3(red, green, blue))
            }
        }
        guard dimension > 0, values.count == dimension * dimension * dimension else { return nil }
        self.dimension = dimension
        self.values = values
    }

    func data(strength: Int) -> Data {
        let amount = Float(strength) / 100
        let denominator = Float(dimension - 1)
        var rgba: [SIMD4<Float>] = []
        rgba.reserveCapacity(values.count)
        for (index, value) in values.enumerated() {
            let identity = SIMD3(Float(index % dimension), Float(index / dimension % dimension),
                                 Float(index / (dimension * dimension))) / denominator
            let mixed = identity + (value - identity) * amount
            rgba.append(SIMD4(mixed.x, mixed.y, mixed.z, 1))
        }
        return rgba.withUnsafeBytes { Data($0) }
    }
}
