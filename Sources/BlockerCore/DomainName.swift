import Foundation

/// Domain name normalization shared by list parsing, set building and filtering.
public enum DomainName {
    /// Canonical form of a domain name: lowercase, without the trailing dot.
    ///
    /// Leading/trailing whitespace (space, tab, CR, LF) is trimmed. Only ASCII letters, digits,
    /// `-` and `_` are accepted in labels (`_` appears in real names such as `_dmarc`);
    /// internationalized names must already be in Punycode (`xn--...`).
    /// Length limits follow RFC 1035: at most 253 characters, 63 per label.
    ///
    /// - Returns: `nil` for strings that are not filterable hostnames: IP addresses (no letter
    ///   at all), names without a dot such as `localhost`, empty labels (`a..b.com`), and
    ///   invalid characters.
    public static func normalize<S: StringProtocol>(_ raw: S) -> String? {
        let utf8 = Array(raw.utf8)
        var start = 0
        var end = utf8.count
        while start < end, isSpace(utf8[start]) { start += 1 }
        while end > start, isSpace(utf8[end - 1]) { end -= 1 }
        if end > start, utf8[end - 1] == 0x2E { end -= 1 } // drop one trailing "."

        let length = end - start
        guard length > 0, length <= 253 else { return nil }

        var out = [UInt8]()
        out.reserveCapacity(length)
        var hasDot = false
        var hasLetter = false
        var labelLength = 0

        for index in start..<end {
            var c = utf8[index]
            if c >= 0x41 && c <= 0x5A { c += 0x20 } // A-Z -> a-z
            switch c {
            case 0x61...0x7A:
                hasLetter = true
                labelLength += 1
            case 0x30...0x39, 0x2D, 0x5F: // 0-9 - _
                labelLength += 1
            case 0x2E: // .
                guard labelLength > 0 else { return nil } // empty label (leading or double dot)
                hasDot = true
                labelLength = 0
            default:
                return nil
            }
            guard labelLength <= 63 else { return nil }
            out.append(c)
        }
        // `hasLetter` rejects dotted IPv4 addresses such as `0.0.0.0`.
        guard labelLength > 0, hasDot, hasLetter else { return nil }
        return String(decoding: out, as: UTF8.self)
    }

    private static func isSpace(_ c: UInt8) -> Bool {
        c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A
    }
}
