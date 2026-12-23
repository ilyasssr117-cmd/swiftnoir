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

    // ---- Smart search scoring (user, 2026-12-22) ----
    //
    // Sites return intruders (same surname, different person) AND real
    // hits whose title never mentions the query (performer is a cast
    // member / channel owner). Strict title filtering would lose the
    // real hits, so nothing is deleted: results are SCORED and tiered.
    //
    //   Score = 40*channelOrPerformerMatch
    //         + 30*fullNameInUrlOrTags
    //         + 20*fullNameInTitle
    //         + min(30, 15*(sourcesCount-1))   // consensus, capped
    //         + 10*clamp(sourceTrust, 0, 1)
    //         - 35*nameConflict
    //         - 25*noSignalAtAll
    //
    // Tiers: >=50 confirmed, 20-49 probable, <20 tail (shown last,
    // never dropped). sourcesCount is counted AFTER dedupe by
    // normalized title + exact duration, distinct hosts only.

    static func tokens(_ raw: String) -> [String] {
        var v = raw.lowercased()
        if let decoded = percentDecode(v) { v = decoded }
        return rxSplit(#"[^\p{L}\p{N}]+"#, v).filter { !$0.isEmpty }
    }

    /// Name normalization: spaces/dashes/underscores/dots vanish, so
    /// "mew slut", "mew-slut" and "mewslut" are the same name.
    static func norm(_ raw: String) -> String { tokens(raw).joined() }

    static func fullMatch(_ field: String, _ qTokens: [String],
                          _ qNorm: String) -> Bool {
        if field.isEmpty || qNorm.isEmpty { return false }
        if norm(field).contains(qNorm) { return true }
        let ft = Set(tokens(field))
        return qTokens.allSatisfy { ft.contains($0) }
    }

    static func anySignal(_ field: String, _ qTokens: [String]) -> Bool {
        if field.isEmpty { return false }
        let ft = Set(tokens(field))
        let fn = norm(field)
        return qTokens.contains { ft.contains($0) || fn.contains($0) }
    }

    /// Hosts live-verified to return a RANDOM fallback list for a
    /// gibberish query with NO no-result marker (see trustSiteResults).
    static let randomFallbackHosts: Set<String> = ["sheeshfans.com", "thepornbang.com"]

    /// Initial per-host trust in [0,1]. Random-fallback hosts lowest;
    /// direct-mp4 sources highest. A starting table, meant to be tuned.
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

    /// How many distinct query terms hit anywhere (title, channel,
    /// tags, URL). A term hits as a whole token, at a token edge for
    /// concatenated names ("hijabigirl"), or via the feet/foot
    /// synonym. Multi-word ranking is coverage-first (2026-12-23
    /// phone review: "hijabi feet" page 1 was mostly neither term,
    /// because consensus/trust could outscore a both-term hit whose
    /// terms were split across fields).
    static func termCoverage(_ v: VideoItem, query: String) -> Int {
        let qTokens = Array(Set(tokens(query)))
        if qTokens.isEmpty { return 0 }
        var fieldTokens: [String] = []
        for f in [v.title, v.channel, v.tags, v.url] {
            fieldTokens += tokens(f)
        }
        let tokenSet = Set(fieldTokens)
        func hit(_ w: String) -> Bool {
            if tokenSet.contains(w) { return true }
            if w == "feet" && tokenSet.contains("foot") { return true }
            if w == "foot" && tokenSet.contains("feet") { return true }
            if w.count >= 4 {
                for t in tokenSet where t.hasPrefix(w) || t.hasSuffix(w) {
                    return true
                }
            }
            return false
        }
        return qTokens.filter(hit).count
    }

    /// The formula above for one item. [sourcesCount] = distinct hosts
    /// that returned this same video (title+duration) for this query.
    static func smartScore(_ v: VideoItem, query: String,
                           sourcesCount: Int = 1,
                           trust: Double? = nil) -> Int {
        let qTokens = tokens(query)
        if qTokens.isEmpty { return 1 }
        let qNorm = qTokens.joined()
        let channelMatch = fullMatch(v.channel, qTokens, qNorm)
        let urlTagsMatch = fullMatch(v.url, qTokens, qNorm)
            || fullMatch(v.tags, qTokens, qNorm)
        let titleMatch = fullMatch(v.title, qTokens, qNorm)
        let signal = channelMatch || urlTagsMatch || titleMatch
            || anySignal(v.title, qTokens) || anySignal(v.url, qTokens)
            || anySignal(v.channel, qTokens) || anySignal(v.tags, qTokens)
        // Name conflict: "Mia Steele" for query "Valerica Steele" —
        // same last name token, a different token right before it,
        // first name nowhere, no channel/url match to excuse it.
        var conflict = false
        if qTokens.count >= 2 && !channelMatch && !urlTagsMatch {
            let first = qTokens.first!, last = qTokens.last!
            let fields = [v.title, v.url, v.channel, v.tags]
            let firstSeen = fields.contains { anySignal($0, [first]) }
            if !firstSeen {
                for f in fields {
                    let ft = tokens(f)
                    if ft.count > 1 {
                        for i in 1..<ft.count where ft[i] == last && ft[i - 1] != first {
                            conflict = true
                        }
                    }
                }
            }
        }
        let consensus = sourcesCount <= 1
            ? 0 : min(30, max(0, 15 * (sourcesCount - 1)))
        let trustBonus = 10 * min(1.0, max(0.0, trust ?? sourceTrust(v.url)))
        // Multi-word coverage: every term present is worth more than
        // consensus+trust combined; each missing term is penalized.
        // Single-word queries are untouched (exact-name behavior was
        // already correct on the phone). Nothing is deleted either
        // way — coverage only orders.
        var coverageBonus = 0
        if qTokens.count >= 2 {
            let covered = termCoverage(v, query: query)
            let distinct = Set(qTokens).count
            coverageBonus = covered >= distinct
                ? 30 : -20 * (distinct - covered)
            if exactPhrase(v, query: query) { coverageBonus += 10 }
        }
        let total = Double((channelMatch ? 40 : 0) + (urlTagsMatch ? 30 : 0)
            + (titleMatch ? 20 : 0) + consensus + coverageBonus)
            + trustBonus
            - Double(conflict ? 35 : 0)
            - Double(signal ? 0 : 25)
        return Int(total.rounded())
    }

    /// 0 = confirmed (>=50), 1 = probable (20-49), 2 = tail (<20).
    static func tierOf(_ score: Int) -> Int {
        score >= 50 ? 0 : (score >= 20 ? 1 : 2)
    }

    /// Exact-phrase-in-title tiebreak inside a tier (ordering only).
    static func exactPhrase(_ v: VideoItem, query: String) -> Bool {
        let q = tokens(query)
        if q.count < 2 { return false }
        let t = tokens(v.title)
        if t.count < q.count { return false }
        for i in 0...(t.count - q.count) {
            if Array(t[i..<(i + q.count)]) == q { return true }
        }
        return false
    }

    /// Distinct-host count per video identity (normalized title +
    /// exact duration) — consensus input, post-dedupe.
    static func consensusCounts(_ items: [VideoItem]) -> [String: Int] {
        var hosts: [String: Set<String>] = [:]
        for v in items {
            if v.titleKey.isEmpty { continue }
            let host = hostOf(v.url).isEmpty ? v.url : hostOf(v.url)
            hosts["\(v.titleKey)|\(v.seconds)", default: []].insert(host)
        }
        return hosts.mapValues { $0.count }
    }

    /// Rescore [items] with consensus from the whole list, then order
    /// by tier, exact phrase, score, arrival. Nothing is removed.
    static func rankBatch(_ items: [VideoItem], query: String,
                          countsOverride: [String: Int]? = nil) -> [VideoItem] {
        if query.trimmingCharacters(in: .whitespaces).isEmpty { return items }
        let counts = countsOverride ?? consensusCounts(items)
        var scored: [(Int, VideoItem)] = items.enumerated().map { i, v in
            (i, v.withScore(smartScore(
                v, query: query,
                sourcesCount: counts["\(v.titleKey)|\(v.seconds)"] ?? 1)))
        }
        scored.sort { a, b in
            // Coverage first: a both-term hit always outranks a
            // one-term or zero-term item in the same batch, whatever
            // consensus/trust say. Then exact phrase, tier, score.
            let ca = termCoverage(a.1, query: query)
            let cb = termCoverage(b.1, query: query)
            if ca != cb { return ca > cb }
            let tier = tierOf(a.1.score) - tierOf(b.1.score)
            if tier != 0 { return tier < 0 }
            if a.1.score != b.1.score { return a.1.score > b.1.score }
            // Exact phrase only breaks score ties (its +10 is already
            // in the score; it must not override consensus).
            let ea = exactPhrase(a.1, query: query) ? 1 : 0
            let eb = exactPhrase(b.1, query: query) ? 1 : 0
            if ea != eb { return eb < ea }
            return a.0 < b.0
        }
        return scored.map { $0.1 }
    }

    /// Relevance for one card/item against [query]. With 2+ words
    /// EVERY word must hit (title + decoded URL, feet/foot synonym).
    static func relevant(title: String, url: String, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return true }
        let words = rxSplit(#"[^\p{L}\p{N}]+"#, q).filter { !$0.isEmpty }
        var decodedUrl = url.lowercased()
        if let d = percentDecode(decodedUrl) { decodedUrl = d }
        let hay = "\(title.lowercased()) \(decodedUrl)"
        if words.isEmpty {
            // Symbol-only query: require the literal text, never pass all.
            return hay.contains(q)
        }
        let toks = Set(rxSplit(#"[^\p{L}\p{N}]+"#, hay).filter { !$0.isEmpty })
        func wordHit(_ w: String) -> Bool {
            if toks.contains(w) { return true }
            // Brand/concatenated tokens: a >=4-char word at a token
            // edge counts, buried mid-token does not.
            if w.count >= 4 {
                for t in toks where t.hasPrefix(w) || t.hasSuffix(w) { return true }
            }
            return false
        }
        func hit(_ w: String) -> Bool {
            wordHit(w) || (w == "feet" && wordHit("foot"))
                || (w == "foot" && wordHit("feet"))
        }
        return words.allSatisfy(hit)
    }

    /// Page-overlap protection: drop items already seen on earlier
    /// pages of the same source/query.
    static func onlyNewPageItems(previouslySeen: [VideoItem],
                                 current: [VideoItem]) -> [VideoItem] {
        let urls = Set(previouslySeen.map { $0.key })
        let titles = Set(previouslySeen.map { "\($0.titleKey)|\($0.seconds)" })
        return current.filter { v in
            !urls.contains(v.key)
                && (v.titleKey.isEmpty
                    || !titles.contains("\(v.titleKey)|\(v.seconds)"))
        }
    }

    /// Smart search rule: trust the site's own search across ALL
    /// sources — title mismatch NEVER drops a card or a page. The
    /// ONLY exclusions: an explicit no-result page, an empty
    /// response, and the two evidenced random-fallback hosts.
    static func trustSiteResults(_ items: [VideoItem], query: String,
                                 noResultPage: Bool = false,
                                 pageUrl: String = "") -> [VideoItem] {
        if noResultPage { return [] }
        if items.isEmpty
            || query.trimmingCharacters(in: .whitespaces).isEmpty { return items }
        let host = hostOf(pageUrl)
        if randomFallbackHosts.contains(where: { host.hasSuffix($0) })
            && !items.contains(where: {
                relevant(title: $0.title, url: $0.url, query: query)
            }) {
            return []
        }
        return items
    }

    /// Cache seed, BEFORE first paint only: displayable items trusted
    /// and ordered by smart-score tier. Scores recomputed (disk items
    /// carry 0). After first paint nothing reorders.
    static func prepareSeed(_ items: [VideoItem], query: String) -> [VideoItem] {
        let displayable = items.filter(isDisplayableResult)
        let trusted = trustSiteResults(displayable, query: query)
        if trusted.isEmpty { return [] }
        return rankBatch(displayable, query: query)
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

    /// Channel/performer + tag names from the card around [a]: links
    /// to model/channel/pornstar/user and tag/category pages inside
    /// the smallest bounded ancestor.
    private static func cardSignals(_ a: HTMLElement) -> (String, String) {
        var el = a.parent
        for _ in 0..<4 {
            guard let e = el else { break }
            let text = rxReplace(#"\s+"#, e.textCapped(701), " ")
            if text.count <= 700 && e.descendants("img").count <= 2 {
                var channel: [String] = []
                var tags: [String] = []
                for link in e.descendants("a") {
                    guard let href0 = link.attrs["href"] else { continue }
                    let href = href0.lowercased()
                    let label = rxReplace(#"\s+"#,
                        link.text.trimmingCharacters(in: .whitespaces), " ")
                    let slug = href.split(separator: "/")
                        .filter { !$0.isEmpty }.last.map(String.init) ?? ""
                    let value = label.count >= 2 ? label : slug
                    if value.isEmpty { continue }
                    if href.contains("/model") || href.contains("/channel")
                        || href.contains("/pornstar")
                        || href.contains("/performer")
                        || href.contains("/user/")
                        || href.contains("/profile") {
                        channel.append(value)
                    } else if href.contains("/tag") || href.contains("/categor") {
                        tags.append(value)
                    }
                }
                if !channel.isEmpty || !tags.isEmpty {
                    return (channel.joined(separator: " "),
                            tags.joined(separator: " "))
                }
            }
            el = e.parent
        }
        return ("", "")
    }

    static func parse(body: String, pageUrl: String, query: String) -> [VideoItem] {
        // Explicit no-result marker = page excluded. Host-specific:
        // leak.xxx/3movs KVS phrase; hornyfap/shareanynudes heading.
        let low = body.lowercased()
        let host = hostOf(pageUrl)
        let noResult = noResultMarkers.contains(where: { low.contains($0) })
            || ((host.hasSuffix("leak.xxx") || host.hasSuffix("3movs.com"))
                && low.contains("there is no data in this list"))
            || ((host.hasSuffix("hornyfap.tv")
                 || host.hasSuffix("shareanynudes.com"))
                && low.contains("top videos today")
                && !low.contains("videos for:"))
        if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            return parseJson(body: body, pageUrl: pageUrl, query: query)
        }
        if pageUrl.contains("allpornstream.com") {
            return parseAllPornStream(body: body, pageUrl: pageUrl, query: query)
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
            item = item.withScore(smartScore(item, query: query))
            if seen.insert(item.key).inserted { out.append(item) }
            if out.count >= 40 { break }
        }
        return trustSiteResults(out, query: query, noResultPage: noResult,
                                pageUrl: pageUrl)
    }

    /// allpornstream: cards in the Next.js RSC payload as escaped
    /// JSON-LD VideoObject entries. Preview mp4s are never candidates.
    static func parseAllPornStream(body: String, pageUrl: String,
                                   query: String) -> [VideoItem] {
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
            item = item.withScore(smartScore(item, query: query))
            if seen.insert(item.key).inserted { out.append(item) }
            if out.count >= 40 { break }
        }
        return trustSiteResults(
            out, query: query,
            noResultPage: noResultMarkers.contains(
                where: { body.lowercased().contains($0) }),
            pageUrl: pageUrl)
    }

    static func parseJson(body: String, pageUrl: String,
                          query: String) -> [VideoItem] {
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
                for k in keys {
                    let val = v[k]
                    if let arr = val as? [Any], !arr.isEmpty {
                        return arr.map { stringify($0) }.joined(separator: " ")
                    }
                    let s = stringify(val).trimmingCharacters(in: .whitespaces)
                    if !s.isEmpty { return s }
                }
                return ""
            }
            var item = VideoItem(
                title: title, url: url, thumb: thumbUrl, seconds: seconds,
                referer: pageUrl,
                channel: field(["channel", "uploader", "performer", "model",
                                "models", "pornstars", "actors"]),
                tags: field(["tags", "categories", "keywords"]))
            item = item.withScore(smartScore(item, query: query))
            out.append(item)
        }
        return trustSiteResults(out, query: query, pageUrl: pageUrl)
    }
}

