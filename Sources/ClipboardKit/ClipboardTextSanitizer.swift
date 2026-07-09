import Foundation

public enum ClipboardTextSanitizer {
    /// Strip terminal/private control sequences from plain text clipboard payloads.
    /// Formatting has already been flattened by NSPasteboard; this removes bytes that
    /// should not become visible or executable when the history item is pasted later.
    public static func sanitize(_ string: String) -> String {
        var output = String.UnicodeScalarView()
        let scalars = string.unicodeScalars
        var index = scalars.startIndex

        while index < scalars.endIndex {
            let scalar = scalars[index]
            let value = scalar.value

            switch value {
            case 0x1B:
                index = skipEscapeSequence(in: scalars, from: scalars.index(after: index))
            case 0x241B:
                let next = scalars.index(after: index)
                if next < scalars.endIndex, startsEscapeSequence(scalars[next].value) {
                    index = skipEscapeSequence(in: scalars, from: next)
                } else {
                    output.append(scalar)
                    index = next
                }
            case 0x9B:
                index = skipCSI(in: scalars, from: scalars.index(after: index))
            case 0x90, 0x98, 0x9D, 0x9E, 0x9F:
                index = skipStringControl(in: scalars, from: scalars.index(after: index))
            case 0x0D:
                output.append("\n")
                let next = scalars.index(after: index)
                index = next < scalars.endIndex && scalars[next].value == 0x0A
                    ? scalars.index(after: next)
                    : next
            case 0x09, 0x0A:
                output.append(scalar)
                index = scalars.index(after: index)
            default:
                if !isControl(value) {
                    output.append(scalar)
                }
                index = scalars.index(after: index)
            }
        }

        return String(output)
    }

    private static func skipEscapeSequence(
        in scalars: String.UnicodeScalarView,
        from index: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index {
        guard index < scalars.endIndex else { return index }

        switch scalars[index].value {
        case 0x5B:
            return skipCSI(in: scalars, from: scalars.index(after: index))
        case 0x5D, 0x50, 0x58, 0x5E, 0x5F:
            return skipStringControl(in: scalars, from: scalars.index(after: index))
        case 0x20...0x2F:
            var next = index
            while next < scalars.endIndex, (0x20...0x2F).contains(scalars[next].value) {
                next = scalars.index(after: next)
            }
            return next < scalars.endIndex ? scalars.index(after: next) : next
        default:
            return scalars.index(after: index)
        }
    }

    private static func skipCSI(
        in scalars: String.UnicodeScalarView,
        from index: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index {
        var next = index
        while next < scalars.endIndex {
            let value = scalars[next].value
            let after = scalars.index(after: next)
            if (0x40...0x7E).contains(value) {
                return after
            }
            if isEscape(value) {
                return next
            }
            next = after
        }
        return next
    }

    private static func skipStringControl(
        in scalars: String.UnicodeScalarView,
        from index: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index {
        var next = index
        while next < scalars.endIndex {
            let value = scalars[next].value
            let after = scalars.index(after: next)
            if value == 0x07 || value == 0x9C {
                return after
            }
            if isEscape(value), after < scalars.endIndex, scalars[after].value == 0x5C {
                return scalars.index(after: after)
            }
            next = after
        }
        return next
    }

    private static func startsEscapeSequence(_ value: UInt32) -> Bool {
        value == 0x5B || value == 0x5D || value == 0x50 || value == 0x58 ||
            value == 0x5E || value == 0x5F
    }

    private static func isEscape(_ value: UInt32) -> Bool {
        value == 0x1B || value == 0x241B
    }

    private static func isControl(_ value: UInt32) -> Bool {
        (value <= 0x1F) || value == 0x7F || (0x80...0x9F).contains(value)
    }
}
