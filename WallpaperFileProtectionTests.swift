import Foundation

@main
struct WallpaperFileProtectionTests {
    typealias Record = WallpaperFileProtection.Record

    static func url(_ name: String) -> URL {
        URL(fileURLWithPath: "/wallpaper-fixtures/\(name).png")
    }

    static func assignment(_ name: String, kind: String = "Desktop") -> Record {
        [kind: ["Content": ["Choices": [["Files": [["relative": url(name).absoluteString]]]]]]]
    }

    static func monitor(_ name: String, current: String, spaces: [String]) -> Record {
        ["Display Identifier": name, "Current Space": ["uuid": current],
         "Spaces": spaces.map { ["uuid": $0] }]
    }

    static func main() {
        let monitors = [monitor("Main", current: "", spaces: ["", "inactive"]),
                        monitor("external", current: "second", spaces: ["second"])]
        let spaces: [String: Record] = [
            "": ["Displays": ["primary": assignment("current"),
                              "external": assignment("wrong display")]],
            "inactive": ["Default": assignment("space default"),
                         "Displays": ["primary": assignment("inactive desktop")]],
            "second": ["Displays": ["external": assignment("second desktop")]],
            "removed": ["Default": assignment("obsolete default"),
                        "Displays": ["primary": assignment("obsolete desktop"),
                                     "unplugged": assignment("unplugged desktop")]]
        ]
        let index: Record = ["SystemDefault": assignment("system default"),
                             "Displays": ["primary": assignment("primary default"),
                                          "unplugged": assignment("unplugged default")],
                             "AllSpacesAndDisplays": assignment("screen saver", kind: "Idle"),
                             "Spaces": spaces]
        let expected = Set(["current", "space default", "inactive desktop", "second desktop",
                            "unplugged desktop", "system default", "primary default",
                            "unplugged default", "screen saver"].map(url))
        let actual = WallpaperFileProtection.assignedURLs(in: index, monitors: monitors, main: "primary")
        guard actual == expected else {
            print("FAIL: expected protected wallpaper assignments, got \(String(describing: actual))")
            exit(1)
        }
        print("PASS: inactive desktops and disconnected displays are protected; stale and mismatched assignments are excluded")

        func replacingSpace(_ id: String, with record: Record) -> Record {
            var modified = spaces
            modified[id] = record
            return ["Spaces": modified]
        }
        let unknownFile: Record = ["Desktop": ["Content": ["Choices": [["Files": [["bookmark": "unknown"]]]]]]]
        let malformed: [(String, Record)] = [
            ("unknown file reference", ["SystemDefault": unknownFile]),
            ("invalid global assignment", ["AllSpacesAndDisplays": "unknown"]),
            ("invalid live display overrides", replacingSpace("inactive", with: ["Displays": "unknown"])),
            ("invalid live default assignment", replacingSpace("inactive", with: ["Default": "unknown"])),
            ("unreadable overrides for disconnected displays", replacingSpace("removed", with: ["Displays": "unknown"]))
        ]
        var failures = 0
        for (name, changes) in malformed {
            let broken = index.merging(changes) { _, new in new }
            if WallpaperFileProtection.assignedURLs(in: broken, monitors: monitors, main: "primary") != nil {
                failures += 1
                print("FAIL: \(name) must prevent cleanup")
            }
        }
        guard failures == 0 else { exit(1) }
        print("PASS: unrecognized assignment data prevents cleanup")
    }
}
