import Darwin
import Foundation
import IOKit

public enum ChargeManagementMode: String, CaseIterable, Sendable {
    case off
    case hold80
    case range70To80
    case custom

    public var menuTitle: String {
        switch self {
        case .off: return "停用"
        case .hold80: return "维持电量在 80%"
        case .range70To80: return "维持在 70–80%"
        case .custom: return "自定义范围…"
        }
    }
}

public struct ChargeRange: Equatable, Sendable {
    public let lower: Int
    public let upper: Int

    public init(lower: Int, upper: Int) throws {
        guard (10...100).contains(lower), (10...100).contains(upper) else {
            throw BatteryChargeError.invalidRange("范围必须在 10–100% 之间")
        }
        guard lower < upper else {
            throw BatteryChargeError.invalidRange("下限必须小于上限")
        }
        self.lower = lower
        self.upper = upper
    }

    public var displayTitle: String { "\(lower)–\(upper)%" }
}

public enum ChargeTarget: Equatable, Sendable {
    case fixed(Int)
    case range(ChargeRange)

    var lower: Int {
        switch self {
        case .fixed(let value): return value
        case .range(let range): return range.lower
        }
    }

    var upper: Int {
        switch self {
        case .fixed(let value): return value
        case .range(let range): return range.upper
        }
    }

    public var displayTitle: String {
        switch self {
        case .fixed(let value): return "\(value)%"
        case .range(let range): return range.displayTitle
        }
    }
}

public struct ChargeManagementSelection: Equatable, Sendable {
    public let mode: ChargeManagementMode
    public let target: ChargeTarget?

    public init(mode: ChargeManagementMode, customRange: ChargeRange? = nil) throws {
        self.mode = mode
        switch mode {
        case .off:
            target = nil
        case .hold80:
            target = .fixed(80)
        case .range70To80:
            target = .range(try ChargeRange(lower: 70, upper: 80))
        case .custom:
            guard let customRange else {
                throw BatteryChargeError.invalidRange("自定义范围不能为空")
            }
            target = .range(customRange)
        }
    }

    public var statusTitle: String {
        switch (mode, target) {
        case (.off, _): return "停用"
        case (.hold80, _): return "维持 80%"
        case (.range70To80, _): return "维持 70–80%"
        case (.custom, .range(let range)): return "维持 \(range.displayTitle)"
        case (.custom, _): return "自定义范围未设置"
        }
    }
}

public struct BatterySnapshot: Equatable, Sendable {
    public let percent: Int
    public let isChargingEnabled: Bool
    public let isAdapterEnabled: Bool?
    public let canControlAdapter: Bool

    public init(
        percent: Int,
        isChargingEnabled: Bool,
        isAdapterEnabled: Bool? = nil,
        canControlAdapter: Bool = false
    ) {
        self.percent = percent
        self.isChargingEnabled = isChargingEnabled
        self.isAdapterEnabled = isAdapterEnabled
        self.canControlAdapter = canControlAdapter || isAdapterEnabled != nil
    }
}

public enum BatteryChargeAction: Equatable, Sendable {
    case noChange
    case setCharging(enabled: Bool)
    case setAdapter(enabled: Bool)
    case setChargingAndAdapter(chargingEnabled: Bool, adapterEnabled: Bool)
}

public enum ChargePolicy {
    public static func action(for selection: ChargeManagementSelection, snapshot: BatterySnapshot) -> BatteryChargeAction {
        guard let target = selection.target else {
            if snapshot.isChargingEnabled {
                if snapshot.canControlAdapter {
                    if snapshot.isAdapterEnabled == true { return .noChange }
                } else {
                    return .noChange
                }
            }
            if snapshot.canControlAdapter {
                return .setChargingAndAdapter(chargingEnabled: true, adapterEnabled: true)
            }
            return .setCharging(enabled: true)
        }

        if snapshot.percent > target.upper {
            if snapshot.canControlAdapter {
                if !snapshot.isChargingEnabled, snapshot.isAdapterEnabled == false { return .noChange }
                return .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: false)
            }
            guard snapshot.isChargingEnabled else { return .noChange }
            return .setCharging(enabled: false)
        }

