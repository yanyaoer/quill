import CryptoKit
import Foundation
import Security
@preconcurrency import XPC

public enum BatteryHelperIPC {
    public static let serviceName = "com.yanyao.quill.battery-helper"
    public static let appSigningIdentifier = "com.yanyao.quill"
    public static let helperSigningIdentifier = "com.yanyao.quill.battery-helper"
    public static let protocolVersion: Int64 = 1

    public static func call(
        operation: String,
        selection: ChargeManagementSelection? = nil,
        timeout: TimeInterval = 10
    ) async throws -> String {
        let connection = xpc_connection_create_mach_service(
            serviceName,
            nil,
            UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED)
        )
        let requirement = try ownCertificateRequirement(identifier: helperSigningIdentifier)
        guard xpc_connection_set_peer_code_signing_requirement(connection, requirement) == 0 else {
            throw BatteryChargeError.privilegedHelperUnavailable
        }

        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_int64(message, "version", protocolVersion)
        xpc_dictionary_set_string(message, "operation", operation)
        if let selection {
            xpc_dictionary_set_string(message, "mode", selection.mode.rawValue)
            if case .range(let range) = selection.target {
                xpc_dictionary_set_int64(message, "lower", Int64(range.lower))
                xpc_dictionary_set_int64(message, "upper", Int64(range.upper))
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let reply = BatteryHelperReply(continuation)
            xpc_connection_set_event_handler(connection) { _ in }
            xpc_connection_activate(connection)
            xpc_connection_send_message_with_reply(connection, message, nil) { response in
                defer { xpc_connection_cancel(connection) }
                guard xpc_get_type(response) == XPC_TYPE_DICTIONARY else {
                    reply.finish(.failure(BatteryChargeError.privilegedHelperUnavailable))
                    return
                }
                guard xpc_dictionary_get_int64(response, "version") == protocolVersion else {
                    reply.finish(.failure(BatteryChargeError.privilegedHelperFailed("后台服务协议版本不兼容，请重新安装后台服务。")))
                    return
                }
                if xpc_dictionary_get_bool(response, "ok") {
                    reply.finish(.success(string(in: response, key: "output") ?? "后台服务已就绪。"))
                } else {
                    reply.finish(.failure(BatteryChargeError.privilegedHelperFailed(
                        string(in: response, key: "error") ?? "后台服务返回未知错误。"
                    )))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                xpc_connection_cancel(connection)
                reply.finish(.failure(BatteryChargeError.privilegedHelperUnavailable))
            }
        }
    }

    public static func ownCertificateRequirement(identifier: String) throws -> String {
        guard identifier.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil else {
            throw BatteryChargeError.privilegedHelperSigningUnavailable
        }

        var dynamicCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &dynamicCode) == errSecSuccess, let dynamicCode else {
            throw BatteryChargeError.privilegedHelperSigningUnavailable
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(dynamicCode, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            throw BatteryChargeError.privilegedHelperSigningUnavailable
        }
        var signingInfo: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &signingInfo
        ) == errSecSuccess,
        let info = signingInfo as? [String: Any],
        let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
        let certificate = certificates.first else {
            throw BatteryChargeError.privilegedHelperSigningUnavailable
        }
        let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data)
        let fingerprint = digest.map { String(format: "%02X", $0) }.joined()
        return #"identifier "\#(identifier)" and certificate leaf = H"\#(fingerprint)""#
    }

    private static func string(in dictionary: xpc_object_t, key: String) -> String? {
        guard let value = xpc_dictionary_get_string(dictionary, key) else { return nil }
        return String(cString: value)
    }
}

private final class BatteryHelperReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?

    init(_ continuation: CheckedContinuation<String, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<String, Error>) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: result)
    }
}
