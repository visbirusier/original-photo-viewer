import Foundation

enum PhotoDecision: String, Codable, CaseIterable {
    case pending, keep, reject

    var title: String {
        switch self {
        case .pending: return "待定"
        case .keep: return "保留"
        case .reject: return "淘汰"
        }
    }

    var shortcut: String {
        switch self {
        case .pending: return "u"
        case .keep: return "p"
        case .reject: return "x"
        }
    }
}

struct PhotoFileMoveReport {
    var moved: [URL] = []
    var failures: [(file: URL, message: String)] = []
}

final class PhotoCullingStore: NSObject {
    static let decisionDidChange = Notification.Name("PhotoCullingDecisionDidChange")
    static let filesDidChange = Notification.Name("PhotoCullingFilesDidChange")

    private struct Entry: Codable {
        let decision: PhotoDecision
        let size: Int
        let modified: Date
    }

    private struct LocatedPhoto {
        let photo: PhotoFile
        let location: URL
    }

    private enum Destination { case trash, originalFolder }

    private let file: URL?
    private let moveToTrash: (URL) throws -> URL?
    private let trashQueue = DispatchQueue(label: "PhotoViewer.trash", qos: .userInitiated)
    private var entries: [String: Entry] = [:]
    private var readError: Error?
    private var lastTrashed: [LocatedPhoto] = []
    private var lastDecision: [(photo: PhotoFile, previous: PhotoDecision)] = []
    private var activeExports = 0 {
        didSet {
            if (oldValue == 0) != (activeExports == 0) {
                NotificationCenter.default.post(name: Self.filesDidChange, object: self)
            }
        }
    }
    private(set) var isMovingFiles = false
    var isExporting: Bool { activeExports > 0 }
    var canTrash: Bool { !isMovingFiles && activeExports == 0 }
    var canRestore: Bool { canTrash && !lastTrashed.isEmpty }
    var canUndoDecision: Bool { !lastDecision.isEmpty }

    init(file: URL? = nil, moveToTrash: @escaping (URL) throws -> URL? = {
        var moved: NSURL?
        try FileManager.default.trashItem(at: $0, resultingItemURL: &moved)
        return moved as URL?
    }) {
        self.file = file
        self.moveToTrash = moveToTrash
        super.init()
        if let file {
            do {
                entries = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // A fresh profile has no saved decisions.
            } catch {
                readError = error
            }
        }
    }

    func decision(for photo: PhotoFile, pairedWith partner: PhotoFile? = nil) -> PhotoDecision {
        if let entry = entries[photo.url.path], entry.size == photo.size, entry.modified == photo.modified {
            return entry.decision
        }
        return partner.map { decision(for: $0) } ?? .pending
    }

    func setDecision(_ decision: PhotoDecision, for photos: [PhotoFile]) throws {
        if let readError { throw readError }
        let changed = photos.compactMap { photo -> (PhotoFile, PhotoDecision)? in
            let previous = self.decision(for: photo)
            return previous == decision ? nil : (photo, previous)
        }
        guard !changed.isEmpty else { return }
        try saveDecisions(changed.map { ($0.0, decision) })
        lastDecision = changed
        NotificationCenter.default.post(name: Self.decisionDidChange, object: self)
    }

    func undoLastDecision() throws {
        guard canUndoDecision else { return }
        try saveDecisions(lastDecision)
        lastDecision = []
        NotificationCenter.default.post(name: Self.decisionDidChange, object: self)
    }

    private func saveDecisions(_ decisions: [(PhotoFile, PhotoDecision)]) throws {
        var updated = entries
        for (photo, decision) in decisions {
            updated[photo.url.path] = decision == .pending ? nil : Entry(decision: decision, size: photo.size, modified: photo.modified)
        }
        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        }
        entries = updated
    }

    func beginExport() -> Bool {
        guard !isMovingFiles else { return false }
        activeExports += 1
        return true
    }

    func endExport() { activeExports -= 1 }

    @discardableResult
    func trash(_ photos: [PhotoFile], completion: @escaping (PhotoFileMoveReport) -> Void) -> Bool {
        move(photos.map { LocatedPhoto(photo: $0, location: $0.url) }, to: .trash, completion: completion)
    }

    @discardableResult
    func restoreLastTrashed(completion: @escaping (PhotoFileMoveReport) -> Void) -> Bool {
        move(lastTrashed, to: .originalFolder, completion: completion)
    }

    private func move(_ items: [LocatedPhoto], to destination: Destination, completion: @escaping (PhotoFileMoveReport) -> Void) -> Bool {
        guard !items.isEmpty, canTrash else { return false }
        isMovingFiles = true
        NotificationCenter.default.post(name: Self.filesDidChange, object: self)
        trashQueue.async {
            var report = PhotoFileMoveReport()
            var trashed: [LocatedPhoto] = []
            var restored: [PhotoFile] = []
            var visited: Set<URL> = []
            for item in items where visited.insert(item.photo.url).inserted {
                let photo = item.photo
                do {
                    let url = URL(fileURLWithPath: item.location.path)
                    guard try photo.matchesFile(at: url) else {
                        report.failures.append((photo.url, "文件已变更，请检查后再试。"))
                        continue
                    }
                    switch destination {
                    case .trash:
                        if let location = try self.moveToTrash(url) {
                            trashed.append(LocatedPhoto(photo: photo, location: location))
                        }
                    case .originalFolder:
                        try FileManager.default.moveItem(at: url, to: photo.url)
                        restored.append(photo)
                    }
                    report.moved.append(photo.url)
                } catch {
                    report.failures.append((photo.url, error.localizedDescription))
                }
            }
            let result = report
            DispatchQueue.main.async { [trashed, restored] in
                self.isMovingFiles = false
                var changes: [String: Any] = [:]
                switch destination {
                case .trash:
                    if !result.moved.isEmpty { self.lastTrashed = trashed }
                    changes["trashed"] = result.moved
                case .originalFolder:
                    let restoredURLs = Set(result.moved)
                    self.lastTrashed.removeAll { restoredURLs.contains($0.photo.url) }
                    changes["restored"] = restored
                }
                NotificationCenter.default.post(name: Self.filesDidChange, object: self, userInfo: changes)
                completion(result)
            }
        }
        return true
    }
}
