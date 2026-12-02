import AppKit
import AVKit
import AVFoundation
import ImageIO

let imageExts: Set<String> = ["jpg","jpeg","png","gif","heic","heif","tiff","tif","bmp","webp","raw","cr2","cr3","nef","arw","dng","orf","rw2"]
let videoExts: Set<String> = ["mp4","mov","m4v","avi","mkv","3gp","mts","m2ts","webm"]

func isMedia(_ u: URL) -> Bool {
    let e = u.pathExtension.lowercased()
    return imageExts.contains(e) || videoExts.contains(e)
}

/// Thread-safe cancel flag for background folder scans.
final class CancelFlag {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
}

// MARK: - Image loading (respects EXIF orientation, real pixel size)

func loadImage(_ url: URL) -> NSImage? {
    if url.pathExtension.lowercased() == "gif" { return NSImage(contentsOf: url) } // keep animation
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return NSImage(contentsOf: url) }
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
    let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(w, h, 1),
        kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
        return NSImage(contentsOf: url)
    }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}

// MARK: - Zoomable, centered image view

final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let doc = documentView else { return r }
        let f = doc.frame
        if r.width > f.width { r.origin.x = (f.width - r.width) / 2 }
        if r.height > f.height { r.origin.y = (f.height - r.height) / 2 }
        return r
    }
}

final class ZoomImageView: NSScrollView {
    let imageView = NSImageView()
    private(set) var fitMode = true
    var onZoomChange: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentView = CenteringClipView()
        drawsBackground = true
        backgroundColor = .black
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = 0.01
        maxMagnification = 32
        imageView.imageScaling = .scaleAxesIndependently
        imageView.animates = true
        documentView = imageView

