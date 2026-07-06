import Foundation

// MARK: - 模型

public enum CandidateKind: String, Sendable {
    case app
    case shortcut
    case pass
    case special
    case shell
}

public struct Candidate: Equatable, Sendable {
    public let kind: CandidateKind
    public let title: String
    public let subtitle: String
    /// 动作载荷：app 名 / shortcut 名 / pass 条目路径 / shell 命令。
    public let value: String
    /// 来源 id（CandidateSource.id）；(source, sourceID) 是索引与 frecency 的主键。
    public let source: String
    public let sourceID: String

    public init(kind: CandidateKind, title: String, subtitle: String, value: String, source: String, sourceID: String) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.value = value
        self.source = source
        self.sourceID = sourceID
    }

    var searchText: String {
        "\(title) \(subtitle) \(value)".lowercased()
    }

    public var usageKey: String {
        "\(source)\u{1f}\(sourceID)"
    }
}

public struct PassField: Equatable, Sendable {
    public let title: String
    public let value: String

    public init(title: String, value: String) {
        self.title = title
        self.value = value
    }
}

/// 执行结果 → UI 的下一步动作。
public enum ActionOutcome: Sendable {
    /// 完成（app 已打开 / 命令已发出 / 值已复制），收窗。
    case dismiss
    /// pass 条目已解密：进入字段选择（只显示字段名，选中复制）。
    case passFields(passName: String, fields: [PassField])
    /// 失败：面板保持打开，显示消息。
    case failure(String)
}
