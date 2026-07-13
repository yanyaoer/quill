import BatteryKit
import Darwin
import Foundation

enum BatteryHelperInstaller {
    private static let label = BatteryHelperIPC.serviceName
    private static let installedExecutable = "/Library/PrivilegedHelperTools/\(label)"
    private static let installedPlist = "/Library/LaunchDaemons/\(label).plist"

    static func isAvailable() async -> Bool {
        (try? await BatteryHelperIPC.call(operation: "ping", timeout: 2)) != nil
    }

    /// The only administrator prompt in the battery workflow. Normal maintenance uses the
    /// narrowly scoped helper and never invokes a shell or asks for credentials.
    static func install() async throws {
        _ = try BatteryHelperIPC.ownCertificateRequirement(identifier: BatteryHelperIPC.appSigningIdentifier)
        guard Bundle.main.bundlePath.hasSuffix(".app"),
              let executable = Bundle.main.executablePath else {
            throw BatteryChargeError.privilegedHelperUnavailable
        }
        let command = [executable, "--battery-install-helper", String(getuid())]
            .map(shellQuote)
            .joined(separator: " ")
        let script = "do shell script \(appleScriptString(command)) with administrator privileges"
        let result = await runProcess(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            timeout: 120
        )
        guard result.status == 0 else {
            throw BatteryChargeError.privilegedHelperFailed(result.output.isEmpty ? "安装被取消或失败。" : result.output)
        }
        guard await isAvailable() else {
            throw BatteryChargeError.privilegedHelperFailed("服务已安装，但启动检查失败。")
        }
    }

    static func installBundledHelperAsRoot(allowedUID: uid_t) throws {
        guard geteuid() == 0 else {
            throw InstallError("后台服务安装入口必须以 root 运行。")
        }
        guard allowedUID > 0, getpwuid(allowedUID) != nil else {
            throw InstallError("后台服务安装用户 UID 无效。")
        }
        _ = try BatteryHelperIPC.ownCertificateRequirement(identifier: BatteryHelperIPC.appSigningIdentifier)

        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let sourceExecutable = contents
            .appendingPathComponent("Library/PrivilegedHelperTools", isDirectory: true)
            .appendingPathComponent(label)
        let sourcePlist = contents
            .appendingPathComponent("Library/LaunchDaemons", isDirectory: true)
            .appendingPathComponent("\(label).plist")
        guard FileManager.default.isExecutableFile(atPath: sourceExecutable.path),
              FileManager.default.fileExists(atPath: sourcePlist.path) else {
            throw InstallError("App bundle 中缺少后台服务文件。")
        }

        try validatePlist(at: sourcePlist)
        try runChecked("/usr/bin/codesign", ["--verify", "--deep", "--strict", Bundle.main.bundlePath])
        _ = try? runChecked("/bin/launchctl", ["bootout", "system/\(label)"])
        try runChecked("/bin/mkdir", ["-p", "/Library/PrivilegedHelperTools"])
        try runChecked("/usr/bin/install", ["-o", "root", "-g", "wheel", "-m", "755", sourceExecutable.path, installedExecutable])
        try installPlist(from: sourcePlist, allowedUID: allowedUID)
        try runChecked("/bin/launchctl", ["bootstrap", "system", installedPlist])
        try runChecked("/bin/launchctl", ["kickstart", "-k", "system/\(label)"])
        print("后台电池服务已安装。")
    }

    private static func validatePlist(at url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["Label"] as? String == label,
              plist["ProgramArguments"] as? [String] == [installedExecutable],
              let services = plist["MachServices"] as? [String: Any],
              services[label] as? Bool == true else {
            throw InstallError("后台服务 plist 内容无效。")
        }
    }

    private static func installPlist(from source: URL, allowedUID: uid_t) throws {
        let data = try Data(contentsOf: source)
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw InstallError("后台服务 plist 内容无效。")
        }
        plist["ProgramArguments"] = [installedExecutable, "--allowed-uid", String(allowedUID)]
        let installedData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let temporary = URL(fileURLWithPath: "\(installedPlist).new")
        try? FileManager.default.removeItem(at: temporary)
        try installedData.write(to: temporary, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try runChecked("/usr/bin/install", ["-o", "root", "-g", "wheel", "-m", "644", temporary.path, installedPlist])
    }

    @discardableResult
    private static func runChecked(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let output = [stdout, stderr]
            .map { String(data: $0.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "" }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard process.terminationStatus == 0 else {
            throw InstallError("\(executable) 失败（exit \(process.terminationStatus)）：\(output)")
        }
        return output
    }
}

private struct InstallError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func appleScriptString(_ value: String) -> String {
    "\"" + value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

private func runProcess(
    executable: String,
    arguments: [String],
    timeout: TimeInterval
) async -> (status: Int32, output: String) {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            let process = Process()
            let stdout = Pipe()
            let stderr = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = stdout
            process.standardError = stderr
            do {
                try process.run()
            } catch {
                continuation.resume(returning: (-1, error.localizedDescription))
                return
            }
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning, Date() < deadline { usleep(50_000) }
            if process.isRunning {
                process.terminate()
                usleep(200_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
            let output = [stdout, stderr]
                .map { String(data: $0.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "" }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            continuation.resume(returning: (process.terminationStatus, output))
        }
    }
}
