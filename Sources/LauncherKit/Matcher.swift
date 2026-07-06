import Foundation

/// 评分排序：替代布尔子串过滤。每个查询词都必须命中（AND），
/// 命中质量决定分数：标题前缀 > 词首缩写（"gc"→Google Chrome）> 标题子串 > 其他字段子串；
/// 总分再加使用频率加成（Frecency）。纯函数，表驱动单测。
public enum Matcher {
    /// 空查询返回按 frecency 降序的原序稳定排列。
    public static func rank(_ candidates: [Candidate], query: String, frecency: [String: Double] = [:]) -> [Candidate] {
        let tokens = query.lowercased().split(separator: " ").map(String.init)
        let scored: [(candidate: Candidate, score: Double, index: Int)]
        if tokens.isEmpty {
            scored = candidates.enumerated().map { ($0.element, frecency[$0.element.usageKey] ?? 0, $0.offset) }
        } else {
            scored = candidates.enumerated().compactMap { index, candidate in
                guard let base = score(candidate, tokens: tokens) else { return nil }
                return (candidate, base + (frecency[candidate.usageKey] ?? 0), index)
            }
        }
        // Swift sort 不稳定：以原始下标作二级键保持稳定序。
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
            .map(\.candidate)
    }

    /// nil = 有查询词未命中。internal 供单测直接断言分档。
    static func score(_ candidate: Candidate, tokens: [String]) -> Double? {
        let title = candidate.title.lowercased()
        let initials = Self.initials(of: candidate.title)
        let rest = "\(candidate.subtitle) \(candidate.value)".lowercased()

        var total = 0.0
        for token in tokens {
            if title.hasPrefix(token) {
                total += 100
            } else if initials.hasPrefix(token) {
                total += 80
            } else if title.contains(token) {
                total += 60
            } else if rest.contains(token) {
                total += 30
            } else {
                return nil
            }
        }
        return total
    }

    /// 标题词首字母序列（小写）："Google Chrome" → "gc"，"QuickTime Player" → "qtp"
    /// （空格/-/_/. 分词 + camelCase 边界）。
    static func initials(of title: String) -> String {
        var result = ""
        var previousWasBoundary = true
        var previousWasLower = false
        for ch in title {
            if ch == " " || ch == "-" || ch == "_" || ch == "." {
                previousWasBoundary = true
                previousWasLower = false
                continue
            }
            if previousWasBoundary || (ch.isUppercase && previousWasLower) {
                result.append(Character(ch.lowercased()))
            }
            previousWasBoundary = false
            previousWasLower = ch.isLowercase
        }
        return result
    }
}