// MARK: - StableResults

/// Order-stable result merger. Once an item is displayed its
/// position NEVER changes: late sources append below existing items
/// only. Smart-score tier ordering happens only inside the first
/// batch, before first paint, and inside each later batch before it
/// is appended — page 1 stays exactly where the user left it.
final class StableResults {
    static let maxItems = 240
    let query: String
    private var _items: [VideoItem] = []
    private var keys = Set<String>()
    private var titles = Set<String>()
    private(set) var painted = false

    init(seed: [VideoItem] = [], query: String = "") {
        self.query = query
        for v in Self.dedupeBatch(seed) { _ = add(v) }
        painted = !_items.isEmpty
    }

    var items: [VideoItem] { _items }
    var isEmpty: Bool { _items.isEmpty }

    /// Download-friendliness of the copy's source (higher = better):
    /// direct signed mp4 first, mirror-embed/encrypted last.
    static func sourceRank(_ v: VideoItem) -> Int {
        let host = hostOf(v.url)
        if host.contains("allpornstream") || host.contains("feettube") {
            return 0 // mirror embeds / AES segments: most restricted
        }
        if host.contains("fullporner") || host.contains("thotchicks")
            || host.contains("hornyleak") || host.contains("leakporner")
            || host.contains("leakslove") {
            return 1 // token/short-TTL extraction
        }
        if host.contains("pornone") || host.contains("fpo.xxx")
            || host.contains("thepornbang") || host.contains("watchporn")
            || host.contains("ifuqyou") || host.contains("eporner")
            || host.contains("youjizz") {
            return 3 // direct mp4, fast unrestricted download
        }
        return 2
    }

