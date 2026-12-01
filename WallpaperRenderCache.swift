import Foundation
import CryptoKit

/// Persist one image per wallpaper and display geometry, across app restarts.
struct WallpaperRenderCache {
    let directory: URL
    private static let lock = NSLock()
    private var indexURL: URL { directory.appendingPathComponent(".render-index-v1.plist") }

    private struct Entry: Codable, Equatable {
        let fileName: String
        let sourceID: String?
    }
    private typealias Index = [String: Entry]

    enum CacheError: LocalizedError {
        case emptyImage
        case unexpectedCachePath
        var errorDescription: String? {
            switch self {
            case .emptyImage: return "无法保存空的壁纸图片。"
            case .unexpectedCachePath: return "缓存路径不是预期的文件或目录，已跳过清理。"
            }
        }
    }

    func imageURL(sourceID: String, width: Int, height: Int, menuBarHeight: Int,
                  createImage: () throws -> Data) throws -> URL {
        // A manual refresh and a screen-change refresh must not race to write
        // two copies or lose each other's request-to-content mapping.
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let identity = "clear-bar-render-v1:\(sourceID):\(width):\(height):\(menuBarHeight)"
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent("cached-\(digest).png")
        // Rebuild malformed lookup data on a successful request. A transient I/O failure
        // must never cause us to overwrite a valid index with a partial one.
        let index: Index?
        do { index = try readIndex() }
        catch is DecodingError { index = [:] }
        catch { index = nil }
        var result = url
        if !usable(url) {
            if let entry = index?[digest], (entry.fileName as NSString).lastPathComponent == entry.fileName,
               entry.fileName.hasSuffix(".png") {
                result = directory.appendingPathComponent(entry.fileName)
            }
            if !usable(result) {
                let data = try createImage()
                guard !data.isEmpty else { throw CacheError.emptyImage }
                let contentDigest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                let contentURL = directory.appendingPathComponent("content-\(contentDigest).png")
                if let existing = matchingImage(data, preferred: contentURL) {
                    result = existing
                } else {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try data.write(to: contentURL, options: .atomic)
                    result = contentURL
                }
            }
        }
        let entry = Entry(fileName: result.lastPathComponent, sourceID: sourceID)
        if var updated = index, updated[digest] != entry {
            updated[digest] = entry
            try? writeIndex(updated)
        }
        return result
    }

    /// Keep every geometry for retained source file names and the exact paths used by any Space.
    func prune(retainingSourceIDs: Set<String>, protectedURLs: Set<URL>) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let fm = FileManager.default
        // Inspect the path components themselves, before opening the index or enumerating files.
        // A symlink at either app-owned directory would redirect all subsequent operations.
        do {
            for folder in [directory.deletingLastPathComponent(), directory] {
                let attributes = try fm.attributesOfItem(atPath: folder.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                    throw CacheError.unexpectedCachePath
                }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        do {
            let attributes = try fm.attributesOfItem(atPath: indexURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CacheError.unexpectedCachePath
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { /* No lookup index yet. */ }
        let index = try readIndex()
        let kept = index.filter { $0.value.sourceID.map(retainingSourceIDs.contains) == true }
        var keepNames = Set(kept.values.map { $0.fileName.lowercased() })
        let cachePath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        for url in protectedURLs where url.isFileURL {
            let file = url.resolvingSymlinksInPath().standardizedFileURL
            if file.deletingLastPathComponent().path.caseInsensitiveCompare(cachePath) == .orderedSame {
                keepNames.insert(file.lastPathComponent.lowercased())
            }
        }
        let files: [URL]
        do { files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        // Commit the new index before unlinking anything. Failed or interrupted deletions
        // leave retryable orphans; one source can never unlink another source's result.
        if kept != index { try writeIndex(kept) }
        for file in files where !keepNames.contains(file.lastPathComponent.lowercased()) && isGeneratedName(file) {
            let attributes = try fm.attributesOfItem(atPath: file.path)
            if attributes[.type] as? FileAttributeType == .typeRegular { try fm.removeItem(at: file) }
        }
    }

    private func isGeneratedName(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "png" else { return false }
        let stem = url.deletingPathExtension().lastPathComponent
        if UUID(uuidString: stem) != nil { return true }
        let pieces = stem.split(separator: "-", maxSplits: 1)
        return pieces.count == 2 && (pieces[0] == "cached" || pieces[0] == "content")
            && pieces[1].count == 64 && pieces[1].allSatisfy { $0.isHexDigit }
    }

    private func usable(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber else { return false }
        return size.intValue > 0
    }

    private func readIndex() throws -> Index {
        let data: Data
        do { data = try Data(contentsOf: indexURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
        let decoder = PropertyListDecoder()
        if let entries = try? decoder.decode(Index.self, from: data) { return entries }
        let legacy = try decoder.decode([String: String].self, from: data)
        return legacy.mapValues { Entry(fileName: $0, sourceID: nil) }
    }

    private func writeIndex(_ index: Index) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(index).write(to: indexURL, options: .atomic)
    }

    private func matchingImage(_ data: Data, preferred: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let candidates = [preferred] + files.filter { $0.pathExtension.lowercased() == "png" && $0 != preferred }
            .sorted {
                let a = $0.lastPathComponent, b = $1.lastPathComponent
                if a.hasPrefix("cached-") != b.hasPrefix("cached-") { return a.hasPrefix("cached-") }
                return a < b
            }
        var checkedInodes = Set<UInt64>()
        for candidate in candidates {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: candidate.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue == data.count else { continue }
            if let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
               !checkedInodes.insert(inode).inserted { continue }
            if let previous = try? Data(contentsOf: candidate, options: .mappedIfSafe), previous == data {
                // Directory enumeration may resolve /var to /private/var.
                // Keep URLs in the caller's original namespace so reuse does
                // not look like a wallpaper change to NSWorkspace.
                return directory.appendingPathComponent(candidate.lastPathComponent)
            }
        }
        return nil
    }
}
