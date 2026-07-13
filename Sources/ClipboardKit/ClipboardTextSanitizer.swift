import Foundation

public enum ClipboardTextSanitizer {
    /// 清理纯文本剪贴板里的终端控制序列与不可见杂字。
    /// 原则（对齐 Maccy 的内容保真哲学）：只有「完整且合法」的控制序列才整段剥离；
    /// 残缺/杂散的控制符只删自身，后续正文一律保留。宁可留下无害的可见杂字，
    /// 也不吞用户内容——旧实现 ESC+字母会连字母一起吞（"\u{1B}orch" → "rch"）、
    /// C1 串控制符找不到终止符时会吞掉剩余全文。
    public static func sanitize(_ string: String) -> String {
        var output = String.UnicodeScalarView()
        let scalars = string.unicodeScalars
        var index = scalars.startIndex

        while index < scalars.endIndex {
            let scalar = scalars[index]
            let next = scalars.index(after: index)

            switch scalar.value {
            case 0x1B, 0x241B:
                // 真实 ESC 与被终端渲染成可见 ␛（U+241B）的形态同规则处理
                //（fish commandline 复制会带出真实 ESC，tmux 网格复制带出 ␛）。
                if let end = wellFormedSequenceEnd(in: scalars, after: index) {
                    index = end
                } else {
                    // 不是完整序列：ESC 是杂散控制符丢弃自身；␛ 是可见字符，保留。
                    if scalar.value == 0x241B { output.append(scalar) }
                    index = next
                }
            case 0x0D:
                output.append("\n")
                index = next < scalars.endIndex && scalars[next].value == 0x0A
                    ? scalars.index(after: next)
                    : next
            case 0x09, 0x0A:
                output.append(scalar)
                index = next
            case 0xA0:
                // TUI 提示符（如 claude code 的「❯ 」）用 nbsp 防换行；粘贴回 shell 时
                // nbsp 不是分词符，命令与前缀粘成一个 token 报错。纯文本历史里
                // 视觉与语义都等价于空格，归一处理。
                output.append(" ")
                index = next
            default:
                if !isControl(scalar.value) {
                    output.append(scalar)
                }
                index = next
            }
        }

        return String(output)
    }

    /// introducer（ESC/␛）起是完整合法序列时返回序列结束后的位置；否则返回 nil，
    /// 由调用方只丢弃 introducer 本身。「合法」从严认定，避免把普通正文误当序列吞掉。
    private static func wellFormedSequenceEnd(
        in scalars: String.UnicodeScalarView,
        after escIndex: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index? {
        var index = scalars.index(after: escIndex)
        guard index < scalars.endIndex else { return nil }

        switch scalars[index].value {
        case 0x5B:
            // CSI：参数/中间字节（0x20–0x3F）后必须跟终结字节（0x40–0x7E）；
            // 中途出现其他字符（含中文、换行、ESC）即判为非序列。
            index = scalars.index(after: index)
            while index < scalars.endIndex {
                let value = scalars[index].value
                if (0x40...0x7E).contains(value) {
                    return scalars.index(after: index)
                }
                guard (0x20...0x3F).contains(value) else { return nil }
                index = scalars.index(after: index)
            }
            return nil
        case 0x5D, 0x50, 0x58, 0x5E, 0x5F:
            // OSC/DCS/SOS/PM/APC：必须有 BEL 或 ST 终止；找不到终止符时按非序列
            // 处理（旧实现此处吞到文末，超链接尾缺个 BEL 就丢光后面全部正文）。
            index = scalars.index(after: index)
            while index < scalars.endIndex {
                let value = scalars[index].value
                let after = scalars.index(after: index)
                if value == 0x07 || value == 0x9C {
                    return after
                }
                if value == 0x1B || value == 0x241B {
                    // ST = ESC \（␛ 渲染形态同理）；ESC 后不是 \ 则整段判非序列。
                    guard after < scalars.endIndex, scalars[after].value == 0x5C else { return nil }
                    return scalars.index(after: after)
                }
                index = after
            }
            return nil
        default:
            // 两字符序列（ESC 7、ESC ( B 等）不再识别：剪贴板文本里孤立 ESC
            // 远多于真实两字符序列，按序列吞会吃掉紧随的正文字符。
            return nil
        }
    }

    /// C0（保留 \t\n，\r 已单独归一）、DEL 与 C1。C1 里的 CSI/OSC（0x9B/0x9D 等）
    /// 在 UTF-8 剪贴板文本中几乎必是乱码残片而非活序列，只删自身、不吞后文。
    private static func isControl(_ value: UInt32) -> Bool {
        (value <= 0x1F) || value == 0x7F || (0x80...0x9F).contains(value)
    }
}