    /// Cross-site dedupe within one not-yet-displayed batch: same
    /// normalized title AND exactly same duration, OR a 100% title
    /// match, is the same video — keep the best/fastest copy
    /// (sourceRank, then score, then arrival). The 100%-title key
    /// subsumes the title+duration rule, so one key implements both.
    static func dedupeBatch(_ batch: [VideoItem]) -> [VideoItem] {
        var best: [String: (Int, VideoItem)] = [:]
        var order: [String] = []
        for (i, v) in batch.enumerated() {
            if v.titleKey.isEmpty {
                order.append("#\(i)")
                best["#\(i)"] = (i, v)
                continue
            }
            let key = v.titleKey
            if let cur = best[key] {
                let a = cur.1
                let better = sourceRank(v) > sourceRank(a)
                    || (sourceRank(v) == sourceRank(a) && v.score > a.score)
                if better { best[key] = (cur.0, v) }
            } else {
                best[key] = (i, v)
                order.append(key)
            }
        }
        return order.compactMap { best[$0]?.1 }
    }

    private func add(_ v: VideoItem) -> Bool {
        if !isDisplayableResult(v) { return false }
        if keys.contains(v.key) { return false }
        // Same video from another source: position never changes, but
        // a strictly more playable copy swaps in place — a restricted
        // mirror copy must never shadow a direct copy arriving later.
        if !v.titleKey.isEmpty && titles.contains(v.titleKey) {
            if let i = _items.firstIndex(where: { $0.titleKey == v.titleKey }),
               Self.sourceRank(v) > Self.sourceRank(_items[i]) {
                keys.remove(_items[i].key)
                keys.insert(v.key)
                _items[i] = v
                return true
            }
            return false
        }
        if _items.count >= Self.maxItems { return false }
        keys.insert(v.key)
        if !v.titleKey.isEmpty { titles.insert(v.titleKey) }
        _items.append(v)
        return true
    }

