import Foundation
#if os(iOS)
import os
#endif

/// Refuses to start another parse when the process is close to jetsam.
enum MemoryGovernor {
    static let floorBytes = 400 * 1024 * 1024
    static var availableBytes: () -> Int = {
        #if os(iOS)
        return Int(os_proc_available_memory())
        #else
        return Int.max
        #endif
    }
    static var hasHeadroom: Bool {
        let n = availableBytes()
        return n <= 0 || n >= floorBytes // 0 = unavailable (simulator)
    }
    static func wait(until deadline: Date) async -> Bool {
        while !hasHeadroom {
            if Task.isCancelled || Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return true
    }
}

/// Committed application pages. Before freeze, full-coverage cards are
/// ordered before partials. After freeze, R3 requires late cards to append
/// without moving shown pages. Consequently R4 cannot be guaranteed when a
/// full match arrives after a partial has already been committed.
struct PageLedger {
    static let maxPages = 20
    private(set) var pages: [[VideoItem]] = []
    private(set) var frozenPageCount = 0

    var itemCount: Int { pages.reduce(0) { $0 + $1.count } }

    func items(_ page: Int) -> [VideoItem] {
        page >= 1 && page <= pages.count ? pages[page - 1] : []
    }

    func unseen(_ ranked: [VideoItem]) -> [VideoItem] {
        var seen = Set(pages.joined().map { SearchParser.identityKey($0) })
        return ranked.filter { seen.insert(SearchParser.identityKey($0)).inserted }
    }

    mutating func freeze(through page: Int) {
        frozenPageCount = min(pages.count, max(frozenPageCount, page))
    }

    mutating func seed(page: Int, items: [VideoItem], freeze: Bool = true) {
        guard page == pages.count + 1, page <= Self.maxPages, !items.isEmpty else { return }
        pages.append(items)
        // A short restored slice is an incomplete paint, not a committed
        // page. Freezing it would pin that order for the whole TTL and
        // block a later full-match block from forming (R4). Only a full
        // app page is frozen as shown.
        if freeze { frozenPageCount = pages.count }
    }

