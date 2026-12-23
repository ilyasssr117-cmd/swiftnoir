import Foundation

// Port of search.dart. HTML parsing is CPU heavy (a search page can
// be 1 MB of markup); it runs detached so scrolling never stalls.
// No external HTML library: the small DOM below implements exactly
// the operations the Dart parser uses (a[href] scan, img descendants,
// bounded ancestor text, sibling links).

// MARK: - Minimal DOM

final class HTMLElement {
    let tag: String
    let attrs: [String: String]
    var children: [HTMLNode] = []
    weak var parent: HTMLElement?
    init(tag: String, attrs: [String: String]) {
        self.tag = tag
        self.attrs = attrs
    }
    /// Descendant text (Dart Element.text).
    var text: String {
        var out = ""
        for c in children {
            switch c {
            case .text(let t): out += t
            case .element(let e): out += e.text
            }
        }
        return out
    }
    /// Descendant text, stopping once [limit] chars are exceeded
    /// (card checks only care whether ancestor text is <= 700).
    func textCapped(_ limit: Int) -> String {
        var out = ""
        var stack: [HTMLNode] = children.reversed()
        while let node = stack.popLast() {
            switch node {
            case .text(let t):
                out += t
                if out.count > limit { return out }
            case .element(let e):
                stack += e.children.reversed()
            }
        }
        return out
    }
    func descendants(_ tag: String) -> [HTMLElement] {
        var out: [HTMLElement] = []
        for c in children {
            if case .element(let e) = c {
                if e.tag == tag { out.append(e) }
                out += e.descendants(tag)
            }
        }
        return out
    }
}

enum HTMLNode {
    case element(HTMLElement)
    case text(String)
}

private let voidTags: Set<String> = [
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
]

/// Named entities: the full HTML4 Latin-1 set (U+00A0...U+00FF, in
/// codepoint order) plus the HTML4 punctuation/symbol set titles
/// actually carry. Dart's package:html decodes all of these; the
/// old 7-entry replace chain left &rsquo; / &eacute; literal in
/// titles (and double-decoded &amp;lt; to "<").
private let namedEntities: [String: UnicodeScalar] = {
    let latin1 = [
        "nbsp", "iexcl", "cent", "pound", "curren", "yen", "brvbar",
        "sect", "uml", "copy", "ordf", "laquo", "not", "shy", "reg",
        "macr", "deg", "plusmn", "sup2", "sup3", "acute", "micro",
        "para", "middot", "cedil", "sup1", "ordm", "raquo", "frac14",
        "frac12", "frac34", "iquest", "Agrave", "Aacute", "Acirc",
        "Atilde", "Auml", "Aring", "AElig", "Ccedil", "Egrave",
        "Eacute", "Ecirc", "Euml", "Igrave", "Iacute", "Icirc", "Iuml",
        "ETH", "Ntilde", "Ograve", "Oacute", "Ocirc", "Otilde", "Ouml",
        "times", "Oslash", "Ugrave", "Uacute", "Ucirc", "Uuml",
        "Yacute", "THORN", "szlig", "agrave", "aacute", "acirc",
        "atilde", "auml", "aring", "aelig", "ccedil", "egrave",
        "eacute", "ecirc", "euml", "igrave", "iacute", "icirc",
        "iuml", "eth", "ntilde", "ograve", "oacute", "ocirc", "otilde",
        "ouml", "divide", "oslash", "ugrave", "uacute", "ucirc",
        "uuml", "yacute", "thorn", "yuml",
    ]
    var table: [String: UnicodeScalar] = [:]
    for (i, name) in latin1.enumerated() {
        table[name] = UnicodeScalar(UInt32(0xA0 + i))!
    }
    // &nbsp; stays a plain space (existing title behaviour; Dart's
    // \s+ collapse treats U+00A0 the same way downstream).
    table["nbsp"] = " "
    let extra: [String: UInt32] = [
        "quot": 0x22, "amp": 0x26, "apos": 0x27, "lt": 0x3C, "gt": 0x3E,
        "OElig": 0x152, "oelig": 0x153, "Scaron": 0x160, "scaron": 0x161,
        "Yuml": 0x178, "fnof": 0x192, "circ": 0x2C6, "tilde": 0x2DC,
        "ensp": 0x2002, "emsp": 0x2003, "thinsp": 0x2009,
        "zwnj": 0x200C, "zwj": 0x200D, "lrm": 0x200E, "rlm": 0x200F,
        "ndash": 0x2013, "mdash": 0x2014, "lsquo": 0x2018,
        "rsquo": 0x2019, "sbquo": 0x201A, "ldquo": 0x201C,
        "rdquo": 0x201D, "bdquo": 0x201E, "dagger": 0x2020,
        "Dagger": 0x2021, "bull": 0x2022, "hellip": 0x2026,
        "permil": 0x2030, "prime": 0x2032, "Prime": 0x2033,
        "lsaquo": 0x2039, "rsaquo": 0x203A, "oline": 0x203E,
        "frasl": 0x2044, "euro": 0x20AC, "image": 0x2111,
        "weierp": 0x2118, "real": 0x211C, "trade": 0x2122,
        "aleph": 0x2135, "larr": 0x2190, "uarr": 0x2191,
        "rarr": 0x2192, "darr": 0x2193, "harr": 0x2194,
        "crarr": 0x21B5, "forall": 0x2200, "exist": 0x2203,
        "empty": 0x2205, "nabla": 0x2207, "isin": 0x2208,
        "notin": 0x2209, "ni": 0x220B, "prod": 0x220F, "sum": 0x2211,
        "minus": 0x2212, "lowast": 0x2217, "radic": 0x221A,
        "prop": 0x221D, "infin": 0x221E, "ang": 0x2220, "and": 0x2227,
        "or": 0x2228, "cap": 0x2229, "cup": 0x222A, "int": 0x222B,
        "therefour": 0x2234, "sim": 0x223C, "cong": 0x2245,
        "asymp": 0x2248, "ne": 0x2260, "equiv": 0x2261, "le": 0x2264,
        "ge": 0x2265, "sub": 0x2282, "sup": 0x2283, "nsub": 0x2284,
        "sube": 0x2286, "supe": 0x2287, "oplus": 0x2295,
        "otimes": 0x2297, "perp": 0x22A5, "sdot": 0x22C5,
        "lceil": 0x2308, "rceil": 0x2309, "lfloor": 0x230A,
        "rfloor": 0x230B, "lang": 0x2329, "rang": 0x232A,
        "loz": 0x25CA, "spades": 0x2660, "clubs": 0x2663,
        "hearts": 0x2665, "diams": 0x2666,
    ]
    for (name, cp) in extra { table[name] = UnicodeScalar(cp)! }
    return table
}()

/// HTML5 remapping for numeric references in the C1 range
/// (&#150; is an en dash, not a control character).
private let c1Remap: [UInt32: UInt32] = [
    0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E,
    0x85: 0x2026, 0x86: 0x2020, 0x87: 0x2021, 0x88: 0x02C6,
    0x89: 0x2030, 0x8A: 0x0160, 0x8B: 0x2039, 0x8C: 0x0152,
    0x8E: 0x017D, 0x91: 0x2018, 0x92: 0x2019, 0x93: 0x201C,
    0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014,
    0x98: 0x02DC, 0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A,
    0x9C: 0x0153, 0x9E: 0x017E, 0x9F: 0x0178,
]

/// Single-pass entity decoding: &name;, &#123; and &#x1F600;.
/// Unknown or malformed references stay literal; decoded text is
/// never rescanned, so &amp;lt; decodes to "&lt;", not "<".
func decodeHTMLEntities(_ s: String) -> String {
    if !s.contains("&") { return s }
    var result = ""
    result.reserveCapacity(s.count)
    var i = s.startIndex
    while i < s.endIndex {
        let ch = s[i]
        guard ch == "&" else {
            result.append(ch)
            i = s.index(after: i)
            continue
        }
        // Longest reference we accept: "&#x10FFFF;" / "&thetasym;".
        let tail = s[i...].prefix(12)
        guard let semi = tail.firstIndex(of: ";"), semi > tail.startIndex
        else {
            result.append("&")
            i = s.index(after: i)
            continue
        }
        let body = tail[tail.index(after: tail.startIndex)..<semi]
        var decoded: Character?
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let hex = digits.hasPrefix("x") || digits.hasPrefix("X")
            let num = hex ? digits.dropFirst() : digits
            if !num.isEmpty,
               let n = UInt32(num, radix: hex ? 16 : 10) {
                if n == 0 || n > 0x10FFFF || (0xD800...0xDFFF).contains(n) {
                    decoded = "\u{FFFD}"
                } else if let scalar = UnicodeScalar(c1Remap[n] ?? n) {
                    decoded = Character(scalar)
                }
            }
        } else if let scalar = namedEntities[String(body)] {
            decoded = Character(scalar)
        }
        if let decoded {
            result.append(decoded)
            i = s.index(after: semi)
        } else {
            result.append("&")
            i = s.index(after: i)
        }
    }
    return result
}

