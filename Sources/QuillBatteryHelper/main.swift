import BatteryKit
import Darwin
import Foundation
@preconcurrency import XPC

guard geteuid() == 0 else {
    fputs("quill-battery-helper must run as root\n", stderr)
    exit(1)
}

guard CommandLine.arguments.count == 3,
      CommandLine.arguments[1] == "--allowed-uid",
      let allowedUID = uid_t(CommandLine.arguments[2]),
      allowedUID > 0 else {
    fputs("quill-battery-helper requires --allowed-uid <uid>\n", stderr)
    exit(2)
}

let clientRequirement: String
do {
    clientRequirement = try BatteryHelperIPC.ownCertificateRequirement(
        identifier: BatteryHelperIPC.appSigningIdentifier
    )
} catch {
    fputs("cannot build client signing requirement: \(error)\n", stderr)
    exit(1)
}

let queue = DispatchQueue(label: BatteryHelperIPC.serviceName)
let listener = xpc_connection_create_mach_service(
    BatteryHelperIPC.serviceName,
    queue,
    UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER)
)
guard xpc_connection_set_peer_code_signing_requirement(listener, clientRequirement) == 0 else {
    fputs("cannot enforce client signing requirement\n", stderr)
    exit(1)
}

let operationLock = NSLock()
xpc_connection_set_event_handler(listener) { event in
    guard xpc_get_type(event) == XPC_TYPE_CONNECTION else { return }
    let peer = event
    guard xpc_connection_get_euid(peer) == allowedUID else {
        xpc_connection_cancel(peer)
        return
    }
    xpc_connection_set_event_handler(peer) { message in
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY,
              let reply = xpc_dictionary_create_reply(message) else { return }

        xpc_dictionary_set_int64(reply, "version", BatteryHelperIPC.protocolVersion)
        guard xpc_dictionary_get_int64(message, "version") == BatteryHelperIPC.protocolVersion else {
            xpc_dictionary_set_string(reply, "error", "不兼容的请求协议。")
            xpc_connection_send_message(peer, reply)
            return
        }
        guard let operationValue = xpc_dictionary_get_string(message, "operation") else {
            xpc_dictionary_set_string(reply, "error", "缺少 operation。")
            xpc_connection_send_message(peer, reply)
            return
        }

        let operation = String(cString: operationValue)
        if operation == "ping" {
            xpc_dictionary_set_bool(reply, "ok", true)
            xpc_dictionary_set_string(reply, "output", "后台服务已就绪。")
            xpc_connection_send_message(peer, reply)
            return
        }
        guard operation == "maintain" else {
            xpc_dictionary_set_string(reply, "error", "不支持的 operation。")
            xpc_connection_send_message(peer, reply)
            return
        }

        do {
            guard let modeValue = xpc_dictionary_get_string(message, "mode"),
                  let mode = ChargeManagementMode(rawValue: String(cString: modeValue)) else {
                throw BatteryChargeError.invalidRange("无效的充电管理模式。")
            }
            let customRange: ChargeRange?
            if mode == .custom {
                customRange = try ChargeRange(
                    lower: Int(xpc_dictionary_get_int64(message, "lower")),
                    upper: Int(xpc_dictionary_get_int64(message, "upper"))
                )
            } else {
                customRange = nil
            }
            let selection = try ChargeManagementSelection(mode: mode, customRange: customRange)

            operationLock.lock()
            defer { operationLock.unlock() }
            let semaphore = DispatchSemaphore(value: 0)
            var result: Result<String, Error>?
            Task {
                do {
                    result = .success(try await BatteryChargeController(allowPrivilegedHelper: false).maintain(selection))
                } catch {
                    result = .failure(error)
                }
                semaphore.signal()
            }
            semaphore.wait()
            switch result {
            case .success(let output):
                xpc_dictionary_set_bool(reply, "ok", true)
                xpc_dictionary_set_string(reply, "output", output)
            case .failure(let error):
                xpc_dictionary_set_string(reply, "error", "\(error)")
            case .none:
                xpc_dictionary_set_string(reply, "error", "后台维护任务未返回。")
            }
        } catch {
            xpc_dictionary_set_string(reply, "error", "\(error)")
        }
        xpc_connection_send_message(peer, reply)
    }
    xpc_connection_activate(peer)
}
xpc_connection_activate(listener)
dispatchMain()