        if snapshot.percent == target.upper {
            if snapshot.canControlAdapter {
                if !snapshot.isChargingEnabled, snapshot.isAdapterEnabled != false { return .noChange }
                return .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: true)
            }
            guard snapshot.isChargingEnabled else { return .noChange }
            return .setCharging(enabled: false)
        }

        if snapshot.percent < target.lower {
            if snapshot.canControlAdapter {
                guard !snapshot.isChargingEnabled || snapshot.isAdapterEnabled == false else { return .noChange }
                return .setChargingAndAdapter(chargingEnabled: true, adapterEnabled: true)
            }
            return snapshot.isChargingEnabled ? .noChange : .setCharging(enabled: true)
        }

        if snapshot.canControlAdapter, snapshot.isAdapterEnabled != true {
            return .setAdapter(enabled: true)
        }
        return .noChange
    }
}

public enum BatteryChargeError: Error, CustomStringConvertible, Equatable {
    case invalidRange(String)
    case smcServiceNotFound
    case smcOpenFailed(IOReturn)
    case smcCallFailed(operation: String, key: String, code: IOReturn)
    case smcOperationFailed(operation: String, key: String, result: UInt8, status: UInt8)
    case unsupportedSMCKeys
    case invalidSMCValue(key: String)
    case privilegedHelperUnavailable
    case privilegedCommandFailed(status: Int32, output: String)

    public var description: String {
        switch self {
        case .invalidRange(let message):
            return message
        case .smcServiceNotFound:
            return "未找到 AppleSMC 服务。充电管理仅支持可访问 AppleSMC 的 Apple Silicon MacBook。"
        case .smcOpenFailed(let code):
            return "打开 AppleSMC 失败：IOReturn \(code)"
        case .smcCallFailed(let operation, let key, let code):
            return "AppleSMC \(operation) \(key) 失败：IOReturn \(code)"
        case .smcOperationFailed(let operation, let key, let result, let status):
            return "AppleSMC \(operation) \(key) 被 SMC 拒绝：result \(result), status \(status)"
        case .unsupportedSMCKeys:
            return "当前固件不支持已知充电/电源输入控制 SMC key。"
        case .invalidSMCValue(let key):
            return "AppleSMC \(key) 返回了无法解析的数据。"
        case .privilegedHelperUnavailable:
            return "无法定位 Quill 可执行文件，不能请求管理员权限写入 SMC。"
        case .privilegedCommandFailed(let status, let output):
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "管理员权限写入 SMC 失败（exit \(status)）。"
            }
            return "管理员权限写入 SMC 失败（exit \(status)）：\n\(detail)"
        }
    }
}

public struct BatteryChargeController: Sendable {
    private let driver: SMCBatteryDriver
    private let privilegedExecutablePath: String?
    private let allowPrivilegedHelper: Bool

    public init(
        privilegedExecutablePath: String? = ProcessInfo.processInfo.arguments.first,
        allowPrivilegedHelper: Bool = true
    ) {
        self.driver = SMCBatteryDriver()
        self.privilegedExecutablePath = privilegedExecutablePath
        self.allowPrivilegedHelper = allowPrivilegedHelper
    }

    public func maintain(_ selection: ChargeManagementSelection) async throws -> String {
        do {
            return try await maintainDirect(selection)
        } catch let error as BatteryChargeError where allowPrivilegedHelper && error.canRetryWithPrivileges {
            return try await runPrivilegedMaintain(selection)
        }
    }

    private func maintainDirect(_ selection: ChargeManagementSelection) async throws -> String {
        let snapshot = try driver.snapshot()
        let action = ChargePolicy.action(for: selection, snapshot: snapshot)
        switch action {
        case .noChange:
            return noChangeMessage(snapshot: snapshot, selection: selection)
        case .setCharging(let enabled):
            try await setCharging(enabled: enabled)
            return chargingMessage(enabled: enabled, percent: snapshot.percent, selection: selection)
        case .setAdapter(let enabled):
            try await setAdapter(enabled: enabled)
            return adapterMessage(enabled: enabled, percent: snapshot.percent, selection: selection)
        case .setChargingAndAdapter(let chargingEnabled, let adapterEnabled):
            try await setChargingAndAdapter(chargingEnabled: chargingEnabled, adapterEnabled: adapterEnabled)
            if chargingEnabled, adapterEnabled {
                return "电量 \(snapshot.percent)%，已恢复电源输入并恢复充电（\(selection.statusTitle)）。"
            }
            if !chargingEnabled, !adapterEnabled {
                return "电量 \(snapshot.percent)%，已停止充电并切断电源输入，开始放电至区间内（\(selection.statusTitle)）。"
            }
            return "电量 \(snapshot.percent)%，已更新充电与电源输入状态（\(selection.statusTitle)）。"
        }
    }

    public func setChargingEnabled(_ enabled: Bool) async throws -> String {
        try await setCharging(enabled: enabled)
        return enabled ? "已恢复充电。" : "已停止充电。"
    }

