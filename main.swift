// Local integrated edition, GPL-3.0-or-later. Source is bundled with the app.
import Cocoa
import QuartzCore
import ImageIO
import UniformTypeIdentifiers
import CoreImage
import ServiceManagement

final class WallpaperPreview: NSImageView {
    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).addClip()
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        let factor = max(bounds.width / image.size.width, bounds.height / image.size.height)
        image.draw(in: NSRect(x: (bounds.width - image.size.width * factor) / 2,
                              y: (bounds.height - image.size.height * factor) / 2,
                              width: image.size.width * factor, height: image.size.height * factor),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

final class WallpaperCard: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        let clip = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        clip.addClip()
        if let image, image.size.width > 0, image.size.height > 0 {
            let factor = max(bounds.width / image.size.width, bounds.height / image.size.height)
            image.draw(in: NSRect(x: (bounds.width - image.size.width * factor) / 2,
                                  y: (bounds.height - image.size.height * factor) / 2,
                                  width: image.size.width * factor, height: image.size.height * factor),
                       from: .zero, operation: .sourceOver, fraction: isHighlighted ? 0.75 : 1, respectFlipped: true, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        if state == .on {
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 8, yRadius: 8)
            border.lineWidth = 3
            border.stroke()
        }
    }
}

final class WallpaperPanel: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func performClose(_ sender: Any?) { orderOut(sender) }
}

final class ScreenOverlay {
    let window: OverlayWindow
    let generatedURL: URL
    let signature: String
    let strip: CGImage
    init(window: OverlayWindow, generatedURL: URL, signature: String, strip: CGImage) {
        self.window = window
        self.generatedURL = generatedURL
        self.signature = signature
        self.strip = strip
    }
}

