import Foundation

/// A styled region of one paragraph. All ranges are UTF-16 offsets into the
/// whole document (NSString / NSRange semantics).
public struct MarkdownSpan: Equatable {
    public enum Kind: Equatable {
        case heading(Int)
        case blockquote
        case sceneBreak
        case bold
        case italic
        case boldItalic
        /// A backslash escape: `content` is the literal character, the marker is the backslash.
        case escape
    }

    public var kind: Kind
    /// The text the style applies to (markers excluded).
    public var content: NSRange
    /// Syntax characters that are hidden unless the paragraph is active.
    public var markers: [NSRange]

    public init(kind: Kind, content: NSRange, markers: [NSRange]) {
        self.kind = kind
        self.content = content
        self.markers = markers
    }
}

/// Scans one line of Solitude Markdown (docs/MARKDOWN.md) into spans.
public enum MarkdownScanner {
    private static let backslash = UInt16(UInt8(ascii: "\\"))
    private static let star = UInt16(UInt8(ascii: "*"))
    private static let underscore = UInt16(UInt8(ascii: "_"))
    private static let hash = UInt16(UInt8(ascii: "#"))
    private static let greater = UInt16(UInt8(ascii: ">"))
    private static let dash = UInt16(UInt8(ascii: "-"))
    private static let space = UInt16(UInt8(ascii: " "))
    private static let tab = UInt16(UInt8(ascii: "\t"))

    /// Scans one paragraph. Block-level spans come first, then inline spans.
    public static func scan(_ text: NSString, paragraph: NSRange) -> [MarkdownSpan] {
        let line = lineRange(text, paragraph)
        guard line.length > 0 else { return [] }
        let c = Array(text.substring(with: line).utf16)
        let base = line.location
        var spans: [MarkdownSpan] = []

        if isSceneBreak(c) {
            return [MarkdownSpan(kind: .sceneBreak, content: line, markers: [])]
        }

        var inlineStart = 0

        // Heading: 1-6 '#' followed by a space or end of line.
        var n = 0
        while n < c.count, c[n] == hash { n += 1 }
        if (1...6).contains(n), n == c.count || c[n] == space {
            let markerLen = n < c.count ? n + 1 : n
            spans.append(MarkdownSpan(
                kind: .heading(n),
                content: NSRange(location: base + markerLen, length: c.count - markerLen),
                markers: [NSRange(location: base, length: markerLen)]
            ))
            inlineStart = markerLen
        } else if c[0] == greater {
            let markerLen = c.count > 1 && c[1] == space ? 2 : 1
            spans.append(MarkdownSpan(
                kind: .blockquote,
                content: NSRange(location: base + markerLen, length: c.count - markerLen),
                markers: [NSRange(location: base, length: markerLen)]
            ))
            inlineStart = markerLen
        }

        // Escapes first: an escaped character can't be a delimiter.
        var escaped = [Bool](repeating: false, count: c.count)
        var i = inlineStart
        while i < c.count {
            if c[i] == backslash, i + 1 < c.count, isEscapable(c[i + 1]) {
                escaped[i] = true
                escaped[i + 1] = true
                spans.append(MarkdownSpan(kind: .escape, content: NSRange(location: base + i + 1, length: 1),
                                          markers: [NSRange(location: base + i, length: 1)]))
                i += 2
            } else {
                i += 1
            }
        }

        scanInline(c, escaped, inlineStart, c.count, base: base, into: &spans)
        return spans
    }

    /// The paragraph range without its trailing line terminator.
    static func lineRange(_ text: NSString, _ paragraph: NSRange) -> NSRange {
        var end = NSMaxRange(paragraph)
        while end > paragraph.location {
            let ch = text.character(at: end - 1)
            if ch == 0x0A || ch == 0x0D || ch == 0x2028 || ch == 0x2029 { end -= 1 } else { break }
        }
        return NSRange(location: paragraph.location, length: end - paragraph.location)
    }

    /// `***`, `* * *`, `---`, `___` (three or more of one character, spaces allowed).
    private static func isSceneBreak(_ c: [UInt16]) -> Bool {
        var mark: UInt16?
        var count = 0
        for ch in c {
            if ch == space || ch == tab { continue }
            guard ch == star || ch == dash || ch == underscore else { return false }
            if let m = mark, m != ch { return false }
            mark = ch
            count += 1
        }
        return count >= 3
    }

    private static func isEscapable(_ ch: UInt16) -> Bool {
        ch == star || ch == underscore || ch == hash || ch == greater || ch == backslash
    }

    private static func isSpace(_ ch: UInt16) -> Bool {
        ch == space || ch == tab || ch == 0x0A || ch == 0x0D
    }

    private static func isWordChar(_ ch: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(ch) else { return true } // surrogate half: part of a word
        return CharacterSet.alphanumerics.contains(scalar)
    }

    private static func scanInline(_ c: [UInt16], _ escaped: [Bool], _ lo: Int, _ hi: Int,
                                   base: Int, into spans: inout [MarkdownSpan]) {
        var i = lo
        while i < hi {
            let ch = c[i]
            guard ch == star || ch == underscore, !escaped[i] else { i += 1; continue }

            let n = run(c, escaped, of: ch, at: i, hi)
            let after = i + n

            // Opening delimiter: 1-3 long, followed by non-space; `_` must not be intraword.
            let leftFlanking = after < hi && !isSpace(c[after])
            let intraword = ch == underscore && i > lo && isWordChar(c[i - 1])
            guard n <= 3, leftFlanking, !intraword,
                  let j = findClose(c, escaped, ch, n, from: after, hi) else {
                i = after
                continue
            }

            let kind: MarkdownSpan.Kind = n == 1 ? .italic : n == 2 ? .bold : .boldItalic
            spans.append(MarkdownSpan(
                kind: kind,
                content: NSRange(location: base + after, length: j - after),
                markers: [NSRange(location: base + i, length: n), NSRange(location: base + j, length: n)]
            ))
            if n < 3 { scanInline(c, escaped, after, j, base: base, into: &spans) }
            i = j + n
        }
    }

    /// Length of the run of unescaped `ch` starting at `i`.
    private static func run(_ c: [UInt16], _ escaped: [Bool], of ch: UInt16, at i: Int, _ hi: Int) -> Int {
        var n = 0
        while i + n < hi, c[i + n] == ch, !escaped[i + n] { n += 1 }
        return n
    }

    /// Finds a closing run of exactly `len` `ch` characters after non-empty content.
    private static func findClose(_ c: [UInt16], _ escaped: [Bool], _ ch: UInt16, _ len: Int,
                                  from: Int, _ hi: Int) -> Int? {
        var k = from + 1
        while k < hi {
            guard c[k] == ch, !escaped[k] else { k += 1; continue }
            let m = run(c, escaped, of: ch, at: k, hi)
            let rightFlanking = !isSpace(c[k - 1])
            let intraword = ch == underscore && k + m < hi && isWordChar(c[k + m])
            if m == len, rightFlanking, !intraword { return k }
            k += m
        }
        return nil
    }
}
