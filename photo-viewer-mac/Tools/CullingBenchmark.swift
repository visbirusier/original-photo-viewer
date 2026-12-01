import AppKit

struct CullingBenchmarkResult: Encodable {
    let rawCopies: Int
    let savedDecisions: [String]
    let simulatedTrashMoves: [String]
    let protectedFailures: [String]
    let restoredPhotos: [String]
    let restoreNameCollisionProtected: Bool
    let exportFromKeepFilter: [String]
    let originalPixelsRetained: Bool
    let synchronizedWindows: Bool
}

extension BenchmarkDelegate {
    func runCulling(rawDirectory: URL, lutDirectory: URL, scratch: URL) async throws -> CullingBenchmarkResult {
        let manager = FileManager.default
        let folder = scratch.appendingPathComponent("Culling-Photos", isDirectory: true)
        let trash = scratch.appendingPathComponent("Culling-Trash", isDirectory: true)
        let decisions = scratch.appendingPathComponent("Profile/Culling.json")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        let fixtures = try PhotoLibrary.scan(rawDirectory, recursive: false, stop: { false }).filter(\.isRaw)
        try requireCulling(fixtures.count >= 5, "The culling benchmark needs five RAW samples")
        for fixture in fixtures.prefix(5) {
            try manager.copyItem(at: fixture.url, to: folder.appendingPathComponent(fixture.url.lastPathComponent))
        }
        let photos = try PhotoLibrary.scan(folder, recursive: false, stop: { false })
        let urls = photos.map(\.url)
        let deniedName = urls[3].lastPathComponent
        let culling = PhotoCullingStore(file: decisions) { url in
            if url.lastPathComponent == deniedName { throw CocoaError(.fileWriteNoPermission) }
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try manager.moveItem(at: url, to: target)
            return target
        }
        let pipeline = ImagePipeline(cacheDirectory: nil, portraitDirectory: lutDirectory)
        let viewer = makeViewer(pipeline: pipeline, culling: culling)
        let other = makeViewer(pipeline: pipeline, culling: culling)
        defer { other.close(); viewer.close() }
        guard let window = viewer.window, let root = window.contentView,
              let strip = root.subviews.compactMap({ $0 as? PhotoCollection }).first,
              let gallery = strip.documentView as? NSCollectionView,
              let canvas = root.subviews.compactMap({ $0 as? PhotoCanvas }).first else {
            throw BenchmarkFailure("Missing the culling viewer controls")
        }
        window.setContentSize(NSSize(width: 660, height: 460))
        _ = try await captureFrame(viewer, url: urls[0], quality: .preview) { viewer.openFolder(folder, recursive: false) }
        _ = try await captureFrame(other, url: urls[0], quality: .preview) { other.openFolder(folder, recursive: false) }
        let detail = try await captureFrame(viewer, url: urls[0], quality: .original, verifyPixels: true) { sendKey(18, "1", to: viewer) }
        try verifyRawDetail(detail.measurement, url: urls[0])
        let viewport = canvas.displayedImageRect
        sendKey(35, "p", to: viewer)
        try requireCulling(culling.decision(for: photos[0]) == .keep && strip.selectionCount == 0 &&
                           canvas.frameImage?.serial == detail.frame.frame.serial && canvas.displayedImageRect == viewport,
                           "Keeping a photo altered the 100% frame or checked the thumbnail")

        let popups = root.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews).compactMap { $0 as? NSPopUpButton }
        guard let filter = popups.first(where: { $0.itemTitles.contains("仅看待定") }), filter.isEnabled,
              filter.frame.width >= filter.intrinsicContentSize.width else {
            throw BenchmarkFailure("The culling filter is unavailable at minimum window width")
        }
        filter.selectItem(withTitle: "仅看待定")
        filter.sendAction(filter.action, to: filter.target)
        try requireCulling(viewer.decisionFilter == .pending && viewer.currentPhoto?.url == urls[1], "Pending filter did not advance to the next photo")
        sendKey(7, "x", to: viewer)
        try requireCulling(viewer.currentPhoto?.url == urls[2] && viewer.photos.map(\.url) == Array(urls[2...]), "Reject did not advance within the pending list")