final class UnifiedMenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let fm = FileManager.default
    private let defaults = UserDefaults.standard
    private lazy var root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TransparentMenuBar", isDirectory: true)
    private var library: URL { root.appendingPathComponent("Wallpapers", isDirectory: true) }
    private var generated: URL { root.appendingPathComponent("Rendered", isDirectory: true) }
    private var settings = SavedSettings()
    private var overlays: [String: ScreenOverlay] = [:]
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var preview: NSImageView?
    private var titleLabel: NSTextField?
    private var statusLabel: NSTextField?
    private var gallery: NSStackView?
    private var transparencySwitch: NSSwitch?
    private var nextButton: NSButton?
    private var pendingScreenRefresh: DispatchWorkItem?
    private var pendingCleanup: DispatchWorkItem?
    private var settingsOnDisk = false
    private var busy = false
    private var initialized = false
    private var status = "正在准备…"
    private var loginItem: NSMenuItem?
    private var loginDetailItem: NSMenuItem?
    private var loginError: String?

    private var selected: WallpaperItem? { settings.items.first { $0.id == settings.selectedID } }
    private var sourceURL: URL? { selected.map { library.appendingPathComponent($0.fileName) } }
    private let imageOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
        .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier!).count == 1 else {
            NSApp.terminate(nil)
            return
        }
        do {
            for directory in [root, library, generated] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
            let legacySettings = NSWorkspace.shared.runningApplications
                .filter { $0.bundleIdentifier?.hasSuffix(".SecondaryMenuBar") == true }
                .compactMap { app -> Data? in
                    guard let identifier = app.bundleIdentifier else { return nil }
                    return UserDefaults(suiteName: identifier)?.data(forKey: "unifiedSettings")
                }.first
            if let data = defaults.data(forKey: "unifiedSettings") ?? legacySettings {
                settings = try JSONDecoder().decode(SavedSettings.self, from: data)
                settings.items.removeAll {
                    !WallpaperItem.ownsFile(named: $0.fileName)
                        || !fm.fileExists(atPath: library.appendingPathComponent($0.fileName).path)
                }
            }
            if selected == nil {
                let legacyPath = defaults.string(forKey: "sourcePath")
                    ?? UserDefaults(suiteName: "com.zorth64.ClearMenuBar")?.string(forKey: "currentWallpaperPath")
                let legacyURL = legacyPath.map { URL(fileURLWithPath: $0) }
                let currentWallpapers = NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0) }
                let candidates = [legacyURL].compactMap { $0 } + currentWallpapers
                if let candidate = candidates.first(where: isUsableOriginal) {
                    let item = try importImage(candidate)
                    if !settings.items.contains(where: { $0.id == item.id }) { settings.items.append(item) }
                    settings.selectedID = item.id
                }
            }
            let libraryURL = library
            settings.normalizeHistory { first, second in
                fm.contentsEqual(atPath: libraryURL.appendingPathComponent(first.fileName).path,
                                 andPath: libraryURL.appendingPathComponent(second.fileName).path)
            }
            save()
            initialized = true
            makeMenu()
            NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                         NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged), name: name, object: nil)
            }
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenChanged), name: .init("com.apple.screenIsUnlocked"), object: nil)
            refresh(adoptSystemWallpaper: false)
            // Launch quietly, including at login. The panel is created only on request.
        } catch { setStatus("未启用：\(error.localizedDescription)"); makeMenu() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }

    private func save() {
        settingsOnDisk = false
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: "unifiedSettings")
        settingsOnDisk = defaults.synchronize()
    }

    private func scheduleCleanup() {
        pendingCleanup?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.cleanUnusedWallpapers() }
        pendingCleanup = work
        // Allow wallpaper services to finish recording newly applied URLs first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func cleanUnusedWallpapers() {
        if !settingsOnDisk { save() }
        guard settingsOnDisk, var protected = WallpaperFileProtection.references() else { return }
        protected.formUnion(overlays.values.map { $0.generatedURL })
        protected.formUnion((settings.queuedPaths ?? []).map { URL(fileURLWithPath: $0) })
        let retained = Set(settings.items.map { $0.fileName })
        // A wallpaper slideshow can reference an entire directory instead of its files.
        func coveredByFolderChoice(_ folder: URL) -> Bool {
            let path = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            return protected.contains {
                let choice = $0.resolvingSymlinksInPath().standardizedFileURL.path
                return path.hasPrefix(choice.hasSuffix("/") ? choice : choice + "/")
            }
        }
        do {
            if !coveredByFolderChoice(library) {
                try SavedSettings.removeUnusedOriginals(in: library, keeping: retained, protectedURLs: protected)
            }
            if !coveredByFolderChoice(generated) {
                try WallpaperRenderCache(directory: generated).prune(
                    retainingSourceIDs: settings.paused ? [] : retained, protectedURLs: protected)
            }
        } catch {
            // Retry on the next launch, change of Space, or wallpaper change.
            NSLog("Clear Bar: wallpaper cleanup deferred: %@", error.localizedDescription)
        }
    }

    private func recordSelection(_ item: WallpaperItem, queuedPaths: [String]?) {
        settings.remember(item)
        if let queuedPaths { settings.queuedPaths = queuedPaths }
        save()
        updateLibraryUI()
    }

    private func managed(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path.hasPrefix(generated.path + "/")
            || path.contains("/com.zorth64.ClearMenuBar/")
            || url.lastPathComponent.hasPrefix("Managed by Clear Menu Bar")
    }

    private func isUsableOriginal(_ url: URL) -> Bool {
        guard url.isFileURL, !managed(url), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source) else { return false }
        return [UTType.jpeg.identifier, UTType.png.identifier].contains(type as String)
    }

    @discardableResult private func importImage(_ url: URL) throws -> WallpaperItem {
        guard isUsableOriginal(url), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source), CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
            throw Failure.message("请选择可读取的静态 JPG 或 PNG 原图。")
        }
        if let existing = settings.items.first(where: {
            let stored = library.appendingPathComponent($0.fileName)
            return stored.standardizedFileURL == url.standardizedFileURL ||
                fm.contentsEqual(atPath: stored.path, andPath: url.path)
        }) { return existing }
        let id = UUID().uuidString
        let fileName = id + ((type as String) == UTType.png.identifier ? ".png" : ".jpg")
        try fm.copyItem(at: url.resolvingSymlinksInPath(), to: library.appendingPathComponent(fileName))
        let item = WallpaperItem(id: id, title: url.deletingPathExtension().lastPathComponent, fileName: fileName, importedFrom: url.path)
        return item
    }

    private func screenID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private func screenKey(_ screen: NSScreen) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(screenID(screen))?.takeRetainedValue() else { return String(screenID(screen)) }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func menuHeight(_ screen: NSScreen) -> CGFloat {
        if screen.safeAreaInsets.top > 0 { return max(37, screen.safeAreaInsets.top) }
        return 24
    }

    private func render(_ screen: NSScreen, sourceURL: URL) throws -> (CGImage, CGImage) {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              var image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure.message("无法读取当前壁纸。") }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
        if orientation != 1 {
            let corrected = CIImage(cgImage: image).oriented(forExifOrientation: orientation)
            guard let oriented = CIContext(options: [.cacheIntermediates: false]).createCGImage(corrected, from: corrected.extent) else {
                throw Failure.message("无法读取这张照片的旋转方向。")
            }
            image = oriented
        }
        let scale = screen.backingScaleFactor
        let width = Int((screen.frame.width * scale).rounded())
        let height = Int((screen.frame.height * scale).rounded())
        let bar = Int((menuHeight(screen) * scale).rounded())
        // Render into an RGB canvas so grayscale JPEGs also work.
        let space = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard width > 0, height > bar,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure.message("无法建立屏幕壁纸画布。") }
        // Flatten transparency against black to match the menu-bar base.
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let factor = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        context.draw(image, in: CGRect(x: (CGFloat(width) - CGFloat(image.width) * factor) / 2,
                                      y: (CGFloat(height) - CGFloat(image.height) * factor) / 2,
                                      width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor))
        guard let full = context.makeImage(), let top = full.cropping(to: CGRect(x: 0, y: 0, width: width, height: bar)) else {
            throw Failure.message("无法裁剪菜单栏区域。")
        }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: height - bar, width: width, height: bar))
        guard let wallpaper = context.makeImage() else { throw Failure.message("无法生成屏幕专用壁纸。") }
        return (wallpaper, top)
    }

    private func prepare(_ screen: NSScreen, sourceURL: URL, signature: String) throws -> ScreenOverlay {
        let (wallpaper, top) = try render(screen, sourceURL: sourceURL)
        let cache = WallpaperRenderCache(directory: generated)
        let url = try cache.imageURL(sourceID: sourceURL.lastPathComponent,
                                     width: wallpaper.width, height: wallpaper.height, menuBarHeight: top.height) {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                throw Failure.message("无法创建屏幕壁纸文件。")
            }
            CGImageDestinationAddImage(destination, wallpaper, nil)
            guard CGImageDestinationFinalize(destination) else { throw Failure.message("无法保存屏幕壁纸文件。") }
            return data as Data
        }
        return try makeOverlay(screen, strip: top, generatedURL: url, signature: signature)
    }

    private func makeOverlay(_ screen: NSScreen, strip: CGImage, generatedURL: URL, signature: String) throws -> ScreenOverlay {
        let height = menuHeight(screen)
        let frame = NSRect(x: screen.frame.minX, y: screen.frame.maxY - height, width: screen.frame.width, height: height)
        let content = try WallpaperOverlay(frame: NSRect(origin: .zero, size: frame.size), image: strip, scale: screen.backingScaleFactor)
        let overlay = OverlayWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.title = "Clear Bar · \(screen.localizedName)"
        overlay.isReleasedWhenClosed = false
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        // AppKit's inferred order-in/out zoom can expose the wallpaper's black
        // base while only a small part of this blend has returned. Let Mission
        // Control animate its own UI without a second animation on this window.
        overlay.animationBehavior = .none
        overlay.level = .statusBar
        overlay.ignoresMouseEvents = true
        // The menu-bar blend must leave with the menu bar during Mission
        // Control. Keeping it stationary paints a 24-point strip over the
        // Spaces bar, whose background uses a different tint and blur.
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenNone, .transient, .ignoresCycle]
        overlay.contentView = content
        // Prepare the complete layer geometry before the first ordered frame.
        content.layoutSubtreeIfNeeded()
        overlay.displayIfNeeded()
        CATransaction.flush()
        return ScreenOverlay(window: overlay, generatedURL: generatedURL, signature: signature, strip: strip)
    }

    private func conflictingApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                ($0.bundleIdentifier == "com.zorth64.ClearMenuBar" || $0.bundleIdentifier?.hasSuffix(".SecondaryMenuBar") == true)
        }
    }

    @objc private func screenChanged() {
        pendingScreenRefresh?.cancel()
        // Let the system's menu bar settle, then resample its current surface.
        let work = DispatchWorkItem { [weak self] in
            self?.pendingScreenRefresh = nil
            self?.refresh(adoptSystemWallpaper: false)
        }
        pendingScreenRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    @objc private func refreshManually() {
        pendingScreenRefresh?.cancel()
        refresh()
    }

    private func refresh(force: Bool = false,
                         adoptSystemWallpaper: Bool = true, requested: WallpaperItem? = nil,
                         queuedPaths: [String]? = nil) {
        guard initialized, !busy else { return }
        defer { scheduleCleanup() }
        if !conflictingApps().isEmpty {
            setStatus("旧版工具仍在运行，点透明开关即可接管全部屏幕。")
            return
        }
        if settings.paused {
            // A previously inactive Space or a reconnected screen can still point to an old render.
            let restored = restore()
            setStatus(restored ? "正在使用系统菜单栏" : "未能恢复原图，请重新选择壁纸。")
            return
        }
        var candidateItem = requested ?? selected
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else {
            setStatus("系统“降低透明度”已打开。关闭该设置后，再点“启用透明”。")
            return
        }
        busy = true
        defer { busy = false }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        do {
            if adoptSystemWallpaper {
                for screen in screens {
                    if let current = NSWorkspace.shared.desktopImageURL(for: screen), !managed(current),
                       current.standardizedFileURL != sourceURL?.standardizedFileURL, isUsableOriginal(current) {
                        candidateItem = try importImage(current)
                        break
                    }
                }
            }
            guard let candidateItem else { throw Failure.message("请先选择一张壁纸。") }
            let inputURL = library.appendingPathComponent(candidateItem.fileName)
            var candidates: [(NSScreen, String, ScreenOverlay)] = []
            // Finish all image generation and view construction before
            // changing any display. A failed preparation preserves live output.
            for screen in screens {
                let key = screenKey(screen)
                let signature = "\(candidateItem.id):\(screen.frame):\(screen.backingScaleFactor):\(menuHeight(screen))"
                if !force, let active = overlays[key], active.signature == signature,
                   fm.fileExists(atPath: active.generatedURL.path) {
                    let overlay = try makeOverlay(screen, strip: active.strip,
                                                  generatedURL: active.generatedURL, signature: signature)
                    candidates.append((screen, key, overlay))
                } else {
                    candidates.append((screen, key, try prepare(screen, sourceURL: inputURL, signature: signature)))
                }
            }
            var applied: [(NSScreen, URL?, [NSWorkspace.DesktopImageOptionKey: Any]?, String, ScreenOverlay)] = []
            do {
                for (screen, key, candidate) in candidates {
                    let oldURL = NSWorkspace.shared.desktopImageURL(for: screen)
                    let oldOptions = NSWorkspace.shared.desktopImageOptions(for: screen)
                    // Reapplying an unchanged URL can itself create system
                    // wallpaper caches. Manual overlay refresh needs no reset.
                    if oldURL != candidate.generatedURL {
                        try NSWorkspace.shared.setDesktopImageURL(candidate.generatedURL, for: screen, options: imageOptions)
                    }
                    applied.append((screen, oldURL, oldOptions, key, candidate))
                }
            } catch {
                for (screen, oldURL, options, _, candidate) in applied.reversed() {
                    if let oldURL, oldURL != candidate.generatedURL {
                        try? NSWorkspace.shared.setDesktopImageURL(oldURL, for: screen, options: options ?? imageOptions)
                    }
                    candidate.window.close()
                }
                throw error
            }
            let present = Set(screens.map(screenKey))
            for key in Array(overlays.keys) where !present.contains(key) { overlays.removeValue(forKey: key)?.window.close() }
            // Remove old surfaces before showing new ones. Otherwise a backdrop
            // can sample another Clear Bar window instead of the system glyphs.
            for (_, _, _, key, _) in applied {
                overlays[key]?.window.close()
            }
            for (_, _, _, key, candidate) in applied {
                candidate.window.orderFrontRegardless()
                overlays[key] = candidate
            }
            if requested != nil || settings.selectedID != candidateItem.id {
                recordSelection(candidateItem, queuedPaths: queuedPaths)
            }
            setStatus("已为 \(screens.count) 块屏幕启用透明菜单栏\n" + screens.map(\.localizedName).joined(separator: " · "))
        } catch { setStatus("更换未完成：\(error.localizedDescription)\n可重新选择壁纸，或暂停透明效果。") }
    }

    @discardableResult private func restore() -> Bool {
        guard let sourceURL else { return true }
        var success = true
        let retained = Set(settings.items.map { $0.fileName })
        for screen in NSScreen.screens {
            guard let current = NSWorkspace.shared.desktopImageURL(for: screen)?.standardizedFileURL else { continue }
            let parent = current.deletingLastPathComponent().standardizedFileURL.path
            let isExpiredOriginal = parent == library.standardizedFileURL.path
                && WallpaperItem.ownsFile(named: current.lastPathComponent)
                && !retained.contains(current.lastPathComponent)
            if parent == generated.standardizedFileURL.path || isExpiredOriginal {
                do { try NSWorkspace.shared.setDesktopImageURL(sourceURL, for: screen, options: imageOptions) }
                catch { success = false }
            }
        }
        if success {
            for active in overlays.values { active.window.close() }
            overlays.removeAll()
        }
        return success
    }

    private func applyOriginalWallpaper(_ url: URL) throws {
        let workspace = NSWorkspace.shared
        var applied: [(NSScreen, URL, [NSWorkspace.DesktopImageOptionKey: Any])] = []
        do {
            for screen in NSScreen.screens {
                let previous = workspace.desktopImageURL(for: screen)
                guard previous?.standardizedFileURL != url.standardizedFileURL else { continue }
                let options = workspace.desktopImageOptions(for: screen) ?? imageOptions
                try workspace.setDesktopImageURL(url, for: screen, options: imageOptions)
                if let previous { applied.append((screen, previous, options)) }
            }
        } catch {
            for (screen, previous, options) in applied.reversed() {
                try? workspace.setDesktopImageURL(previous, for: screen, options: options)
            }
            throw error
        }
    }

    private func choose(_ id: String) {
        guard let item = settings.items.first(where: { $0.id == id }) else { return }
        choose(item)
    }

    private func choose(_ item: WallpaperItem, queuedPaths: [String]? = nil) {
        if settings.paused {
            do {
                guard !NSScreen.screens.isEmpty else { throw Failure.message("未找到连接的显示器。") }
                try applyOriginalWallpaper(library.appendingPathComponent(item.fileName))
                recordSelection(item, queuedPaths: queuedPaths)
                refresh(adoptSystemWallpaper: false)
            } catch {
                setStatus("更换壁纸未完成：\(error.localizedDescription)")
                scheduleCleanup()
            }
        } else {
            refresh(force: true, adoptSystemWallpaper: false, requested: item, queuedPaths: queuedPaths)
        }
    }

    @objc private func chooseImage() { openImages(multiple: false) }
    @objc private func importMany() { openImages(multiple: true) }

    private func openImages(multiple: Bool) {
        let panel = NSOpenPanel()
        panel.title = multiple ? "选择最多 3 张壁纸" : "选择壁纸"
        if multiple { panel.message = "应用第一张，其余两张可用“下一张”切换。轮到它们之前，请将原图保存在当前位置。" }
        panel.prompt = multiple ? "添加并应用" : "应用到全部屏幕"
        panel.allowedContentTypes = [.png, .jpeg]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = multiple
        panel.directoryURL = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        do {
            var distinct: [URL] = []
            for url in panel.urls {
                if !distinct.contains(where: { fm.contentsEqual(atPath: $0.path, andPath: url.path) }) {
                    distinct.append(url)
                }
                if distinct.count == SavedSettings.historyLimit { break }
            }
            guard let first = distinct.first else { return }
            choose(try importImage(first), queuedPaths: distinct.dropFirst().map { $0.path })
        } catch { setStatus("无法添加：\(error.localizedDescription)") }
    }

    @objc private func nextImage() {
        var paths = settings.queuedPaths ?? []
        if !paths.isEmpty {
            let next = URL(fileURLWithPath: paths.removeFirst())
            do {
                choose(try importImage(next), queuedPaths: paths)
            } catch {
                settings.queuedPaths = paths
                save()
                updateLibraryUI()
                setStatus("跳过无法读取的待选壁纸：\(next.lastPathComponent)")
            }
            return
        }
        guard let oldest = settings.items.last else { chooseImage(); return }
        choose(oldest.id)
    }

    @objc private func selectFromMenu(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { choose(id) } }
    @objc private func selectFromCard(_ sender: NSButton) { if let id = sender.identifier?.rawValue { choose(id) } }

    @objc private func togglePause() {
        if settings.paused || !conflictingApps().isEmpty {
            // This explicit user action hands ownership to the integrated app.
            for app in conflictingApps() { app.terminate() }
            settings.paused = false
            save()
            updateLibraryUI()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.refresh(force: true, adoptSystemWallpaper: false) }
        } else if restore() {
            settings.paused = true
            save()
            updateLibraryUI()
            setStatus("正在使用系统菜单栏")
            scheduleCleanup()
        } else { setStatus("有屏幕未能恢复原图。请重试暂停，或到系统墙纸设置选择原图。") }
    }

    @objc private func toggleLaunchAtLogin() {
        loginError = nil
        do {
            switch SMAppService.mainApp.status {
            case .enabled:
                try SMAppService.mainApp.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            case .notRegistered, .notFound:
                try SMAppService.mainApp.register()
            @unknown default:
                loginError = "无法读取登录项状态"
            }
        } catch {
            loginError = "设置未完成：\(error.localizedDescription)"
        }
        updateLoginMenu()
    }

    private func updateLoginMenu() {
        let serviceStatus = SMAppService.mainApp.status
        loginItem?.state = serviceStatus == .enabled ? .on : .off
        loginItem?.title = serviceStatus == .requiresApproval
            ? "开机静默启动（需在系统设置允许）" : "开机静默启动"
        let detail = loginError ?? (serviceStatus == .requiresApproval
            ? "点击上方项目，在系统登录项中允许 Clear Bar" : nil)
        loginDetailItem?.title = detail ?? ""
        loginDetailItem?.isHidden = detail == nil
    }

    func menuWillOpen(_ menu: NSMenu) { updateLoginMenu() }

    private func makeMenu() {
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem?.button?.image = NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: "Clear Bar")
        }
        let menu = NSMenu()
        menu.delegate = self
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add("更换壁纸…（全部屏幕）", #selector(chooseImage))
        add("下一张壁纸", #selector(nextImage))
        add("添加多张壁纸…", #selector(importMany))
        if !settings.items.isEmpty {
            let recent = NSMenuItem(title: "最近使用的壁纸", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for wallpaper in settings.items {
                let item = NSMenuItem(title: wallpaper.title, action: #selector(selectFromMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = wallpaper.id
                item.state = wallpaper.id == settings.selectedID ? .on : .off
                submenu.addItem(item)
            }
            recent.submenu = submenu
            menu.addItem(recent)
        }
        menu.addItem(.separator())
        add(settings.paused || !conflictingApps().isEmpty ? "使用壁纸全透明菜单栏" : "使用系统菜单栏", #selector(togglePause))
        if !settings.paused { add("手动刷新菜单栏图片（全部屏幕）", #selector(refreshManually)) }
        add("打开壁纸面板", #selector(showWindow))
        let login = NSMenuItem(title: "开机静默启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.toolTip = "登录 Mac 后只显示菜单栏图标，不弹出页面"
        menu.addItem(login)
        loginItem = login
        let detail = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        detail.isEnabled = false
        menu.addItem(detail)
        loginDetailItem = detail
        updateLoginMenu()
        menu.addItem(.separator())
        add("退出并恢复原图", #selector(quit))
        statusItem?.menu = menu
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        return label
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    private func makeWindow() {
        guard window == nil else { updateLibraryUI(); return }
        let panel = WallpaperPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 470), styleMask: .borderless, backing: .buffered, defer: false)
        panel.title = "Clear Bar"
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        let glass = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 400, height: 470))
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 16
        glass.layer?.masksToBounds = true
        panel.contentView = glass
        panel.center()
        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView?.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.widthAnchor.constraint(equalToConstant: 360),
            rootStack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 20),
            rootStack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -20),
            rootStack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 18)
        ])
        let heading = NSStackView()
        heading.orientation = .horizontal
        heading.alignment = .centerY
        heading.spacing = 8
        heading.addArrangedSubview(label("Clear Bar", size: 19, weight: .semibold))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        heading.addArrangedSubview(spacer)
        let more = button("更多操作", action: #selector(showActions(_:)))
        more.isBordered = false
        more.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "更多操作")
        more.imagePosition = .imageOnly
        more.toolTip = "壁纸库、暂停和恢复原图"
        heading.addArrangedSubview(more)
        let close = button("收起面板", action: #selector(hidePanel))
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "收起面板")
        close.imagePosition = .imageOnly
        close.contentTintColor = .secondaryLabelColor
        close.keyEquivalent = "\u{1b}"
        close.toolTip = "收起面板，透明效果继续运行"
        close.setAccessibilityLabel("收起面板，后台继续运行")
        close.widthAnchor.constraint(equalToConstant: 24).isActive = true
        close.heightAnchor.constraint(equalToConstant: 24).isActive = true
        heading.addArrangedSubview(close)
        rootStack.addArrangedSubview(heading)
        heading.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        rootStack.addArrangedSubview(label("为所有屏幕更换壁纸", size: 11, color: .secondaryLabelColor))
        let imageView = WallpaperPreview()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 12
        imageView.layer?.masksToBounds = true
        imageView.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        rootStack.addArrangedSubview(imageView)
        imageView.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: 136).isActive = true
        preview = imageView
        let title = label("", size: 11, weight: .medium, color: .secondaryLabelColor)
        title.maximumNumberOfLines = 1
        title.lineBreakMode = .byTruncatingMiddle
        rootStack.addArrangedSubview(title)
        title.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        titleLabel = title
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 10
        let change = button("更换壁纸", action: #selector(chooseImage))
        change.keyEquivalent = "\r"
        actions.addArrangedSubview(change)
        let next = button("下一张", action: #selector(nextImage))
        actions.addArrangedSubview(next)
        nextButton = next
        let add = button("添加多张", action: #selector(importMany))
        actions.addArrangedSubview(add)
        change.widthAnchor.constraint(equalToConstant: 140).isActive = true
        next.widthAnchor.constraint(equalToConstant: 90).isActive = true
        add.widthAnchor.constraint(equalToConstant: 90).isActive = true
        rootStack.addArrangedSubview(actions)
        rootStack.addArrangedSubview(label("最近使用 · 最多保留 3 张", size: 10, weight: .medium, color: .secondaryLabelColor))
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let cards = NSStackView()
        cards.orientation = .horizontal
        cards.alignment = .top
        cards.spacing = 8
        scroll.documentView = cards
        gallery = cards
        rootStack.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 72).isActive = true
        let statusField = label(status.components(separatedBy: "\n").first ?? status, size: 11, color: .secondaryLabelColor)
        rootStack.addArrangedSubview(statusField)
        statusField.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        statusField.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        statusLabel = statusField
        let bottom = NSStackView()
        bottom.orientation = .horizontal
        bottom.spacing = 10
        bottom.addArrangedSubview(label("壁纸全透明", size: 11))
        let toggle = NSSwitch()
        toggle.controlSize = .small
        toggle.target = self
        toggle.action = #selector(togglePause)
        toggle.setAccessibilityLabel("壁纸全透明，关闭时使用系统菜单栏")
        bottom.addArrangedSubview(toggle)
        transparencySwitch = toggle
        bottom.addArrangedSubview(label("关闭面板后继续运行", size: 10, color: .tertiaryLabelColor))
        rootStack.addArrangedSubview(bottom)
        window = panel
        updateLibraryUI()
    }

    private func updateLibraryUI() {
        if let sourceURL { preview?.image = NSImage(contentsOf: sourceURL) }
        titleLabel?.stringValue = selected?.title ?? "尚未选择壁纸"
        transparencySwitch?.state = settings.paused || !conflictingApps().isEmpty ? .off : .on
        nextButton?.isEnabled = settings.items.count > 1 || !(settings.queuedPaths ?? []).isEmpty
        if let gallery {
            for view in gallery.arrangedSubviews { gallery.removeArrangedSubview(view); view.removeFromSuperview() }
            for wallpaper in settings.items {
                let card = WallpaperCard(title: wallpaper.title, target: self, action: #selector(selectFromCard(_:)))
                card.state = wallpaper.id == settings.selectedID ? .on : .off
                card.setAccessibilityLabel(wallpaper.title + (wallpaper.id == settings.selectedID ? "，当前壁纸" : ""))
                card.identifier = NSUserInterfaceItemIdentifier(wallpaper.id)
                card.toolTip = wallpaper.title
                card.image = NSImage(contentsOf: library.appendingPathComponent(wallpaper.fileName))
                card.imagePosition = .imageOnly
                card.imageScaling = .scaleProportionallyDown
                card.bezelStyle = .regularSquare
                card.font = .systemFont(ofSize: 10)
                card.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                gallery.addArrangedSubview(card)
                card.widthAnchor.constraint(equalToConstant: 96).isActive = true
                card.heightAnchor.constraint(equalToConstant: 60).isActive = true
            }
            let width = CGFloat(settings.items.count) * 104
            gallery.frame = NSRect(x: 0, y: 0, width: max(width, 360), height: 62)
        }
        makeMenu()
    }

    private func setStatus(_ text: String) {
        if status != text {
            status = text
            statusLabel?.stringValue = text.components(separatedBy: "\n").first ?? text
            statusLabel?.toolTip = text
            statusItem?.button?.toolTip = text
        }
        let switchState: NSControl.StateValue = settings.paused || !conflictingApps().isEmpty ? .off : .on
        if transparencySwitch?.state != switchState { transparencySwitch?.state = switchState }
    }

    @objc private func showActions(_ sender: NSButton) {
        guard let menu = statusItem?.menu else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
    }

    @objc private func showWindow() {
        makeWindow()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func hidePanel() { window?.orderOut(nil) }

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard initialized else { return .terminateNow }
        if restore() { return .terminateNow }
        setStatus("暂未退出：有屏幕未能恢复原图，请点“暂停透明”重试。")
        showWindow()
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        pendingScreenRefresh?.cancel()
        pendingCleanup?.cancel()
    }
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let controller = UnifiedMenuBar()
application.delegate = controller
application.run()