    /// Returns true if anything new was appended.
    @discardableResult
    func addBatch(_ batch: [VideoItem]) -> Bool {
        if batch.isEmpty { return false }
        // Consensus counts distinct hosts per title+duration across
        // this batch AND what is already displayed, before dedupe.
        // Then dedupe, then tier order inside the batch only.
        let sorted: [VideoItem]
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            sorted = Self.dedupeBatch(batch).sorted { $0.score > $1.score }
        } else {
            let counts = SearchParser.consensusCounts(_items + batch)
            let rescored = batch.map { v in
                v.withScore(SearchParser.smartScore(
                    v, query: query,
                    sourcesCount: counts["\(v.titleKey)|\(v.seconds)"] ?? 1))
            }
            sorted = SearchParser.rankBatch(Self.dedupeBatch(rescored),
                                            query: query,
                                            countsOverride: counts)
        }
        var changed = false
        for v in sorted where add(v) { changed = true }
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
                    await gate.acquire()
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

/// Aggregated search.
/// - All 46 sources run concurrently (network gate caps sockets),
///   results stream in as each source finishes, throttled to a few
///   yields a second. No fresh-cache shortcut: every search queries
///   ALL sources; cache only paints instantly while they run.
/// - Memory LRU (10 queries) + disk (last 24, stale-while-revalidate).
/// - One generation counter per channel, so one screen's new query
///   never cancels the other screen's load.
/// - Numbered pagination: page N queries each source's verified
///   page template; page 1 items are preserved by the UI holding its
///   own StableResults per page and by per-source cumulative
///   onlyNewPageItems overlap protection here. (+10/-10 is player
///   seek, not search; it lives in the player, not this engine.)
final class SearchEngine: @unchecked Sendable {
    static let shared = SearchEngine()
    static let ttl: TimeInterval = 15 * 60
    private static let memEntries = 10