    @discardableResult
    mutating func commit(page: Int, ranked: [VideoItem], pageSize: Int,
                         query: String = "",
                         accept: (VideoItem) -> Bool = { _ in true }) -> [VideoItem] {
        guard page >= 1, page <= Self.maxPages, pageSize > 0 else { return [] }
        func isBlock(_ v: VideoItem) -> Bool {
            !query.isEmpty && SearchParser.blockMatch(v, query: query)
        }

        if frozenPageCount > 0 {
            // Never flatten/rebuild a frozen page. Re-rank only the unseen tail.
            let frozen = Array(pages.prefix(frozenPageCount))
            let oldTail = Array(pages.dropFirst(frozenPageCount)).flatMap { $0 }
            let frozenIDs = Set(frozen.flatMap { $0 }.map { SearchParser.identityKey($0) })
            var seenOccurrences = Set<String>()
            var tail = ranked.filter {
                let id = SearchParser.identityKey($0)
                return !frozenIDs.contains(id) && accept($0)
                    && seenOccurrences.insert(id).inserted
            }
            let rankedIDs = Set(tail.map { SearchParser.identityKey($0) })
            tail.append(contentsOf: oldTail.filter {
                !frozenIDs.contains(SearchParser.identityKey($0))
                    && !rankedIDs.contains(SearchParser.identityKey($0))
            })
            let ordered = tail.filter(isBlock) + tail.filter { !isBlock($0) }
            // Fill a short frozen page at its tail first (shown cards never
            // move), then at most one further page: lesser cards must not
            // flood future pages ahead of late full matches still in flight.
            let frozenCount = frozen.reduce(0) { $0 + $1.count }
            let room = max(0, min(page, Self.maxPages) * pageSize - frozenCount)
            let capacity = max(room, pageSize)
            var capped = Array(ordered.prefix(capacity))
            var rebuilt = frozen
            if let last = rebuilt.last, last.count < pageSize {
                let fill = Array(capped.prefix(pageSize - last.count))
                rebuilt[rebuilt.count - 1] = last + fill
                capped = Array(capped.dropFirst(fill.count))
            }
            var index = 0
            while index < capped.count {
                let end = min(index + pageSize, capped.count)
                rebuilt.append(Array(capped[index..<end]))
                index = end
            }
            pages = Array(rebuilt.prefix(Self.maxPages))
            return items(page)
        }

        let existingIDs = Set(pages.joined().map { SearchParser.identityKey($0) })
        var seenOccurrences = Set<String>()
        let candidates = ranked.filter {
            let id = SearchParser.identityKey($0)
            return !existingIDs.contains(id) && accept($0)
                && seenOccurrences.insert(id).inserted
        }
        let flat = Array(pages.joined())
        let block = candidates.filter(isBlock)
        let lesser = candidates.filter { !isBlock($0) }
        let lesserBudget = max(0, page * pageSize - flat.count - block.count)
        guard !block.isEmpty || (!lesser.isEmpty && lesserBudget > 0) else {
            return items(page)
        }

        let merged = flat.filter(isBlock) + block
            + flat.filter { !isBlock($0) }
            + Array(lesser.prefix(lesserBudget))
        let capped = Array(merged.prefix(Self.maxPages * pageSize))
        var rebuilt: [[VideoItem]] = []
        var index = 0
        while index < capped.count {
            let end = min(index + pageSize, capped.count)
            rebuilt.append(Array(capped[index..<end]))
            index = end
        }
        pages = rebuilt
        return items(page)
    }
}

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
        var pending: [HTMLElement] = []
        for child in children.reversed() {
            if case .element(let element) = child { pending.append(element) }
        }
        while let element = pending.popLast() {
            if Task.isCancelled { return [] }
            if element.tag == tag { out.append(element) }
            for child in element.children.reversed() {
                if case .element(let nested) = child { pending.append(nested) }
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
private let maxHTMLDOMNodes = 40_000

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
    var nodeCount = 1
    func appendText(_ raw: String) {
        guard !raw.isEmpty, nodeCount < maxHTMLDOMNodes,
              !Task.isCancelled else { return }
        stack.last?.children.append(.text(decodeHTMLEntities(raw)))
        nodeCount += 1
    }
    while i < n && nodeCount < maxHTMLDOMNodes && !Task.isCancelled {
      noirPool {
      var steps = 0
      while i < n && steps < 128 && nodeCount < maxHTMLDOMNodes && !Task.isCancelled {
        steps += 1
        let lt = ns.range(of: "<", range: NSRange(location: i, length: n - i))
        if lt.location == NSNotFound {
            appendText(ns.substring(from: i))
            i = n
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
        if gtLocation == NSNotFound { i = n; break }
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
        guard nodeCount < maxHTMLDOMNodes else { break }
        let el = HTMLElement(tag: tag, attrs: attrs)
        el.parent = stack.last
        stack.last?.children.append(.element(el))
        nodeCount += 1
        if voidTags.contains(tag) || selfClosing { continue }
        if tag == "script" || tag == "style" {
            // Skip executable/style payloads; card extraction uses page markup.
            let close = ns.range(of: "</\(tag)",
                                 options: .caseInsensitive,
                                 range: NSRange(location: i, length: n - i))
            if close.location == NSNotFound { i = n } else {
                let gt2 = ns.range(of: ">", range: NSRange(location: close.location,
                                                           length: n - close.location))
                i = gt2.location == NSNotFound ? n : gt2.location + 1
            }
            continue
        }
        if stack.count < 512 { stack.append(el) }
      }
      }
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
    // Tier 1 admits cards carrying every distinct query term across title,
    // performer/channel, URL path/query, or tags. Tier 2 admits partial-term
    // cards or siblings from a clean response for this exact query. Cards with
    // no term signal and no exact-query confirmation remain excluded.
    // Exact ordered full-name matches lead each tier; consensus and source
    // trust are tie-breakers, never relevance proof.

    static func tokens(_ raw: String) -> [String] {
        var v = raw.lowercased()
        if let decoded = percentDecode(v) { v = decoded }
        return rxSplit(#"[^\p{L}\p{N}]+"#, v).filter { !$0.isEmpty }
    }

    private static func uniqueTokens(_ raw: String) -> [String] {
        var seen = Set<String>()
        return tokens(raw).filter { seen.insert($0).inserted }
    }

    /// Stable query identity for persisted Tier-2 source confirmation.
    static func queryConfirmationKey(_ query: String) -> String {
        uniqueTokens(query).joined(separator: " ").lowercased()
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
        // A search parameter echoed into a card link is not evidence:
        // it made every card of a random list "match" gibberish.
        let echo: Set<String> = ["q", "query", "search", "s", "what", "keyword"]
        let query = (c.queryItems ?? [])
            .filter { !echo.contains($0.name.lowercased()) }
            .compactMap(\.value)
            .joined(separator: " ")
        return "\(path) \(query)"
    }

    private static func evidenceFields(_ v: VideoItem) -> [String] {
        [v.title, v.channel, urlSearchText(v.url), v.tags]
    }

    /// One-typo tolerance so a single wrong letter ("baca" for "beca")
    /// does not collapse every real result to weak partial evidence.
    /// Bounded: edit distance 1 for words of 4+, 2 only for 8+. True
    /// gibberish is nowhere near any real token at that distance, so it
    /// still admits nothing.
    static func fuzzyToken(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        // Digit sequences are identity, not typos: name15 != name16.
        let da = a.filter { $0.isNumber }, db = b.filter { $0.isNumber }
        if !da.isEmpty && !db.isEmpty && da != db { return false }
        let limit = min(a.count, b.count) >= 8 ? 2
            : (min(a.count, b.count) >= 4 ? 1 : 0)
        guard limit > 0, abs(a.count - b.count) <= limit else { return false }
        let x = Array(a), y = Array(b)
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + Array(repeating: 0, count: y.count)
            var rowMin = cur[0]
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1,
                             prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > limit { return false }
            prev = cur
        }
        return prev[y.count] <= limit
    }

    private static func tokenHit(_ wanted: String, in available: Set<String>) -> Bool {
        if available.contains(wanted) { return true }
        if wanted == "feet" && available.contains("foot") { return true }
        if wanted == "foot" && available.contains("feet") { return true }
        // Prefix matching handles name + suffix forms (namefree/nameofficial).
        // Suffix matching is disabled for known concept tokens: otherwise
        // "teen" matches the end of the unrelated word "sixteen".
        if wanted.count >= 4 {
            return available.contains {
                $0.hasPrefix(wanted)
                    || (!conceptWords.contains(wanted) && $0.hasSuffix(wanted))
                    || fuzzyToken(wanted, $0)
            }
        }
        return false
    }

    static func fullMatch(_ field: String, _ qTokens: [String],
                          _ qNorm: String) -> Bool {
        guard !field.isEmpty, !qTokens.isEmpty else { return false }
        let ft = tokens(field)
        if qTokens.count == 1 {
            if ft.contains(qTokens[0]) { return true }
            // Spaced name in the field, concatenated query (any name):
            // adjacent-token concatenation, same fuzzy thresholds.
            if adjacentConcatHit(qTokens[0], ft) { return true }
            let joined = ft.joined()
            return qTokens[0].count >= 4
                && (joined == qTokens[0] || joined.hasPrefix(qTokens[0])
                    || (!conceptWords.contains(qTokens[0])
                        && joined.hasSuffix(qTokens[0])))
        }
        if ft.count >= qTokens.count {
            for start in 0...(ft.count - qTokens.count) {
                if zip(ft[start..<(start + qTokens.count)], qTokens)
                    .allSatisfy({ fuzzyToken($0, $1) }) { return true }
            }
        }
        // Some sites render a full performer name as one concatenated
        // slug, possibly with a suffix (name + "official"/"free"/...).
        let allowSuffix = !qTokens.contains(where: { conceptWords.contains($0) })
        return ft.contains {
            $0 == qNorm || $0.hasPrefix(qNorm)
                || (allowSuffix && $0.hasSuffix(qNorm))
                || fuzzyToken($0, qNorm)
        }
    }

    static func anySignal(_ field: String, _ qTokens: [String]) -> Bool {
        let available = Set(tokens(field))
        return qTokens.contains { tokenHit($0, in: available) }
    }

    /// Query intent: not every search is a performer name. Concept words
    /// (acts/body/general) carry no identity; a query made only of them is
    /// a concept search, concept + other words is mixed, anything else is
    /// treated as a person/literal name learned from the results
    /// themselves — no hardcoded performer lexicon.
    enum QueryIntent { case person, concept, mixed, single, ambiguous }
    static let conceptWords: Set<String> = [
        "feet", "foot", "toes", "soles", "sole", "footjob", "footjobs",
        "licking", "lick", "spit", "spitting", "pegging", "ass", "big",
        "socks", "sock", "heels", "shoes", "dirty", "cleaning", "worship",
        "trampling", "facesitting", "goddess", "barbie", "milf", "latina",
        "blonde", "brunette", "ebony", "asian", "arab", "moroccan",
        "gym", "yoga", "massage", "pedicure", "nails", "barefoot",
        "stockings", "pantyhose", "boots", "sneakers", "sandals",
        "lesbian", "threesome", "solo", "masturbation", "orgasm",
        "creampie", "blowjob", "handjob", "titjob", "anal", "vaginal",
        "deepthroat", "facial", "cumshot", "squirt", "joi", "femdom",
        "findom", "slave", "humiliation", "cuckold", "hotwife", "wife",
        "mom", "stepmom", "sister", "stepsister", "teen", "young",
        "mature", "old", "hairy", "shaved", "tattoo", "piercing",
        "pregnant", "lactating", "public", "outdoor", "beach", "pool",
        "shower", "bath", "bedroom", "kitchen", "office", "car",
    ]
    static func queryIntent(_ query: String) -> QueryIntent {
        let q = uniqueTokens(query)
        if q.count <= 1 { return .single }
        let concepts = q.filter { conceptWords.contains($0) }.count
        if concepts == q.count { return .concept }
        if concepts > 0 { return .mixed }
        // Unknown multi-word phrase: do NOT assume a person. It stays
        // ambiguous until the results themselves prove an interpretation
        // (exact phrase repeated in channels = person-like; exact phrase
        // in titles/tags only = literal phrase).
        return .ambiguous
    }

    /// Resolve an ambiguous query from batch evidence: the exact phrase
    /// appearing as a channel/performer identity across sources means a
    /// person; exact phrase only in titles/tags means a literal phrase.
    static func effectiveIntent(_ query: String,
                                items: [VideoItem]) -> QueryIntent {
        let base = queryIntent(query)
        guard base == .ambiguous else { return base }
        let q = uniqueTokens(query)
        let identity = items.filter {
            fullMatch($0.channel, q, q.joined())
                || fullMatch($0.tags, q, q.joined())
        }.count
        return identity >= 3 ? .person : .ambiguous
    }

    /// Hosts documented by the existing app as returning generic fallback
    /// lists. The per-source rule now lives beside each source definition.
    static let randomFallbackHosts: Set<String> = [
        "sheeshfans.com", "thepornbang.com", "ultrathots.com", "thothd.com",
        "hornyfans.to", "pornone.com", "x-tg.tube", "tsthots.com",
        "xxbrits.com", "ifuqyou.com", "tnaflix.com", "thotslife.com",
    ]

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

    /// GENERAL, every search: a name written as separate words in a
    /// field against its concatenated query form (or the reverse,
    /// via termCoverage's query-side windows): only concatenations of
    /// 2-3 ADJACENT tokens count, judged by the same edge/fuzzy rules
    /// as a single token — same thresholds, no buried substrings, so
    /// this cannot admit a stranger whose name merely sits nearby.
    private static func adjacentConcatHit(_ word: String,
                                          _ fieldTokens: [String]) -> Bool {
        guard word.count >= 4, fieldTokens.count >= 2 else { return false }
        for start in fieldTokens.indices {
            var joined = fieldTokens[start]
            for end in (start + 1)..<min(start + 3, fieldTokens.count) {
                joined += fieldTokens[end]
                if joined == word || joined.hasPrefix(word)
                    || (!conceptWords.contains(word) && joined.hasSuffix(word))
                    || fuzzyToken(word, joined) {
                    return true
                }
                // Longer windows only grow: once the concatenation is
                // far past the word and does not start with it, no
                // wider window from this start can match either.
                if joined.count > word.count + 2
                    && !joined.hasPrefix(word) { break }
            }
        }
        return false
    }

    /// Number of distinct query terms evidenced anywhere in the four
    /// searchable fields. Terms may be split across fields.
    static func termCoverage(_ v: VideoItem, query: String) -> Int {
        let q = uniqueTokens(query)
        guard !q.isEmpty else { return 0 }
        let fields = evidenceFields(v).map(tokens)
        var covered = Set<Int>()
        for (index, word) in q.enumerated() {
            let hit = fields.contains { fieldTokens in
                let available = Set(fieldTokens)
                if tokenHit(word, in: available) { return true }
                guard word.count >= 4 else { return false }
                // Field spells the name spaced, query concatenated.
                if adjacentConcatHit(word, fieldTokens) { return true }
                let joined = fieldTokens.joined()
                return joined == word || joined.hasPrefix(word)
                    || (!conceptWords.contains(word) && joined.hasSuffix(word))
            }
            if hit { covered.insert(index) }
        }
        // Reverse direction, also general: the QUERY is spaced and a
        // field carries the name concatenated (one slug token, maybe
        // suffixed). A 2-3 word query window whose concatenation
        // matches a field token covers every word in that window,
        // judged by the same edge/fuzzy rules as a single token.
        if q.count >= 2, covered.count < q.count {
            for start in q.indices {
                var joined = q[start]
                for end in (start + 1)..<min(start + 3, q.count) {
                    joined += q[end]
                    guard joined.count >= 4 else { continue }
                    let hit = fields.contains { fieldTokens in
                        tokenHit(joined, in: Set(fieldTokens))
                            || adjacentConcatHit(joined, fieldTokens)
                    }
                    if hit {
                        for i in start...end { covered.insert(i) }
                    }
                }
            }
        }
        return covered.count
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

    private static func surnameConflict(_ v: VideoItem, query: String,
                                        intent: QueryIntent? = nil) -> Bool {
        // Concept and unresolved-ambiguous (literal phrase) searches
        // have no identity to conflict with. An ambiguous phrase only
        // earns identity penalties once batch evidence resolves it to
        // .person via effectiveIntent — see rankBatch.
        let resolved = intent ?? queryIntent(query)
        if resolved == .concept || resolved == .ambiguous { return false }
        let q = uniqueTokens(query)
        guard q.count >= 2 else { return false }
        let titleTokens = tokens(v.title)
        let given = q[0]
        let surname = q[q.count - 1]
        let titleSet = Set(titleTokens)
        guard tokenHit(surname, in: titleSet),
              !tokenHit(given, in: titleSet) else {
            return false
        }
        // A complete performer name in channel, URL or tags is authoritative
        // evidence and prevents a surname-only title penalty.
        let metadataFields = [v.channel, urlSearchText(v.url), v.tags]
        return !metadataFields.contains { fullMatch($0, q, q.joined()) }
    }

    /// Score is subordinate to admission tier. Full query evidence starts
    /// at 100; partial evidence starts at 50; source-confirmed cards whose
    /// individual metadata omits the query start below both at 20.
    /// Consensus and trust remain small tie-breakers.
    static func smartScore(_ v: VideoItem, query: String,
                           sourcesCount: Int = 1,
                           trust: Double? = nil,
                           intent: QueryIntent? = nil) -> Int {
        let q = uniqueTokens(query)
        guard !q.isEmpty else { return 0 }
        guard let admissionTier = admissionTier(v, query: query) else { return -100 }
        let exact = exactFullName(v, query: query)
        let titleExact = fullMatch(v.title, q, q.joined())
        let channelExact = fullMatch(v.channel, q, q.joined())
        let urlExact = fullMatch(urlSearchText(v.url), q, q.joined())
        let tagsExact = fullMatch(v.tags, q, q.joined())
        let consensus = sourcesCount <= 1 ? 0 : min(12, (sourcesCount - 1) * 3)
        let trustBonus = Int((4 * min(1.0, max(0.0, trust ?? sourceTrust(v.url)))).rounded())
        // Partial signal strength: the name evidenced in channel/tags/URL
        // (performer identity) outranks one generic word in a stranger's
        // title, even when the title itself carries no name.
        let channelHits = q.filter { tokenHit($0, in: Set(tokens(v.channel))) }.count
        let tagsHits = q.filter { tokenHit($0, in: Set(tokens(v.tags))) }.count
        let urlHits = q.filter {
            tokenHit($0, in: Set(tokens(urlSearchText(v.url))))
        }.count
        let titleHits = q.filter { tokenHit($0, in: Set(tokens(v.title))) }.count
        let fieldBonus = (titleExact ? 8 : 0) + (channelExact ? 10 : 0)
            + (urlExact ? 6 : 0) + (tagsExact ? 6 : 0)
            + channelHits * 6 + tagsHits * 4 + urlHits * 4 + titleHits * 2
        let conflictPenalty = surnameConflict(v, query: query, intent: intent) ? 60 : 0
        let base = admissionTier == 0 ? 100 : (termCoverage(v, query: query) > 0 ? 50 : 20)
        return (exact ? max(100, base) : base) + fieldBonus + consensus + trustBonus
            - conflictPenalty
    }

    /// Admission is deliberately tiered rather than a boolean all-terms
    /// gate. Tier 0 contains every term. Tier 1 contains partial-term cards
    /// plus source-confirmed cards from a clean exact-query response. A
    /// source confirmation is set only after its page contained some term
    /// evidence, so an all-no-signal/gibberish search still admits nothing.
    static func admissionTier(_ v: VideoItem, query: String) -> Int? {
        let required = uniqueTokens(query)
        guard !required.isEmpty else { return nil }
        let covered = termCoverage(v, query: query)
        if covered == required.count { return 0 }
        if covered > 0
            || v.sourceQueryConfirmation == queryConfirmationKey(query) {
            return 1
        }
        return nil
    }

    /// Compatibility tier: exact-name candidates occupy the top band;
    /// admitted split-field matches remain below them.
    static func tierOf(_ score: Int) -> Int {
        score >= 100 ? 0 : (score >= 50 ? 1 : 2)
    }

    static func exactPhrase(_ v: VideoItem, query: String) -> Bool {
        exactInTitle(v, query: query)
    }

    /// Ingestion identity is occurrence-scoped; content similarity is never
    /// used to suppress a card. Legacy items fall back to their complete URL.
    static func identityKey(_ v: VideoItem) -> String {
        v.occurrenceID.isEmpty ? v.key : v.occurrenceID
    }

    /// Content consensus is a ranking signal only. It never removes rows.
    static func consensusKey(_ v: VideoItem) -> String {
        v.titleKey.isEmpty ? v.key : "\(v.titleKey)|\(v.seconds)"
    }

    static func consensusCounts(_ items: [VideoItem]) -> [String: Int] {
        var hosts: [String: Set<String>] = [:]
        for v in items {
            let key = consensusKey(v)
            if key.isEmpty { continue }
            let host = hostOf(v.url).isEmpty ? v.url : hostOf(v.url)
            hosts[key, default: []].insert(host)
        }
        return hosts.mapValues { $0.count }
    }

    /// Globally rank a complete candidate pool: all Tier 0 candidates first,
    /// then Tier 1 candidates. Stable input order breaks otherwise-equal ties.
    static func rankBatch(_ items: [VideoItem], query: String,
                          countsOverride: [String: Int]? = nil) -> [VideoItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return [] }
        // Resolve the intent once from the whole pool's evidence, so an
        // unknown phrase is treated as a person only when channels/tags
        // prove it, and as a literal phrase otherwise.
        let intent = effectiveIntent(q, items: items)
        var eligible = items.enumerated().compactMap { index, item
            -> (Int, Int, VideoItem)? in
            guard let tier = admissionTier(item, query: q) else { return nil }
            return (index, tier, item)
        }
        // Per-source fallback filter (HAR evidence 2026-12-25): mixer and
        // random-fallback sources answer a name search with dozens of
        // cards matching one generic word ("goddess", "barbie") or a
        // namesake, and zero cards carrying the full name. When a host
        // contributes a real batch with no Tier 0 card at all, its
        // partial-only cards are that noise and are dropped. A card whose
        // channel/tags carry the given name (performer identity) survives.
        if uniqueTokens(q).count >= 2 {
            var byHost: [String: [(Int, Int, VideoItem)]] = [:]
            for row in eligible { byHost[hostOf(row.2.url), default: []].append(row) }
            var drop = Set<Int>()
            for (_, rows) in byHost where rows.count >= 6
                && !rows.contains(where: { $0.1 == 0 }) {
                for row in rows where row.1 > 0
                    && !identitySignalMatch(row.2, query: q, intent: intent) {
                    drop.insert(row.0)
                }
            }
            if !drop.isEmpty { eligible.removeAll { drop.contains($0.0) } }
        }
        // Mixed query (concept + distinctive word, e.g. "goddess grazi"):
        // cards matching ONLY the concept word (Goddess Jessica/Christina)
        // are strangers, not partials. Once any full-coverage card exists,
        // concept-only cards are dropped entirely.
        do {
            let qTokens = uniqueTokens(q)
            let distinctive = qTokens.filter { !conceptWords.contains($0) }
            if !distinctive.isEmpty, distinctive.count < qTokens.count,
               eligible.contains(where: { $0.1 == 0 }) {
                let stopwords: Set<String> = ["only", "here", "video",
                    "scene", "session", "clip", "the", "and", "with",
                    "fetish", "worship", "foot", "feet"]
                eligible.removeAll { row in
                    guard row.1 > 0,
                          !identitySignalMatch(row.2, query: q, intent: intent),
                          !blockMatch(row.2, query: q),
                          !distinctive.contains(where: { token in
                              evidenceFields(row.2).contains {
                                  tokenHit(token, in: Set(tokens($0)))
                              }
                          }) else { return false }
                    // A generic concept-only title with no other
                    // name-like token is a partial, not a stranger.
                    // Title AND channel: a stranger's name may sit
                    // only in the channel ("Feet Fetish" by another
                    // performer), which is still a stranger.
                    let others = tokens(row.2.title + " " + row.2.channel)
                        .filter {
                            !conceptWords.contains($0)
                                && !stopwords.contains($0)
                        }
                    return !others.isEmpty
                }
            }
        }
        // Single distinctive word (e.g. "sufalia"): only two sources
        // carry her, the rest return random lists. Source-confirmed
        // cards with zero token evidence are dropped once any real
        // card exists — confirmation alone is not evidence.
        do {
            let qTokens = uniqueTokens(q)
            if qTokens.count == 1, !conceptWords.contains(qTokens[0]),
               eligible.contains(where: { $0.1 == 0 }) {
                eligible.removeAll { row in
                    row.1 > 0 && termCoverage(row.2, query: q) == 0
                        && !blockMatch(row.2, query: q)
                }
            }
        }
        let counts = countsOverride ?? consensusCounts(eligible.map { $0.2 })
        // Never tokenize inside the sort comparator: that allocated
        // heavily on every progressive re-rank.
        struct Row {
            let item: VideoItem
            let tier, coverage: Int
            let exact, conflict, title: Bool
            let tie: String
        }
        // Per-search source quality: a host whose batch is mostly exact
        // outranks one with a single exact card buried in noise. Judged
        // fresh every search, never a fixed host verdict.
        var hostTotal: [String: Int] = [:]
        var hostExact: [String: Int] = [:]
        for row in eligible {
            let h = hostOf(row.2.url)
            hostTotal[h, default: 0] += 1
            if row.1 == 0 { hostExact[h, default: 0] += 1 }
        }
        func sourceBonus(_ v: VideoItem) -> Int {
            let h = hostOf(v.url)
            let total = hostTotal[h] ?? 0
            guard total >= 6 else { return 0 }
            let ratio = Double(hostExact[h] ?? 0) / Double(total)
            return Int((ratio * 10).rounded()) - (ratio == 0 ? 5 : 0)
        }
        let rows: [Row] = eligible.map { _, tier, v in
            noirPool { () -> Row in
                let item = v.withScore(smartScore(
                    v, query: q, sourcesCount: counts[consensusKey(v)] ?? 1,
                    intent: intent)
                    + sourceBonus(v))
                return Row(item: item, tier: tier,
                           coverage: termCoverage(v, query: q),
                           exact: exactFullName(v, query: q),
                           conflict: surnameConflict(v, query: q, intent: intent),
                           title: exactInTitle(v, query: q),
                           tie: stableTie(v.url))
            }
        }
        return rows.sorted { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.exact != b.exact { return a.exact }
            if a.conflict != b.conflict { return !a.conflict }
            if a.coverage != b.coverage { return a.coverage > b.coverage }
            if a.item.score != b.item.score { return a.item.score > b.item.score }
            if a.title != b.title { return a.title }
            if a.tie != b.tie { return a.tie < b.tie }
            return a.item.url < b.item.url
        }.map { $0.item }
    }

    /// Arrival-independent tie-break that still interleaves hosts.
    static func stableTie(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(format: "%016llx", h)
    }

    /// Early progressive paint is limited to these.
    static func strongMatch(_ v: VideoItem, query: String) -> Bool {
        exactFullName(v, query: query) && !surnameConflict(v, query: query)
    }

    /// Identity evidence may preserve a partial candidate against a noisy
    /// source batch, but it is not full coverage and must never enter the
    /// consecutive full-match block.
    static func identitySignalMatch(_ v: VideoItem, query: String,
                                    intent: QueryIntent? = nil) -> Bool {
        let resolved = intent ?? queryIntent(query)
        if resolved == .concept || resolved == .ambiguous { return false }
        let q = uniqueTokens(query)
        guard q.count >= 2, termCoverage(v, query: query) > 0,
              !surnameConflict(v, query: query, intent: resolved)
        else { return false }
        let identity = Set(tokens(v.channel) + tokens(v.tags))
        // Channel/tags are identity fields: matching any query word
        // there (even the concept word, e.g. channel "goddess" for
        // "goddess grazi") is performer identity evidence.
        let identityTerms = resolved == .mixed ? q : Array(q.prefix(1))
        return identityTerms.contains { tokenHit($0, in: identity) }
    }

    /// Only full-coverage candidates belong to R4's leading block.
    static func blockMatch(_ v: VideoItem, query: String) -> Bool {
        admissionTier(v, query: query) == 0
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

    /// Compatibility helper retained for the harness. Native-page overlap is
    /// not removed: each source/page occurrence is a distinct result (R5).
    static func onlyNewPageItems(previouslySeen: [VideoItem],
                                 current: [VideoItem]) -> [VideoItem] {
        current
    }

    /// Tier-2 page confirmation is allowed only for a response produced by
    /// this exact query after redirect/no-result/fallback checks passed, and
    /// only when at least one parsed card on that response contains a query
    /// term. This lets its generic sibling cards survive in Tier 2 while a
    /// completely signal-free gibberish response remains empty.
    static func confirmedQueryPageItems(_ items: [VideoItem], query: String,
                                        hasFallbackMarkers: Bool = false)
        -> [VideoItem] {
        guard !hasFallbackMarkers,
              !uniqueTokens(query).isEmpty,
              items.contains(where: { termCoverage($0, query: query) > 0 })
        else { return [] }
        // Multi-word queries: partial signal alone (e.g. only the generic
        // word "feet" on a "prii feet" search) must not vouch for a whole
        // random list — that flooded page 1 with unrelated cards. No-signal
        // siblings are source-confirmed only when this exact page contains
        // at least one full-coverage card; otherwise only cards carrying
        // their own signal survive (partial evidence, later pages).
        let terms = uniqueTokens(query).count
        let coverage = items.map { termCoverage($0, query: query) }
        if terms > 1 && !coverage.contains(terms) {
            return items.filter { termCoverage($0, query: query) > 0 }
        }
        if coverage.filter({ $0 > 0 }).count * 4 < items.count {
            return items.filter { termCoverage($0, query: query) > 0 }
        }
        let confirmation = queryConfirmationKey(query)
        return items.map { $0.withSourceQueryConfirmation(confirmation) }
    }

    static func trustSiteResults(_ items: [VideoItem], query: String,
                                 noResultPage: Bool = false,
                                 pageUrl: String = "",
                                 allowNoTermEvidence: Bool = false) -> [VideoItem] {
        guard !noResultPage else { return [] }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return items
        }
        // Standalone parser callers get only cards with at least one term.
        // The network fetch path may retain no-signal cards temporarily, but
        // it confirms them only if the same clean source page has term signal.
        return allowNoTermEvidence
            ? items
            : items.filter { termCoverage($0, query: query) > 0 }
    }

    /// Cached results are revalidated with current metadata-aware relevance
    /// and globally ranked before the first cached paint.
    static func prepareSeed(_ items: [VideoItem], query: String) -> [VideoItem] {
        let displayable = items.filter(isDisplayableResult)
        // Cached Tier-2 cards carry a persisted confirmation for this exact
        // normalized query. The global ranker rejects confirmations for others.
        return rankBatch(displayable, query: query)
    }

    /// Ad cards masquerade as videos: banner anchors with an image and a
    /// duration borrowed from a neighbouring container. They cannot play,
    /// so they are dropped on confirmed ad patterns only — a real video
    /// with thin metadata but no ad pattern is never removed by this.
    static let adHosts: [String] = [
        "exoclick", "juicyads", "trafficjunky", "adsterra", "popads",
        "popcash", "clickadu", "hilltopads", "propellerads", "adcash",
        "ero-advertising", "doubleclick", "googlesyndication", "adskeeper",
        "mgid.com", "taboola", "outbrain", "revcontent", "chaturbate",
        "livejasmin", "stripchat", "bongacams", "cam4.com", "myfreecams",
        "adultfriendfinder", "benaughty", "meetnfuck", "fuckbook",
        "ashleymadison", "fling.com", "snapsext", "localsluts",
        "adserver", "adclick", "clickaine", "galaksion", "pushground",
    ]
    static let adTitleMarkers: [String] = [
        "advertisement", "sponsored", "meet singles", "hot singles",
        "singles near", "girls near you", "live cam", "cam girls",
        "watch live now", "sex chat", "video chat with", "free trial",
        "join now free", "sign up free", "play now", "install now",
        "download the app", "casino", "betting", "make money",
        "earn money", "work from home", "weight loss", "enlargement",
        "dating near", "stripchat", "chaturbate", "livejasmin",
    ]
    static let adUrlMarkers: [String] = [
        "/ad/", "/ads/", "/banner", "/sponsor", "/promo/", "/campaign",
        "/click.php", "/out.php", "/go.php", "utm_medium=cpc",
        "utm_source=ad", "/tracking", "/redirect?url=", "affiliate",
    ]
    static func isAdCard(title: String, url: String, thumb: String) -> Bool {
        let u = url.lowercased()
        let th = thumb.lowercased()
        if adHosts.contains(where: { u.contains($0) || th.contains($0) }) {
            return true
        }
        if adUrlMarkers.contains(where: { u.contains($0) }) { return true }
        let t = title.lowercased()
        return adTitleMarkers.contains(where: { t.contains($0) })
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
                     "data-lazy-src", "data-webp", "src"] {
            var v = (img.attrs[attr] ?? "").trimmingCharacters(in: .whitespaces)
            if v.isEmpty || v.hasPrefix("data:") { continue }
            if v.hasPrefix("//") { v = "https:" + v }
            if v.lowercased().hasPrefix("javascript:")
                || v.lowercased().hasPrefix("blob:") { continue }
            if !v.lowercased().hasPrefix("http") {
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
    /// Per-source channel/tag extraction profile. VERIFIED 2026-12-25 by
    /// one real search request per host (see SOURCE_SIGNALS.md): only
    /// href path prefixes actually observed are listed. Blocked hosts
    /// (ultrathots: 403) and hosts with no observed signal fall
    /// through to generic markers only. (pimpbunny was 403 in that
    /// sweep; its /onlyfans-creators/<name>/ channel path, observed
    /// in a real search response HAR 2026-12-26, is handled by the
    /// generic channel markers in cardSignals, for every host.)
    static func signalProfile(host: String) -> (channel: [String], tag: [String]) {
        let h = host.lowercased()
        switch true {
        case h.contains("ifuqyou.com"):
            return (["/models/", "/channels/"], ["/categories/"])
        case h.contains("watchporn.to"):
            return (["/models/"], ["/categories/"])
        case h.contains("porngo.com"):
            return (["/models/"], ["/categories/"])
        case h.contains("porntrex.com"):
            return (["/models/", "/channels/"], ["/tags/", "/categories/"])
        case h.contains("redtube.com"):
            return (["/pornstar/", "/channel/", "/channels/"], ["/categories/"])
        case h.contains("tnaflix.com"):
            return (["/channels/", "/pornstars/", "/porn-stars/", "/profile/", "/channel/"], ["/categories/", "/tags/"])
        case h.contains("whoreshub.com"):
            return (["/models/"], ["/categories/", "/tags/"])
        case h.contains("xnxx.com"):
            return (["/pornstars/"], ["/tags/"])
        case h.contains("youporn.com"):
            return (["/pornstars/", "/pornstar/", "/channels/", "/channel/"], ["/porntags/", "/categories/", "/category/"])
        case h.contains("x-fetish.tube"):
            return (["/models/"], ["/categories/"])
        case h.contains("findhername.net"):
            return (["/models/"], ["/categories/"])
        case h.contains("gotanynudes.com"):
            return (["/models/"], ["/tag/", "/category/"])
        case h.contains("hornyfans.to"):
            return (["/models/"], ["/categories/"])
        case h.contains("hornyfap.tv"):
            return (["/models/", "/star/"], ["/categories/"])
        case h.contains("leak.xxx"):
            return (["/onlyfans-models/", "/onlyfans-model/"], [])
        case h.contains("porn4fans.com"):
            return (["/models/"], ["/categories/", "/tags/"])
        case h.contains("porntn.com"):
            return ([], ["/tags/"])
        case h.contains("shareanynudes.com"):
            return (["/models/", "/channels/", "/star/", "/pornstars/"], ["/categories/"])
        case h.contains("sheeshfans.com"):
            return (["/models/"], ["/categories/", "/tags/"])
        case h.contains("thothd.com"):
            return (["/models/"], ["/categories/"])
        case h.contains("thotslife.com"):
            return ([], ["/category/"])
        case h.contains("tsthots.com"):
            return (["/models/"], ["/categories/"])
        case h.contains("viralxxxporn.com"):
            return (["/models/"], ["/categories/"])
        case h.contains("3movs.com"):
            return (["/pornstars/", "/channels/"], ["/categories/"])
        case h.contains("tube8.com"):
            return (["/pornstars/", "/pornstar/", "/channel/"], ["/porntags/"])
        case h.contains("x-tg.tube"):
            return (["/models/"], ["/categories/"])
        case h.contains("xxthots.com"):
            return (["/models/"], ["/categories/"])
        case h.contains("fullporner.com"):
            return (["/pornstars/"], ["/gtag/", "/category/"])
        case h.contains("youjizz.com"):
            return (["/profile/", "/pornstars/"], ["/tags/", "/categories/"])
        case h.contains("thotchicks.com"):
            return (["/actors/"], ["/categories/"])
        case h.contains("hornyleak.tv"):
            return (["/models/"], ["/categories/", "/tags/"])
        case h.contains("influencersgonewild.com"):
            return ([], ["/category/", "/tag/"])
        case h.contains("leakporner.com"):
            return (["/actors/"], [])
        case h.contains("leakslove.com"):
            return (["/actors/"], [])
        case h.contains("pornone.com"):
            return (["/pornstars/", "/channels/"], ["/categories/"])
        case h.contains("thepornbang.com"):
            return (["/pornstar/", "/pornstars_24/"], ["/category/", "/tag/"])
        case h.contains("allpornstream.com"):
            return (["/actors/"], ["/categories/"])
        case h.contains("feettube.net"):
            return (["/stars/"], ["/tag/", "/tags/"])
        case h.contains("x-x-x.tube"):
            return (["/models/"], ["/categories/"])
        default:
            return ([], [])
        }
    }

    private static func cardSignals(_ a: HTMLElement, host: String = "") -> (String, String) {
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
                    let profile = signalProfile(host: host)
                    // "/onlyfans-creators/<name>/" is a performer
                    // channel path on the hosts that use it (observed
                    // pimpbunny, HAR 2026-12-26) — generic marker for
                    // every host, except the category index some
                    // hosts expose at /categories/onlyfans-creators/.
                    let channelPath = (["/model", "/channel", "/pornstar", "/performer",
                                       "/user/", "/profile", "/actor", "/cast", "/star/",
                                       "/onlyfans-creators/"]
                        + profile.channel)
                        .contains(where: { path.contains($0) })
                        && !path.contains("/categories/onlyfans-creators")
                    let tagPath = (["/tag", "/categor", "/keyword"] + profile.tag)
                        .contains { path.contains($0) }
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
                      fallbackRule: SearchFallbackRule? = nil,
                      allowNoTermEvidence: Bool = false) -> [VideoItem] {
        let noResult = noResultPage(body: body, pageUrl: pageUrl,
                                    fallbackRule: fallbackRule, query: query)
        if noResult { return [] }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            return parseJson(body: body, pageUrl: pageUrl, query: query,
                             fallbackRule: fallbackRule,
                             allowNoTermEvidence: allowNoTermEvidence)
        }
        if pageUrl.contains("allpornstream.com") {
            return parseAllPornStream(body: body, pageUrl: pageUrl, query: query,
                                      fallbackRule: fallbackRule,
                                      allowNoTermEvidence: allowNoTermEvidence)
        }
        let doc = parseHTML(body)
        if Task.isCancelled { return [] }
        var out: [VideoItem] = []
        let anchors = doc.descendants("a")
        var start = 0
        while start < anchors.count && out.count <= SearchEngine.maxSourcePageItems
            && !Task.isCancelled {
          let end = min(start + 16, anchors.count)
          noirPool {
          for a in anchors[start..<end] {
            if Task.isCancelled { break }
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
            if isJunk(title: title, url: url)
                || isAdCard(title: title, url: url, thumb: thumbUrl) { continue }
            let (channel, tags) = cardSignals(a, host: URLComponents(string: pageUrl)?.host ?? "")
            var item = VideoItem(title: title, url: url, thumb: thumbUrl,
                                 seconds: seconds, referer: pageUrl,
                                 channel: channel, tags: tags)
            item = item.withScore(smartScore(item, query: query))
            out.append(item)
            if out.count > SearchEngine.maxSourcePageItems { break }
          }
          }
          start = end
        }
        if Task.isCancelled { return [] }
        return trustSiteResults(out, query: query, pageUrl: pageUrl,
                                allowNoTermEvidence: allowNoTermEvidence)
    }

    /// allpornstream: cards in the Next.js RSC payload as escaped
    /// JSON-LD VideoObject entries. Preview mp4s are never candidates.
    static func parseAllPornStream(body: String, pageUrl: String,
                                   query: String,
                                   fallbackRule: SearchFallbackRule? = nil,
                                   allowNoTermEvidence: Bool = false) -> [VideoItem] {
        if noResultPage(body: body, pageUrl: pageUrl,
                        fallbackRule: fallbackRule, query: query) { return [] }
        let flat = body
            .replacingOccurrences(of: "\\\\\"", with: "\"")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\/", with: "/")
        var out: [VideoItem] = []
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
            if isJunk(title: title, url: url)
                || isAdCard(title: title, url: url, thumb: thumbUrl) { continue }
            var item = VideoItem(title: title, url: url, thumb: thumbUrl,
                                 seconds: seconds, referer: pageUrl)
            item = item.withScore(smartScore(item, query: query))
            out.append(item)
            if out.count > SearchEngine.maxSourcePageItems { break }
        }
        return trustSiteResults(out, query: query, pageUrl: pageUrl,
                                allowNoTermEvidence: allowNoTermEvidence)
    }

    static func parseJson(body: String, pageUrl: String,
                          query: String,
                          fallbackRule: SearchFallbackRule? = nil,
                          allowNoTermEvidence: Bool = false) -> [VideoItem] {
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
            let rawURL = stringify(v["url"] ?? v["link"])
            let loweredRawURL = rawURL.lowercased()
            guard !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !loweredRawURL.hasPrefix("javascript:"),
                  !loweredRawURL.hasPrefix("data:"),
                  !loweredRawURL.hasPrefix("blob:"),
                  let url = resolveUrl(pageUrl, rawURL) else { continue }
            var thumbUrl = ""
            if let dt = v["default_thumb"] as? [String: Any] {
                thumbUrl = stringify(dt["src"])
            }
            if thumbUrl.isEmpty {
                thumbUrl = stringify(v["thumb"] ?? v["thumbnail"])
            }
            let seconds = parseDuration(
                stringify(v["length_min"] ?? v["duration"] ?? v["length"]))
            guard !thumbUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let absoluteThumb = resolveUrl(pageUrl, thumbUrl),
                  !title.isEmpty, seconds >= 30 else { continue }
            thumbUrl = absoluteThumb
            if isJunk(title: title, url: url)
                || isAdCard(title: title, url: url, thumb: thumbUrl) { continue }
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
            item = item.withScore(smartScore(item, query: query))
            out.append(item)
            if out.count > SearchEngine.maxSourcePageItems { break }
        }
        return trustSiteResults(out, query: query, pageUrl: pageUrl,
                                allowNoTermEvidence: allowNoTermEvidence)
    }
}

// MARK: - StableResults

/// Merge and globally rerank the complete admitted pool. The UI's page
/// cache preserves already-visited 60-item slices; the underlying search
/// collection itself is never treated as source-page-sized blocks.
final class StableResults {
    static let maxItems = 1_200
    let query: String
    private var _items: [VideoItem] = []
    private(set) var painted = false

    init(seed: [VideoItem] = [], query: String = "") {
        self.query = query
        let validSeed = seed.filter {
            isDisplayableResult($0)
        }
        let consensus = SearchParser.consensusCounts(validSeed)
        _items = SearchParser.rankBatch(validSeed, query: query,
                                        countsOverride: consensus)
        painted = !_items.isEmpty
    }

    var items: [VideoItem] { _items }
    var isEmpty: Bool { _items.isEmpty }

    /// Legacy API name retained for callers; intentionally performs no
    /// deduplication. Similar-looking cards remain separate occurrences (R5).
    static func dedupeBatch(_ batch: [VideoItem],
                            query: String = "") -> [VideoItem] {
        batch
    }

    /// Insert then globally rerank. Used by the portable harness and any
    /// caller that incrementally assembles a pool; network search uses the
    /// same parser ranker after each complete source-page round.
    @discardableResult
    func addBatch(_ batch: [VideoItem]) -> Bool {
        guard !batch.isEmpty else { return false }
        let old = _items
        let combined = _items + batch.filter {
            isDisplayableResult($0)
        }
        let consensus = SearchParser.consensusCounts(combined)
        _items = Array(SearchParser.rankBatch(
            combined, query: query, countsOverride: consensus)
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
    static let maxConcurrentVerifications = NOIRResourceBudget.current.maxConcurrentMirrorChecks
    static let verificationDeadline: TimeInterval = 3
    static let perItemTimeout: TimeInterval = 2.2
    static let maxCachedVerdicts = 120

    private enum VerifyEvent: Sendable {
        case result(index: Int, playable: Bool)
        case deadline
    }

    private static let lock = NSLock()
    private static var verdicts: [String: Bool] = [:]
    private static var verdictOrder: [String] = []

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
        let cached = lock.withLock { verdicts[v.url] }
        if let cached { return cached }

        let r = await Net.get(v.url, referer: v.url,
                              timeout: perItemTimeout, maxBytes: 160 * 1024)
        // Unverified = not shown. The network layer enforces this as a hard
        // wall-clock deadline and cancels its URLSession task on cancellation.
        let ok = r.map { playableBody($0.body) } ?? false
        lock.withLock {
            if verdicts[v.url] == nil { verdictOrder.append(v.url) }
            verdicts[v.url] = ok
            while verdictOrder.count > maxCachedVerdicts {
                let expired = verdictOrder.removeFirst()
                verdicts.removeValue(forKey: expired)
            }
        }
        return ok
    }

    /// All mirror checks share one short batch deadline. Previously this
    /// awaited every candidate in serial groups of four, so one noisy search
    /// card could keep a multi-source search alive for tens of seconds.
    static func filter(_ items: [VideoItem]) async -> [VideoItem] {
        let apsItems = items.enumerated().filter { isAps($0.element) }
        if apsItems.isEmpty { return items }

        let gate = AsyncGate(maxConcurrentVerifications)
        var playable = [Bool](repeating: false, count: items.count)
        for (index, item) in items.enumerated() where !isAps(item) {
            playable[index] = true
        }

        await withTaskGroup(of: VerifyEvent.self) { group in
            for (index, item) in apsItems {
                group.addTask {
                    guard await gate.acquire(timeout: verificationDeadline) else {
                        return .result(index: index, playable: false)
                    }
                    defer { gate.release() }
                    let ok = await verify(item)
                    return .result(index: index, playable: ok)
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: UInt64(
                        verificationDeadline * 1_000_000_000))
                } catch {
                    return .deadline
                }
                return .deadline
            }

            var completed = 0
            for await event in group {
                switch event {
                case let .result(index, isPlayable):
                    playable[index] = isPlayable
                    completed += 1
                    if completed >= apsItems.count { group.cancelAll() }
                case .deadline:
                    group.cancelAll()
                    return
                }
            }
        }

        return items.enumerated().filter { playable[$0.offset] }.map { $0.element }
    }
}

// MARK: - Source completion state

/// A missing network response is not an empty search page. Only an actual
/// empty/fallback response exhausts a source; a timeout keeps the same native
/// page number pending for a later retry.
enum SearchSourceOutcome: Sendable {
    case results([VideoItem])
    case truncatedResults([VideoItem])
    case unknownResponse
    case empty
    case retryableFailure
    case cancelled
}

struct SearchSourceCompletion: Sendable {
    let index: Int
    let source: SourceDef
    let page: Int
    let outcome: SearchSourceOutcome

    var items: [VideoItem] {
        switch outcome {
        case .results(let items), .truncatedResults(let items): return items
        case .unknownResponse, .empty, .retryableFailure, .cancelled: return []
        }
    }
}

/// Cursor state is independently testable. Retryable failures increment a
/// counter but do not advance `nextPage` or mark the source exhausted.
struct SearchSourceProgress: Sendable {
    private(set) var lastSuccessfulPage = 0
    private(set) var isExhausted = false
    private(set) var retriesOnCurrentPage = 0
    private(set) var lastPageURLs: [String] = []
    private(set) var consecutiveDuplicatePages = 0
    static let maxConsecutiveDuplicatePages = 3

    var nextPage: Int { lastSuccessfulPage + 1 }
    var shouldFetch: Bool { !isExhausted }

    mutating func merge(_ other: SearchSourceProgress) {
        if other.lastSuccessfulPage > lastSuccessfulPage {
            lastSuccessfulPage = other.lastSuccessfulPage
            retriesOnCurrentPage = other.retriesOnCurrentPage
            lastPageURLs = other.lastPageURLs
            consecutiveDuplicatePages = other.consecutiveDuplicatePages
        } else if other.lastSuccessfulPage == lastSuccessfulPage {
            retriesOnCurrentPage = max(retriesOnCurrentPage,
                                       other.retriesOnCurrentPage)
            if other.consecutiveDuplicatePages > consecutiveDuplicatePages {
                lastPageURLs = other.lastPageURLs
                consecutiveDuplicatePages = other.consecutiveDuplicatePages
            }
        }
        isExhausted = isExhausted || other.isExhausted
    }

    @discardableResult
    mutating func apply(_ outcome: SearchSourceOutcome, page: Int,
                        hasPageTemplate: Bool) -> Bool {
        guard !isExhausted, page == nextPage else { return false }
        switch outcome {
        case .results(let items) where !items.isEmpty,
             .truncatedResults(let items) where !items.isEmpty:
            let pageURLs = items.map(\.url).sorted()
            if !lastPageURLs.isEmpty && pageURLs == lastPageURLs {
                consecutiveDuplicatePages += 1
            } else {
                consecutiveDuplicatePages = 0
            }
            lastPageURLs = pageURLs
            lastSuccessfulPage = page
            retriesOnCurrentPage = 0
            if !hasPageTemplate
                || consecutiveDuplicatePages >= Self.maxConsecutiveDuplicatePages {
                isExhausted = true
            }
            return true
        case .truncatedResults, .unknownResponse, .retryableFailure:
            // Truncated-with-items advanced above; unknown/empty-truncated
            // retry the same page within the caller's bounded rounds.
            retriesOnCurrentPage += 1
            return true
        case .empty:
            isExhausted = true
            retriesOnCurrentPage = 0
            return true
        case .cancelled:
            return false
        case .results:
            retriesOnCurrentPage += 1
            return true
        }
    }
}

/// Retry limits apply to one background-fill session, not to the lifetime of
/// a source/query. A later app-page request creates a fresh window, so a source
/// that repeatedly timed out remains eligible for another attempt.
struct SearchBackgroundRetryWindow {
    let maxAttemptsPerSourcePage: Int
    private var failures: [String: Int] = [:]

    init(maxAttemptsPerSourcePage: Int) {
        self.maxAttemptsPerSourcePage = max(0, maxAttemptsPerSourcePage)
    }

    private func key(host: String, page: Int) -> String {
        "\(host)|\(page)"
    }

    func shouldAttempt(host: String, page: Int) -> Bool {
        (failures[key(host: host, page: page)] ?? 0) < maxAttemptsPerSourcePage
    }

    mutating func record(_ completion: SearchSourceCompletion) {
        switch completion.outcome {
        case .retryableFailure, .unknownResponse, .truncatedResults:
            let k = key(host: completion.source.host, page: completion.page)
            failures[k, default: 0] += 1
        default:
            return
        }
    }

    func failureCount(host: String, page: Int) -> Int {
        failures[key(host: host, page: page)] ?? 0
    }
}

enum SearchRoundEvent: Sendable {
    case result(SearchSourceCompletion)
    case firstPaintDeadline
    case blockingDeadline
    case softDeadline
}

/// What the page controls may believe. `hasAnotherPage` is a committed
/// page, an unseen card, or a late completion that was counted and
/// dropped (it was not applied, so the next app page must refetch it).
/// In-flight sources are `stillSearching` and must not invent an empty
/// next page by themselves (a pending host is not a result).
struct SearchPageSignal: Sendable, Equatable {
    var hasAnotherPage: Bool
    var stillSearching: Bool

    static func resolve(pageCount: Int, page: Int, unseenCount: Int,
                        pending: Bool, overflowDropped: Int = 0) -> SearchPageSignal {
        SearchPageSignal(
            hasAnotherPage: pageCount > page || unseenCount > 0
                || overflowDropped > 0,
            stillSearching: pending)
    }
}

/// Mailbox used by a blocking search turn to observe unstructured source
/// tasks. Ending the mailbox wait never cancels those source tasks; their
/// results are retained in the query's bounded late-result queue.
final class SearchRoundMailbox: @unchecked Sendable {
    let stream: AsyncStream<SearchRoundEvent>
    private let continuation: AsyncStream<SearchRoundEvent>.Continuation
    private let expected: Int
    private let lock = NSLock()
    private var completed = 0

    init(expected: Int) {
        self.expected = expected
        var stored: AsyncStream<SearchRoundEvent>.Continuation!
        // Keep the earliest completions in the round. With bufferingOldest,
        // a full mailbox drops the new event, which `record` can hand to the
        // late-result queue instead of silently discarding an older result.
        self.stream = AsyncStream(bufferingPolicy: .bufferingOldest(128)) {
            stored = $0
        }
        self.continuation = stored
        if expected == 0 { continuation.finish() }
    }

    @discardableResult
    func record(_ completion: SearchSourceCompletion) -> Bool {
        lock.lock()
        completed += 1
        let shouldFinish = completed >= expected
        lock.unlock()
        let delivery = continuation.yield(.result(completion))
        if shouldFinish { continuation.finish() }
        switch delivery {
        case .enqueued:
            return true
        case .dropped, .terminated:
            return false
        @unknown default:
            return false
        }
    }

    func signal(_ event: SearchRoundEvent) {
        continuation.yield(event)
    }

    func finish() { continuation.finish() }
}

/// Bounds response bodies alive at once (fetching or waiting to parse).
private let searchBodyGate = AsyncGate(
    NOIRResourceBudget.current.isLowMemory ? 8 : 12)

private let searchHTMLParseGate = AsyncGate(
    NOIRResourceBudget.current.maxConcurrentSearchParses)

// MARK: - SearchEngine

/// Multi-source search pool. Native source pages are fetched into one
/// query-wide candidate pool, ranked once across all hosts, then sliced
/// into application pages of 60. Previously visited UI pages are cached
/// by SearchView and therefore remain stable when later source pages load.
final class SearchEngine: @unchecked Sendable {
    static let shared = SearchEngine()
    static let ttl: TimeInterval = 15 * 60
    static func isFresh(_ date: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(date) < ttl
    }
    static let appPageSize = 60
    static func firstPaintDeadline(for budget: NOIRResourceBudget) -> TimeInterval {
        budget.isLowMemory ? 1.8 : 2.5
    }
    static let firstPaintDeadline: TimeInterval =
        firstPaintDeadline(for: NOIRResourceBudget.current)
    static let pageOneExpansionRounds = NOIRResourceBudget.current.isLowMemory ? 0 : 1
    static let maxRawPoolItems = NOIRResourceBudget.current.maxSearchRawItems
    static let maxSourcePageItems = NOIRResourceBudget.current.maxSourcePageItems
    // On 4 GB devices, HTML parsing is serialized to protect memory.
    // Give that single parser enough queue time to visit the full source sweep;
    // otherwise later sources time out before they are ever parsed.
    /// No global hard close: this bounds only how long one round may
    /// block painting. Slow sources keep running in the background and
    /// their results append to the tail; per-source timeouts bound each
    /// request, never the whole search.
    static let maxSearchDuration: TimeInterval = 120
    static let sourceRequestTimeout: TimeInterval = 3
    static let sourceQueueTimeout: TimeInterval = maxSearchDuration
    /// Once something is painted, stop blocking here; tasks keep running.
    static let softSearchDeadline: TimeInterval = 7
    /// Page 1 withholds partials only while sources from the first sweep
    /// are still in flight, and never longer than this (from search
    /// start). Exact matches paint during the hold; partials fill the
    /// tail after it. Capped at 12s: a partial-only or category query
    /// must not sit on a skeleton for 20s waiting for an exact block
    /// that may never form. Late exacts after the hold append at the
    /// tail under R3.
    static let exactBlockHold: TimeInterval = 12
    static let lateResultDrainDuration: TimeInterval = 6
    static let sourceParseQueueTimeout: TimeInterval =
        NOIRResourceBudget.current.isLowMemory ? 14 : 3
    static let maxNativeRoundsPerAppPage = 3
    /// Bounded low-priority rounds preserve late source results without the
    /// previous unbounded native-page crawler.
    static func backgroundFillRounds(for budget: NOIRResourceBudget) -> Int {
        // On 4 GB devices, do not launch speculative native-page work after
        // the first-page source sweep. Explicit app-page requests can fetch
        // the next page when the user asks for it.
        budget.isLowMemory ? 1 : 3
    }
    static func allowsBackgroundPage(_ page: Int,
                                     budget: NOIRResourceBudget) -> Bool {
        !budget.isLowMemory || page == 1
    }
    static let maxBackgroundFillRounds =
        backgroundFillRounds(for: NOIRResourceBudget.current)
    static let maxBackgroundRetriesPerSourcePage = 1
    static let maxPoolItems = NOIRResourceBudget.current.maxSearchPoolItems
    private static let maxPageOneRounds = 1 + pageOneExpansionRounds
    private static let memEntries = NOIRResourceBudget.current.searchMemoryEntries
    private static let poolEntries = NOIRResourceBudget.current.searchPoolEntries
    let sources: [SourceDef] = buildSources()

    private struct Entry {
        let items: [VideoItem]
        let at: Date
    }

    private struct PoolEntry {
        // A hard ceiling prevents slow/broad queries from retaining every
        // card returned by every source-native page.
        var rawItems: [VideoItem] = []
        var query = ""
        var updatedAt = Date()
        var droppedRawItems = 0
        var sourceProgress: [String: SearchSourceProgress] = [:]
        var ledger = PageLedger()
        var loadedPageOne = false
        /// Lesser cards wait until the bounded first sweep/retry completes.
        /// A full match may still arrive after freeze and must append under R3.
        var lesserReleased = false

        var hasMoreHosts: Set<String> {
            Set(sourceProgress.compactMap { $0.value.shouldFetch ? $0.key : nil })
        }
    }

    private struct ActiveSourceTask {
        let poolKey: String
        let channel: String
        let generation: Int
        let task: Task<SearchSourceOutcome, Never>
        var listeners: [SearchRoundMailbox]
    }

    private let lock = NSLock()
    private var mem: [String: Entry] = [:]
    private var memOrder: [String] = []
    private var pools: [String: PoolEntry] = [:]
    private var poolOrder: [String] = []
    private var gens: [String: Int] = [:]
    private var slowHosts: Set<String> = [] // at most one per source
    private var activeQueries: [String: String] = [:]
    private var sourceTasks: [String: ActiveSourceTask] = [:]
    private var lateSourceResults: [String: [SearchSourceCompletion]] = [:]
    private var lateSourceItemCounts: [String: Int] = [:]
    private var lateResultOverflowKeys: [String: Set<String>] = [:]

    private init() {}

    func lateQueueOverflowCount(for poolKey: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return lateResultOverflowKeys[poolKey]?.count ?? 0
    }

    func rawPoolOverflowCount(for query: String) -> Int {
        pool("search-pool-v12|\(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())")?
            .droppedRawItems ?? 0
    }

    /// Drops work that is not on screen. Single caller:
    /// `AppDelegate.applicationDidReceiveMemoryWarning` (the diagnostics
    /// observer records the event and must not call this again — a second
    /// call would bump the generation and cancel a search that just restarted).
    ///
    /// Dropped: in-flight source tasks (cancelled), the late-result queue,
    /// overflow keys, raw candidate arrays, and the in-memory page cache.
    /// Kept: each pool's `PageLedger` (pages already shown). Sources are
    /// not marked exhausted; the next search refetches them (R1, R9).
    func handleMemoryWarning() {
        lock.lock()
        for channel in Array(gens.keys) { gens[channel, default: 0] += 1 }
        let sourceWork = sourceTasks.values.map(\.task)
        sourceTasks.removeAll()
        lateSourceResults.removeAll()
        lateSourceItemCounts.removeAll()
        lateResultOverflowKeys.removeAll()
        // Keep only committed pages; native sources are refetched on demand.
        for key in Array(pools.keys) {
            var kept = PoolEntry()
            kept.ledger = pools[key]?.ledger ?? PageLedger()
            pools[key] = kept
        }
        mem.removeAll()
        memOrder.removeAll()
        lock.unlock()
        sourceWork.forEach { $0.cancel() }
    }

    private func hostTimeout(_ host: String) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return slowHosts.contains(host) ? 6 : Self.sourceRequestTimeout
    }

    /// The field was cleared: stop this channel's network and parse work.
    func cancel(channel: String) {
        lock.lock()
        gens[channel, default: 0] += 1
        activeQueries[channel] = nil
        let sourceKeys = sourceTasks.filter { $0.value.channel == channel }.map(\.key)
        let sourceWork = sourceKeys.compactMap { sourceTasks.removeValue(forKey: $0)?.task }
        lock.unlock()
        sourceWork.forEach { $0.cancel() }
    }

    private func isStale(_ channel: String, _ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gens[channel] != gen
    }

    private func remember(_ key: String, _ items: [VideoItem], at: Date = Date()) {
        lock.lock()
        if mem[key] == nil { memOrder.append(key) }
        mem[key] = Entry(items: items, at: at)
        while memOrder.count > Self.memEntries {
            mem.removeValue(forKey: memOrder.removeFirst())
        }
        lock.unlock()
    }

    private func cached(_ key: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = mem[key] else { return nil }
        guard Self.isFresh(hit.at) else {
            mem.removeValue(forKey: key)
            memOrder.removeAll { $0 == key }
            return nil
        }
        memOrder.removeAll { $0 == key }
        memOrder.append(key)
        return hit
    }

    private func pool(_ key: String) -> PoolEntry? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = pools[key] else { return nil }
        guard Self.isFresh(hit.updatedAt) else {
            pools.removeValue(forKey: key)
            poolOrder.removeAll { $0 == key }
            return nil
        }
        poolOrder.removeAll { $0 == key }
        poolOrder.append(key)
        return hit
    }

    private func rememberPool(_ key: String, _ value: PoolEntry) {
        lock.lock()
        if pools[key] == nil { poolOrder.append(key) }
        var merged = pools[key] ?? value
        merged.query = value.query
        merged.updatedAt = Date()
        merged.droppedRawItems = max(merged.droppedRawItems,
                                      value.droppedRawItems)
        appendBounded(value.rawItems, to: &merged)
        for (host, progress) in value.sourceProgress {
            if var existing = merged.sourceProgress[host] {
                existing.merge(progress)
                merged.sourceProgress[host] = existing
            } else {
                merged.sourceProgress[host] = progress
            }
        }
        if value.ledger.itemCount >= merged.ledger.itemCount {
            merged.ledger = value.ledger
        }
        merged.loadedPageOne = merged.loadedPageOne || value.loadedPageOne
        merged.lesserReleased = merged.lesserReleased || value.lesserReleased
        pools[key] = merged
        while poolOrder.count > Self.poolEntries {
            pools.removeValue(forKey: poolOrder.removeFirst())
        }
        lock.unlock()
    }

    static func occurrenceIdentifier(host: String, page: Int,
                                     ordinal: Int, url: String) -> String {
        let normalizedHost = host.lowercased()
        let value = "\(normalizedHost.utf8.count):\(normalizedHost)"
            + "\(page):\(ordinal):\(url.utf8.count):\(url)"
        return Data(value.utf8).base64EncodedString()
    }

    private func sourceRequestKey(_ poolKey: String, _ host: String,
                                  _ page: Int, _ channel: String,
                                  _ generation: Int) -> String {
        "\(poolKey)|\(channel)|g\(generation)|\(host)|\(page)"
    }

    /// Starts a source-page task once and lets multiple app-page requests
    /// observe the same in-flight work. The Task is intentionally unstructured:
    /// ending the current UI wait does not cancel useful network work.
    private func startOrJoinSourceTask(
        poolKey: String, request: (index: Int, source: SourceDef, page: Int),
        query: String, channel: String, gen: Int,
        mailbox: SearchRoundMailbox
    ) {
        let requestKey = sourceRequestKey(
            poolKey, request.source.host, request.page, channel, gen)
        lock.lock()

        if let cachedIndex = lateSourceResults[poolKey]?.firstIndex(where: {
            $0.source.host == request.source.host && $0.page == request.page
        }), var queued = lateSourceResults[poolKey] {
            let cached = queued.remove(at: cachedIndex)
            lateSourceResults[poolKey] = queued.isEmpty ? nil : queued
            lateSourceItemCounts[poolKey] = max(
                0, (lateSourceItemCounts[poolKey] ?? 0) - cached.items.count)
            lock.unlock()
            if !mailbox.record(cached) {
                lock.lock()
                enqueueLateSourceResultLocked(cached, poolKey: poolKey)
                lock.unlock()
            }
            return
        }

        if var active = sourceTasks[requestKey] {
            active.listeners.append(mailbox)
            sourceTasks[requestKey] = active
            lock.unlock()
            return
        }

        let task = Task<SearchSourceOutcome, Never> { [weak self] in
            guard let self else { return .cancelled }
            let outcome = await self.fetchOutcome(
                request.source, query: query, channel: channel,
                gen: gen, page: request.page)
            self.finishSourceTask(
                poolKey: poolKey, requestKey: requestKey,
                completion: SearchSourceCompletion(
                    index: request.index, source: request.source,
                    page: request.page, outcome: outcome))
            return outcome
        }
        sourceTasks[requestKey] = ActiveSourceTask(
            poolKey: poolKey, channel: channel, generation: gen,
            task: task, listeners: [mailbox])
        lock.unlock()
    }

    private func finishSourceTask(poolKey: String, requestKey: String,
                                  completion: SearchSourceCompletion) {
        lock.lock()
        guard let active = sourceTasks.removeValue(forKey: requestKey) else {
            // The query was cleared or invalidated while this unstructured
            // request was finishing. Do not resurrect a discarded pool.
            lock.unlock()
            return
        }
        let isCurrentGeneration = gens[active.channel] == active.generation
            && active.poolKey == poolKey
        let listeners = active.listeners
        let deliveredToAll = listeners.reduce(true) { wasDelivered, listener in
            let accepted = listener.record(completion)
            return accepted && wasDelivered
        }
        if isCurrentGeneration && !deliveredToAll {
            switch completion.outcome {
            case .results, .truncatedResults, .unknownResponse, .empty,
                 .retryableFailure:
                enqueueLateSourceResultLocked(completion, poolKey: poolKey)
            case .cancelled:
                break
            }
        }
        if case .retryableFailure = completion.outcome {
            slowHosts.insert(completion.source.host) // retry gets longer
        }
        lock.unlock()
    }

    /// Caller holds `lock`. Both the count and payload limits are enforced
    /// for every enqueue path, including replay into a terminated mailbox.
    private func enqueueLateSourceResultLocked(
        _ completion: SearchSourceCompletion, poolKey: String
    ) {
        let list = lateSourceResults[poolKey] ?? []
        let currentItems = lateSourceItemCounts[poolKey] ?? 0
        let incomingItems = completion.items.count
        guard list.count < 96,
              currentItems + incomingItems <= Self.maxRawPoolItems else {
            let overflowKey = "\(completion.source.host)|\(completion.page)"
            lateResultOverflowKeys[poolKey, default: []].insert(overflowKey)
            AppDiagnostics.shared.record("Search late-result queue overflow", details: [
                "count": "\(lateResultOverflowKeys[poolKey]?.count ?? 0)"
            ])
            return
        }
        lateSourceResults[poolKey, default: []].append(completion)
        lateSourceItemCounts[poolKey, default: 0] += incomingItems
    }

    private func takeLateSourceResults(_ poolKey: String)
        -> [SearchSourceCompletion] {
        lock.lock(); defer { lock.unlock() }
        let results = lateSourceResults.removeValue(forKey: poolKey) ?? []
        lateSourceItemCounts.removeValue(forKey: poolKey)
        return results
    }

    private func hasPendingSourceWork(poolKey: String, channel: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let active = sourceTasks.values.contains {
            $0.poolKey == poolKey && $0.channel == channel
        }
        let queued = !(lateSourceResults[poolKey]?.isEmpty ?? true)
        return active || queued
    }

    private func cancelObsoleteWork(keepingPoolKey poolKey: String,
                                   channel: String, generation: Int) {
        lock.lock()
        let obsoleteSourceTasks = sourceTasks.values
            .filter {
                $0.channel == channel
                    && ($0.poolKey != poolKey || $0.generation != generation)
            }.map(\.task)
        let liveKeys = Set(sourceTasks.values.filter { $0.channel != channel }.map(\.poolKey))
        for key in Array(lateSourceResults.keys)
        where key != poolKey && !liveKeys.contains(key) {
            lateSourceResults.removeValue(forKey: key)
            lateSourceItemCounts.removeValue(forKey: key)
            lateResultOverflowKeys.removeValue(forKey: key)
        }
        lock.unlock()
        obsoleteSourceTasks.forEach { $0.cancel() }
    }

    private func apply(_ completion: SearchSourceCompletion,
                       to pool: inout PoolEntry, poolKey: String) {
        let host = completion.source.host
        var progress = pool.sourceProgress[host] ?? SearchSourceProgress()
        let accepted = progress.apply(
            completion.outcome, page: completion.page,
            hasPageTemplate: completion.source.pageTemplate != nil)
        pool.sourceProgress[host] = progress
        guard accepted else { return }
        lock.lock()
        let overflowKey = "\(host)|\(completion.page)"
        lateResultOverflowKeys[poolKey]?.remove(overflowKey)
        if lateResultOverflowKeys[poolKey]?.isEmpty == true {
            lateResultOverflowKeys.removeValue(forKey: poolKey)
        }
        lock.unlock()
        switch completion.outcome {
        case .results(let items), .truncatedResults(let items):
            appendBounded(items, to: &pool)
        case .unknownResponse, .empty, .retryableFailure, .cancelled:
            break
        }
    }

    private func fetchOutcome(_ s: SourceDef, query: String, channel: String,
                              gen: Int, page: Int) async -> SearchSourceOutcome {
        // One bounded budget per source/page, including queue time and URL
        // alternatives. A nil response is retryable, never a genuine empty page.
        let sourceBudget = Self.sourceRequestTimeout
            + Self.sourceQueueTimeout + Self.sourceParseQueueTimeout
        let sourceDeadline = Date().addingTimeInterval(sourceBudget)
        var receivedHTTPResponse = false
        var sawHomepageFallback = false
        var sawRequestFailure = false

        for url in s.pageUrlsFor(query, page) {
            if Task.isCancelled { return .cancelled }
            if isStale(channel, gen) { return .cancelled }
            let remaining = sourceDeadline.timeIntervalSinceNow
            guard remaining > 0.05 else { break }
            guard await searchBodyGate.acquire(timeout: remaining) else {
                sawRequestFailure = true
                break
            }
            defer { searchBodyGate.release() } // end of this iteration
            if Task.isCancelled || isStale(channel, gen) { return .cancelled }
            let requestTimeout = min(hostTimeout(s.host), remaining)
            let queueTimeout = min(Self.sourceQueueTimeout, remaining)
            let response = await Net.get(
                url, referer: url, timeout: requestTimeout,
                queueTimeout: queueTimeout,
                cancelled: { [weak self] in
                    Task.isCancelled || (self?.isStale(channel, gen) ?? true)
                },
                desktopUa: s.desktopUa)
            if Task.isCancelled || isStale(channel, gen) { return .cancelled }
            guard let response else {
                sawRequestFailure = true
                continue
            }
            receivedHTTPResponse = true

            let finalURL = response.finalUrl.isEmpty ? url : response.finalUrl
            if SearchParser.isHomepageFallback(
                requestedURL: url, finalURL: finalURL, query: query) {
                sawHomepageFallback = true
                Diag.note("search.homepageFallback",
                          NSError(domain: "search", code: 2))
                continue
            }
            if !response.truncated && SearchParser.noResultPage(
                body: response.body, pageUrl: finalURL,
                fallbackRule: s.fallbackRule, query: query) {
                return .empty
            }

            // Parsing is allowed to retain unmatched cards temporarily. They
            // receive Tier-2 source confirmation only if this exact-query page
            // itself contains at least one card with a query-term signal.
            let parseWait = max(0.05, sourceDeadline.timeIntervalSinceNow)
            guard await searchHTMLParseGate.acquire(timeout: parseWait) else {
                AppDiagnostics.shared.record("Search HTML parse queue timed out", details: [
                    "page": "\(page)"
                ])
                sawRequestFailure = true
                continue
            }
            guard await MemoryGovernor.wait(until: sourceDeadline) else {
                searchHTMLParseGate.release()
                sawRequestFailure = true
                continue
            }
            AppDiagnostics.shared.record("Search HTML parse started", details: [
                "bodyBytes": "\(response.body.utf8.count)",
                "page": "\(page)",
                "truncated": "\(response.truncated)"
            ])
            if response.truncated {
                AppDiagnostics.shared.record("Search response body truncated", details: [
                    "bodyBytes": "\(response.body.utf8.count)",
                    "page": "\(page)"
                ])
            }
            let parseTask = Task.detached(priority: .userInitiated) {
                SearchParser.parse(
                    body: response.body, pageUrl: finalURL, query: query,
                    fallbackRule: s.fallbackRule,
                    allowNoTermEvidence: true)
            }
            let parsed = await withTaskCancellationHandler {
                await parseTask.value
            } onCancel: {
                parseTask.cancel()
            }
            searchHTMLParseGate.release()
            AppDiagnostics.shared.record("Search HTML parse finished", details: [
                "results": "\(parsed.count)",
                "page": "\(page)"
            ])
            if Task.isCancelled || isStale(channel, gen) { return .cancelled }

            let parserTruncated = parsed.count > Self.maxSourcePageItems
            let confirmedPageItems = SearchParser.confirmedQueryPageItems(
                parsed, query: query, hasFallbackMarkers: false)
            guard !confirmedPageItems.isEmpty else {
                // A response without any term evidence is not confirmation
                // that the site honored this query (even when HTTP 200).
                if s.fallbackRule == .randomUnlessQueryMatch {
                    sawHomepageFallback = true
                }
                if s.primary { break }
                continue
            }

            var items = Array(confirmedPageItems.prefix(Self.maxSourcePageItems))
            if s.host.contains("allpornstream") {
                items = await ApsMirrorFilter.filter(items)
                if Task.isCancelled || isStale(channel, gen) { return .cancelled }
            }
            guard !items.isEmpty else { return .unknownResponse }

            // Assign an occurrence identity after source-specific filtering.
            // It is stable for the same source/page/URL/duplicate ordinal,
            // but never collapses copies from another source or page.
            var occurrenceOrdinals: [String: Int] = [:]
            let identifiedItems = items.map { item -> VideoItem in
                let urlKey = item.key
                let ordinal = occurrenceOrdinals[urlKey, default: 0]
                occurrenceOrdinals[urlKey] = ordinal + 1
                return item.withOccurrenceID(Self.occurrenceIdentifier(
                    host: s.host, page: page, ordinal: ordinal, url: urlKey))
            }
            if response.truncated || parserTruncated {
                AppDiagnostics.shared.record("Search source page truncated", details: [
                    "page": "\(page)",
                    "reason": response.truncated ? "body-cap" : "card-cap"
                ])
                return identifiedItems.isEmpty
                    ? .unknownResponse : .truncatedResults(identifiedItems)
            }
            return .results(identifiedItems)
        }

        if Task.isCancelled || isStale(channel, gen) { return .cancelled }
        // If one configured URL timed out, keep the source retryable even if
        // another alternative returned an unmatched shell page. Only a fully
        // completed, signal-free response set is considered genuinely empty.
        if sawRequestFailure { return .retryableFailure }
        if sawHomepageFallback || receivedHTTPResponse { return .unknownResponse }
        return .retryableFailure
    }

    /// Waits for source completions only for the caller's UI budget. Each
    /// fetch runs in a retained unstructured task; on a blocking deadline the
    /// mailbox closes while those tasks continue and enqueue late results.
    private func fetchRound(
        query: String, poolKey: String, channel: String, gen: Int,
        requests: [(index: Int, source: SourceDef, page: Int)],
        firstPaintAfter: TimeInterval? = nil,
        cancelAfter: TimeInterval? = nil,
        onPartial: (([SearchSourceCompletion]) -> Void)? = nil,
        softAfter: TimeInterval? = nil,
        canStopEarly: (() -> Bool)? = nil
    ) async -> [SearchSourceCompletion] {
        guard !requests.isEmpty else { return [] }
        let mailbox = SearchRoundMailbox(expected: requests.count)
        for request in requests {
            startOrJoinSourceTask(
                poolKey: poolKey, request: request, query: query,
                channel: channel, gen: gen, mailbox: mailbox)
        }

        let paintTimer: Task<Void, Never>? = firstPaintAfter.map { delay in
            Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0.01, delay) * 1_000_000_000))
                    mailbox.signal(.firstPaintDeadline)
                } catch { }
            }
        }
        let waitTimer: Task<Void, Never>? = cancelAfter.map { delay in
            Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0.01, delay) * 1_000_000_000))
                    mailbox.signal(.blockingDeadline)
                } catch { }
            }
        }

        let softTimer: Task<Void, Never>? = softAfter.map { delay in
            Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0.01, delay) * 1_000_000_000))
                    mailbox.signal(.softDeadline)
                } catch { }
            }
        }

        var softReached = false
        var completed: [SearchSourceCompletion] = []
        var emittedCompletionKeys = Set<String>()
        var firstPaintReached = firstPaintAfter == nil
        var lastEmission = Date.distantPast
        func emitNewResults() {
            guard let onPartial else { return }
            let fresh = completed.filter { completion in
                guard !completion.items.isEmpty else { return false }
                let key = "\(completion.index)|\(completion.source.host)|\(completion.page)"
                return emittedCompletionKeys.insert(key).inserted
            }.sorted { $0.index < $1.index }
            if !fresh.isEmpty { onPartial(fresh) }
        }
        roundEvents: for await event in mailbox.stream {
            if Task.isCancelled || isStale(channel, gen) {
                mailbox.finish()
                break roundEvents
            }
            switch event {
            case .result(let completion):
                completed.append(completion)
                // Do not wait for the paint deadline when real (full-
                // coverage) results have already arrived.
                let hasStrong = completion.items.contains {
                    SearchParser.admissionTier($0, query: query) == 0
                }
                if (firstPaintReached || hasStrong), !completion.items.isEmpty,
                   Date().timeIntervalSince(lastEmission) >= 0.25,
                   onPartial != nil {
                    lastEmission = Date()
                    emitNewResults()
                }
                if softReached, canStopEarly?() == true {
                    emitNewResults()
                    mailbox.finish()
                    break roundEvents
                }
            case .softDeadline:
                softReached = true
                emitNewResults()
                if canStopEarly?() == true {
                    mailbox.finish()
                    break roundEvents
                }
            case .firstPaintDeadline:
                firstPaintReached = true
                // Never paint a partial-only page: it would commit
                // strangers to page 1 before the real block arrives
                // (goddess grazi phone test). Wait for strong results
                // or the soft deadline instead.
                let anyStrong = completed.contains { c in
                    c.items.contains {
                        SearchParser.admissionTier($0, query: query) == 0
                    }
                }
                if anyStrong {
                    emitNewResults()
                }
                lastEmission = completed.contains { !$0.items.isEmpty }
                    ? Date() : .distantPast
            case .blockingDeadline:
                // Closing this wait does NOT cancel the source tasks. Their
                // completion callback writes to the bounded late-result queue.
                emitNewResults()
                mailbox.finish()
                break roundEvents
            }
            if completed.count >= requests.count {
                mailbox.finish()
                break roundEvents
            }
        }
        paintTimer?.cancel()
        waitTimer?.cancel()
        softTimer?.cancel()
        mailbox.finish()
        return completed.sorted { $0.index < $1.index }
    }

    /// Hard cap. Overflow evicts the lowest-ranked cards, not the latest
    /// arrivals, so a slow source's exact match is not thrown away.
    private func appendBounded(_ items: [VideoItem], to pool: inout PoolEntry,
                               query: String? = nil) {
        guard !items.isEmpty else { return }
        var known = Set(pool.rawItems.map { SearchParser.identityKey($0) })
        for item in items where !item.key.isEmpty && item.url.utf8.count <= 2048
            && item.thumb.utf8.count <= 2048 {
            let occurrence = SearchParser.identityKey(item)
            if known.insert(occurrence).inserted {
                pool.rawItems.append(Self.boundedFields(item))
            }
        }
        guard pool.rawItems.count > Self.maxRawPoolItems else { return }
        let q = query ?? pool.query
        let best = SearchParser.rankBatch(pool.rawItems, query: q)
        let ranked = best.isEmpty ? pool.rawItems : best
        if ranked.count > Self.maxRawPoolItems {
            let dropped = ranked.count - Self.maxRawPoolItems
            pool.droppedRawItems += dropped
            AppDiagnostics.shared.record("Search raw pool truncated", details: [
                "dropped": "\(dropped)",
                "limit": "\(Self.maxRawPoolItems)"
            ])
        }
        pool.rawItems = Array(ranked.prefix(Self.maxRawPoolItems))
    }

    private static func boundedFields(_ v: VideoItem) -> VideoItem {
        VideoItem(title: String(v.title.prefix(300)), url: v.url, thumb: v.thumb,
                  seconds: v.seconds, referer: v.referer, score: v.score,
                  channel: String(v.channel.prefix(200)),
                  tags: String(v.tags.prefix(400)),
                  sourceQueryConfirmation: v.sourceQueryConfirmation,
                  occurrenceID: v.occurrenceID)
    }

    private func commitProgress(
        _ pool: inout PoolEntry, query: String, channel: String, page: Int,
        additional: [VideoItem], onHasNext: ((Bool) -> Void)?,
        onSignal: ((SearchPageSignal) -> Void)? = nil,
        yield: ([VideoItem]) -> Void
    ) -> Bool {
        var preview = pool
        appendBounded(additional, to: &preview)
        pool.rawItems = preview.rawItems
        pool.droppedRawItems = preview.droppedRawItems
        let ranked = rankedPool(pool.rawItems, query: query)
        let before = pool.ledger.items(page).map { SearchParser.identityKey($0) }
        let released = pool.lesserReleased
        let pageItems = pool.ledger.commit(
            page: page, ranked: ranked, pageSize: Self.appPageSize,
            query: query,
            accept: released
                ? { _ in true }
                : { SearchParser.admissionTier($0, query: query) == 0 })
        let changed = !pageItems.isEmpty
            && pageItems.map({ SearchParser.identityKey($0) }) != before
        if changed {
            pool.ledger.freeze(through: page)
        }
        publishPageSignal(pool: pool, ranked: ranked, page: page,
                          poolKey: "search-pool-v12|\(query.lowercased())",
                          channel: channel, onHasNext: onHasNext,
                          onSignal: onSignal)
        rememberPool("search-pool-v12|\(query.lowercased())", pool)
        if changed {
            yield(pageItems)
        }
        return changed
    }

    private func publishPageSignal(
        pool: PoolEntry, ranked: [VideoItem], page: Int,
        poolKey: String, channel: String,
        onHasNext: ((Bool) -> Void)?,
        onSignal: ((SearchPageSignal) -> Void)?
    ) {
        let signal = SearchPageSignal.resolve(
            pageCount: pool.ledger.pages.count, page: page,
            unseenCount: pool.ledger.unseen(ranked).count,
            pending: hasPendingSourceWork(poolKey: poolKey, channel: channel),
            overflowDropped: lateQueueOverflowCount(for: poolKey))
        onHasNext?(signal.hasAnotherPage)
        onSignal?(signal)
    }

    private func rankedPool(_ raw: [VideoItem], query: String) -> [VideoItem] {
        let eligible = raw.filter {
            isDisplayableResult($0)
                && !SearchParser.isAdCard(title: $0.title, url: $0.url,
                                          thumb: $0.thumb)
        }
        let consensus = SearchParser.consensusCounts(eligible)
        return Array(SearchParser.rankBatch(
            eligible, query: query, countsOverride: consensus)
            .prefix(Self.maxPoolItems))
    }

    private func makeEmptyPoolState() -> PoolEntry {
        var state = PoolEntry()
        for source in sources {
            state.sourceProgress[source.host] = SearchSourceProgress()
        }
        return state
    }

    private func pendingRequests(
        from state: PoolEntry
    ) -> [(index: Int, source: SourceDef, page: Int)] {
        sources.enumerated().compactMap { index, source in
            let progress = state.sourceProgress[source.host] ?? SearchSourceProgress()
            guard progress.shouldFetch else { return nil }
            let page = progress.nextPage
            // A page-1-only source may be retried after a timeout, but is
            // never asked for a native page it does not define.
            if page > 1 && source.pageTemplate == nil { return nil }
            return (index: index, source: source, page: page)
        }
    }

    /// Continue filling a small number of native-page rounds after the
    /// final commit, INSIDE this stream's lifetime: late-source cards
    /// are committed and yielded to the UI as they land instead of
    /// being saved silently to the pool (alliebabyxx: a slow source's
    /// exact matches never appeared without a re-search). The ledger
    /// is frozen by then, so late cards only append to the tail of
    /// the requested page — shown cards never move or vanish — and
    /// hasNext is recomputed after every round. Bounded by the query
    /// pool, per-source page caps and the retry window on 4 GB
    /// devices; a new query / cancel / memory warning bumps the
    /// generation, which stops this loop at its next check, and the
    /// retained source tasks still queue their results for the next
    /// run of the same query.
    private func backgroundFillLoop(poolKey: String, query: String,
                                     channel: String, gen: Int,
                                     initial: PoolEntry, page: Int,
                                     deadline: Date,
                                     onHasNext: ((Bool) -> Void)?,
                                     onSignal: ((SearchPageSignal) -> Void)?,
                                     yield: ([VideoItem]) -> Void) async {
        guard Self.maxBackgroundFillRounds > 0,
              !Task.isCancelled, !isStale(channel, gen) else { return }

        var state = initial
        var retryWindow = SearchBackgroundRetryWindow(
            maxAttemptsPerSourcePage: Self.maxBackgroundRetriesPerSourcePage)

        for _ in 0..<Self.maxBackgroundFillRounds {
            guard !Task.isCancelled, !isStale(channel, gen),
                  MemoryGovernor.hasHeadroom else { return }
            let requests = pendingRequests(from: state).filter { request in
                Self.allowsBackgroundPage(
                    request.page, budget: NOIRResourceBudget.current)
                    && retryWindow.shouldAttempt(
                        host: request.source.host, page: request.page)
            }
            guard !requests.isEmpty else { break }

            let completed = await fetchRound(
                query: query, poolKey: poolKey, channel: channel,
                gen: gen, requests: requests, cancelAfter: 4)
            guard !Task.isCancelled, !isStale(channel, gen) else { return }

            var changed = false
            for completion in completed {
                retryWindow.record(completion)
                apply(completion, to: &state, poolKey: poolKey)
                changed = true
            }
            let late = takeLateSourceResults(poolKey)
            for completion in late {
                retryWindow.record(completion)
                apply(completion, to: &state, poolKey: poolKey)
                changed = true
            }
            if !changed { break }

            // Commit + yield: frozen pages only grow at the tail.
            let ranked = rankedPool(state.rawItems, query: query)
            let before = state.ledger.items(page).map { SearchParser.identityKey($0) }
            _ = state.ledger.commit(
                page: page, ranked: ranked, pageSize: Self.appPageSize,
                query: query)
            if !state.ledger.items(page).isEmpty {
                state.ledger.freeze(through: page)
            }
            rememberPool(poolKey, state)
            state = pool(poolKey) ?? state
            guard !Task.isCancelled, !isStale(channel, gen) else { return }
            publishPageSignal(pool: state, ranked: ranked, page: page,
                              poolKey: poolKey, channel: channel,
                              onHasNext: onHasNext, onSignal: onSignal)
            let pageItems = state.ledger.items(page)
            if !pageItems.isEmpty,
               pageItems.map({ SearchParser.identityKey($0) }) != before {
                let pageKey = "search-v12|\(query)#\(page)"
                remember(pageKey, pageItems)
                Task { await DiskCache.write(key: pageKey, items: pageItems) }
                yield(pageItems)
            }
        }

        // Drain in-flight completions until the search deadline
        // (searchStartedAt + maxSearchDuration). No new requests are
        // launched. Anything still running at the deadline stays in
        // the bounded late queue for the next run of the same query;
        // extending past the deadline would keep the stream (and the
        // still-searching state) alive for minutes on battery/data.
        let drainUntil = deadline
        while !Task.isCancelled && !isStale(channel, gen) && Date() < drainUntil {
            let late = takeLateSourceResults(poolKey)
            if !late.isEmpty {
                for completion in late { apply(completion, to: &state, poolKey: poolKey) }
                let finalRanked = rankedPool(state.rawItems, query: query)
                let before = state.ledger.items(page).map {
                    SearchParser.identityKey($0)
                }
                _ = state.ledger.commit(page: page, ranked: finalRanked,
                                        pageSize: Self.appPageSize, query: query)
                let pageItems = state.ledger.items(page)
                if !pageItems.isEmpty,
                   pageItems.map({ SearchParser.identityKey($0) }) != before {
                    state.ledger.freeze(through: page)
                    rememberPool(poolKey, state)
                    let pageKey = "search-v12|\(query)#\(page)"
                    remember(pageKey, pageItems)
                    Task { await DiskCache.write(key: pageKey, items: pageItems) }
                    yield(pageItems)
                } else {
                    rememberPool(poolKey, state)
                }
            }
            if !hasPendingSourceWork(poolKey: poolKey, channel: channel) { break }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                break
            }
        }
        guard !Task.isCancelled, !isStale(channel, gen) else { return }
        // Close the race where a source completes between the last queue
        // drain and the no-active-task check. Such completions are already
        // queued before their task is removed from the registry.
        let trailingLate = takeLateSourceResults(poolKey)
        if !trailingLate.isEmpty {
            for completion in trailingLate {
                apply(completion, to: &state, poolKey: poolKey)
            }
            let trailingRanked = rankedPool(state.rawItems, query: query)
            let before = state.ledger.items(page).map {
                SearchParser.identityKey($0)
            }
            _ = state.ledger.commit(page: page, ranked: trailingRanked,
                                    pageSize: Self.appPageSize, query: query)
            let pageItems = state.ledger.items(page)
            if !pageItems.isEmpty,
               pageItems.map({ SearchParser.identityKey($0) }) != before {
                state.ledger.freeze(through: page)
                rememberPool(poolKey, state)
                let pageKey = "search-v12|\(query)#\(page)"
                remember(pageKey, pageItems)
                Task { await DiskCache.write(key: pageKey, items: pageItems) }
                yield(pageItems)
            } else {
                rememberPool(poolKey, state)
            }
        }
        let finalRanked = rankedPool(state.rawItems, query: query)
        publishPageSignal(pool: state, ranked: finalRanked, page: page,
                          poolKey: poolKey, channel: channel,
                          onHasNext: onHasNext, onSignal: onSignal)
    }

    /// Public stream yields an application-page slice, never a native
    /// source page or an unbounded merged list.
    func stream(query: String, channel: String = "search", page: Int = 1,
                onHasNext: ((Bool) -> Void)? = nil,
                onSignal: ((SearchPageSignal) -> Void)? = nil) -> AsyncStream<[VideoItem]> {
        let engine = self
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                await engine.run(query: query, channel: channel, page: max(1, page),
                                 onHasNext: onHasNext, onSignal: onSignal) {
                    continuation.yield($0)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(query: String, channel: String, page: Int,
                     onHasNext: ((Bool) -> Void)?,
                     onSignal: ((SearchPageSignal) -> Void)?,
                     yield: @escaping ([VideoItem]) -> Void) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryTokens = SearchParser.tokens(q)
        guard !q.isEmpty, !queryTokens.isEmpty else {
            let settled = SearchPageSignal(hasAnotherPage: false, stillSearching: false)
            onHasNext?(false)
            onSignal?(settled)
            yield([])
            return
        }

        let normalized = q.lowercased()
        let poolKey = "search-pool-v12|\(normalized)"
        let pageKey = "search-v12|\(normalized)#\(page)"

        // App-page changes for the same query share a generation. A genuinely
        // different query advances it and cancels only the obsolete query's
        // background/source tasks.
        let gen: Int = lock.withLock {
            if activeQueries[channel] != normalized {
                gens[channel] = (gens[channel] ?? 0) + 1
                activeQueries[channel] = normalized
            }
            return gens[channel] ?? 1
        }
        cancelObsoleteWork(keepingPoolKey: poolKey,
                           channel: channel, generation: gen)

        let searchStartedAt = Date()
        var shownCached = false

        // A cached page can paint immediately; source-confirmation metadata
        // is persisted with each item and old cache entries remain fail-closed.
        var cachedPage = cached(pageKey)
        if cachedPage == nil, let disk = await DiskCache.read(key: pageKey) {
            if isStale(channel, gen) { return }
            cachedPage = Entry(items: disk.items, at: disk.at)
            if Self.isFresh(disk.at) {
                remember(pageKey, disk.items, at: disk.at)
            }
        }
        var poolState = pool(poolKey) ?? makeEmptyPoolState()
        poolState.query = q
        for source in sources where poolState.sourceProgress[source.host] == nil {
            poolState.sourceProgress[source.host] = SearchSourceProgress()
        }

        // Restore committed pages if the in-memory pool was evicted.
        if page > 1 && poolState.ledger.pages.count < page - 1 {
            for number in (poolState.ledger.pages.count + 1)..<page {
                let key = "search-v12|\(normalized)#\(number)"
                var entry = cached(key)
                if entry == nil, let disk = await DiskCache.read(key: key) {
                    if isStale(channel, gen) { return }
                    entry = Entry(items: disk.items, at: disk.at)
                }
                guard let entry,
                      Self.isFresh(entry.at) else { break }
                let restored = entry.items.filter(isDisplayableResult)
                poolState.ledger.seed(page: number, items: restored,
                                      freeze: restored.count >= Self.appPageSize)
            }
        }

        if let cachedPage, Self.isFresh(cachedPage.at) {
            let restored = cachedPage.items.filter {
                isDisplayableResult($0)
                    && SearchParser.admissionTier($0, query: q) != nil
            }
            poolState.ledger.seed(page: page, items: restored,
                                  freeze: restored.count >= Self.appPageSize)
        }
        if !poolState.ledger.items(page).isEmpty {
            yield(poolState.ledger.items(page))
            shownCached = true
        }

        // Merge completions from requests that outlived a previous page's
        // blocking wait. Source progress advances only for a real result or
        // an explicitly empty/fallback response; timeouts keep the same page.
        for completion in takeLateSourceResults(poolKey) {
            apply(completion, to: &poolState, poolKey: poolKey)
        }

        if !poolState.loadedPageOne {
            let requests = pendingRequests(from: poolState)
            let completed = await fetchRound(
                query: q, poolKey: poolKey, channel: channel, gen: gen,
                requests: requests,
                firstPaintAfter: Self.firstPaintDeadline,
                cancelAfter: max(0.05, Self.maxSearchDuration
                    - Date().timeIntervalSince(searchStartedAt)),
                onPartial: { partial in
                    guard !self.isStale(channel, gen) else { return }
                    let incoming = partial.flatMap(\.items)
                    guard !incoming.isEmpty else { return }
                    if self.commitProgress(
                        &poolState, query: q, channel: channel, page: page,
                        additional: incoming, onHasNext: onHasNext,
                        onSignal: onSignal, yield: yield) {
                        shownCached = true
                    }
                },
                softAfter: Self.softSearchDeadline,
                canStopEarly: {
                    // Stop waiting early only when page 1 is already a
                    // full page of full-coverage cards; otherwise keep
                    // collecting the block until the sweep settles or
                    // the hard duration cap hits, so lesser cards are
                    // not released ahead of slow full-coverage ones.
                    poolState.ledger.items(1).count >= Self.appPageSize
                })
            if isStale(channel, gen) { return }
            for completion in completed { apply(completion, to: &poolState, poolKey: poolKey) }
            for completion in takeLateSourceResults(poolKey) {
                apply(completion, to: &poolState, poolKey: poolKey)
            }
            // Mark the first-page round as scheduled, not all sources as
            // successful. Any timeout remains pending at native page 1.
            poolState.loadedPageOne = true
            rememberPool(poolKey, poolState)
        }

        var ranked = rankedPool(poolState.rawItems, query: q)
        var nativeRounds = 1

        // Give timed-out sites one longer try before lesser cards are
        // released, while the block can still grow from native page 1.
        if !poolState.lesserReleased,
           Date().timeIntervalSince(searchStartedAt) < Self.softSearchDeadline {
            let retries = pendingRequests(from: poolState).filter {
                $0.page == 1
                    && (poolState.sourceProgress[$0.source.host]?.retriesOnCurrentPage ?? 0) > 0
            }
            let round = await fetchRound(
                query: q, poolKey: poolKey, channel: channel, gen: gen,
                requests: retries,
                cancelAfter: max(0.05, Self.softSearchDeadline
                    - Date().timeIntervalSince(searchStartedAt)),
                onPartial: { partial in
                    guard !self.isStale(channel, gen) else { return }
                    let incoming = partial.flatMap(\.items)
                    guard !incoming.isEmpty else { return }
                    if self.commitProgress(
                        &poolState, query: q, channel: channel, page: page,
                        additional: incoming,
                        onHasNext: onHasNext, onSignal: onSignal, yield: yield) {
                        shownCached = true
                    }
                })
            if isStale(channel, gen) { return }
            for completion in round { apply(completion, to: &poolState, poolKey: poolKey) }
            rememberPool(poolKey, poolState)
            ranked = rankedPool(poolState.rawItems, query: q)
        }
        // Withhold partials while the first sweep's tasks are still running
        // so a slow exact match can join the leading block. Exacts already
        // paint through commitProgress (tier 0 only). The loop does not
        // start new requests; it only drains what is already in flight.
        if page == 1, !poolState.lesserReleased,
           poolState.ledger.items(1).count < Self.appPageSize {
            let holdUntil = searchStartedAt.addingTimeInterval(Self.exactBlockHold)
            publishPageSignal(
                pool: poolState,
                ranked: ranked, page: page, poolKey: poolKey, channel: channel,
                onHasNext: onHasNext, onSignal: onSignal)
            while !Task.isCancelled, !isStale(channel, gen), Date() < holdUntil {
                let late = takeLateSourceResults(poolKey)
                if !late.isEmpty {
                    for completion in late {
                        apply(completion, to: &poolState, poolKey: poolKey)
                    }
                    if commitProgress(
                        &poolState, query: q, channel: channel, page: page,
                        additional: [], onHasNext: onHasNext,
                        onSignal: onSignal, yield: yield) {
                        shownCached = true
                    }
                }
                if !hasPendingSourceWork(poolKey: poolKey, channel: channel) { break }
                do {
                    try await Task.sleep(nanoseconds: 100_000_000)
                } catch {
                    break
                }
            }
            if isStale(channel, gen) { return }
            ranked = rankedPool(poolState.rawItems, query: q)
        }
        // The first sweep has settled or hit exactBlockHold. Partials may
        // fill the tail after the full-match block. A full match that
        // arrives after this freeze appends under R3 and cannot jump back
        // in front of a partial that is already on screen.
        poolState.lesserReleased = true

        // These limits govern only how long this UI turn blocks. Any source
        // request not completed by the deadline remains alive in the task
        // registry and can be joined by background fill or the next app page.
        let roundLimit = page == 1
            ? Self.maxPageOneRounds : Self.maxNativeRoundsPerAppPage
        while (poolState.ledger.items(page).count
                + poolState.ledger.unseen(ranked).count < Self.appPageSize
               || (poolState.ledger.items(page).isEmpty
                   && !poolState.ledger.unseen(ranked).contains {
                       SearchParser.blockMatch($0, query: q)
                   })),
              !(shownCached && Date().timeIntervalSince(searchStartedAt)
                >= Self.softSearchDeadline),
              !poolState.hasMoreHosts.isEmpty,
              nativeRounds < roundLimit,
              Date().timeIntervalSince(searchStartedAt) < Self.maxSearchDuration,
              !isStale(channel, gen) {
            let requests = pendingRequests(from: poolState)
            guard !requests.isEmpty else { break }

            let round = await fetchRound(
                query: q, poolKey: poolKey, channel: channel, gen: gen,
                requests: requests,
                firstPaintAfter: Self.firstPaintDeadline,
                cancelAfter: max(0.05, Self.maxSearchDuration
                    - Date().timeIntervalSince(searchStartedAt)),
                onPartial: { partial in
                    guard !self.isStale(channel, gen) else { return }
                    let incoming = partial.flatMap(\.items)
                    guard !incoming.isEmpty else { return }
                    if self.commitProgress(
                        &poolState, query: q, channel: channel, page: page,
                        additional: incoming, onHasNext: onHasNext,
                        onSignal: onSignal, yield: yield) {
                        shownCached = true
                    }
                },
                softAfter: max(0.05, Self.softSearchDeadline
                    - Date().timeIntervalSince(searchStartedAt)),
                canStopEarly: { shownCached })
            if isStale(channel, gen) { return }
            for completion in round { apply(completion, to: &poolState, poolKey: poolKey) }
            for completion in takeLateSourceResults(poolKey) {
                apply(completion, to: &poolState, poolKey: poolKey)
            }
            nativeRounds += 1
            rememberPool(poolKey, poolState)
            ranked = rankedPool(poolState.rawItems, query: q)
        }

        if isStale(channel, gen) { return }
        // Full matches precede partials among uncommitted cards. After
        // freeze, later arrivals append under R3 (see PageLedger contract).
        let pageItems = poolState.ledger.commit(
            page: page, ranked: ranked, pageSize: Self.appPageSize,
            query: q)
        if !pageItems.isEmpty { poolState.ledger.freeze(through: page) }
        rememberPool(poolKey, poolState)

        // hasMoreHosts alone must not invent a page: sufalia showed a
        // page 3 that was empty because hosts still had native pages
        // but no real results left.
        publishPageSignal(pool: poolState, ranked: ranked, page: page,
                          poolKey: poolKey, channel: channel,
                          onHasNext: onHasNext, onSignal: onSignal)

        if !pageItems.isEmpty {
            remember(pageKey, pageItems)
            Task { await DiskCache.write(key: pageKey, items: pageItems) }
            yield(pageItems)
        } else if !shownCached {
            yield([])
        }

        // Late-source fill, still inside this stream: the filler is not
        // constrained by this turn's 2/3-round cap, and every round it
        // commits + yields, so a slow source's cards append to the
        // shown page (and hasNext updates) without a re-search. The
        // stream finishes when the bounded fill rounds end.
        await backgroundFillLoop(
            poolKey: poolKey, query: q, channel: channel,
            gen: gen, initial: poolState, page: page,
            deadline: searchStartedAt.addingTimeInterval(Self.maxSearchDuration),
            onHasNext: onHasNext, onSignal: onSignal, yield: yield)
    }

    func clearCache() async {
        let sourceWork = lock.withLock {
            for channel in Array(gens.keys) { gens[channel, default: 0] += 1 }
            let sourceWork = sourceTasks.values.map(\.task)
            sourceTasks.removeAll()
            activeQueries.removeAll()
            lateSourceResults.removeAll()
            lateSourceItemCounts.removeAll()
            lateResultOverflowKeys.removeAll()
            mem = [:]
            memOrder = []
            pools = [:]
            poolOrder = []
            return sourceWork
        }
        sourceWork.forEach { $0.cancel() }
        await DiskCache.clear()
    }
}

/// Dart class name.
typealias Search = SearchEngine