    private func setCharging(enabled: Bool) async throws {
        do {
            try driver.setCharging(enabled: enabled)
        } catch let error as BatteryChargeError where allowPrivilegedHelper && error.canRetryWithPrivileges {
            try await runPrivilegedSetCharging(enabled: enabled)
        }
    }

    private func setAdapter(enabled: Bool) async throws {
        do {
            try driver.setAdapter(enabled: enabled)
        } catch let error as BatteryChargeError where allowPrivilegedHelper && error.canRetryWithPrivileges {
            try await runPrivilegedSetAdapter(enabled: enabled)
        }
    }

    private func setChargingAndAdapter(chargingEnabled: Bool, adapterEnabled: Bool) async throws {
        do {
            if adapterEnabled {
                try driver.setAdapter(enabled: true)
                try driver.setCharging(enabled: chargingEnabled)
            } else {
                try driver.setCharging(enabled: chargingEnabled)
                try driver.setAdapter(enabled: false)
            }
        } catch let error as BatteryChargeError where allowPrivilegedHelper && error.canRetryWithPrivileges {
            try await runPrivilegedSetChargingAndAdapter(chargingEnabled: chargingEnabled, adapterEnabled: adapterEnabled)
        }
    }

    private func runPrivilegedSetChargingAndAdapter(chargingEnabled: Bool, adapterEnabled: Bool) async throws {
        _ = try await runPrivileged(arguments: ["--battery-set-charging-and-adapter", chargingEnabled ? "on" : "off", adapterEnabled ? "on" : "off"])
    }

    private func runPrivilegedSetCharging(enabled: Bool) async throws {
        _ = try await runPrivileged(arguments: ["--battery-set-charging", enabled ? "on" : "off"])
    }

    private func runPrivilegedSetAdapter(enabled: Bool) async throws {
        _ = try await runPrivileged(arguments: ["--battery-set-adapter", enabled ? "on" : "off"])
    }

    private func runPrivilegedMaintain(_ selection: ChargeManagementSelection) async throws -> String {
        let output = try await runPrivileged(arguments: privilegedMaintainArguments(for: selection))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if output.isEmpty {
            return "管理员权限维护完成（\(selection.statusTitle)）。"
        }
        return output
    }

    private func privilegedMaintainArguments(for selection: ChargeManagementSelection) -> [String] {
        switch (selection.mode, selection.target) {
        case (.custom, .range(let range)):
            return ["--battery-maintain", selection.mode.rawValue, String(range.lower), String(range.upper)]
        default:
            return ["--battery-maintain", selection.mode.rawValue]
        }
    }

    private func runPrivileged(arguments: [String]) async throws -> String {
        guard let executable = privilegedExecutablePath, !executable.isEmpty else {
            throw BatteryChargeError.privilegedHelperUnavailable
        }
        let command = ([executable] + arguments).map(shellQuote).joined(separator: " ")
        let script = "do shell script \(appleScriptString(command)) with administrator privileges"
        let result = await runProcess(executable: "/usr/bin/osascript", arguments: ["-e", script], timeout: 120)
        guard result.status == 0 else {
            throw BatteryChargeError.privilegedCommandFailed(status: result.status, output: result.output)
        }
        return result.output
    }

    private func noChangeMessage(snapshot: BatterySnapshot, selection: ChargeManagementSelection) -> String {
        if let target = selection.target,
           snapshot.percent >= target.upper,
           !snapshot.isChargingEnabled,
           snapshot.isAdapterEnabled == false {
            return "电量 \(snapshot.percent)%，正在从电池放电至 \(target.displayTitle)（\(selection.statusTitle)）。"
        }
        if !snapshot.isChargingEnabled {
            return "电量 \(snapshot.percent)%，已停止充电（\(selection.statusTitle)）。"
        }
        return "电量 \(snapshot.percent)%，充电状态无需变更（\(selection.statusTitle)）。"
    }

    private func chargingMessage(enabled: Bool, percent: Int, selection: ChargeManagementSelection) -> String {
        enabled
            ? "电量 \(percent)%，已恢复充电（\(selection.statusTitle)）。"
            : "电量 \(percent)%，已停止充电（\(selection.statusTitle)）。"
    }

    private func adapterMessage(enabled: Bool, percent: Int, selection: ChargeManagementSelection) -> String {
        enabled
            ? "电量 \(percent)%，已恢复电源输入（\(selection.statusTitle)）。"
            : "电量 \(percent)%，已切断电源输入，开始从电池放电（\(selection.statusTitle)）。"
    }
}