        let dbl = NSClickGestureRecognizer(target: self, action: #selector(toggleFitActual))
        dbl.numberOfClicksRequired = 2
        addGestureRecognizer(dbl)

        NotificationCenter.default.addObserver(self, selector: #selector(userMagnified),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }
    required init?(coder: NSCoder) { fatalError() }

    var image: NSImage? {
        get { imageView.image }
        set {
            imageView.image = newValue
            let s = newValue?.size ?? .zero
            imageView.frame = NSRect(origin: .zero, size: s)
            fit()
        }
    }

    override func layout() {
        super.layout()
        if fitMode { applyFit() }
    }

    private func applyFit() {
        guard let s = image?.size, s.width > 0, s.height > 0 else { return }
        let area = contentSize
        guard area.width > 0, area.height > 0 else { return }
        let m = min(area.width / s.width, area.height / s.height)
        if abs(magnification - m) > 0.0001 { magnification = m }
        contentView.scroll(to: contentView.constrainBoundsRect(contentView.bounds).origin)
    }

    func fit() { fitMode = true; applyFit(); onZoomChange?() }

    func actualSize() {
        fitMode = false
        setMagnification(1, centeredAt: NSPoint(x: imageView.frame.midX, y: imageView.frame.midY))
        onZoomChange?()
    }

    func zoom(by factor: CGFloat) {
        fitMode = false
        let c = contentView.bounds
        setMagnification(magnification * factor, centeredAt: NSPoint(x: c.midX, y: c.midY))
        onZoomChange?()
    }

    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    @objc func toggleFitActual() { fitMode ? actualSize() : fit() }
    @objc private func userMagnified() { fitMode = false; onZoomChange?() }
}

// MARK: - Folder tree

final class FolderNode {
    let url: URL
    let name: String
    private var _children: [FolderNode]?
    init(_ url: URL, name: String? = nil) {
        self.url = url
        self.name = name ?? FileManager.default.displayName(atPath: url.path)
    }
    var loaded: Bool { _children != nil }
    var children: [FolderNode] {
        if let c = _children { return c }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles])) ?? []
        let c = items.filter {
            let v = try? $0.resourceValues(forKeys: Set(keys))
            return v?.isDirectory == true && v?.isPackage != true
        }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        .map { FolderNode($0) }
        _children = c
        return c
    }
    func reset() { _children = nil }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSToolbarDelegate {
    var window: NSWindow!
    let zoomView = ZoomImageView(frame: .zero)
    let playerView = AVPlayerView()
    let infoLabel = NSTextField(labelWithString: "")
    let hintLabel = NSTextField(labelWithString: "")
    let outline = NSOutlineView()
    var split: NSSplitViewController!
    var roots: [FolderNode] = []
    var files: [URL] = []
    var index = 0
    var currentFolder: URL?
    var didLoad = false
    var revealing = false
    var loadToken = 0
    var keyMonitor: Any?
    // Slideshow
    var slideshowOn = false
    var slideTimer: Timer?
    var videoEndObserver: Any?
    var slideInterval: Double = {
        let v = UserDefaults.standard.double(forKey: "slideInterval"); return v > 0 ? v : 3
    }()
    var intervalItems: [NSMenuItem] = []
    var slideshowMenuItem: NSMenuItem!
    // Subfolder photos
    var includeSubfolders: Bool = UserDefaults.standard.object(forKey: "includeSubfolders") as? Bool ?? true
    var subfoldersMenuItem: NSMenuItem!
    var scanCancel: CancelFlag?
    var scanning = false
    var scanHitLimit = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        buildMenu()

        // Viewer pane
        let viewer = NSView()
        viewer.wantsLayer = true
        viewer.layer?.backgroundColor = NSColor.black.cgColor
        playerView.controlsStyle = .floating
        playerView.isHidden = true
        infoLabel.textColor = NSColor(white: 1, alpha: 0.8)
        infoLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        infoLabel.lineBreakMode = .byTruncatingMiddle
        hintLabel.textColor = NSColor(white: 1, alpha: 0.6)
        hintLabel.font = .systemFont(ofSize: 15)
        hintLabel.alignment = .center
        zoomView.onZoomChange = { [weak self] in self?.updateInfo() }

        for v in [zoomView, playerView, infoLabel, hintLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            viewer.addSubview(v)
        }
        NSLayoutConstraint.activate([
            zoomView.leadingAnchor.constraint(equalTo: viewer.leadingAnchor),
            zoomView.trailingAnchor.constraint(equalTo: viewer.trailingAnchor),
            zoomView.topAnchor.constraint(equalTo: viewer.safeAreaLayoutGuide.topAnchor),
            zoomView.bottomAnchor.constraint(equalTo: viewer.bottomAnchor, constant: -26),
            playerView.leadingAnchor.constraint(equalTo: zoomView.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: zoomView.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: zoomView.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: zoomView.bottomAnchor),
            infoLabel.leadingAnchor.constraint(equalTo: viewer.leadingAnchor, constant: 12),
            infoLabel.trailingAnchor.constraint(equalTo: viewer.trailingAnchor, constant: -12),
            infoLabel.bottomAnchor.constraint(equalTo: viewer.bottomAnchor, constant: -5),
            hintLabel.centerXAnchor.constraint(equalTo: zoomView.centerXAnchor),
            hintLabel.centerYAnchor.constraint(equalTo: zoomView.centerYAnchor),
            hintLabel.widthAnchor.constraint(lessThanOrEqualTo: zoomView.widthAnchor, constant: -40),
            viewer.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ])
        let viewerVC = NSViewController(); viewerVC.view = viewer

        // Sidebar
        let col = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .sourceList
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(outlineClicked)
        let sideScroll = NSScrollView()
        sideScroll.documentView = outline
        sideScroll.hasVerticalScroller = true
        sideScroll.drawsBackground = false
        let sideVC = NSViewController(); sideVC.view = sideScroll

        roots = [FolderNode(FileManager.default.homeDirectoryForCurrentUser)]
        let vols = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: "/Volumes"),
                    includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        roots += vols.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { FolderNode($0) }

        split = NSSplitViewController()
        let sideItem = NSSplitViewItem(sidebarWithViewController: sideVC)
        sideItem.minimumThickness = 180
        sideItem.maximumThickness = 400
        sideItem.canCollapse = true
        split.addSplitViewItem(sideItem)
        split.addSplitViewItem(NSSplitViewItem(viewController: viewerVC))

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1250, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1250, height: 800))
        window.title = "Media Viewer"
        window.center()
        window.setFrameAutosaveName("MediaViewerWindow2")
        split.splitView.autosaveName = "MediaViewerSplit"
        // Toolbar with a sidebar show/hide button
        let tb = NSToolbar(identifier: "MediaViewerToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        window.toolbar = tb
        window.toolbarStyle = .unifiedCompact
        if UserDefaults.standard.bool(forKey: "sidebarHidden") { split.splitViewItems[0].isCollapsed = true }
        outline.reloadData()
        outline.expandItem(roots.first)

        // Arrow keys work everywhere in the app.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self else { return e }
            return self.handleKey(e) ? nil : e
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !didLoad {
            if let p = UserDefaults.standard.string(forKey: "lastFolder"),
               FileManager.default.fileExists(atPath: p) {
                load(folder: URL(fileURLWithPath: p))
            } else {
                load(folder: FileManager.default.homeDirectoryForCurrentUser)
            }
        }
        focusViewer()
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: filename, isDirectory: &isDir)
        if isDir.boolValue { load(folder: url) }
        else { load(folder: url.deletingLastPathComponent(), select: url) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Keys

    func handleKey(_ e: NSEvent) -> Bool {
        if e.modifierFlags.contains(.command) { return false }
        if window.attachedSheet != nil || NSApp.modalWindow != nil { return false }
        let isVideo = !playerView.isHidden
        if window.firstResponder === outline {
            // Folder mode: ↑↓ change folder, ←→ collapse/expand (handled by the outline itself)
            switch e.keyCode {
            case 48, 36, 76: focusViewer(); return true       // Tab / Return → photos
            case 4: toggleSidebar(); return true               // H → hide folders
            default: return false
            }
        }
        switch e.keyCode {
        case 48: focusSidebar(); return true                  // Tab → folders
        case 124, 125: step(1); return true                  // → ↓
        case 123, 126: step(-1); return true                 // ← ↑
        case 49:                                              // space
            if let p = playerView.player, isVideo {
                p.timeControlStatus == .playing ? p.pause() : p.play(); return true
            }
            step(1); return true
        case 115: show(0); return true                        // Home
        case 119: show(files.count - 1); return true          // End
        case 3: window.toggleFullScreen(nil); return true     // F
        case 1: toggleSlideshow(); return true                // S → slideshow
        case 4: toggleSidebar(); return true                  // H → show/hide folders
        case 32: toggleSubfolders(); return true              // U → include subfolders
        case 29: zoomFit(); return true                       // 0
        case 18: zoomActual(); return true                    // 1
        case 24, 69: zoomIn(); return true                    // = / +
        case 27, 78: zoomOut(); return true                   // -
        case 51: goUp(); return true                          // Backspace → parent folder
        case 53:
            var handled = false
            if slideshowOn { setSlideshow(false); handled = true }
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil); handled = true }
            return handled
        default: return false
        }
    }

    // MARK: Actions

    @objc func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Άνοιγμα"
        panel.directoryURL = currentFolder
        panel.beginSheetModal(for: window) { [weak self] r in
            if r == .OK, let u = panel.url { self?.load(folder: u) }
        }
    }
    @objc func goUp() {
        guard let f = currentFolder, f.path != "/" else { return }
        load(folder: f.deletingLastPathComponent())
    }
    @objc func revealInFinder() {
        if files.indices.contains(index) { NSWorkspace.shared.activateFileViewerSelecting([files[index]]) }
        else if let f = currentFolder { NSWorkspace.shared.activateFileViewerSelecting([f]) }
    }
    @objc func refreshFolder() {
        roots.forEach { $0.reset() }
        outline.reloadData()
        outline.expandItem(roots.first)
        if let f = currentFolder { load(folder: f, select: files.indices.contains(index) ? files[index] : nil) }
    }
    @objc func zoomFit() { if playerView.isHidden { zoomView.fit() } }
    @objc func zoomActual() { if playerView.isHidden { zoomView.actualSize() } }
    @objc func zoomIn() { if playerView.isHidden { zoomView.zoom(by: 1.25) } }
    @objc func zoomOut() { if playerView.isHidden { zoomView.zoom(by: 0.8) } }
    @objc func toggleSidebar() { setSidebar(hidden: !split.splitViewItems[0].isCollapsed) }
    func setSidebar(hidden: Bool) {
        let item = split.splitViewItems[0]
        guard item.isCollapsed != hidden else { return }
        if hidden && window.firstResponder === outline { focusViewer() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            item.animator().isCollapsed = hidden
        }
        UserDefaults.standard.set(hidden, forKey: "sidebarHidden")
    }
    @objc func focusSidebar() {
        setSidebar(hidden: false)
        window.makeFirstResponder(outline)
    }

    // MARK: Toolbar
    static let sidebarItemID = NSToolbarItem.Identifier("toggleFolders")
    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.sidebarItemID] }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.sidebarItemID] }
    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar f: Bool) -> NSToolbarItem? {
        guard id == Self.sidebarItemID else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Φάκελοι"
        item.toolTip = "Εμφάνιση/απόκρυψη φακέλων (H)"
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Φάκελοι")
        item.isBordered = true
        item.target = self
        item.action = #selector(toggleSidebar)
        return item
    }
    @objc func focusViewer() {
        window.makeFirstResponder(playerView.isHidden ? zoomView as NSView : playerView)
    }

    // MARK: Loading

    func load(folder: URL, select: URL? = nil) {
        didLoad = true
        let folder = folder.standardizedFileURL
        currentFolder = folder
        UserDefaults.standard.set(folder.path, forKey: "lastFolder")
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        let direct = items.filter(isMedia)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let hasSubs = items.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        files = direct
        window.title = FileManager.default.displayName(atPath: folder.path)
        window.representedURL = folder
        reveal(folder)

        scanCancel?.cancel(); scanCancel = nil
        scanning = includeSubfolders && hasSubs
        scanHitLimit = false
        if scanning { scanSubfolders(of: folder) }

        if files.isEmpty {
            showEmpty(scanning ? "Αναζήτηση φωτογραφιών στους υποφακέλους…"
                      : hasSubs ? "Δεν υπάρχουν φωτογραφίες ή βίντεο εδώ.\nΔιάλεξε υποφάκελο από τα αριστερά (ή πάτα U για προβολή υποφακέλων)."
                      : "Δεν υπάρχουν φωτογραφίες ή βίντεο σε αυτόν τον φάκελο.")
            return
        }
        hintLabel.isHidden = true
        let start = select.flatMap { s in files.firstIndex { $0.standardizedFileURL == s.standardizedFileURL } } ?? 0
        show(start)
    }

    func showEmpty(_ message: String) {
        stopVideo()
        if slideshowOn { slideshowOn = false; slideshowMenuItem.title = "Έναρξη slideshow" }
        slideTimer?.invalidate()
        loadToken += 1
        zoomView.image = nil
        zoomView.isHidden = false
        playerView.isHidden = true
        index = 0
        hintLabel.stringValue = message
        hintLabel.isHidden = false
        window.subtitle = ""
        infoLabel.stringValue = currentFolder?.path ?? ""
    }

    /// Walks the subfolders in display order (each folder's own files, then its subfolders, A→Z)
    /// and appends what it finds in batches, so photos are viewable right away and the order never shuffles.
    /// `limit` is only a safety valve for absurdly large trees.
    func scanSubfolders(of folder: URL) {
        let cancel = CancelFlag(); scanCancel = cancel
        let limit = 100_000
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        let byName: (URL, URL) -> Bool = { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var batch: [URL] = []
            var total = 0
            var lastFlush = Date()

            func flush(done: Bool) {
                let chunk = batch; batch = []; lastFlush = Date()
                DispatchQueue.main.async {
                    guard let self = self, !cancel.isCancelled, self.currentFolder == folder else { return }
                    self.appendScanned(chunk, done: done, hitLimit: done && total >= limit)
                }
            }

            func subdirs(_ items: [URL]) -> [URL] {
                items.filter {
                    guard let v = try? $0.resourceValues(forKeys: Set(keys)) else { return false }
                    return v.isDirectory == true && v.isPackage != true && v.isSymbolicLink != true
                }.sorted(by: byName)
            }

            // Depth-first, in the same order the list is shown.
            let rootItems = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            var stack: [URL] = subdirs(rootItems).reversed()
            while let dir = stack.popLast(), total < limit {
                if cancel.isCancelled { return }
                let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
                let media = items.filter(isMedia).sorted(by: byName)
                let room = limit - total
                batch += media.prefix(room)
                total += min(media.count, room)
                stack += subdirs(items).reversed()
                // Hand a chunk to the UI every ~500 files or ~0.3 s, whichever comes first.
                if batch.count >= 500 || (!batch.isEmpty && Date().timeIntervalSince(lastFlush) > 0.3) {
                    flush(done: false)
                }
            }
            if cancel.isCancelled { return }
            flush(done: true)
        }
    }

    func appendScanned(_ chunk: [URL], done: Bool, hitLimit: Bool) {
        let wasEmpty = files.isEmpty
        files += chunk
        if done { scanning = false; scanCancel = nil }
        if files.isEmpty {
            if done { showEmpty("Δεν υπάρχουν φωτογραφίες ή βίντεο εδώ ούτε στους υποφακέλους.") }
        } else if wasEmpty {
            hintLabel.isHidden = true
            show(0)
        } else {
            updateInfo()
        }
        if hitLimit { scanHitLimit = true; updateInfo() }
    }

    /// File name relative to the open folder, e.g. "Διακοπές/IMG_001.jpg".
    func displayName(_ url: URL) -> String {
        guard let f = currentFolder else { return url.lastPathComponent }
        let base = f.path.hasSuffix("/") ? f.path : f.path + "/"
        let p = url.standardizedFileURL.path
        return p.hasPrefix(base) ? String(p.dropFirst(base.count)) : url.lastPathComponent
    }

    @objc func toggleSubfolders() {
        includeSubfolders.toggle()
        UserDefaults.standard.set(includeSubfolders, forKey: "includeSubfolders")
        subfoldersMenuItem.state = includeSubfolders ? .on : .off
        if let f = currentFolder {
            let cur = files.indices.contains(index) ? files[index] : nil
            load(folder: f, select: cur)
        }
    }

    func step(_ d: Int) {
        guard !files.isEmpty else { return }
        show((index + d + files.count) % files.count)
    }

    func stopVideo() {
        if let o = videoEndObserver { NotificationCenter.default.removeObserver(o); videoEndObserver = nil }
        playerView.player?.pause()
        playerView.player = nil
    }

    // MARK: Slideshow

    @objc func toggleSlideshow() { setSlideshow(!slideshowOn) }

    func setSlideshow(_ on: Bool) {
        slideshowOn = on && !files.isEmpty
        slideshowMenuItem.title = slideshowOn ? "Διακοπή slideshow" : "Έναρξη slideshow"
        scheduleNext()
        updateInfo()
    }

    @objc func setInterval(_ sender: NSMenuItem) {
        slideInterval = Double(sender.tag)
        UserDefaults.standard.set(slideInterval, forKey: "slideInterval")
        intervalItems.forEach { $0.state = $0.tag == sender.tag ? .on : .off }
        if slideshowOn { scheduleNext() }
        updateInfo()
    }

    /// Images advance after `slideInterval`; videos advance when they finish playing.
    func scheduleNext() {
        slideTimer?.invalidate(); slideTimer = nil
        if let o = videoEndObserver { NotificationCenter.default.removeObserver(o); videoEndObserver = nil }
        guard slideshowOn, files.indices.contains(index) else { return }
        if !playerView.isHidden, let item = playerView.player?.currentItem {
            videoEndObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                    self?.step(1)
                }
        } else {
            slideTimer = Timer.scheduledTimer(withTimeInterval: slideInterval, repeats: false) { [weak self] _ in
                self?.step(1)
            }
        }
    }

    func show(_ i: Int) {
        guard files.indices.contains(i) else { return }
        index = i
        let url = files[i]
        stopVideo()
        loadToken += 1
        if videoExts.contains(url.pathExtension.lowercased()) {
            zoomView.image = nil
            zoomView.isHidden = true
            playerView.isHidden = false
            let player = AVPlayer(url: url)
            playerView.player = player
            player.play()
        } else {
            playerView.isHidden = true
            zoomView.isHidden = false
            let token = loadToken
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let img = loadImage(url)
                DispatchQueue.main.async {
                    guard let self = self, self.loadToken == token else { return }
                    self.zoomView.image = img
                    self.updateInfo()
                }
            }
        }
        window.subtitle = displayName(url)
        scheduleNext()
        updateInfo()
    }

    func updateInfo() {
        guard files.indices.contains(index) else { return }
        let url = files[index]
        var s = "\(index + 1) / \(files.count)\(scanning ? "+" : "")   ·   \(displayName(url))"
        if playerView.isHidden, let img = zoomView.image {
            s += "   ·   \(Int(img.size.width))×\(Int(img.size.height))"
            s += "   ·   \(Int((zoomView.magnification * 100).rounded()))%"
            if zoomView.fitMode { s += " (fit)" }
        }
        if scanHitLimit { s += "   ·   όριο 100.000 αρχείων: άνοιξε υποφάκελο για τα υπόλοιπα" }
        if slideshowOn { s = "▶ Slideshow \(Int(slideInterval))s   ·   " + s }
        infoLabel.stringValue = s
    }

    // MARK: Sidebar

    func reveal(_ folder: URL) {
        let path = folder.resolvingSymlinksInPath().path
        guard let root = roots.first(where: {
            let r = $0.url.resolvingSymlinksInPath().path
            return path == r || path.hasPrefix(r == "/" ? "/" : r + "/")
        }) else { outline.deselectAll(nil); return }
        revealing = true
        defer { revealing = false }
        var node = root
        let rootPath = root.url.resolvingSymlinksInPath().path
        let rest = path.dropFirst(rootPath.count).split(separator: "/").map(String.init)
        outline.expandItem(node)
        for comp in rest {
            guard let next = node.children.first(where: { $0.url.lastPathComponent == comp }) else { break }
            node = next
            if comp != rest.last { outline.expandItem(node) }
        }
        let row = outline.row(forItem: node)
        if row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }
    }

    @objc func outlineClicked() {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? FolderNode else { return }
        if node.url.standardizedFileURL != currentFolder { load(folder: node.url) }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !revealing, outline.selectedRow >= 0,
              let node = outline.item(atRow: outline.selectedRow) as? FolderNode,
              node.url.standardizedFileURL != currentFolder else { return }
        load(folder: node.url)
    }

    func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? FolderNode else { return roots.count }
        return n.children.count
    }
    func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let n = item as? FolderNode else { return roots[index] }
        return n.children[index]
    }
    func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool {
        // Don't scan folders just to draw arrows (avoids macOS permission prompts for Desktop etc.)
        guard let n = item as? FolderNode else { return false }
        return n.loaded ? !n.children.isEmpty : true
    }
    func outlineViewItemDidExpand(_ notification: Notification) {
        if let n = notification.userInfo?["NSObject"] as? FolderNode, n.children.isEmpty {
            outline.reloadItem(n)
        }
    }
    func outlineView(_ ov: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? FolderNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell: NSTableCellView
        if let c = ov.makeView(withIdentifier: id, owner: nil) as? NSTableCellView { cell = c } else {
            cell = NSTableCellView()
            cell.identifier = id
            let iv = NSImageView(); let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingTail
            for v in [iv, tf] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            cell.imageView = iv; cell.textField = tf
        }
        cell.textField?.stringValue = n.name
        let icon = NSWorkspace.shared.icon(forFile: n.url.path)
        icon.size = NSSize(width: 16, height: 16)
        cell.imageView?.image = icon
        return cell
    }

    // MARK: Menu

    func buildMenu() {
        let main = NSMenu()
        func add(_ m: NSMenu, _ t: String, _ a: Selector, _ k: String, _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
            let i = m.addItem(withTitle: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            i.target = target ?? self
        }
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        add(appMenu, "Έξοδος", #selector(NSApplication.terminate(_:)), "q", target: NSApp)
        appItem.submenu = appMenu

        let fileItem = NSMenuItem(); main.addItem(fileItem)
        let fileMenu = NSMenu(title: "Αρχείο")
        add(fileMenu, "Άνοιγμα φακέλου…", #selector(openFolder), "o")
        add(fileMenu, "Γονικός φάκελος", #selector(goUp), String(UnicodeScalar(NSUpArrowFunctionKey)!))
        add(fileMenu, "Ανανέωση", #selector(refreshFolder), "r", [.command, .shift])
        add(fileMenu, "Εμφάνιση στο Finder", #selector(revealInFinder), "r")
        fileMenu.addItem(.separator())
        let close = fileMenu.addItem(withTitle: "Κλείσιμο", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        close.target = nil
        fileItem.submenu = fileMenu

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let viewMenu = NSMenu(title: "Προβολή")
        add(viewMenu, "Προσαρμογή στο παράθυρο (Fit)", #selector(zoomFit), "0")
        add(viewMenu, "Πραγματικό μέγεθος (100%)", #selector(zoomActual), "1")
        add(viewMenu, "Μεγέθυνση", #selector(zoomIn), "+")
        add(viewMenu, "Σμίκρυνση", #selector(zoomOut), "-")
        viewMenu.addItem(.separator())
        add(viewMenu, "Εμφάνιση/απόκρυψη φακέλων (H)", #selector(toggleSidebar), "s", [.command, .control])
        subfoldersMenuItem = viewMenu.addItem(withTitle: "Φωτογραφίες από υποφακέλους (U)", action: #selector(toggleSubfolders), keyEquivalent: "u")
        subfoldersMenuItem.target = self
        subfoldersMenuItem.state = includeSubfolders ? .on : .off
        add(viewMenu, "Εστίαση στους φακέλους", #selector(focusSidebar), "l", [.command])
        add(viewMenu, "Εστίαση στις φωτογραφίες", #selector(focusViewer), "k", [.command])
        let fs = viewMenu.addItem(withTitle: "Πλήρης οθόνη", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        fs.target = nil
        viewItem.submenu = viewMenu

        let showItem = NSMenuItem(); main.addItem(showItem)
        let showMenu = NSMenu(title: "Slideshow")
        slideshowMenuItem = showMenu.addItem(withTitle: "Έναρξη slideshow", action: #selector(toggleSlideshow), keyEquivalent: "s")
        slideshowMenuItem.keyEquivalentModifierMask = [.command, .option]
        slideshowMenuItem.target = self
        showMenu.addItem(.separator())
        let header = showMenu.addItem(withTitle: "Χρόνος ανά φωτογραφία", action: nil, keyEquivalent: "")
        header.isEnabled = false
        for sec in [1, 2, 3, 5, 10, 20, 30] {
            let it = showMenu.addItem(withTitle: "   \(sec) δευτ.", action: #selector(setInterval(_:)), keyEquivalent: "")
            it.tag = sec
            it.target = self
            it.state = Int(slideInterval) == sec ? .on : .off
            intervalItems.append(it)
        }
        showMenu.addItem(.separator())
        let note = showMenu.addItem(withTitle: "Τα βίντεο παίζουν ολόκληρα πριν την αλλαγή", action: nil, keyEquivalent: "")
        note.isEnabled = false
        showItem.submenu = showMenu
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
