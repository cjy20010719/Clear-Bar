import Foundation

struct WallpaperItem: Codable {
    let id: String
    let title: String
    let fileName: String
    let importedFrom: String

    static func ownsFile(named name: String) -> Bool {
        let path = name as NSString
        return path.lastPathComponent == name
            && ["jpg", "png"].contains(path.pathExtension.lowercased())
            && UUID(uuidString: path.deletingPathExtension) != nil
    }
}

struct SavedSettings: Codable {
    static let historyLimit = 3
    var items: [WallpaperItem] = []
    var selectedID: String?
    var paused = false
    var queuedPaths: [String]?
    private var historyVersion: Int?

    // Older libraries were in import order and didn't record previous selections.
    mutating func normalizeHistory(sameFile: (WallpaperItem, WallpaperItem) -> Bool = { _, _ in false }) {
        let newestFirst = historyVersion == nil ? Array(items.reversed()) : items
        let current = selectedID.flatMap { id in items.first { $0.id == id } }
        let candidates = current.map { [$0] + newestFirst } ?? newestFirst
        var recent: [WallpaperItem] = []
        for candidate in candidates {
            if recent.contains(where: { $0.id == candidate.id || (historyVersion == nil && sameFile($0, candidate)) }) {
                continue
            }
            recent.append(candidate)
            if recent.count == Self.historyLimit { break }
        }
        items = recent
        selectedID = items.first?.id
        queuedPaths = Array((queuedPaths ?? []).prefix(Self.historyLimit - 1))
        historyVersion = 1
    }

    mutating func remember(_ item: WallpaperItem) {
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        items = Array(items.prefix(Self.historyLimit))
        selectedID = item.id
    }

    static func removeUnusedOriginals(in directory: URL, keeping fileNames: Set<String>,
                                      protectedURLs: Set<URL>) throws {
        let fm = FileManager.default
        for folder in [directory.deletingLastPathComponent(), directory] {
            guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return }
        }
        let protected = Set(protectedURLs.map { $0.standardizedFileURL.resolvingSymlinksInPath() })
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
            guard WallpaperItem.ownsFile(named: url.lastPathComponent),
                  !fileNames.contains(url.lastPathComponent),
                  !protected.contains(url.standardizedFileURL.resolvingSymlinksInPath()) else { continue }
            let attributes = try url.resourceValues(forKeys: keys)
            if attributes.isRegularFile == true, attributes.isSymbolicLink == false {
                try fm.removeItem(at: url)
            }
        }
    }
}