private extension BatteryChargeError {
    var canRetryWithPrivileges: Bool {
        switch self {
        case .smcOpenFailed, .smcCallFailed, .smcOperationFailed:
            return true
        default:
            return false
        }
    }
}

public struct SMCBatteryDriver: Sendable {
    public init() {}

    public func snapshot() throws -> BatterySnapshot {
        let smc = try AppleSMCConnection()
        let percentBytes = try smc.read(key: "BUIC")
        guard let first = percentBytes.first else { throw BatteryChargeError.invalidSMCValue(key: "BUIC") }
        let charging = try chargingControl(using: smc)
        let adapters = adapterControls(using: smc)
        let adapterEnabled = adapters.lazy.compactMap { try? $0.isEnabled(using: smc) }.first
        return BatterySnapshot(
            percent: Int(first),
            isChargingEnabled: try charging.isEnabled(using: smc),
            isAdapterEnabled: adapterEnabled,
            canControlAdapter: !adapters.isEmpty
        )
    }

    public func setCharging(enabled: Bool) throws {
        let smc = try AppleSMCConnection()
        let charging = try chargingControl(using: smc)
        try charging.set(enabled: enabled, using: smc)
    }

    public func setAdapter(enabled: Bool) throws {
        let smc = try AppleSMCConnection()
        let adapters = adapterControls(using: smc)
        guard !adapters.isEmpty else {
            throw BatteryChargeError.unsupportedSMCKeys
        }
        var lastError: Error?
        for adapter in adapters {
            do {
                try adapter.set(enabled: enabled, using: smc)
                return
            } catch {
                lastError = error
            }
        }
        throw lastError ?? BatteryChargeError.unsupportedSMCKeys
    }

    private func chargingControl(using smc: AppleSMCConnection) throws -> ChargingControl {
        if smc.canRead(key: "CHTE") {
            return .tahoe
        }
        if smc.canRead(key: "CH0B"), smc.canRead(key: "CH0C") {
            return .legacy
        }
        throw BatteryChargeError.unsupportedSMCKeys
    }

    private func adapterControls(using smc: AppleSMCConnection) -> [AdapterControl] {
        AdapterControl.allCases.filter { smc.canRead(key: $0.key) }
    }
}

private enum ChargingControl {
    case tahoe
    case legacy

    func isEnabled(using smc: AppleSMCConnection) throws -> Bool {
        switch self {
        case .tahoe:
            return try smc.read(key: "CHTE") == [0x00, 0x00, 0x00, 0x00]
        case .legacy:
            let bytes = try smc.read(key: "CH0B")
            guard let first = bytes.first else { throw BatteryChargeError.invalidSMCValue(key: "CH0B") }
            return first == 0x00
        }
    }

    func set(enabled: Bool, using smc: AppleSMCConnection) throws {
        switch self {
        case .tahoe:
            try smc.write(key: "CHTE", bytes: enabled ? [0x00, 0x00, 0x00, 0x00] : [0x01, 0x00, 0x00, 0x00])
        case .legacy:
            let value: UInt8 = enabled ? 0x00 : 0x02
            try smc.write(key: "CH0B", bytes: [value])
            try smc.write(key: "CH0C", bytes: [value])
        }
    }
}

private enum AdapterControl: CaseIterable {
    case ch0i
    case ch0j
    case chie

    var key: String {
        switch self {
        case .ch0i: return "CH0I"
        case .ch0j: return "CH0J"
        case .chie: return "CHIE"
        }
    }

    private var disabledValue: UInt8 {
        switch self {
        case .ch0i, .ch0j: return 0x01
        case .chie: return 0x08
        }
    }

    func isEnabled(using smc: AppleSMCConnection) throws -> Bool {
        let bytes = try smc.read(key: key)
        guard let first = bytes.first else { throw BatteryChargeError.invalidSMCValue(key: key) }
        return first == 0x00
    }

    func set(enabled: Bool, using smc: AppleSMCConnection) throws {
        try smc.write(key: key, bytes: [enabled ? 0x00 : disabledValue])
    }
}

private final class AppleSMCConnection {
    private var connection: io_connect_t = 0