        other.filterPhotos(.keep)
        sendKey(32, "u", to: other)
        try requireCulling(other.currentPhoto == nil && other.photos.isEmpty && other.hasFolderPhotos &&
                           viewer.photos.first?.url == urls[0] && viewer.currentPhoto?.url == urls[2],
                           "Clearing a decision did not refresh both windows")
        other.showPhoto(urls[0])
        sendKey(35, "p", to: other)
        viewer.filterPhotos(nil)
        gallery.selectionIndexPaths = [IndexPath(item: 2, section: 0), IndexPath(item: 3, section: 0)]
        let mark = NSMenuItem(title: "标为淘汰", action: #selector(ViewerWindowController.markChecked(_:)), keyEquivalent: "")
        mark.representedObject = PhotoDecision.reject.rawValue
        viewer.markChecked(mark)
        let reopenedStore = PhotoCullingStore(file: decisions)
        let saved = photos.map { reopenedStore.decision(for: $0) }
        try requireCulling(saved == [.keep, .reject, .reject, .reject, .pending], "Batch marking or restoring the culling file changed the wrong decisions")
        try requireCulling(try PhotoLibrary.scan(folder, recursive: false, stop: { false }) == photos, "Marking modified the RAW copies")

        let adjustment = PortraitAdjustment(.astia100F, strength: 67)
        viewer.setPortraitAdjustment(adjustment)
        viewer.filterPhotos(.keep)
        try requireCulling(strip.selectedPhotos.isEmpty, "Filtering silently kept checked photos out of sight")
        viewer.checkAll(nil)
        guard let selection = viewer.selectedJPEGExport(), selection.files.map(\.url) == [urls[0]], selection.adjustment == adjustment else {
            throw BenchmarkFailure("Selecting all in the keep filter did not prepare the correct filtered JPEGs")
        }

        viewer.filterPhotos(nil)
        viewer.showPhoto(urls[2])
        gallery.selectionIndexPaths = [IndexPath(item: 3, section: 0), IndexPath(item: 4, section: 0)]
        other.filterPhotos(.reject)
        try requireCulling(viewer.trashTargets(.current).map(\.url) == [urls[2]] &&
                           viewer.trashTargets(.checked).map(\.url) == Array(urls[3...]), "Current and checked trash targets got mixed")
        try requireCulling(culling.beginExport(), "Could not set up an export for the trash test")
        let racedExport = viewer.startTrash(viewer.trashTargets(.current)) { _ in }
        culling.endExport()
        try requireCulling(!racedExport, "Trash started during an export in another window")
        let single = try await moveToTestTrash(viewer, scope: .current)
        try requireCulling(single.moved == [urls[2]] && single.failures.isEmpty && viewer.currentPhoto?.url == urls[3] &&
                           viewer.trashTargets(.checked).map(\.url) == Array(urls[3...]) && other.photos.map(\.url) == [urls[1], urls[3]],
                           "Trash did not remove the right photo and continue in both windows")

        viewer.filterPhotos(.reject)
        viewer.checkAll(nil)
        let batch = try await moveToTestTrash(viewer, scope: .checked)
        try requireCulling(batch.moved == [urls[1]] && batch.failures.map(\.file) == [urls[3]] &&
                           viewer.trashTargets(.checked).map(\.url) == [urls[3]] && other.photos.map(\.url) == [urls[3]],
                           "Partial trash failure removed or unchecked the wrong photo")

        let collision = Data([0xCA, 0xFE])
        try collision.write(to: urls[1], options: .withoutOverwriting)
        let failedRestore = await restoreFromTestTrash(culling)
        try requireCulling(failedRestore.moved.isEmpty && failedRestore.failures.map(\.file) == [urls[1]] &&
                           Data(contentsOf: urls[1]) == collision && culling.canRestore,
                           "Restoring over a same-name file overwrote it or dropped the restore action")
        try manager.removeItem(at: urls[1])
        let restored = await restoreFromTestTrash(culling)
        try requireCulling(restored.moved == [urls[1]] && restored.failures.isEmpty && !culling.canRestore &&
                           viewer.photos.map(\.url) == [urls[1], urls[3]] && other.photos.map(\.url) == [urls[1], urls[3]] &&
                           viewer.currentPhoto?.url == urls[3] && viewer.trashTargets(.checked).map(\.url) == [urls[3]],
                           "Restore did not preserve the selection, decisions, and viewing position")

        viewer.filterPhotos(nil)
        viewer.showPhoto(urls[4])
        let displaced = scratch.appendingPathComponent(urls[4].lastPathComponent)
        try manager.moveItem(at: urls[4], to: displaced)
        try manager.copyItem(at: displaced, to: urls[4])
        let stale = try await moveToTestTrash(viewer, scope: .current)
        try requireCulling(stale.moved.isEmpty && stale.failures.map(\.file) == [urls[4]], "A replacement was moved using stale scan data")
        let moved = single.moved + batch.moved
        let movedNames = moved.map(\.lastPathComponent)
        let remainingInTrash = Set(moved).subtracting(restored.moved)
        try requireCulling(Set(try manager.contentsOfDirectory(atPath: trash.path)) == Set(remainingInTrash.map(\.lastPathComponent)) &&
                           urls.allSatisfy { manager.fileExists(atPath: $0.path) == !remainingInTrash.contains($0) },
                           "Trash changed unexpected files on disk")
        print("Verified RAW culling, persistent marks, contained trash moves, and conflict-safe restore")
        return CullingBenchmarkResult(rawCopies: photos.count, savedDecisions: saved.map(\.rawValue), simulatedTrashMoves: movedNames,
                                      protectedFailures: (batch.failures + stale.failures).map { $0.file.lastPathComponent },
                                      restoredPhotos: restored.moved.map(\.lastPathComponent), restoreNameCollisionProtected: true,
                                      exportFromKeepFilter: selection.files.map { $0.url.lastPathComponent },
                                      originalPixelsRetained: true, synchronizedWindows: true)
    }

    private func moveToTestTrash(_ viewer: ViewerWindowController, scope: PhotoTrashScope) async throws -> PhotoFileMoveReport {
        try await withCheckedThrowingContinuation { continuation in
            if !viewer.startTrash(viewer.trashTargets(scope), completion: { continuation.resume(returning: $0) }) {
                continuation.resume(throwing: BenchmarkFailure("The culling trash job did not start"))
            }
        }
    }

    private func restoreFromTestTrash(_ culling: PhotoCullingStore) async -> PhotoFileMoveReport {
        await withCheckedContinuation { continuation in
            if !culling.restoreLastTrashed(completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: PhotoFileMoveReport())
            }
        }
    }

    private func requireCulling(_ result: Bool, _ message: String) throws {
        if !result { throw BenchmarkFailure(message) }
    }
}
