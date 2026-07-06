import Foundation

/// 使用频率加成：次数取对数（防高频霸榜）× 半衰期 14 天的时间衰减 × 档位系数。
/// 一次新近使用 ≈ +28（介于「其他字段子串 30」与「标题子串 60」之间）；
/// 高频常用项（count≈10）≈ +96，可越过陌生项的标题前缀档。纯函数，单测锁单调性。
enum Frecency {
    static let halfLifeDays = 14.0
    static let scale = 40.0

    static func boost(count: Int, lastUsed: Date, now: Date) -> Double {
        guard count > 0 else { return 0 }
        let ageDays = max(0, now.timeIntervalSince(lastUsed) / 86400)
        return log(1 + Double(count)) * pow(0.5, ageDays / halfLifeDays) * scale
    }
}
