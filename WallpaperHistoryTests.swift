import Foundation

@main
enum WallpaperHistoryTests {
    static func main() throws {
        func item(_ title: String) -> WallpaperItem {
            let id = UUID().uuidString
            return WallpaperItem(id: id, title: title, fileName: id + ".jpg", importedFrom: "/original/" + title)
        }
        let a = item("A"), b = item("B"), c = item("C"), d = item("D")
        let legacy: [String: Any] = ["paused": true, "selectedID": b.id,
                                    "items": [a, b, c, d].map {
                                        ["id": $0.id, "title": $0.title, "fileName": $0.fileName,
                                         "importedFrom": $0.importedFrom]
                                    }]
        let encoded = try JSONSerialization.data(withJSONObject: legacy)
        var history = try JSONDecoder().decode(SavedSettings.self, from: encoded)
        history.normalizeHistory()
        assert(history.paused && history.items.map { $0.title } == ["B", "D", "C"])
        history.remember(d)
        history.remember(d)
        assert(history.items.map { $0.title } == ["D", "B", "C"])
        history.remember(a)
        assert(history.selectedID == a.id && history.items.map { $0.title } == ["A", "D", "B"])
        let cycle = history.items.reversed().map { $0.title }
        for title in cycle {
            assert(history.items.last!.title == title)
            history.remember(history.items.last!)
        }
        history.queuedPaths = ["/photos/X", "/photos/Y"]
        var relaunched = try JSONDecoder().decode(SavedSettings.self, from: JSONEncoder().encode(history))
        relaunched.normalizeHistory()
        assert(relaunched.items.map { $0.id } == history.items.map { $0.id })
        assert(relaunched.selectedID == history.selectedID && relaunched.queuedPaths == history.queuedPaths)

        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = sandbox.appendingPathComponent("Wallpapers")
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }
        let kept = library.appendingPathComponent(a.fileName)
        let protected = library.appendingPathComponent(b.fileName)
        let expired = library.appendingPathComponent(c.fileName)
        let foreign = library.appendingPathComponent("user-photo.jpg")
        let external = sandbox.appendingPathComponent("external.jpg")
        let linked = library.appendingPathComponent(d.fileName)
        for file in [kept, protected, expired, foreign, external] { try Data([1]).write(to: file) }
        try fm.createSymbolicLink(at: linked, withDestinationURL: external)
        try SavedSettings.removeUnusedOriginals(in: library, keeping: [a.fileName], protectedURLs: [protected])
        assert(!fm.fileExists(atPath: expired.path))
        assert([kept, protected, foreign, external, linked].allSatisfy { fm.fileExists(atPath: $0.path) })
        try SavedSettings.removeUnusedOriginals(in: library, keeping: [a.fileName], protectedURLs: [])
        assert(!fm.fileExists(atPath: protected.path) && fm.fileExists(atPath: kept.path))
        print("PASS: legacy migration, three distinct uses, cycling, persisted queue, safe cleanup and retry")
    }
}
