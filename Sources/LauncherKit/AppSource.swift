import AppKit

/// macOS 应用目录扫描；appURL 供 ActionRunner 打开时解析。
struct AppSource: CandidateSource {
    let id = "app"

    static let appDirectories: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "/Applications",
            "\(home)/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices/Applications"
        ]
    }()

    func fetch() async -> [Candidate] {
        await runBlocking {
            Self.listAppNames().map { appName in
                Candidate(
                    kind: .app,
                    title: String(appName.dropLast(4)),
                    subtitle: "App",
                    value: appName,
                    source: id,
                    sourceID: appName
                )
            }
        }
    }

    static func listAppNames() -> [String] {
        let fileManager = FileManager.default
        var names: [String] = []
        for dir in appDirectories {
            guard let entries = try? fileManager.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                names.append(entry)
            }
        }
        return stableUnique(names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) { $0 }
    }

    static func appURL(named appNameOrBundle: String) -> URL? {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: appNameOrBundle) {
            return URL(fileURLWithPath: appNameOrBundle)
        }

        let bundleName = appNameOrBundle.hasSuffix(".app") ? appNameOrBundle : "\(appNameOrBundle).app"
        for dir in appDirectories {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(bundleName)
            if fileManager.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }
}
