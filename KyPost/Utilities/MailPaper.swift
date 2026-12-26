//
//  MailPaper.swift
//  KyPost
//
//  How the reader dresses a message's HTML: on the theme's page, or on the
//  one a message with colours of its own was written for. Same rule as the
//  web reader and kypost-android's mail/MailPaper.kt.
//
//  Presentation only. Nothing here decides what may load; that is
//  `RemoteContentBlocker` and `EmailBodyWebView`.
//

import Foundation

/// The page a message with colours of its own is shown on, in every theme:
/// white with dark ink, or what its `<body>` asks for. The two always change
/// together, so neither meets the theme's.
///
/// Both values go into the reader's own `<style>`, and are nothing but
/// `safeColour` matches or the constants below.
nonisolated struct MailPaper: Equatable {
    var ground = "#ffffff"
    var ink = "#111111"
    /// The message brings its page in a `<style>`, which comes after the
    /// reader's and takes over. Without one the reader's pair is held against
    /// a lone text colour, which would be lost on the wrong page.
    var pageInStyle = false

    /// The paper for `html`, or nil when it sets no colours and the theme's
    /// pair applies.
    init?(html: String) {
        var own = false
        var page = false
        var body: [String: String] = [:]
        HTMLTags.forEach(in: html) { tag in
            if tag.name == "style" {
                own = own || Self.setsColour(tag.text)
                page = page || Self.setsPage(tag.text)
            }
            let isBody = tag.name == "body"
            guard isBody || !own else { return }
            for (name, value) in tag.attributes {
                switch name {
                case "color", "bgcolor", "background": own = true
                case "text" where isBody: own = true
                case "style": own = own || Self.setsColour(value)
                default: break
                }
                // A second <body> only adds what the first did not say.
                if isBody, body[name] == nil { body[name] = value }
            }
        }
        guard own else { return nil }

        let css = Dictionary(Self.declarations(body["style"] ?? "")) { _, last in last }
        let asked = Self.colour(in: css["background-color"] ?? css["background"])
            ?? Self.attributeColour(body["bgcolor"])
        let solid = asked.flatMap { Self.isSolid($0) ? $0 : nil }
        pageInStyle = page
        if let solid { ground = solid }
        if solid != nil || page, let asked = Self.colour(in: css["color"]) ?? Self.attributeColour(body["text"]) {
            ink = asked
        }
    }

    // MARK: Reading colours

    /// Every `property: value` in order, lower case. Reads a `<style>` too,
    /// where the braces separate just as semicolons do.
    ///
    /// ponytail: not a CSS parser. Only the choice of page hangs on it.
    private static func declarations(_ css: String) -> [(String, String)] {
        withoutComments(css).lowercased().split(whereSeparator: { ";{}".contains($0) }).compactMap { part in
            guard let colon = part.firstIndex(of: ":") else { return nil }
            let value = part[part.index(after: colon)...]
                .replacingOccurrences(of: #"!\s*important"#, with: "", options: .regularExpression)
            return (part[..<colon].trimmingCharacters(in: .whitespacesAndNewlines),
                    value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// A scan, not a pattern: a lazy one is quadratic on unclosed comments.
    private static func withoutComments(_ css: String) -> String {
        var out = ""
        var rest = css[...]
        while let open = rest.range(of: "/*", options: .literal) {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "*/", options: .literal) else { return out }
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    private static func setsColour(_ css: String) -> Bool {
        declarations(css).contains { name, value in
            ["color", "background-color", "background"].contains(name) && colour(in: value) != nil
        }
    }

    private static let pageRule = pattern(#"(?:^|[\s,}])(?:html|body)\s*(?:,[^{}]{0,200})?\{([^{}]*)"#)

    private static func setsPage(_ css: String) -> Bool {
        matches(pageRule, in: withoutComments(css), group: 1).contains { rule in
            declarations(rule).contains { name, value in
                name.hasPrefix("background") && colour(in: value).map(isSolid) == true
            }
        }
    }

    private static let safeColour = pattern(
        #"#(?:[0-9a-f]{8}|[0-9a-f]{6}|[0-9a-f]{3,4})(?![\w-])|(?:rgb|hsl)a?\([0-9\s.,%/deg]{1,80}\)|(?<![\w#-])[a-z]+(?![\w(-])"#
    )
    private static let otherFunction = pattern(#"(?<![\w-])(?!(?:rgb|hsl)a?\()[\w-]+\([^)]*\)?"#)
    private static let clear = pattern(#"^rgba\(\s*0\s*,\s*0\s*,\s*0\s*,\s*0\s*\)$"#)

    /// Words a `background` or `color` value may hold that pick no colour.
    private static let notAColour: Set<String> = [
        "none", "transparent", "inherit", "initial", "unset", "revert", "currentcolor",
        "repeat", "space", "round", "scroll", "fixed", "local", "top", "right", "bottom", "left", "center",
        "cover", "contain", "auto", "px", "em", "rem", "pt",
    ]

    private static func colour(in value: String?) -> String? {
        guard let value else { return nil }
        let plain = otherFunction.stringByReplacingMatches(
            in: value, range: NSRange(value.startIndex..., in: value), withTemplate: " "
        )
        return matches(safeColour, in: plain, group: 0).first {
            !notAColour.contains($0) && matches(clear, in: $0, group: 0).isEmpty
        }
    }

    /// `bgcolor="101018"` is a colour to a browser, without the `#`.
    private static func attributeColour(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let bare = value.utf8.count == 6 && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
        return colour(in: bare ? "#" + value : value)
    }

    /// A page something shows through is no page: the theme would be behind it.
    private static func isSolid(_ colour: String) -> Bool {
        if colour.hasPrefix("#") { return colour.utf8.count == 4 || colour.utf8.count == 7 }
        guard colour.contains("(") else { return true }
        return !colour.contains("/") && colour.count(where: { $0 == "," }) <= 2
    }

    private static func pattern(_ text: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: text, options: .caseInsensitive)
    }

    private static func matches(_ pattern: NSRegularExpression, in text: String, group: Int) -> [String] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: group), in: text).map { String(text[$0]) }
        }
    }
}

/// The document the reader loads for a message's HTML. `ink`, `ground` and
/// `link` are the theme's, for a message without colours of its own.
nonisolated func readerDocument(_ body: String, ink: String, ground: String, link: String) -> String {
    let paper = MailPaper(html: body)
    // A <body style> of the message lands on this page's <body>, over the rule
    // below. `!important` holds the pair together unless the page is its own.
    // ponytail: an inline `!important` still wins. Wrap the message if one shows up.
    let hold = paper.map { $0.pageInStyle ? "" : " !important" } ?? ""
    return """
    <html>
    <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <style>
            body {
                font-family: "Space Grotesk", system-ui, -apple-system, sans-serif;
                font-size: 15px;
                line-height: 1.5;
                color: \(paper?.ink ?? ink)\(hold);
                background-color: \(paper?.ground ?? ground)\(hold);
                margin: 0;
                padding: 12px;
                overflow-wrap: break-word;
            }
            a { color: \(paper == nil ? link : "inherit"); text-decoration: underline; }
            img { max-width: 100%; height: auto; }
            pre, pre *, div.kypost-plain-text { white-space: pre-wrap !important; overflow-wrap: anywhere; }
        </style>
    </head>
    <body>\(body)</body>
    </html>
    """
}

/// Whether `html` names anything outside itself, so that the reader offers to
/// load it. Only the offer hangs on this: the block is on either way. In doubt
/// it says yes, and links do not count.
nonisolated func refersToRemoteContent(_ html: String) -> Bool {
    func isOutside(_ value: Substring) -> Bool {
        let value = value.drop { $0.isWhitespace || "\"'".contains($0) }.prefix(8).lowercased()
        return !value.isEmpty && !["data:", "cid:", "about:", "#"].contains(where: value.hasPrefix)
    }
    func cssIsOutside(_ css: String) -> Bool {
        let css = css.lowercased().replacingOccurrences(of: "&quot;", with: "\"")
        if ["@import", "image-set(", "\\", "&#"].contains(where: css.contains) { return true }
        return css.components(separatedBy: "url(").dropFirst().contains { isOutside($0[...]) }
    }
    var found = false
    HTMLTags.forEach(in: html) { tag in
        guard !found else { return }
        found = (tag.name == "style" && cssIsOutside(tag.text)) || tag.attributes.contains { name, value in
            switch name {
            case "src", "srcset", "imagesrcset", "background", "poster", "data", "srcdoc", "xlink:href":
                isOutside(value[...])
            case "href": tag.name != "a" && tag.name != "area" && isOutside(value[...])
            case "style": cssIsOutside(value)
            default: false
            }
        }
    }
    return found
}

/// The start tags of an HTML text as a browser finds them: not inside comments
/// or raw text. One pass over the bytes, however malformed they are.
/// Attribute values are as written; character references stay unread.
nonisolated enum HTMLTags {
    struct Tag {
        let name: String
        let attributes: [(name: String, value: String)]
        /// What a `<style>` holds; empty for every other tag.
        var text = ""
    }

    private static let rawText: Set<String> = [
        "style", "script", "title", "textarea", "xmp", "iframe", "noembed", "noframes", "plaintext",
    ]

    static func forEach(in html: String, _ visit: (Tag) -> Void) {
        let bytes = Array(html.utf8)
        let count = bytes.count
        var at = 0
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) && byte != 0x0B }
        func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte | 0x20) }
        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        func starts(_ word: some Collection<UInt8>, at start: Int) -> Bool {
            start + word.count <= count && zip(word, bytes[start...]).allSatisfy { $0 == $1 || (isLetter($1) && $0 == $1 | 0x20) }
        }

        while at < count {
            guard bytes[at] == UInt8(ascii: "<"), at + 1 < count else { at += 1; continue }
            if starts("<!--".utf8, at: at) {
                // From inside the opening: `<!-->` is a whole comment.
                at += 2
                while at < count, !starts("-->".utf8, at: at), !starts("--!>".utf8, at: at) { at += 1 }
                continue
            }
            guard isLetter(bytes[at + 1]) else { at += 1; continue }

            let nameStart = at + 1
            at = nameStart
            while at < count, !isSpace(bytes[at]), bytes[at] != UInt8(ascii: "/"), bytes[at] != UInt8(ascii: ">") { at += 1 }
            let name = text(nameStart..<at).lowercased()
            var attributes: [(name: String, value: String)] = []
            while at < count, bytes[at] != UInt8(ascii: ">") {
                if isSpace(bytes[at]) || bytes[at] == UInt8(ascii: "/") { at += 1; continue }
                let start = at
                at += 1  // a leading "=" belongs to the name
                while at < count, !isSpace(bytes[at]), !"=/>".utf8.contains(bytes[at]) { at += 1 }
                let attribute = text(start..<at).lowercased()
                while at < count, isSpace(bytes[at]) { at += 1 }
                guard at < count, bytes[at] == UInt8(ascii: "=") else { attributes.append((attribute, "")); continue }
                at += 1
                while at < count, isSpace(bytes[at]) { at += 1 }
                guard at < count else { return }
                let quote = bytes[at]
                let isQuoted = quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'")
                if isQuoted { at += 1 }
                let valueStart = at
                while at < count, isQuoted ? bytes[at] != quote : !isSpace(bytes[at]) && bytes[at] != UInt8(ascii: ">") { at += 1 }
                attributes.append((attribute, text(valueStart..<at)))
                if isQuoted { at += 1 }
            }
            // A tag the text ends in is no tag to a browser either.
            guard at < count else { return }
            at += 1

            var tag = Tag(name: name, attributes: attributes)
            if rawText.contains(name) {
                let start = at
                let end = "</\(name)"
                while at < count, bytes[at] != UInt8(ascii: "<") || !starts(end.utf8, at: at) { at += 1 }
                if name == "style" { tag.text = text(start..<at) }
            }
            visit(tag)
        }
    }
}
