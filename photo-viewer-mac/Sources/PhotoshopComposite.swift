import Foundation

enum PhotoshopComposite {
    // Photoshop Version Info resource (0x0421): four version bytes, then hasRealMergedData.
    static func isSaved(in url: URL, size: Int) -> Bool? {
        guard size >= 34, let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        do {
            guard let header = try file.read(upToCount: 30), header.count == 30,
                  header.prefix(4) == Data("8BPS".utf8) else { return nil }
            let resources = 30 + UInt64(bigEndianValue(header, offset: 26, as: UInt32.self))
            guard resources + 4 <= UInt64(size) else { return nil }
            try file.seek(toOffset: resources)
            guard let resourceLength = try file.read(upToCount: 4), resourceLength.count == 4 else { return nil }
            var offset = resources + 4
            let end = offset + UInt64(bigEndianValue(resourceLength, offset: 0, as: UInt32.self))
            guard end <= UInt64(size) else { return nil }
            while offset + 12 <= end {
                try file.seek(toOffset: offset)
                guard let record = try file.read(upToCount: 7), record.count == 7 else { return nil }
                let nameBytes = (UInt64(record[6]) + 2) & ~1
                let sizeOffset = offset + 6 + nameBytes
                guard sizeOffset + 4 <= end else { return nil }
                try file.seek(toOffset: sizeOffset)
                guard let length = try file.read(upToCount: 4), length.count == 4 else { return nil }
                let count = UInt64(bigEndianValue(length, offset: 0, as: UInt32.self))
                offset = sizeOffset + 4 + count + count % 2
                guard offset <= end else { return nil }
                if record.prefix(4) == Data("8BIM".utf8),
                   bigEndianValue(record, offset: 4, as: UInt16.self) == 0x0421,
                   count >= 5, let version = try file.read(upToCount: 5), version.count == 5 {
                    return version[4] != 0
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    private static func bigEndianValue<T: FixedWidthInteger>(_ data: Data, offset: Int, as type: T.Type) -> T {
        T(bigEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) })
    }
}