func parseHTML(_ html: String) -> HTMLElement {
    let root = HTMLElement(tag: "#root", attrs: [:])
    var stack: [HTMLElement] = [root]
    let ns = html as NSString
    var i = 0
    let n = ns.length
    func appendText(_ raw: String) {
        if raw.isEmpty { return }
        stack.last?.children.append(.text(decodeHTMLEntities(raw)))
    }
    while i < n {
        let lt = ns.range(of: "<", range: NSRange(location: i, length: n - i))
        if lt.location == NSNotFound {
            appendText(ns.substring(from: i))
            break
        }
        if lt.location > i {
            appendText(ns.substring(with: NSRange(location: i,
                                                  length: lt.location - i)))
        }
        // Comment / doctype / PI: skip to '>' (comments to '-->').
        if lt.location + 4 <= n
            && ns.substring(with: NSRange(location: lt.location, length: 4)) == "<!--" {
            let end = ns.range(of: "-->",
                               range: NSRange(location: lt.location,
                                              length: n - lt.location))
            i = end.location == NSNotFound ? n : end.location + 3
            continue
        }
        // '<' not starting a tag/comment/PI is literal text ("1 < 2").
        if lt.location + 1 < n {
            let next = ns.character(at: lt.location + 1)
            let tagStart = (next >= 65 && next <= 90)
                || (next >= 97 && next <= 122)
                || next == 47 || next == 33 || next == 63 // / ! ?
            if !tagStart {
                appendText("<")
                i = lt.location + 1
                continue
            }
        }
        // Find the closing '>', ignoring '>' inside a quoted
        // attribute value (title="a > b" must not end the tag).
        // A quote only opens a value right after '=' (modulo
        // whitespace), so an apostrophe in an unquoted value
        // (title=don't) cannot swallow the rest of the tag.
        var gtLocation = NSNotFound
        var quote: unichar = 0
        var prevNonSpace: unichar = 0
        var j = lt.location + 1
        while j < n {
            let c = ns.character(at: j)
            if quote != 0 {
                if c == quote { quote = 0 }
            } else if (c == 34 || c == 39) && prevNonSpace == 61 { // " ' after =
                quote = c
            } else if c == 62 { // >
                gtLocation = j
                break
            }
            if c != 32 && c != 9 && c != 10 && c != 13 { prevNonSpace = c }
            j += 1
        }
        if gtLocation == NSNotFound { break }
        var inside = ns.substring(with: NSRange(location: lt.location + 1,
                                                length: gtLocation - lt.location - 1))
        i = gtLocation + 1
        if inside.hasPrefix("!") || inside.hasPrefix("?") { continue }
        let closing = inside.hasPrefix("/")
        if closing { inside = String(inside.dropFirst()) }
        let selfClosing = inside.hasSuffix("/")
        if selfClosing { inside = String(inside.dropLast()) }
        let nameMatch = rxFirst(#"^\s*([A-Za-z][A-Za-z0-9-]*)"#, inside)
        guard let tag = nameMatch?[1]?.lowercased() else { continue }
        if closing {
            // Pop to the matching open tag; ignore stray closers.
            if let idx = stack.lastIndex(where: { $0.tag == tag }), idx > 0 {
                stack.removeLast(stack.count - idx)
            }
            continue
        }
        var attrs: [String: String] = [:]
        let attrText = String(inside.dropFirst(nameMatch![0]!.count))
        for m in rxMatches(
            // Unquoted values may contain quotes mid-value
            // (title=don't), as package:html tokenizes them.
            #"([A-Za-z_:][A-Za-z0-9_:.-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s=<>`]+)))?"#,
            attrText) {
            let k = (m[1] ?? "").lowercased()
            if k.isEmpty || attrs[k] != nil { continue }
            attrs[k] = decodeHTMLEntities(m[2] ?? m[3] ?? m[4] ?? "")
        }
        let el = HTMLElement(tag: tag, attrs: attrs)
        el.parent = stack.last
        stack.last?.children.append(.element(el))
        if voidTags.contains(tag) || selfClosing { continue }
        if tag == "script" || tag == "style" {
            // Raw text until the close tag.
            let close = ns.range(of: "</\(tag)",
                                 options: .caseInsensitive,
                                 range: NSRange(location: i, length: n - i))
            let end = close.location == NSNotFound ? n : close.location
            if end > i {
                el.children.append(.text(ns.substring(
                    with: NSRange(location: i, length: end - i))))
            }
            if close.location == NSNotFound { i = n } else {
                let gt2 = ns.range(of: ">", range: NSRange(location: end,
                                                           length: n - end))
                i = gt2.location == NSNotFound ? n : gt2.location + 1
            }
            continue
        }
        if stack.count < 512 { stack.append(el) }
    }
    return root
}

// MARK: - SearchParser

/// A result is shown ONLY if it has a real thumbnail AND a real
/// duration — anything without minutes is dropped, which also kills
/// language links, nav, footer and category cards.
enum SearchParser {
    static let noResultMarkers: [String] = [
        "no results found", "no result found", "no results for",
        "no results were found", "no results.", "no search results",
        "no matches found", "no matches for", "0 results",
        "nothing found", "nothing was found", "no videos found",
        "no video found", "no videos for", "no video match",
        "no videos match", "no content here",
        "couldn't find what you were looking for",
        "could not find what you were looking for",
        "aucun résultat", "sin resultados", "keine ergebnisse",
        "nenhum resultado", "nessun risultato", "geen resultaten",
        "ничего не найдено", "لا توجد نتائج", "لا توجد فيديوهات",
        "لم يتم العثور",
    ]
    static let junkTitles: [String] = [
        "change to", "change language", "select language", "language:",
        "sign in", "log in", "sign up", "register", "home",
        "categories", "category", "tags", "models", "channels",
        "pornstars", "community", "upload", "premium", "live cams",
        "webcams", "dating", "games", "recommended", "related videos",
        "trending", "popular", "random", "suggested", "you may also like",
        "more videos", "next page", "previous", "cookie", "privacy",
        "terms", "dmca", "contact",
    ]
    static let junkPaths: [String] = [
        "/tag/", "/tags/", "/category/", "/categories/", "/model/",
        "/models/", "/channel/", "/channels/", "/pornstar", "/playlist",
        "/user/", "/users/", "/profile", "/login", "/signup",
        "/register", "/language", "/lang/", "/change-language",
        "/live", "/cams", "/dating", "/games", "/premium", "/upload",
        "/community", "/forum", "/search", "/sitemap",
    ]

    // ---- Relevance admission and global ranking ----
    // Search results are admitted only when every distinct query term is
    // evidenced by title, performer/channel, URL path/query, or tags.
    // Exact ordered full-name matches rank ahead of split-field matches;
    // consensus and source trust are tie-breakers, never relevance proof.

    static func tokens(_ raw: String) -> [String] {
        var v = raw.lowercased()
        if let decoded = percentDecode(v) { v = decoded }
        return rxSplit(#"[^\p{L}\p{N}]+"#, v).filter { !$0.isEmpty }
    }

    private static func uniqueTokens(_ raw: String) -> [String] {
        var seen = Set<String>()
        return tokens(raw).filter { seen.insert($0).inserted }
    }

    /// Name normalization: spaces/dashes/underscores/dots vanish.
    static func norm(_ raw: String) -> String { tokens(raw).joined() }

    /// URL evidence excludes the hostname (which often contains generic
    /// site/brand words) but includes the percent-decoded path and query.
    static func urlSearchText(_ raw: String) -> String {
        guard let c = URLComponents(string: raw) else {
            return percentDecode(raw) ?? raw
        }
        let path = c.percentEncodedPath.removingPercentEncoding ?? c.path
        let query = (c.queryItems ?? []).compactMap(\.value)
            .joined(separator: " ")
        return "\(path) \(query)"
    }

    private static func evidenceFields(_ v: VideoItem) -> [String] {
        [v.title, v.channel, urlSearchText(v.url), v.tags]
    }

    private static func tokenHit(_ wanted: String, in available: Set<String>) -> Bool {
        if available.contains(wanted) { return true }
        if wanted == "feet" && available.contains("foot") { return true }
        if wanted == "foot" && available.contains("feet") { return true }
        // Sites concatenate performer names and append common suffixes.
        // Only token edges count; buried substrings are not evidence.
        if wanted.count >= 4 {
            return available.contains { $0.hasPrefix(wanted) || $0.hasSuffix(wanted) }
        }
        return false
    }

    static func fullMatch(_ field: String, _ qTokens: [String],
                          _ qNorm: String) -> Bool {
        guard !field.isEmpty, !qTokens.isEmpty else { return false }
        let ft = tokens(field)
        if qTokens.count == 1 {
            if ft.contains(qTokens[0]) { return true }
            let joined = ft.joined()
            return qTokens[0].count >= 4
                && (joined == qTokens[0] || joined.hasPrefix(qTokens[0])
                    || joined.hasSuffix(qTokens[0]))
        }
        if ft.count >= qTokens.count {
            for start in 0...(ft.count - qTokens.count) {
                if Array(ft[start..<(start + qTokens.count)]) == qTokens { return true }
            }
        }
        // Some sites render a full performer name as one concatenated slug.
        return ft.contains(qNorm)
    }

    static func anySignal(_ field: String, _ qTokens: [String]) -> Bool {
        let available = Set(tokens(field))
        return qTokens.contains { tokenHit($0, in: available) }
    }

    /// Hosts documented by the existing app as returning generic fallback
    /// lists. The per-source rule now lives beside each source definition.
    static let randomFallbackHosts: Set<String> = ["sheeshfans.com", "thepornbang.com"]

    /// Playback trust is deliberately a small tie-breaker only.
    static func sourceTrust(_ url: String) -> Double {
        let host = hostOf(url)
        if randomFallbackHosts.contains(where: { host.hasSuffix($0) }) { return 0.2 }
        if host.contains("allpornstream") || host.contains("feettube") { return 0.5 }
        if host.contains("pornone") || host.contains("fpo.xxx")
            || host.contains("thepornbang") || host.contains("watchporn")
            || host.contains("ifuqyou") || host.contains("eporner")
            || host.contains("youjizz") { return 0.9 }
        return 0.7
    }

    /// Number of distinct query terms evidenced anywhere in the four
    /// searchable fields. Terms may be split across fields.
    static func termCoverage(_ v: VideoItem, query: String) -> Int {
        let q = uniqueTokens(query)
        guard !q.isEmpty else { return 0 }
        let fields = evidenceFields(v).map(tokens)
        return q.filter { word in
            fields.contains { fieldTokens in
                let available = Set(fieldTokens)
                if tokenHit(word, in: available) { return true }
                guard word.count >= 4 else { return false }
                let joined = fieldTokens.joined()
                return joined == word || joined.hasPrefix(word) || joined.hasSuffix(word)
            }
        }.count
    }

    /// Exact ordered full-name evidence in any one searchable field.
    /// For a one-word query, only a whole token is considered exact.
    static func exactFullName(_ v: VideoItem, query: String) -> Bool {
        let q = uniqueTokens(query)
        guard !q.isEmpty else { return false }
        let joined = q.joined()
        return evidenceFields(v).contains { fullMatch($0, q, joined) }
    }

    private static func exactInTitle(_ v: VideoItem, query: String) -> Bool {
        let q = uniqueTokens(query)
        return !q.isEmpty && fullMatch(v.title, q, q.joined())
    }

    private static func surnameConflict(_ v: VideoItem, query: String) -> Bool {
        let q = uniqueTokens(query)
        guard q.count >= 2 else { return false }
        let titleTokens = tokens(v.title)
        let given = q[0]
        let surname = q[q.count - 1]
        guard titleTokens.contains(surname), !titleTokens.contains(given) else {
            return false
        }
        // A complete performer name in channel, URL or tags is authoritative
        // evidence and prevents a surname-only title penalty.
        let metadataFields = [v.channel, urlSearchText(v.url), v.tags]
        return !metadataFields.contains { fullMatch($0, q, q.joined()) }
    }

    /// Score is now subordinate to explicit match class. Exact full-name
    /// evidence starts at 100; split-field all-term matches start at 50.
    /// Consensus (max 12) and trust (max 4) cannot outrank an exact name.
    static func smartScore(_ v: VideoItem, query: String,
                           sourcesCount: Int = 1,
                           trust: Double? = nil) -> Int {
        let q = uniqueTokens(query)
        guard !q.isEmpty else { return 0 }
        guard relevant(v, query: query) else { return -100 }
        let exact = exactFullName(v, query: query)
        let titleExact = fullMatch(v.title, q, q.joined())
        let channelExact = fullMatch(v.channel, q, q.joined())
        let urlExact = fullMatch(urlSearchText(v.url), q, q.joined())
        let tagsExact = fullMatch(v.tags, q, q.joined())
        let consensus = sourcesCount <= 1 ? 0 : min(12, (sourcesCount - 1) * 3)
        let trustBonus = Int((4 * min(1.0, max(0.0, trust ?? sourceTrust(v.url)))).rounded())
        let fieldBonus = (titleExact ? 8 : 0) + (channelExact ? 10 : 0)
            + (urlExact ? 6 : 0) + (tagsExact ? 6 : 0)
        let conflictPenalty = surnameConflict(v, query: query) ? 60 : 0
        return (exact ? 100 : 50) + fieldBonus + consensus + trustBonus
            - conflictPenalty
    }

    /// Compatibility tier: exact-name candidates occupy the top band;
    /// admitted split-field matches remain below them.
    static func tierOf(_ score: Int) -> Int {
        score >= 100 ? 0 : (score >= 50 ? 1 : 2)
    }

    static func exactPhrase(_ v: VideoItem, query: String) -> Bool {
        exactInTitle(v, query: query)
    }

    /// Stable video identity for cross-source consensus/deduplication.
    static func identityKey(_ v: VideoItem) -> String {
        if !v.titleKey.isEmpty { return "\(v.titleKey)|\(v.seconds)" }
        return v.key
    }

    static func consensusCounts(_ items: [VideoItem]) -> [String: Int] {
        var hosts: [String: Set<String>] = [:]
        for v in items {
            let key = identityKey(v)
            if key.isEmpty { continue }
            let host = hostOf(v.url).isEmpty ? v.url : hostOf(v.url)
            hosts[key, default: []].insert(host)
        }
        return hosts.mapValues { $0.count }
    }

    /// Globally rank a complete candidate pool. Invalid/partial matches are
    /// removed here as a final defensive gate, including cached candidates.
    static func rankBatch(_ items: [VideoItem], query: String,
                          countsOverride: [String: Int]? = nil) -> [VideoItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return [] }
        let eligible = items.enumerated().filter { relevant($0.element, query: q) }
        let counts = countsOverride ?? consensusCounts(eligible.map { $0.element })
        let scored: [(Int, VideoItem)] = eligible.map { i, v in
            (i, v.withScore(smartScore(
                v, query: q,
                sourcesCount: counts[identityKey(v)] ?? 1)))
        }
        return scored.sorted { a, b in
            let exactA = exactFullName(a.1, query: q)
            let exactB = exactFullName(b.1, query: q)
            if exactA != exactB { return exactA }
            let conflictA = surnameConflict(a.1, query: q)
            let conflictB = surnameConflict(b.1, query: q)
            if conflictA != conflictB { return !conflictA }
            let ca = termCoverage(a.1, query: q)
            let cb = termCoverage(b.1, query: q)
            if ca != cb { return ca > cb }
            if a.1.score != b.1.score { return a.1.score > b.1.score }
            let titleA = exactInTitle(a.1, query: q)
            let titleB = exactInTitle(b.1, query: q)
            if titleA != titleB { return titleA }
            return a.0 < b.0
        }.map { $0.1 }
    }

    static func relevant(_ v: VideoItem, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return true }
        let required = uniqueTokens(q)
        guard !required.isEmpty else { return false }
        return termCoverage(v, query: q) == required.count
    }

    /// Application pagination always slices the globally ranked pool.
    static func pageSlice(_ items: [VideoItem], page: Int,
                          pageSize: Int = SearchEngine.appPageSize) -> [VideoItem] {
        guard page >= 1, pageSize > 0 else { return [] }
        let start = (page - 1) * pageSize
        guard start < items.count else { return [] }
        return Array(items.dropFirst(start).prefix(pageSize))
    }

    /// Keep already displayed page-1 identities fixed when lazy native
    /// source pages add candidates. New candidates are globally ranked in
    /// the remaining tail, so later pages never duplicate/reorder page 1.
    static func preserveCommittedPrefix(_ ranked: [VideoItem],
                                        prefix: [VideoItem]) -> [VideoItem] {
        guard !prefix.isEmpty else { return ranked }
        let committed = Set(prefix.map { identityKey($0) })
        let tail = ranked.filter { !committed.contains(identityKey($0)) }
        return prefix + tail
    }

    /// Compatibility overload for callers/tests that only have title+URL.
    static func relevant(title: String, url: String, query: String) -> Bool {
        let item = VideoItem(title: title, url: url, thumb: "", seconds: 0)
        return relevant(item, query: query)
    }

    static func noResultPage(body: String, pageUrl: String,
                             fallbackRule: SearchFallbackRule? = nil,
                             query: String = "") -> Bool {
        let low = body.lowercased()
        if noResultMarkers.contains(where: { low.contains($0) }) { return true }
        let rule = fallbackRule ?? kSources.first(where: {
            let configured = $0.host.lowercased()
            let actual = hostOf(pageUrl)
            return actual == configured || actual.hasSuffix(configured)
                || configured.hasSuffix(actual)
        })?.fallbackRule ?? .none
        switch rule {
        case .none, .randomUnlessQueryMatch:
            return false
        case .bodyContains(let marker):
            return low.contains(marker.lowercased())
        case .bodyContainsUnless(let marker, let unless):
            return low.contains(marker.lowercased())
                && !low.contains(unless.lowercased())
        }
    }

    /// A redirected search request landing on an unqualified root page is
    /// a homepage fallback, unless the final URL still carries the query in
    /// a recognized search parameter.
    static func isHomepageFallback(requestedURL: String, finalURL: String,
                                   query: String) -> Bool {
        guard requestedURL != finalURL,
              let final = URLComponents(string: finalURL) else { return false }
        let path = final.path.isEmpty ? "/" : final.path
        guard path == "/" || path.lowercased() == "/home" else { return false }
        let searchNames: Set<String> = ["q", "query", "search", "s", "what", "keyword"]
        let queryText = (final.queryItems ?? []).filter {
            searchNames.contains($0.name.lowercased())
        }.compactMap(\.value).joined(separator: " ")
        let required = uniqueTokens(query)
        if !required.isEmpty {
            let queryTokens = Set(tokens(queryText))
            if required.allSatisfy({ tokenHit($0, in: queryTokens) }) { return false }
        }
        return true
    }

    /// Remove overlap between successive native pages from one source.
    /// URL identity catches exact repeats; title+duration catches mirrored
    /// copies while allowing a same-title video with a different duration.
    static func onlyNewPageItems(previouslySeen: [VideoItem],
                                 current: [VideoItem]) -> [VideoItem] {
        let urls = Set(previouslySeen.map { $0.key })
        let identities = Set(previouslySeen.map { identityKey($0) })
        return current.filter { item in
            !urls.contains(item.key) && !identities.contains(identityKey(item))
        }
    }

    static func trustSiteResults(_ items: [VideoItem], query: String,
                                 noResultPage: Bool = false,
                                 pageUrl: String = "") -> [VideoItem] {
        guard !noResultPage else { return [] }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return items
        }
        // Every source is held to the same card-level relevance contract.
        return items.filter { relevant($0, query: query) }
    }

    /// Cached results are revalidated with current metadata-aware relevance
    /// and globally ranked before the first cached paint.
    static func prepareSeed(_ items: [VideoItem], query: String) -> [VideoItem] {
        let displayable = items.filter(isDisplayableResult)
        let trusted = trustSiteResults(displayable, query: query)
        return rankBatch(trusted, query: query)
    }

    static func isJunk(title: String, url: String) -> Bool {
        let t = title.lowercased().trimmingCharacters(in: .whitespaces)
        if t.count < 4 { return true }
        if junkTitles.contains(where: {
            t == $0 || t.hasPrefix("\($0) ") || t.hasPrefix("\($0):")
        }) { return true }
        let u = url.lowercased()
        if junkPaths.contains(where: { u.contains($0) }) { return true }
        if u.contains("lang=") || u.contains("/xx/") || u.hasSuffix("/xx") {
            return true
        }
        return false
    }

    private static func thumb(_ img: HTMLElement, pageUrl: String) -> String {
        for attr in ["data-src", "data-original", "data-thumb",
                     "data-lazy-src", "src"] {
            var v = (img.attrs[attr] ?? "").trimmingCharacters(in: .whitespaces)
            if v.isEmpty || v.hasPrefix("data:") { continue }
            if v.hasPrefix("//") { v = "https:" + v }
            if v.hasPrefix("/") {
                guard let r = resolveUrl(pageUrl, v) else { continue }
                v = r
            }
            let l = v.lowercased()
            if !l.hasPrefix("http") { continue }
            if l.contains("blank") || l.contains("placeholder")
                || l.contains("logo") || l.contains("avatar")
                || l.contains("1x1") || l.hasSuffix(".svg") { continue }
            return v
        }
        return ""
    }

    /// Duration from the card itself: anchor text, then ancestors,
    /// but never a huge container (that would borrow a neighbour's time).
    private static func cardDuration(_ a: HTMLElement) -> Int {
        var el: HTMLElement? = a
        for _ in 0..<5 {
            guard let e = el else { break }
            let text = rxReplace(#"\s+"#, e.textCapped(701), " ")
            if text.count <= 700 {
                let s = parseDuration(text)
                if s >= 30 { return s }
            }
            el = e.parent
        }
        return 0
    }

    /// Title: anchor title / img alt first; some tubes put the title
    /// in a sibling link inside the same card.
    private static func cardTitle(_ a: HTMLElement, _ img: HTMLElement) -> String {
        var title = rxReplace(#"\s+"#, (a.attrs["title"] ?? img.attrs["alt"] ?? "")
            .trimmingCharacters(in: .whitespaces), " ")
        if title.count >= 4 { return title }
        var el = a.parent
        for _ in 0..<4 {
            guard let e = el else { break }
            let text = rxReplace(#"\s+"#, e.textCapped(701), " ")
            if text.count <= 700 {
                for link in e.descendants("a") where link.attrs["href"] != nil {
                    let lt = rxReplace(#"\s+"#,
                        (link.attrs["title"] ?? link.text)
                            .trimmingCharacters(in: .whitespaces), " ")
                    if lt.count > title.count { title = lt }
                }
                if title.count >= 4 { return title }
            }
            el = e.parent
        }
        return title
    }

    /// Collect performer/channel and tag metadata from the bounded card
    /// ancestry. Keep scanning more than the first qualifying ancestor so
    /// separate cast and tag links are not silently lost.
    private static func cardSignals(_ a: HTMLElement) -> (String, String) {
        var el = a.parent
        var channel: [String] = []
        var tags: [String] = []
        var visited = Set<String>()
        for _ in 0..<4 {
            guard let e = el else { break }
            let text = rxReplace(#"\s+"#, e.textCapped(701), " ")
            if text.count <= 700 && e.descendants("img").count <= 2 {
                for link in e.descendants("a") {
                    guard let href0 = link.attrs["href"] else { continue }
                    let href = href0.lowercased()
                    let label0 = link.attrs["title"] ?? link.attrs["aria-label"]
                        ?? link.text
                    let label = rxReplace(#"\s+"#,
                        label0.trimmingCharacters(in: .whitespaces), " ")
                    let slug = href.split(separator: "/")
                        .filter { !$0.isEmpty }.last.map(String.init) ?? ""
                    let value = label.count >= 2 ? label : slug
                    if value.isEmpty { continue }
                    let path = URLComponents(string: href0)?.path.lowercased() ?? href
                    let channelPath = ["/model", "/channel", "/pornstar", "/performer",
                                       "/user/", "/profile", "/actor", "/cast", "/star/"]
                        .contains(where: { path.contains($0) })
                    let tagPath = ["/tag", "/categor", "/keyword"].contains {
                        path.contains($0)
                    }
                    let key = value.lowercased()
                    if channelPath && visited.insert("c|\(key)").inserted {
                        channel.append(value)
                    } else if tagPath && visited.insert("t|\(key)").inserted {
                        tags.append(value)
                    }
                }
            }
            el = e.parent
        }
        return (channel.joined(separator: " "), tags.joined(separator: " "))
    }

    static func parse(body: String, pageUrl: String, query: String,
                      fallbackRule: SearchFallbackRule? = nil) -> [VideoItem] {
        let noResult = noResultPage(body: body, pageUrl: pageUrl,
                                    fallbackRule: fallbackRule, query: query)
        if noResult { return [] }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            return parseJson(body: body, pageUrl: pageUrl, query: query,
                             fallbackRule: fallbackRule)
        }
        if pageUrl.contains("allpornstream.com") {
            return parseAllPornStream(body: body, pageUrl: pageUrl, query: query,
                                      fallbackRule: fallbackRule)
        }
        let doc = parseHTML(body)
        var out: [VideoItem] = []
        var seen = Set<String>()
        for a in doc.descendants("a") {
            guard let href = a.attrs["href"], !href.isEmpty,
                  !href.hasPrefix("#"), !href.hasPrefix("javascript")
            else { continue }
            // Scan every img in the anchor: some tubes put an SVG icon
            // before the real thumbnail.
            var img: HTMLElement?
            var thumbUrl = ""
            for candidate in a.descendants("img") {
                thumbUrl = thumb(candidate, pageUrl: pageUrl)
                if !thumbUrl.isEmpty { img = candidate; break }
            }
            guard let img, !thumbUrl.isEmpty else { continue }
            let seconds = cardDuration(a)
            if seconds < 30 { continue }
            var title = cardTitle(a, img)
            title = rxReplace(#"\b\d{1,2}:[0-5]\d(?::[0-5]\d)?\b"#, title, "")
                .trimmingCharacters(in: .whitespaces)
            guard let url = resolveUrl(pageUrl, href) else { continue }
            if isJunk(title: title, url: url) { continue }
            let (channel, tags) = cardSignals(a)
            var item = VideoItem(title: title, url: url, thumb: thumbUrl,
                                 seconds: seconds, referer: pageUrl,
                                 channel: channel, tags: tags)
            guard relevant(item, query: query) else { continue }
            item = item.withScore(smartScore(item, query: query))
            if seen.insert(item.key).inserted { out.append(item) }
            if out.count >= 40 { break }
        }
        return trustSiteResults(out, query: query, pageUrl: pageUrl)
    }

    /// allpornstream: cards in the Next.js RSC payload as escaped
    /// JSON-LD VideoObject entries. Preview mp4s are never candidates.
    static func parseAllPornStream(body: String, pageUrl: String,
                                   query: String,
                                   fallbackRule: SearchFallbackRule? = nil) -> [VideoItem] {
        if noResultPage(body: body, pageUrl: pageUrl,
                        fallbackRule: fallbackRule, query: query) { return [] }
        let flat = body
            .replacingOccurrences(of: "\\\\\"", with: "\"")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\/", with: "/")
        var out: [VideoItem] = []
        var seen = Set<String>()
        let pattern = #""@type":"VideoObject","@id":"(https://allpornstream\.com/post/[^"]+)""#
            + #".*?"name":"((?:[^"\\]|\\.)*)""#
            + #".*?"thumbnailUrl":\["([^"]+)""#
            + #".*?"duration":"PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?""#
        for m in rxMatches(pattern, flat, options: [.dotMatchesLineSeparators]) {
            guard let url = m[1], let thumbUrl = m[3] else { continue }
            var title = m[2] ?? ""
            if let data = "\"\(title)\"".data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(
                   with: data, options: [.fragmentsAllowed]) as? String {
                title = decoded
            }
            title = title.trimmingCharacters(in: .whitespaces)
            let hh: Int = Int(m[4] ?? "") ?? 0
            let mm: Int = Int(m[5] ?? "") ?? 0
            let ss: Int = Int(m[6] ?? "") ?? 0
            let seconds: Int = hh * 3600 + mm * 60 + ss
            if title.isEmpty || thumbUrl.isEmpty || seconds < 30 { continue }
            if isJunk(title: title, url: url) { continue }
            var item = VideoItem(title: title, url: url, thumb: thumbUrl,
                                 seconds: seconds, referer: pageUrl)
            guard relevant(item, query: query) else { continue }
            item = item.withScore(smartScore(item, query: query))
            if seen.insert(item.key).inserted { out.append(item) }
            if out.count >= 40 { break }
        }
        return trustSiteResults(out, query: query, pageUrl: pageUrl)
    }

    static func parseJson(body: String, pageUrl: String,
                          query: String,
                          fallbackRule: SearchFallbackRule? = nil) -> [VideoItem] {
        if noResultPage(body: body, pageUrl: pageUrl,
                        fallbackRule: fallbackRule, query: query) { return [] }
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let j = obj as? [String: Any],
              let list = (j["videos"] ?? j["results"]) as? [Any] else { return [] }
        var out: [VideoItem] = []
        for entry in list {
            guard let v = entry as? [String: Any] else { continue }
            func stringify(_ x: Any?) -> String {
                switch x {
                case let s as String: return s
                case let n as NSNumber: return n.stringValue
                case let arr as [Any]:
                    return arr.map { stringify($0) }.joined(separator: " ")
                case let dict as [String: Any]:
                    return dict.values.map { stringify($0) }
                        .joined(separator: " ")
                default: return ""
                }
            }
            let title = stringify(v["title"]).trimmingCharacters(in: .whitespaces)
            let url = stringify(v["url"] ?? v["link"])
            var thumbUrl = ""
            if let dt = v["default_thumb"] as? [String: Any] {
                thumbUrl = stringify(dt["src"])
            }
            if thumbUrl.isEmpty {
                thumbUrl = stringify(v["thumb"] ?? v["thumbnail"])
            }
            let seconds = parseDuration(
                stringify(v["length_min"] ?? v["duration"] ?? v["length"]))
            if title.isEmpty || url.isEmpty
                || thumbUrl.trimmingCharacters(in: .whitespaces).isEmpty
                || seconds < 30 { continue }
            if isJunk(title: title, url: url) { continue }
            func field(_ keys: [String]) -> String {
                var values: [String] = []
                var seen = Set<String>()
                for k in keys {
                    let value = stringify(v[k]).trimmingCharacters(in: .whitespaces)
                    guard !value.isEmpty else { continue }
                    let normalized = value.lowercased()
                    if seen.insert(normalized).inserted { values.append(value) }
                }
                return values.joined(separator: " ")
            }
            var item = VideoItem(
                title: title, url: url, thumb: thumbUrl, seconds: seconds,
                referer: pageUrl,
                channel: field(["channel", "uploader", "performer", "model",
                                "models", "pornstars", "actors"]),
                tags: field(["tags", "categories", "keywords"]))
            guard relevant(item, query: query) else { continue }
            item = item.withScore(smartScore(item, query: query))
            out.append(item)
            if out.count >= 40 { break }
        }
        return trustSiteResults(out, query: query, pageUrl: pageUrl)
    }
}

// MARK: - StableResults

/// Merge and globally rerank the complete admitted pool. The UI's page
/// cache preserves already-visited 30-item slices; the underlying search
/// collection itself is never treated as source-page-sized blocks.
final class StableResults {
    static let maxItems = 2_000
    let query: String
    private var _items: [VideoItem] = []
    private(set) var painted = false

    init(seed: [VideoItem] = [], query: String = "") {
        self.query = query
        let validSeed = seed.filter {
            isDisplayableResult($0) && SearchParser.relevant($0, query: query)
        }
        let consensus = SearchParser.consensusCounts(validSeed)
        _items = SearchParser.rankBatch(
            Self.dedupeBatch(validSeed, query: query),
            query: query, countsOverride: consensus)
        painted = !_items.isEmpty
    }

    var items: [VideoItem] { _items }
    var isEmpty: Bool { _items.isEmpty }

    /// Download-friendliness is only a final tie-break after relevance.
    static func sourceRank(_ v: VideoItem) -> Int {
        let host = hostOf(v.url)
        if host.contains("allpornstream") || host.contains("feettube") { return 0 }
        if host.contains("fullporner") || host.contains("thotchicks")
            || host.contains("hornyleak") || host.contains("leakporner")
            || host.contains("leakslove") { return 1 }
        if host.contains("pornone") || host.contains("fpo.xxx")
            || host.contains("thepornbang") || host.contains("watchporn")
            || host.contains("ifuqyou") || host.contains("eporner")
            || host.contains("youjizz") { return 3 }
        return 2
    }

    private static func metadataCount(_ v: VideoItem) -> Int {
        (v.channel.isEmpty ? 0 : 1) + (v.tags.isEmpty ? 0 : 1)
    }

    private static func merged(_ preferred: VideoItem,
                               _ other: VideoItem) -> VideoItem {
        func join(_ a: String, _ b: String) -> String {
            var seen = Set<String>()
            return [a, b].filter { !$0.isEmpty }
                .flatMap { $0.components(separatedBy: " ") }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
                .joined(separator: " ")
        }
        return VideoItem(
            title: preferred.title, url: preferred.url, thumb: preferred.thumb,
            seconds: preferred.seconds, referer: preferred.referer,
            score: max(preferred.score, other.score),
            channel: join(preferred.channel, other.channel),
            tags: join(preferred.tags, other.tags))
    }

    private static func isBetter(_ candidate: VideoItem, than current: VideoItem,
                                 query: String) -> Bool {
        let ce = SearchParser.exactFullName(candidate, query: query)
        let oe = SearchParser.exactFullName(current, query: query)
        if ce != oe { return ce }
        let cc = SearchParser.termCoverage(candidate, query: query)
        let oc = SearchParser.termCoverage(current, query: query)
        if cc != oc { return cc > oc }
        if candidate.score != current.score { return candidate.score > current.score }
        if metadataCount(candidate) != metadataCount(current) {
            return metadataCount(candidate) > metadataCount(current)
        }
        return sourceRank(candidate) > sourceRank(current)
    }

    /// Same normalized title AND duration denotes one result. Different
    /// durations remain distinct. Duplicate copies merge performer/tag
    /// metadata, while relevance outranks playback convenience.
    static func dedupeBatch(_ batch: [VideoItem],
                            query: String = "") -> [VideoItem] {
        var best: [String: (Int, VideoItem)] = [:]
        var order: [String] = []
        for (i, v) in batch.enumerated() {
            let key = SearchParser.identityKey(v)
            if let current = best[key] {
                let currentItem = current.1
                let preferred = isBetter(v, than: currentItem, query: query) ? v : currentItem
                let other = preferred.url == v.url ? currentItem : v
                best[key] = (current.0, merged(preferred, other))
            } else {
                best[key] = (i, v)
                order.append(key)
            }
        }
        return order.compactMap { best[$0]?.1 }
    }

    /// Insert then globally rerank. Used by the portable harness and any
    /// caller that incrementally assembles a pool; network search uses the
    /// same parser ranker after each complete source-page round.
    @discardableResult
    func addBatch(_ batch: [VideoItem]) -> Bool {
        guard !batch.isEmpty else { return false }
        let old = _items
        let combined = _items + batch.filter {
            isDisplayableResult($0) && SearchParser.relevant($0, query: query)
        }
        let consensus = SearchParser.consensusCounts(combined)
        let deduped = Self.dedupeBatch(combined, query: query)
        _items = Array(SearchParser.rankBatch(
            deduped, query: query, countsOverride: consensus)
            .prefix(Self.maxItems))
        let changed = _items != old
        if changed { painted = true }
        return changed
    }
}

// MARK: - allpornstream mirror gate

/// Search cards carry no provider info, and a doodstream-only post
/// can never play (Cloudflare blocks script clients; not bypassed).
/// Every shown video must work, so each such card is verified
/// against its post page before it may appear: only posts with a
/// mixdrop, streamtape or filemoon mirror pass.
enum ApsMirrorFilter {
    static let playableProviders: Set<String> = ["mixdrop", "streamtape", "filemoon"]
    private static let lock = NSLock()
    private static var verdicts: [String: Bool] = [:]

    static func isAps(_ v: VideoItem) -> Bool {
        hostOf(v.url).contains("allpornstream")
    }

    /// Providers named in a post page body (testable).
    static func providersOf(_ body: String) -> Set<String> {
        let flat = body
            .replacingOccurrences(of: "\\\\\"", with: "\"")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\/", with: "/")
        return Set(rxMatches(#""hosting_provider"\s*:\s*"([^"]+)""#, flat)
            .compactMap { $0[1]?.lowercased() })
    }

    /// True only with a playable mirror.
    static func playableBody(_ body: String) -> Bool {
        !providersOf(body).isDisjoint(with: playableProviders)
    }

    private static func verify(_ v: VideoItem) async -> Bool {
        lock.lock()
        let cached = verdicts[v.url]
        lock.unlock()
        if let cached { return cached }
        let r = await Net.get(v.url, referer: v.url, timeout: 8,
                              maxBytes: 160 * 1024)
        // Unverified = not shown.
        let ok = r.map { playableBody($0.body) } ?? false
        lock.lock()
        verdicts[v.url] = ok
        lock.unlock()
        return ok
    }

    /// Drop doodstream-only items; others pass untouched. Bounded
    /// 4-wide so verifies never starve the shared page gate.
    static func filter(_ items: [VideoItem]) async -> [VideoItem] {
        if !items.contains(where: isAps) { return items }
        let gate = AsyncGate(4)
        let verdicts: [Bool] = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, v) in items.enumerated() {
                group.addTask {
                    if !isAps(v) { return (i, true) }
                    guard await gate.acquire() else { return (i, false) }
                    let ok = await verify(v)
                    gate.release()
                    return (i, ok)
                }
            }
            var out = [Bool](repeating: true, count: items.count)
            for await (i, ok) in group { out[i] = ok }
            return out
        }
        return items.enumerated().filter { verdicts[$0.offset] }.map { $0.element }
    }
}

// MARK: - SearchEngine

/// Multi-source search pool. Native source pages are fetched into one
/// query-wide candidate pool, ranked once across all hosts, then sliced
/// into application pages of 30. Previously visited UI pages are cached
/// by SearchView and therefore remain stable when later source pages load.
final class SearchEngine: @unchecked Sendable {
    static let shared = SearchEngine()
    static let ttl: TimeInterval = 15 * 60
    static let appPageSize = 30
    static let firstPaintDeadline: TimeInterval = 2.5
    static let pageOneExpansionRounds = 1
    static let maxRawPoolItems = 2_400
    static let maxSourcePageItems = 80
    private static let maxPoolItems = 2_000
    private static let maxNativePages = 20
    private static let maxPageOneRounds = 1 + pageOneExpansionRounds
    private static let memEntries = 10
    private static let poolEntries = 3
    // 46 first-page source entries fit; 80 items each bounds the auxiliary
    // dedupe history to at most 3,840 compact VideoItems.
    private static let maxCumulativeEntries = 48
    private static let maxCumulativeItems = 80

    let sources: [SourceDef] = buildSources()

    private struct Entry {
        let items: [VideoItem]
        let at: Date
    }

    private struct PoolEntry {
        // A hard ceiling prevents slow/broad queries from retaining every
        // card returned by every source-native page.
        var rawItems: [VideoItem] = []
        var sourcePages: [String: Int] = [:]
        var hasMoreHosts: Set<String> = []
        var committedPrefix: [VideoItem] = []
        var didCommitFirstPage = false
        var loadedPageOne = false
    }

    private enum RoundEvent {
        case result(index: Int, source: SourceDef, page: Int, items: [VideoItem])
        case deadline
        case cancelled
    }

    private let lock = NSLock()
    private var mem: [String: Entry] = [:]
    private var memOrder: [String] = []
    private var pools: [String: PoolEntry] = [:]
    private var poolOrder: [String] = []
    private var sourcePageCumulative: [String: [VideoItem]] = [:]
    private var cumulativeOrder: [String] = []
    private var gens: [String: Int] = [:]

    private init() {}

    private func isStale(_ channel: String, _ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gens[channel] != gen
    }

    private func sourcePageKey(_ query: String, _ host: String, _ page: Int) -> String {
        "\(query.trimmingCharacters(in: .whitespaces).lowercased())|\(host)|\(page)"
    }

    private func rememberSourcePage(_ key: String, _ cumulative: [VideoItem]) {
        lock.lock()
        if sourcePageCumulative[key] == nil { cumulativeOrder.append(key) }
        sourcePageCumulative[key] = Array(cumulative.prefix(Self.maxCumulativeItems))
        while cumulativeOrder.count > Self.maxCumulativeEntries {
            sourcePageCumulative.removeValue(forKey: cumulativeOrder.removeFirst())
        }
        lock.unlock()
    }

    private func cumulative(_ key: String) -> [VideoItem]? {
        lock.lock(); defer { lock.unlock() }
        return sourcePageCumulative[key]
    }

    private func remember(_ key: String, _ items: [VideoItem]) {
        lock.lock()
        if mem[key] == nil { memOrder.append(key) }
        mem[key] = Entry(items: items, at: Date())
        while memOrder.count > Self.memEntries {
            mem.removeValue(forKey: memOrder.removeFirst())
        }
        lock.unlock()
    }

    private func cached(_ key: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = mem[key] else { return nil }
        memOrder.removeAll { $0 == key }
        memOrder.append(key)
        return hit
    }

    private func pool(_ key: String) -> PoolEntry? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = pools[key] else { return nil }
        poolOrder.removeAll { $0 == key }
        poolOrder.append(key)
        return hit
    }

    private func rememberPool(_ key: String, _ value: PoolEntry) {
        lock.lock()
        if pools[key] == nil { poolOrder.append(key) }
        pools[key] = value
        while poolOrder.count > Self.poolEntries {
            pools.removeValue(forKey: poolOrder.removeFirst())
        }
        lock.unlock()
    }

    private func fetch(_ s: SourceDef, query: String, channel: String,
                       gen: Int, page: Int) async -> [VideoItem] {
        // One total budget per source/page, including gate queue time and
        // alternate URL attempts; no slow host can hold a search round open.
        let sourceDeadline = Date().addingTimeInterval(3)
        for url in s.pageUrlsFor(query, page) {
            if isStale(channel, gen) { return [] }
            let remaining = sourceDeadline.timeIntervalSinceNow
            guard remaining > 0.05 else { break }
            let r = await Net.get(
                url, referer: url, timeout: remaining,
                cancelled: { [weak self] in self?.isStale(channel, gen) ?? true },
                desktopUa: s.desktopUa)
            guard let r, !isStale(channel, gen) else { continue }
            let finalURL = r.finalUrl.isEmpty ? url : r.finalUrl
            if SearchParser.isHomepageFallback(
                requestedURL: url, finalURL: finalURL, query: query) {
                Diag.note("search.homepageFallback.\(s.host)",
                          NSError(domain: "search", code: 2))
                continue
            }
            // Parse against the final response URL so relative links resolve
            // correctly after a legitimate canonical-host redirect.
            let items0 = await Task.detached(priority: .userInitiated) {
                SearchParser.parse(body: r.body, pageUrl: finalURL,
                                   query: query, fallbackRule: s.fallbackRule)
            }.value
            // Keep a single unusually broad source page from creating a
            // large temporary fan-in array before the query-wide pool cap.
            var items = Array(items0.prefix(Self.maxSourcePageItems))
            if !items.isEmpty {
                if s.host.contains("allpornstream") {
                    items = await ApsMirrorFilter.filter(items)
                    if isStale(channel, gen) { return [] }
                }
                let pageKey = sourcePageKey(query, s.host, page)
                if page > 1,
                   let previous = cumulative(sourcePageKey(query, s.host, page - 1)),
                   !previous.isEmpty {
                    let novel = SearchParser.onlyNewPageItems(
                        previouslySeen: previous, current: items)
                    if novel.isEmpty {
                        Diag.note("search.paginationDuplicate.\(s.host)",
                                  NSError(domain: "search", code: 1))
                        return []
                    }
                    let boundedNovel = Array(novel.prefix(Self.maxSourcePageItems))
                    rememberSourcePage(pageKey, previous + boundedNovel)
                    return boundedNovel
                }
                rememberSourcePage(pageKey, items)
                return items
            }
            if s.primary { break }
        }
        return []
    }

    /// Fetch a native source page concurrently. When a first-paint deadline
    /// is supplied, the parent receives an ordered partial snapshot at the
    /// deadline and as later sources finish; requests continue in the
    /// background until completion or cancellation.
    private func fetchRound(
        query: String, channel: String, gen: Int,
        requests: [(index: Int, source: SourceDef, page: Int)],
        firstPaintAfter: TimeInterval? = nil,
        onPartial: (([(index: Int, source: SourceDef, page: Int, items: [VideoItem])]) -> Void)? = nil
    ) async -> [(index: Int, source: SourceDef, page: Int, items: [VideoItem])] {
        await withTaskGroup(of: RoundEvent.self) { group in
            for request in requests {
                group.addTask { [self] in
                    let list = await fetch(request.source, query: query,
                                           channel: channel, gen: gen,
                                           page: request.page)
                    return .result(index: request.index, source: request.source,
                                   page: request.page, items: list)
                }
            }
            if let firstPaintAfter {
                group.addTask {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(firstPaintAfter * 1_000_000_000))
                        return .deadline
                    } catch {
                        return .cancelled
                    }
                }
            }

            var results: [(index: Int, source: SourceDef, page: Int, items: [VideoItem])] = []
            var completed = 0
            var deadlineReached = false
            var lastEmission = Date.distantPast
            for await event in group {
                if isStale(channel, gen) {
                    group.cancelAll()
                    break
                }
                switch event {
                case let .result(index, source, page, items):
                    results.append((index, source, page, items))
                    completed += 1
                    if deadlineReached,
                       Date().timeIntervalSince(lastEmission) >= 0.18,
                       let onPartial {
                        lastEmission = Date()
                        onPartial(results.sorted { $0.index < $1.index })
                    }
                case .deadline:
                    deadlineReached = true
                    lastEmission = Date()
                    onPartial?(results.sorted { $0.index < $1.index })
                case .cancelled:
                    break
                }
                if completed >= requests.count {
                    // Avoid waiting for the unused deadline sleeper after
                    // every source has already completed.
                    group.cancelAll()
                }
            }
            return results.sorted { $0.index < $1.index }
        }
    }

    private func appendBounded(_ items: [VideoItem], to pool: inout PoolEntry) {
        let remaining = Self.maxRawPoolItems - pool.rawItems.count
        guard remaining > 0, !items.isEmpty else { return }
        pool.rawItems.append(contentsOf: items.prefix(remaining))
    }

    private func commitProgress(
        _ pool: inout PoolEntry, query: String, page: Int,
        additional: [VideoItem], onHasNext: ((Bool) -> Void)?,
        yield: ([VideoItem]) -> Void
    ) -> Bool {
        var raw = pool.rawItems
        let room = max(0, Self.maxRawPoolItems - raw.count)
        if room > 0 { raw.append(contentsOf: additional.prefix(room)) }
        var ranked = rankedPool(raw, query: query)
        if pool.didCommitFirstPage {
            ranked = SearchParser.preserveCommittedPrefix(
                ranked, prefix: pool.committedPrefix)
        }
        let pageItems = SearchParser.pageSlice(
            ranked, page: page, pageSize: Self.appPageSize)
        guard !pageItems.isEmpty else { return false }

        let committedCount = min(page * Self.appPageSize, ranked.count)
        if committedCount > pool.committedPrefix.count {
            pool.committedPrefix = Array(ranked.prefix(committedCount))
        }
        pool.didCommitFirstPage = true
        rememberPool("search-pool-v4|\(query.lowercased())", pool)
        onHasNext?(!pool.hasMoreHosts.isEmpty || ranked.count > page * Self.appPageSize)
        yield(pageItems)
        return true
    }

    private func rankedPool(_ raw: [VideoItem], query: String) -> [VideoItem] {
        let eligible = raw.filter {
            isDisplayableResult($0) && SearchParser.relevant($0, query: query)
        }
        let consensus = SearchParser.consensusCounts(eligible)
        let deduped = StableResults.dedupeBatch(eligible, query: query)
        return Array(SearchParser.rankBatch(
            deduped, query: query, countsOverride: consensus)
            .prefix(Self.maxPoolItems))
    }

    /// Public stream yields an application-page slice, never a native
    /// source page or an unbounded merged list.
    func stream(query: String, channel: String = "search", page: Int = 1,
                onHasNext: ((Bool) -> Void)? = nil) -> AsyncStream<[VideoItem]> {
        let engine = self
        return AsyncStream { continuation in
            let task = Task {
                await engine.run(query: query, channel: channel, page: max(1, page),
                                 onHasNext: onHasNext) { continuation.yield($0) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(query: String, channel: String, page: Int,
                     onHasNext: ((Bool) -> Void)?,
                     yield: @escaping ([VideoItem]) -> Void) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryTokens = SearchParser.tokens(q)
        guard !q.isEmpty, !queryTokens.isEmpty else {
            onHasNext?(false)
            yield([])
            return
        }

        lock.lock()
        let gen = (gens[channel] ?? 0) + 1
        gens[channel] = gen
        lock.unlock()

        // Versioned keys make pre-fix caches ineligible for the new
        // admission/ranking semantics.
        let normalized = q.lowercased()
        let poolKey = "search-pool-v4|\(normalized)"
        let pageKey = "search-v4|\(normalized)#\(page)"
        var shownCached = false

        // A cached page may paint immediately, but is always revalidated.
        var cachedPage = cached(pageKey)
        if cachedPage == nil, let disk = await DiskCache.read(key: pageKey) {
            if isStale(channel, gen) { return }
            cachedPage = Entry(items: disk.items, at: disk.at)
            remember(pageKey, disk.items)
        }
        if let cachedPage {
            let seed = SearchParser.prepareSeed(cachedPage.items, query: q)
            if !seed.isEmpty {
                yield(Array(seed.prefix(Self.appPageSize)))
                shownCached = true
            }
        }

        var poolState = pool(poolKey) ?? PoolEntry()
        // When a later app page is opened after an engine/cache lifecycle
        // boundary, restore every previously committed app slice in order.
        // This prevents page 2/3 from drifting when the in-memory pool was
        // evicted or the app was relaunched.
        if page > 1 && poolState.committedPrefix.isEmpty {
            var restored: [VideoItem] = []
            var restoredIDs = Set<String>()
            for committedPage in 1..<page {
                let committedKey = "search-v4|\(normalized)#\(committedPage)"
                var committedEntry = cached(committedKey)
                if committedEntry == nil,
                   let disk = await DiskCache.read(key: committedKey) {
                    if isStale(channel, gen) { return }
                    committedEntry = Entry(items: disk.items, at: disk.at)
                    remember(committedKey, disk.items)
                }
                guard let committedEntry else { break }
                // Preserve stored order; only revalidate admission/displayability.
                let valid = committedEntry.items.filter {
                    isDisplayableResult($0) && SearchParser.relevant($0, query: q)
                }
                for item in valid {
                    let identity = SearchParser.identityKey(item)
                    if restoredIDs.insert(identity).inserted {
                        restored.append(item)
                    }
                }
            }
            poolState.committedPrefix = restored
            poolState.didCommitFirstPage = !restored.isEmpty
        }
        if !poolState.loadedPageOne {
            let requests = sources.enumerated().map {
                (index: $0.offset, source: $0.element, page: 1)
            }
            // Make app-page expansion availability known before the first
            // paint; page 1 may be opened while the remaining round finishes.
            poolState.hasMoreHosts = Set(sources.compactMap {
                $0.pageTemplate == nil ? nil : $0.host
            })
            let didEmit = await fetchRound(
                query: q, channel: channel, gen: gen, requests: requests,
                firstPaintAfter: Self.firstPaintDeadline,
                onPartial: { partial in
                    guard !self.isStale(channel, gen) else { return }
                    let incoming = partial.flatMap { $0.items }
                    if self.commitProgress(&poolState, query: q, page: page,
                                      additional: incoming,
                                      onHasNext: onHasNext, yield: yield) {
                        shownCached = true
                    }
                })
            if isStale(channel, gen) { return }
            poolState.loadedPageOne = true
            for result in didEmit {
                poolState.sourcePages[result.source.host] = 1
                appendBounded(result.items, to: &poolState)
            }
            rememberPool(poolKey, poolState)
        }

        var ranked = rankedPool(poolState.rawItems, query: q)
        let requiredCount = page * Self.appPageSize
        var nativeRounds = 1

        if poolState.didCommitFirstPage {
            ranked = SearchParser.preserveCommittedPrefix(
                ranked, prefix: poolState.committedPrefix)
        }

        // App page 1 gets one native expansion round at most. Later app
        // pages can extend farther, but every round remains bounded by the
        // source-page maximum and by the raw-pool memory ceiling.
        let roundLimit = page == 1 ? Self.maxPageOneRounds : Self.maxNativePages
        while ranked.count < requiredCount,
              !poolState.hasMoreHosts.isEmpty,
              nativeRounds < roundLimit,
              !isStale(channel, gen) {
            let requests: [(index: Int, source: SourceDef, page: Int)] =
                sources.enumerated().compactMap { index, source in
                    guard poolState.hasMoreHosts.contains(source.host),
                          source.pageTemplate != nil else { return nil }
                    let nextPage = (poolState.sourcePages[source.host] ?? 1) + 1
                    return (index: index, source: source, page: nextPage)
                }
            if requests.isEmpty { poolState.hasMoreHosts = []; break }
            let round = await fetchRound(query: q, channel: channel,
                                         gen: gen, requests: requests)
            if isStale(channel, gen) { return }
            var returnedHosts = Set<String>()
            for result in round {
                returnedHosts.insert(result.source.host)
                poolState.sourcePages[result.source.host] = result.page
                if result.items.isEmpty {
                    poolState.hasMoreHosts.remove(result.source.host)
                } else {
                    appendBounded(result.items, to: &poolState)
                }
            }
            // Failed/cancelled requests must not spin forever.
            for request in requests where !returnedHosts.contains(request.source.host) {
                poolState.hasMoreHosts.remove(request.source.host)
            }
            nativeRounds += 1
            rememberPool(poolKey, poolState)
            ranked = rankedPool(poolState.rawItems, query: q)
            if poolState.didCommitFirstPage {
                ranked = SearchParser.preserveCommittedPrefix(
                    ranked, prefix: poolState.committedPrefix)
            }
        }

        if isStale(channel, gen) { return }
        ranked = SearchParser.preserveCommittedPrefix(
            ranked, prefix: poolState.committedPrefix)
        let pageItems = SearchParser.pageSlice(
            ranked, page: page, pageSize: Self.appPageSize)
        // Commit every app page reached, not just page 1. Later native source
        // pages may improve ordering only in the unseen tail.
        let committedCount = min(page * Self.appPageSize, ranked.count)
        if committedCount > poolState.committedPrefix.count {
            poolState.committedPrefix = Array(ranked.prefix(committedCount))
        }
        poolState.didCommitFirstPage = true
        rememberPool(poolKey, poolState)
        let hasNext = ranked.count > page * Self.appPageSize
            || !poolState.hasMoreHosts.isEmpty
        onHasNext?(hasNext)

        if !pageItems.isEmpty {
            remember(pageKey, pageItems)
            Task { await DiskCache.write(key: pageKey, items: pageItems) }
            yield(pageItems)
        } else if !shownCached {
            yield([])
        }
    }

    func clearCache() async {
        lock.lock()
        mem = [:]
        memOrder = []
        pools = [:]
        poolOrder = []
        sourcePageCumulative = [:]
        cumulativeOrder = []
        lock.unlock()
        await DiskCache.clear()
    }
}

/// Dart class name.
typealias Search = SearchEngine