    init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw BatteryChargeError.smcServiceNotFound }
        defer { IOObjectRelease(service) }
        let result = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard result == kIOReturnSuccess else { throw BatteryChargeError.smcOpenFailed(result) }
    }

    deinit {
        if connection != 0 {
            IOServiceClose(connection)
        }
    }

    func canRead(key: String) -> Bool {
        (try? keyInfo(key: key)) != nil
    }

    func read(key: String) throws -> [UInt8] {
        let info = try keyInfo(key: key)
        var input = SMCParamStruct()
        input.key = fourCC(key)
        input.keyInfo.dataSize = info.dataSize
        input.data8 = SMCCommand.readBytes.rawValue
        let output = try call(&input, operation: "read", key: key)
        return bytes(from: output, count: Int(info.dataSize))
    }

    func write(key: String, bytes value: [UInt8]) throws {
        var input = SMCParamStruct()
        input.key = fourCC(key)
        input.keyInfo.dataSize = UInt32(value.count)
        input.data8 = SMCCommand.writeBytes.rawValue
        writeBytes(value, to: &input)
        _ = try call(&input, operation: "write", key: key)
    }

    private func keyInfo(key: String) throws -> SMCKeyInfoData {
        var input = SMCParamStruct()
        input.key = fourCC(key)
        input.data8 = SMCCommand.readKeyInfo.rawValue
        return try call(&input, operation: "keyInfo", key: key).keyInfo
    }

    private func call(_ input: inout SMCParamStruct, operation: String, key: String) throws -> SMCParamStruct {
        var output = SMCParamStruct()
        var outputSize = MemoryLayout<SMCParamStruct>.stride
        let result = IOConnectCallStructMethod(
            connection,
            2,
            &input,
            MemoryLayout<SMCParamStruct>.stride,
            &output,
            &outputSize
        )
        guard result == kIOReturnSuccess else {
            throw BatteryChargeError.smcCallFailed(operation: operation, key: key, code: result)
        }
        guard output.result == 0, output.status == 0 else {
            throw BatteryChargeError.smcOperationFailed(
                operation: operation,
                key: key,
                result: output.result,
                status: output.status
            )
        }
        return output
    }
}

private enum SMCCommand: UInt8 {
    case readBytes = 5
    case writeBytes = 6
    case readKeyInfo = 9
}

private struct SMCVersion {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

private struct SMCPLimitData {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}

private struct SMCKeyInfoData {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
}

private struct SMCParamStruct {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var pLimitData = SMCPLimitData()
    var keyInfo = SMCKeyInfoData()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = SMCBytes()
}

private struct SMCBytes {
    var b00: UInt8 = 0; var b01: UInt8 = 0; var b02: UInt8 = 0; var b03: UInt8 = 0
    var b04: UInt8 = 0; var b05: UInt8 = 0; var b06: UInt8 = 0; var b07: UInt8 = 0
    var b08: UInt8 = 0; var b09: UInt8 = 0; var b10: UInt8 = 0; var b11: UInt8 = 0
    var b12: UInt8 = 0; var b13: UInt8 = 0; var b14: UInt8 = 0; var b15: UInt8 = 0
    var b16: UInt8 = 0; var b17: UInt8 = 0; var b18: UInt8 = 0; var b19: UInt8 = 0
    var b20: UInt8 = 0; var b21: UInt8 = 0; var b22: UInt8 = 0; var b23: UInt8 = 0
    var b24: UInt8 = 0; var b25: UInt8 = 0; var b26: UInt8 = 0; var b27: UInt8 = 0
    var b28: UInt8 = 0; var b29: UInt8 = 0; var b30: UInt8 = 0; var b31: UInt8 = 0
}

private func fourCC(_ key: String) -> UInt32 {
    var value: UInt32 = 0
    for byte in key.utf8.prefix(4) {
        value = (value << 8) | UInt32(byte)
    }
    return value
}

private func bytes(from output: SMCParamStruct, count: Int) -> [UInt8] {
    withUnsafeBytes(of: output.bytes) { raw in
        Array(raw.prefix(min(count, 32)))
    }
}

private func writeBytes(_ value: [UInt8], to input: inout SMCParamStruct) {
    withUnsafeMutableBytes(of: &input.bytes) { raw in
        for (index, byte) in value.prefix(32).enumerated() {
            raw[index] = byte
        }
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func appleScriptString(_ value: String) -> String {
    "\"" + value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

private func runProcess(executable: String, arguments: [String], timeout: TimeInterval) async -> (status: Int32, output: String) {
    let process = Process()
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = outPipe
    process.standardError = errPipe
    do {
        try process.run()
    } catch {
        return (-1, error.localizedDescription)
    }
    let started = Date()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            while process.isRunning && Date().timeIntervalSince(started) < timeout {
                usleep(50_000)
            }
            if process.isRunning {
                process.terminate()
                usleep(200_000)
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
            continuation.resume()
        }
    }
    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (process.terminationStatus, [out, err].filter { !$0.isEmpty }.joined(separator: "\n"))
}
