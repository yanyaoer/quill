import AppKit
import SafariServices

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = request?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        let rawURL = message?["url"] as? String

        let opened: Bool
        if message?["action"] as? String == "playBili",
           let rawURL,
           let bridgeURL = BiliURL.bridgeURL(for: rawURL) {
            opened = NSWorkspace.shared.open(bridgeURL)
        } else {
            opened = false
        }

        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: ["opened": opened]]
        context.completeRequest(returningItems: [response])
    }
}
