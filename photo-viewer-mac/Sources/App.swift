import AppKit

@main
enum PhotoViewerApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let temporarySession = ProcessInfo.processInfo.environment["PHOTO_VIEWER_TEMPORARY_SESSION"] == "1"
        let delegate = AppDelegate(temporarySession: temporarySession)
        app.setActivationPolicy(temporarySession ? .accessory : .regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let temporarySession: Bool
    private lazy var pipeline = ImagePipeline(cacheDirectory: cacheDirectory())
    private lazy var culling = PhotoCullingStore(file: cullingFile())
    private var viewers: [ViewerWindowController] = []
    private var pendingURLs: [URL] = []
    private var launched = false
    private var activeViewer: ViewerWindowController? {
        (NSApp.keyWindow?.windowController as? ViewerWindowController)
            ?? (NSApp.mainWindow?.windowController as? ViewerWindowController)
    }
    private var preferences: UserDefaults? {
        temporarySession ? nil : .standard
    }

    init(temporarySession: Bool) {
        self.temporarySession = temporarySession
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenu()
        launched = true
        openURLs(pendingURLs, recursive: false)
        pendingURLs.removeAll()
        if viewers.isEmpty {
            let viewer = makeViewer()
            if let path = preferences?.string(forKey: "lastFolder"), FileManager.default.fileExists(atPath: path) {
                let folder = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
                let preferred = preferences?.string(forKey: "lastPhoto").map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
                viewer.openFolder(folder, recursive: preferences?.bool(forKey: "includesSubfolders") ?? false, preferred: preferred)
            }
            show(viewer)
        }
        if !temporarySession { NSApp.activate() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if launched {
            openURLs(urls, recursive: activeViewer?.includesSubfolders ?? false, from: activeViewer)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if let viewer = activeViewer, viewer.hasFolderPhotos {
            remember(viewer)
        } else if let viewer = viewers.last(where: \.hasFolderPhotos) {
            remember(viewer)
        }
    }

    private func remember(_ viewer: ViewerWindowController) {
        guard let folder = viewer.folder, viewer.hasFolderPhotos else { return }
        preferences?.set(folder.path, forKey: "lastFolder")
        preferences?.set(viewer.currentPhoto?.url.path, forKey: "lastPhoto")
        preferences?.set(viewer.includesSubfolders, forKey: "includesSubfolders")
    }

    private func makeViewer() -> ViewerWindowController {
        let viewer = ViewerWindowController(pipeline: pipeline, culling: culling)
        viewer.onOpen = { [weak self, weak viewer] urls, recursive in
            self?.openURLs(urls, recursive: recursive, from: viewer)
        }
        viewer.onClose = { [weak self] closed in
            self?.remember(closed)
            self?.viewers.removeAll { $0 === closed }
        }
        viewers.append(viewer)
        return viewer
    }

    private func openURLs(_ urls: [URL], recursive: Bool, from source: ViewerWindowController? = nil) {
        var selectedFolders: Set<String> = []
        var unusedViewer = viewers.first { $0.folder == nil }
        var opened: [ViewerWindowController] = []
        var fresh: [(viewer: ViewerWindowController, request: FolderRequest)] = []
        for url in urls where url.isFileURL {
            let request = FolderRequest(url, recursive: recursive)
            guard selectedFolders.insert(request.folder.path).inserted else { continue }
            if let viewer = viewers.first(where: { $0.folder?.path == request.folder.path }) {
                if let photo = request.preferred {
                    viewer.showPhoto(photo)
                } else if viewer.includesSubfolders != request.recursive {
                    viewer.openFolder(request.folder, recursive: request.recursive, preferred: viewer.currentPhoto?.url)
                }
                opened.append(viewer)
            } else {
                let viewer = unusedViewer ?? makeViewer()
                unusedViewer = nil
                fresh.append((viewer, request))
                opened.append(viewer)
            }
        }
        let reference = source?.folder == nil ? nil : source?.window
        place(fresh.compactMap { $0.viewer.window }, near: reference)
        for (viewer, request) in fresh {
            viewer.openFolder(request.folder, recursive: request.recursive, preferred: request.preferred)
        }
        for viewer in opened.reversed() { show(viewer) }
    }

    private func show(_ viewer: ViewerWindowController) {
        guard !temporarySession else { return }
        if viewer.window?.isMiniaturized == true { viewer.window?.deminiaturize(nil) }
        viewer.showWindow(nil)
    }

    private func place(_ windows: [NSWindow], near reference: NSWindow?) {
        guard let first = windows.first, let screen = reference?.screen ?? first.screen ?? NSScreen.main else { return }
        let area = screen.visibleFrame.insetBy(dx: 12, dy: 12)
        let gap: CGFloat = 12
        let halfWidth = floor((area.width - gap) / 2)
        if windows.count == 2, windows.allSatisfy({ halfWidth >= $0.minSize.width && area.height >= $0.minSize.height }) {
            for (index, window) in windows.enumerated() {
                let height = min(area.height, window.frame.height)
                let frame = NSRect(x: area.minX + CGFloat(index) * (halfWidth + gap), y: area.midY - height / 2,
                                   width: halfWidth, height: height)
                window.setFrame(frame, display: false)
            }
        } else if windows.count > 1 || reference != nil {
            let base = reference?.frame ?? first.frame
            var point = NSPoint(x: base.minX, y: base.maxY)
            if reference != nil { point = NSPoint(x: point.x + 24, y: point.y - 24) }
            for window in windows { point = window.cascadeTopLeft(from: point) }
        }
    }

    private func cacheDirectory() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["PHOTO_VIEWER_CACHE_DIRECTORY"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        if temporarySession { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.local.OriginalPhotoViewer", isDirectory: true)
    }

    private func cullingFile() -> URL? {
        guard !temporarySession else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.local.OriginalPhotoViewer", isDirectory: true)
            .appendingPathComponent("Culling.json")
    }

    private func makeMenu() {
        let main = NSMenu()
        let application = NSMenu()
        let file = NSMenu(title: "文件")
        let picks = NSMenu(title: "选片")
        let view = NSMenu(title: "显示")
        let windows = NSMenu(title: "窗口")
        for submenu in [application, file, picks, view, windows] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        application.addItem(withTitle: "关于原片快览", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        application.addItem(.separator())
        application.addItem(withTitle: "退出原片快览", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        file.addItem(withTitle: "打开照片文件夹…", action: #selector(ViewerWindowController.chooseFolder(_:)), keyEquivalent: "o")
        file.addItem(withTitle: "在 Finder 中显示", action: #selector(ViewerWindowController.revealFile(_:)), keyEquivalent: "")
        file.addItem(withTitle: "用默认应用打开照片", action: #selector(ViewerWindowController.openInDefaultApp(_:)), keyEquivalent: "")
        let export = file.addItem(withTitle: "导出所选 JPEG…", action: #selector(ViewerWindowController.chooseJPEGDestination(_:)), keyEquivalent: "e")
        export.keyEquivalentModifierMask = [.command, .shift]
        let exportKept = file.addItem(withTitle: "导出保留照片…", action: #selector(ViewerWindowController.chooseKeptJPEGDestination(_:)), keyEquivalent: "e")
        exportKept.keyEquivalentModifierMask = [.command, .option]
        file.addItem(withTitle: "重试上次导出的失败项", action: #selector(ViewerWindowController.retryLastJPEGExport(_:)), keyEquivalent: "")
        file.addItem(.separator())
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let compare = picks.addItem(withTitle: "并排对比勾选的两张照片", action: #selector(ViewerWindowController.toggleComparison(_:)), keyEquivalent: "c")
        compare.keyEquivalentModifierMask = []
        for (title, arrow, tag) in [("上一候选", NSLeftArrowFunctionKey, -1), ("下一候选", NSRightArrowFunctionKey, 1)] {
            let key = String(UnicodeScalar(arrow)!)
            let step = picks.addItem(withTitle: title, action: #selector(ViewerWindowController.changeCandidate(_:)), keyEquivalent: key)
            step.keyEquivalentModifierMask = [.option]
            step.tag = tag
        }
        for (title, action, shortcut) in [
            ("将当前照片设为参考", #selector(ViewerWindowController.pinComparisonReference(_:)), "r"),
            ("联动查看位置", #selector(ViewerWindowController.toggleComparisonPanLink(_:)), "l"),
            ("全窗 A/B 对比", #selector(ViewerWindowController.toggleFullComparison(_:)), "b")
        ] {
            picks.addItem(withTitle: title, action: action, keyEquivalent: shortcut).keyEquivalentModifierMask = []
        }
        picks.addItem(.separator())
        let markChecked = NSMenu(title: "标记勾选照片")
        for decision in [PhotoDecision.keep, .pending, .reject] {
            let title = "标为\(decision.title)"
            let item = picks.addItem(withTitle: title, action: #selector(ViewerWindowController.markCurrent(_:)), keyEquivalent: decision.shortcut)
            item.keyEquivalentModifierMask = []
            item.representedObject = decision.rawValue
            markChecked.addItem(withTitle: title, action: #selector(ViewerWindowController.markChecked(_:)), keyEquivalent: "")
                .representedObject = decision.rawValue
        }
        let batchMark = picks.addItem(withTitle: "标记勾选照片", action: nil, keyEquivalent: "")
        batchMark.submenu = markChecked
        picks.addItem(withTitle: "撤销上一次选片标记", action: #selector(ViewerWindowController.undoPhotoDecision(_:)), keyEquivalent: "z")
        picks.addItem(.separator())
        picks.addItem(withTitle: "勾选当前列表", action: #selector(ViewerWindowController.checkAll(_:)), keyEquivalent: "a")
        let clear = picks.addItem(withTitle: "清除勾选", action: #selector(ViewerWindowController.clearChecks(_:)), keyEquivalent: "a")
        clear.keyEquivalentModifierMask = [.command, .shift]
        picks.addItem(.separator())
        picks.addItem(withTitle: "将当前照片移到废纸篓…", action: #selector(ViewerWindowController.trashCurrent(_:)), keyEquivalent: "\u{8}")
        picks.addItem(withTitle: "将勾选照片移到废纸篓…", action: #selector(ViewerWindowController.trashChecked(_:)), keyEquivalent: "")
        picks.addItem(withTitle: "放回上次移到废纸篓的照片", action: #selector(ViewerWindowController.restoreLastTrashed(_:)), keyEquivalent: "")
        view.addItem(withTitle: "缩略图网格", action: #selector(ViewerWindowController.toggleGrid(_:)), keyEquivalent: "g")
        let sorting = NSMenu(title: "照片排序")
        for order in PhotoOrder.allCases {
            let item = sorting.addItem(withTitle: order.title, action: #selector(ViewerWindowController.changePhotoOrder(_:)), keyEquivalent: "")
            item.representedObject = order.rawValue
        }
        view.addItem(withTitle: "照片排序", action: nil, keyEquivalent: "").submenu = sorting
        view.addItem(withTitle: "合并同拍 RAW＋JPEG", action: #selector(ViewerWindowController.toggleRawJPEG(_:)), keyEquivalent: "")
        view.addItem(withTitle: "照片信息", action: #selector(ViewerWindowController.toggleInformation(_:)), keyEquivalent: "i")
        view.addItem(withTitle: "照片滤镜", action: #selector(ViewerWindowController.toggleFilters(_:)), keyEquivalent: "")
        view.addItem(withTitle: "适屏", action: #selector(ViewerWindowController.viewFit(_:)), keyEquivalent: "0")
        view.addItem(withTitle: "原始像素（100%）", action: #selector(ViewerWindowController.viewPixels(_:)), keyEquivalent: "1")
        let fullScreen = view.addItem(withTitle: "进入全屏", action: #selector(ViewerWindowController.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = []
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(.separator())
        NSApp.mainMenu = main
        NSApp.windowsMenu = windows
    }
}
