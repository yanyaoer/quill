import Foundation

/// 外部命令执行（阻塞式；async 调用方经 runBlocking 包装）。
enum ProcessRunner {
    @discardableResult
    static func run(
        _ executable: String,
        _ arguments: [String] = [],
        environment: [String: String]? = nil,
        wait: Bool = true
    ) throws -> (stdout: String, stderr: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let out = wait ? Pipe() : nil
        let err = wait ? Pipe() : nil
        process.standardOutput = out
        process.standardError = err

        try process.run()
        guard wait else {
            return ("", "", 0)
        }

        process.waitUntilExit()
        let stdout = out.flatMap { String(data: $0.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) } ?? ""
        let stderr = err.flatMap { String(data: $0.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) } ?? ""
        return (stdout, stderr, process.terminationStatus)
    }

    static func commandExists(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    static func firstExecutable(named name: String, extraPaths: [String] = []) -> String? {
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let paths = extraPaths + envPath.split(separator: ":").map(String.init)
        for dir in paths {
            let path = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
}

func stableUnique<T>(_ values: [T], key: (T) -> String) -> [T] {
    var seen = Set<String>()
    var result: [T] = []
    for value in values where seen.insert(key(value)).inserted {
        result.append(value)
    }
    return result
}
