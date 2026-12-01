import AppKit

/// Read the assignments that macOS can still display before reclaiming app-owned files.
enum WallpaperFileProtection {
    typealias Record = [String: Any]

    static func references() -> Set<URL>? {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        func plist(_ path: String) -> Record? {
            guard let data = try? Data(contentsOf: library.appendingPathComponent(path)) else { return nil }
            return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? Record
        }
        guard let index = plist("Application Support/com.apple.wallpaper/Store/Index.plist"),
              let config = plist("Preferences/com.apple.spaces.plist")?["SpacesDisplayConfiguration"] as? Record,
              let management = config["Management Data"] as? Record,
              let monitors = management["Monitors"] as? [Record],
              let uuid = CGDisplayCreateUUIDFromDisplayID(CGMainDisplayID())?.takeRetainedValue(),
              var files = assignedURLs(in: index, monitors: monitors, main: CFUUIDCreateString(nil, uuid) as String)
        else { return nil }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        for screen in screens {
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
            files.insert(url.standardizedFileURL)
        }
        return files
    }

    static func assignedURLs(in index: Record, monitors: [Record], main: String) -> Set<URL>? {
        guard !monitors.isEmpty, let spaces = index["Spaces"] as? [String: Record],
              let displays = index["Displays"] as? [String: Record],
              let system = index["SystemDefault"] as? Record else { return nil }
        var records = [system] + Array(displays.values)
        if let value = index["AllSpacesAndDisplays"] {
            guard let all = value as? Record else { return nil }
            records.append(all)
        }
        var connected = Set<String>()
        for monitor in monitors {
            guard let name = monitor["Display Identifier"] as? String,
                  let list = monitor["Spaces"] as? [Record], !list.isEmpty,
                  let current = monitor["Current Space"] as? Record else { return nil }
            let display = name == "Main" ? main : name
            connected.insert(display)
            for item in list + [current] {
                guard let id = item["uuid"] as? String else { return nil }
                // A new Space can inherit the display or system default.
                guard let space = spaces[id] else { continue }
                if let value = space["Default"] {
                    guard let fallback = value as? Record else { return nil }
                    records.append(fallback)
                }
                if let value = space["Displays"] {
                    guard let overrides = value as? [String: Record] else { return nil }
                    if let override = overrides[display] { records.append(override) }
                }
            }
        }
        // A disconnected display may reappear with its old assignments. Keep these,
        // while ignoring obsolete Space IDs belonging solely to connected displays.
        for space in spaces.values {
            if let value = space["Displays"] {
                guard let overrides = value as? [String: Record] else { return nil }
                records += overrides.filter { !connected.contains($0.key) }.map(\.value)
            }
        }
        var files = Set<URL>()
        for record in records {
            let kinds = ["Desktop", "Idle", "Linked"].filter { record[$0] != nil }
            guard !kinds.isEmpty else { return nil }
            for kind in kinds {
                guard let entry = record[kind] as? Record, let content = entry["Content"] as? Record,
                      let choices = content["Choices"] as? [Record] else { return nil }
                for choice in choices {
                    guard let references = choice["Files"] as? [Record] else { return nil }
                    for reference in references {
                        guard let path = reference["relative"] as? String, let url = URL(string: path),
                              url.isFileURL, url.path.hasPrefix("/") else { return nil }
                        files.insert(url.standardizedFileURL)
                    }
                }
            }
        }
        return files
    }
}
