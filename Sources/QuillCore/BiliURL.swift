import Foundation

public enum BiliURL {
    public static let bridgeScheme = "quill-bili"

    public static func validated(_ rawValue: String) -> URL? {
        guard !rawValue.isEmpty,
              rawValue.utf8.count <= 8_192,
              let url = URL(string: rawValue),
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              let host = url.host?.lowercased(),
              isAllowedHost(host) else {
            return nil
        }
        return url
    }

    public static func bridgeURL(for rawValue: String) -> URL? {
        guard let target = validated(rawValue) else { return nil }
        var components = URLComponents()
        components.scheme = bridgeScheme
        components.host = "play"
        components.queryItems = [URLQueryItem(name: "url", value: target.absoluteString)]
        return components.url
    }

    public static func target(fromBridgeURL bridgeURL: URL) -> URL? {
        guard bridgeURL.scheme?.lowercased() == bridgeScheme,
              bridgeURL.host?.lowercased() == "play",
              bridgeURL.user == nil,
              bridgeURL.password == nil,
              bridgeURL.port == nil,
              bridgeURL.path.isEmpty,
              bridgeURL.fragment == nil,
              let items = URLComponents(url: bridgeURL, resolvingAgainstBaseURL: false)?.queryItems,
              items.count == 1,
              items[0].name == "url",
              let rawValue = items[0].value else {
            return nil
        }
        return validated(rawValue)
    }

    private static func isAllowedHost(_ host: String) -> Bool {
        host == "bilibili.com" || host.hasSuffix(".bilibili.com") ||
            host == "b23.tv" || host.hasSuffix(".b23.tv")
    }
}