    let sources: [SourceDef] = buildSources()

    private struct Entry {
        let items: [VideoItem]
        let at: Date
    }
    private let lock = NSLock()
    private var mem: [String: Entry] = [:]
    private var memOrder: [String] = []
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
        sourcePageCumulative[key] = cumulative
        while cumulativeOrder.count > 450 {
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

    private func fetch(_ s: SourceDef, query: String, channel: String,
                       gen: Int, page: Int) async -> [VideoItem] {
        for url in s.pageUrlsFor(query, page) {
            if isStale(channel, gen) { return [] }
            let r = await Net.get(
                url, referer: url, timeout: s.primary ? 8 : 5,
                cancelled: { [weak self] in self?.isStale(channel, gen) ?? true },
                desktopUa: s.desktopUa)
            guard let r, !isStale(channel, gen) else { continue }
            // Parse detached (Dart isolate).
            let items0 = await Task.detached(priority: .userInitiated) {
                SearchParser.parse(body: r.body, pageUrl: url, query: query)
            }.value
            var items = items0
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
                    rememberSourcePage(pageKey, previous + novel)
                    return novel
                }
                rememberSourcePage(pageKey, items)
                return items
            }
            if s.primary { break }
        }
        return []
    }

    /// [onHasNext] receives per-source pagination truth once every
    /// source answered: true only if at least one source that HAS a
    /// verified page template returned results on this page.
    func stream(query: String, channel: String = "search", page: Int = 1,
                onHasNext: ((Bool) -> Void)? = nil) -> AsyncStream<[VideoItem]> {
        let engine = self
        return AsyncStream { continuation in
            let task = Task {
                await engine.run(query: query, channel: channel, page: page,
                          onHasNext: onHasNext) { continuation.yield($0) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(query: String, channel: String, page: Int,
                     onHasNext: ((Bool) -> Void)?,
                     yield: @escaping ([VideoItem]) -> Void) async {
        lock.lock()
        let gen = (gens[channel] ?? 0) + 1
        gens[channel] = gen
        lock.unlock()
        let key = "\(query.trimmingCharacters(in: .whitespaces).lowercased())#\(page)"

        // 1) Memory, then disk. Cache paints instantly; network always runs.
        var shown = false
        lock.lock()
        var cached = mem[key]
        if cached != nil {
            memOrder.removeAll { $0 == key }
            memOrder.append(key) // mark recently used
        }
        lock.unlock()
        if cached == nil {
            if let d = await DiskCache.read(key: key) {
                if isStale(channel, gen) { return }
                cached = Entry(items: d.items, at: d.at)
                remember(key, d.items)
                lock.lock()
                mem[key] = cached
                lock.unlock()
            }
        }
        // Never yield raw cache: prepareSeed filters + tiers it first.
        var seed: [VideoItem] = []
        if let cached {
            seed = SearchParser.prepareSeed(cached.items, query: query)
            if seed.contains(where: ApsMirrorFilter.isAps) {
                seed = await ApsMirrorFilter.filter(seed)
                if isStale(channel, gen) { return }
            }
            if !seed.isEmpty {
                yield(seed)
                shown = true
            }
        }

        // 2) Network: every source at once, gate-limited, progressive.
        // Displayed order frozen from first paint; late arrivals append.
        let stable = StableResults(seed: seed, query: query)
        var pending: [VideoItem] = []
        var anySourceHasNext = false
        let start = Date()
        var lastYieldMs = -1000
        await withTaskGroup(of: (SourceDef, [VideoItem]).self) { group in
            for s in sources {
                group.addTask { [self] in
                    (s, await fetch(s, query: query, channel: channel,
                                    gen: gen, page: page))
                }
            }
            for await (source, list) in group {
                if isStale(channel, gen) { continue }
                if source.pageTemplate != nil && !list.isEmpty {
                    anySourceHasNext = true
                }
                pending += list
                let nowMs = Int(Date().timeIntervalSince(start) * 1000)
                if !pending.isEmpty && nowMs - lastYieldMs >= 300 {
                    lastYieldMs = nowMs
                    let batch = pending
                    pending = []
                    if stable.addBatch(batch) {
                        shown = true
                        yield(stable.items)
                    }
                }
                // No early exit: every site was truly searched;
                // StableResults caps display at 240.
            }
        }
        if isStale(channel, gen) { return }
        onHasNext?(anySourceHasNext)
        stable.addBatch(pending)
        let fin = stable.items
        if !fin.isEmpty {
            remember(key, fin)
            Task { await DiskCache.write(key: key, items: fin) }
            yield(fin)
        } else if !shown {
            yield([])
        }
    }

    func clearCache() async {
        lock.lock()
        mem = [:]
        memOrder = []
        lock.unlock()
        await DiskCache.clear()
    }
}

/// Dart class name.
typealias Search = SearchEngine
