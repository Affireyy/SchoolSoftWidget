import Foundation

/// Reads the SchoolSoft news page (`right_student_news.jsp?type=1`), which
/// lists every current post as an accordion with its full HTML body.
enum NewsParser {
    static func parse(_ html: String) -> [SchoolNotification] {
        guard let regex = try? NSRegularExpression(pattern: #"id="accordion-group(\d+)""#) else { return [] }
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var items: [SchoolNotification] = []
        for (index, match) in matches.enumerated() {
            guard let start = Range(match.range, in: html),
                  let idRange = Range(match.range(at: 1), in: html) else { continue }
            let end = index + 1 < matches.count ? Range(matches[index + 1].range, in: html)!.lowerBound : html.endIndex
            let id = String(html[idRange])
            let segment = String(html[start.lowerBound..<end])

            guard let title = between("<span id='name\(id)'>", "</span>", in: segment).map(plainText), !title.isEmpty else { continue }
            let body = between("<span id='description\(id)'>", "</span></p>", in: segment)
            let sender = between("<label>Från</label><div>", "</div>", in: segment).map(plainText)
                .map { $0.replacingOccurrences(of: #"\s*\([A-Z]\)$"#, with: "", options: .regularExpression) }

            items.append(SchoolNotification(
                id: id,
                title: title,
                body: body.map(plainText).flatMap { $0.isEmpty ? nil : String($0.prefix(140)) },
                date: date(id: id, in: segment),
                fullText: body.map(markdown).flatMap { $0.isEmpty ? nil : $0 },
                sender: sender
            ))
        }
        return items
    }

    private static func between(_ open: String, _ close: String, in text: String) -> String? {
        guard let a = text.range(of: open), let b = text.range(of: close, range: a.upperBound..<text.endIndex) else { return nil }
        return String(text[a.upperBound..<b.lowerBound])
    }

    /// The page stores the publish date in hidden fields; its month is 0-based.
    private static func date(id: String, in segment: String) -> Date? {
        func value(_ name: String) -> Int? { between("id='\(name)\(id)'>", "</div>", in: segment).flatMap { Int($0) } }
        guard let day = value("fromDateDay"), let month = value("fromDateMonth"), let year = value("fromDateYear") else { return nil }
        return Calendar.current.date(from: DateComponents(year: year, month: month + 1, day: day))
    }

    private static let entities = ["&nbsp;": " ", "&aring;": "å", "&auml;": "ä", "&ouml;": "ö", "&Aring;": "Å", "&Auml;": "Ä",
                                   "&Ouml;": "Ö", "&eacute;": "é", "&egrave;": "è", "&hellip;": "…", "&ndash;": "–",
                                   "&mdash;": "—", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'"]

    private static func decode(_ value: String) -> String {
        var result = value
        while let match = result.range(of: #"&#(x?)([0-9a-fA-F]+);"#, options: .regularExpression) {
            let token = String(result[match])
            let isHex = token.contains("x")
            let scalar = UInt32(token.dropFirst(isHex ? 3 : 2).dropLast(), radix: isHex ? 16 : 10).flatMap(UnicodeScalar.init)
            result.replaceSubrange(match, with: scalar.map { String(Character($0)) } ?? "")
        }
        for (entity, replacement) in entities { result = result.replacingOccurrences(of: entity, with: replacement) }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func plainText(_ html: String) -> String {
        decode(html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Converts the post's HTML to Markdown (bold, italic, links, bullet lists).
    static func markdown(_ html: String) -> String {
        var text = html
        for char in ["*", "`", "[", "]"] { text = text.replacingOccurrences(of: char, with: "\\" + char) }
        func replace(_ pattern: String, _ template: String) {
            text = text.replacingOccurrences(of: pattern, with: template, options: [.regularExpression, .caseInsensitive])
        }
        replace(#"<(strong|b)(?:\s[^>]*)?>(.*?)</\1>"#, "**$2**")
        replace(#"<(em|i)(?:\s[^>]*)?>(.*?)</\1>"#, "*$2*")
        replace(#"<a\s[^>]*href="([^"]*)"[^>]*>(.*?)</a>"#, "[$2]($1)")
        replace(#"<li[^>]*>"#, "\n• ")
        replace(#"</li>"#, "")
        replace(#"<br\s*/?>"#, "\n")
        replace(#"</(p|ul|ol|div|h[1-6])>"#, "\n\n")
        replace(#"<[^>]+>"#, "")
        text = decode(text)
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
