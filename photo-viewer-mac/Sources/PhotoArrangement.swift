import Foundation

enum PhotoOrder: String, CaseIterable {
    case fileName, captureTime, bursts

    var title: String {
        switch self {
        case .fileName: return "按文件名"
        case .captureTime: return "按拍摄时间"
        case .bursts: return "按连拍分组"
        }
    }
}

struct PhotoCaptureStamp {
    let second: Date
    let fraction: Double?
    let camera: String?
    let serialNumber: String?

    var time: Date { second.addingTimeInterval(fraction ?? 0) }

    func isSameCamera(as other: Self) -> Bool {
        guard let camera, camera == other.camera else { return false }
        if let serialNumber, let otherSerial = other.serialNumber { return serialNumber == otherSerial }
        return true
    }

    func isSameExposure(as other: Self) -> Bool {
        guard isSameCamera(as: other), second == other.second else { return false }
        if let fraction, let otherFraction = other.fraction { return abs(fraction - otherFraction) < 0.01 }
        return true
    }
}

struct PhotoBurst {
    let first: URL
    let position: Int
    let count: Int
}

struct PhotoArrangement {
    private(set) var photos: [PhotoFile]
    private(set) var jpegPartners: [URL: PhotoFile] = [:]
    private(set) var bursts: [URL: PhotoBurst] = [:]
    private var representativeURLs: [URL: URL] = [:]

    init(files: [PhotoFile] = [], order: PhotoOrder = .fileName, combinesRawJPEG: Bool = false,
         stamps: [PhotoFile: PhotoCaptureStamp?] = [:]) {
        photos = files
        if combinesRawJPEG {
            let possiblePairs = Dictionary(grouping: files.filter { $0.isRaw || $0.isJPEG }) { $0.url.deletingPathExtension().path }
            for pair in possiblePairs.values where pair.count == 2 {
                guard let raw = pair.first(where: \.isRaw), let jpeg = pair.first(where: \.isJPEG),
                      let rawStamp = stamps[raw] ?? nil, let jpegStamp = stamps[jpeg] ?? nil,
                      rawStamp.isSameExposure(as: jpegStamp) else { continue }
                jpegPartners[raw.url] = jpeg
                representativeURLs[jpeg.url] = raw.url
            }
            photos.removeAll { representativeURLs[$0.url] != nil }
        }
        if order != .fileName {
            photos.sort { left, right in
                let leftTime = (stamps[left] ?? nil)?.time ?? left.modified
                let rightTime = (stamps[right] ?? nil)?.time ?? right.modified
                return leftTime == rightTime ? PhotoLibrary.areInOrder(left, right) : leftTime < rightTime
            }
        }
        if order == .bursts, !photos.isEmpty {
            var first = 0
            for next in 1..<photos.count {
                if !Self.followsInBurst(photos[next - 1], photos[next], stamps: stamps) {
                    addBurst(photos[first..<next])
                    first = next
                }
            }
            addBurst(photos[first...])
        }
    }

    func representative(for url: URL) -> URL { representativeURLs[url] ?? url }

    func includingPartners(of photos: [PhotoFile]) -> [PhotoFile] {
        var seen: Set<URL> = []
        return photos.flatMap { photo in
            jpegPartners[photo.url].map { [photo, $0] } ?? [photo]
        }.filter { seen.insert($0.url).inserted }
    }

    private mutating func addBurst(_ photos: ArraySlice<PhotoFile>) {
        guard let first = photos.first, photos.count > 1 else { return }
        for (index, photo) in photos.enumerated() {
            bursts[photo.url] = PhotoBurst(first: first.url, position: index + 1, count: photos.count)
        }
    }

    private static func followsInBurst(_ first: PhotoFile, _ second: PhotoFile, stamps: [PhotoFile: PhotoCaptureStamp?]) -> Bool {
        guard first.url.deletingLastPathComponent() == second.url.deletingLastPathComponent(),
              let left = stamps[first] ?? nil, let right = stamps[second] ?? nil,
              left.isSameCamera(as: right) else { return false }
        return right.time.timeIntervalSince(left.time) <= 1
    }
}
