import Foundation

// Internal sources only. NEVER display these in the UI.
// Port of sources.dart: 46 verified sources (19 primary, 3 page-1-only:
// pimpbunny.com, ultrathots.com, hornyleak.tv), each with its verified
// page-N template where one exists. No guessing.

enum SearchFallbackRule: Hashable, Sendable {
    case none
    /// The host may return a trending/random list instead of search results.
    /// The response is retained only when at least one card matches every
    /// query term across title/channel/URL/tags; ordinary card filtering
    /// still runs for every host.
    case randomUnlessQueryMatch
    /// A body phrase proves that the response is an empty-result page.
    case bodyContains(String)
    /// A body phrase identifies a generic homepage unless another phrase
    /// confirms that an actual query result page was returned.
    case bodyContainsUnless(String, unless: String)
}

struct SourceDef: Hashable, Sendable {
    let host: String
    let templates: [String]
    /// Verified page-N template ({page}); nil = page 1 only.
    let pageTemplate: String?
    let primary: Bool
    /// Some sites serve a reduced card set to mobile UA.
    let desktopUa: Bool
    let fallbackRule: SearchFallbackRule

    init(_ host: String, _ templates: [String], primary: Bool = false,
         pageTemplate: String? = nil, desktopUa: Bool = false,
         fallbackRule: SearchFallbackRule = .none) {
        self.host = host
        self.templates = templates
        self.primary = primary
        self.pageTemplate = pageTemplate
        self.desktopUa = desktopUa
        self.fallbackRule = fallbackRule
    }

    private func fill(_ t: String, _ q: String, page: Int? = nil) -> String {
        let enc = dartEncodeQueryComponent(q)
        var slug = q.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        slug = slug.replacingOccurrences(of: "[^a-z0-9]+", with: "-",
                                         options: .regularExpression)
        slug = slug.replacingOccurrences(of: "^-+|-+$", with: "",
                                         options: .regularExpression)
        // Non-Latin query: an empty slug would turn /search/{slug}/ into
        // the site's generic listing page (random videos). Send the
        // encoded query instead so the site actually searches for it.
        if slug.isEmpty && !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            slug = dartEncodeComponent(
                q.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        let plus = enc
        // Resolve template control tokens before inserting encoded query text.
        // A literal "{page}" in the user's query must remain query data.
        var out = t
        if let page { out = out.replacingOccurrences(of: "{page}", with: "\(page)") }
        out = out.replacingOccurrences(of: "{q}", with: enc)
            .replacingOccurrences(of: "{slug}", with: slug)
            .replacingOccurrences(of: "{plus}", with: plus)
        return out
    }

    func urlsFor(_ q: String) -> [String] { templates.map { fill($0, q) } }

    func pageUrlsFor(_ q: String, _ page: Int) -> [String] {
        if page <= 1 { return urlsFor(q) }
        guard let t = pageTemplate else { return [] }
        return [fill(t, q, page: page)]
    }
}

/// Dart Uri.encodeQueryComponent: space -> '+', unreserved
/// A-Za-z0-9 and -_.!~*'() pass through, everything else %XX (UTF-8).
func dartEncodeQueryComponent(_ s: String) -> String { dartEncode(s, spacePlus: true) }

/// Dart Uri.encodeComponent: space -> %20, same unreserved set.
func dartEncodeComponent(_ s: String) -> String { dartEncode(s, spacePlus: false) }

private func dartEncode(_ s: String, spacePlus: Bool) -> String {
    var out = ""
    for b in s.utf8 {
        let c = Character(UnicodeScalar(b))
        if b < 128 && (c.isLetter || c.isNumber) || "-_.!~*'()".contains(c) {
            out.append(c)
        } else if b == 0x20 && spacePlus {
            out.append("+")
        } else {
            out += String(format: "%%%02X", b)
        }
    }
    return out
}

let kSources: [SourceDef] = [
    SourceDef("enwww.ifuqyou.com", ["https://enmob.ifuqyou.com/search/{slug}/"], primary: true, pageTemplate: "https://enmob.ifuqyou.com/search/{slug}/?mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("watchporn.to", ["https://watchporn.to/search/{slug}"], primary: true, pageTemplate: "https://watchporn.to/search/{slug}?mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}"),
    SourceDef("www.porngo.com", ["https://www.porngo.com/search/{slug}/"], primary: true, pageTemplate: "https://www.porngo.com/search/{slug}/{page}/"),
    SourceDef("www.porntrex.com", ["https://www.porntrex.com/search/{slug}/"], primary: true, pageTemplate: "https://www.porntrex.com/search/{slug}/{page}/"),
    SourceDef("www.redtube.com", ["https://www.redtube.com/?search={plus}"], primary: true, pageTemplate: "https://www.redtube.com/?search={plus}&page={page}"),
    SourceDef("www.tnaflix.com", ["https://www.tnaflix.com/search.php?what={plus}"], primary: true, pageTemplate: "https://www.tnaflix.com/search?what={plus}&page={page}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("www.whoreshub.com", ["https://www.whoreshub.com/search/{slug}/"], primary: true, pageTemplate: "https://www.whoreshub.com/search/{slug}/?mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}"),
    SourceDef("www.xnxx.com", ["https://www.xnxx.com/search/{slug}"], primary: true, pageTemplate: "https://www.xnxx.com/search/{slug}/{page}"),
    SourceDef("www.youporn.com", ["https://www.youporn.com/search/?query={plus}"], primary: true, pageTemplate: "https://www.youporn.com/search/?query={plus}&page={page}"),
    SourceDef("x-fetish.tube", ["https://x-fetish.tube/search/{slug}/"], primary: true, pageTemplate: "https://x-fetish.tube/search/{slug}/{page}/"),
    SourceDef("findhername.net", ["https://findhername.net/search/?q={q}"], pageTemplate: "https://findhername.net/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}"),
    SourceDef("gotanynudes.com", ["https://gotanynudes.com/?s={q}"], pageTemplate: "https://gotanynudes.com/page/{page}/?s={q}"),
    SourceDef("hornyfans.to", ["https://hornyfans.to/search/?q={q}"], pageTemplate: "https://hornyfans.to/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("hornyfap.tv", ["https://hornyfap.tv/search/?q={q}"], pageTemplate: "https://hornyfap.tv/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .bodyContainsUnless("top videos today", unless: "videos for:")),
    SourceDef("leak.xxx", ["https://leak.xxx/search/?q={q}"], pageTemplate: "https://leak.xxx/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .bodyContains("there is no data in this list")),
    SourceDef("pimpbunny.com", ["https://pimpbunny.com/search/{slug}/"]),
    SourceDef("porn4fans.com", ["https://www.porn4fans.com/search/?q={q}"], pageTemplate: "https://www.porn4fans.com/search/?q={q}&mode=async&function=get_block&block_id=custom_list_videos_videos_list_search_result&from_videos={page}"),
    SourceDef("porndd.com", ["https://porndd.com/search/?q={q}"], pageTemplate: "https://porndd.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}"),
    SourceDef("porntn.com", ["https://porntn.com/video/?q={q}"], pageTemplate: "https://porntn.com/video/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}"),
    SourceDef("shareanynudes.com", ["https://shareanynudes.com/search/?q={q}"], pageTemplate: "https://shareanynudes.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .bodyContainsUnless("top videos today", unless: "videos for:")),
    SourceDef("sheeshfans.com", ["https://sheeshfans.com/search/?q={q}"], pageTemplate: "https://sheeshfans.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("thotflix.com", ["https://thotflix.com/?s={q}"], pageTemplate: "https://thotflix.com/page/{page}/?s={q}"),
    SourceDef("thothd.com", ["https://thothd.com/search/?q={q}"], pageTemplate: "https://thothd.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("thotslife.com", ["https://thotslife.com/?s={q}"], pageTemplate: "https://thotslife.com/page/{page}/?s={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("tsthots.com", ["https://tsthots.com/search/?q={q}"], pageTemplate: "https://tsthots.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("ultrathots.com", ["https://ultrathots.com/search/?q={q}"], fallbackRule: .randomUnlessQueryMatch),
    SourceDef("viralxxxporn.com", ["https://viralxxxporn.com/search/?q={q}"], pageTemplate: "https://viralxxxporn.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}"),
    SourceDef("www.3movs.com", ["https://www.3movs.com/search_videos/?q={q}"], pageTemplate: "https://www.3movs.com/search_videos/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .bodyContains("there is no data in this list")),
    SourceDef("www.tube8.com", ["https://www.tube8.com/searches.html?q={q}"], pageTemplate: "https://www.tube8.com/searches.html/?q={q}&page={page}"),
    SourceDef("x-tg.tube", ["https://x-tg.tube/search/{slug}/"], pageTemplate: "https://x-tg.tube/search/{slug}/{page}/", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("xxbrits.com", ["https://www.xxbrits.com/search/?q={q}"], pageTemplate: "https://www.xxbrits.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("xxthots.com", ["https://xxthots.com/search/?q={q}"], pageTemplate: "https://xxthots.com/search/?q={q}&mode=async&function=get_block&block_id=list_videos_videos_list_search_result&from_videos={page}&q={q}", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("www.eporner.com", ["https://www.eporner.com/api/v2/video/search/?query={q}&per_page=30&thumbsize=big&order=top-weekly&gay=0&lq=0&format=json"], primary: true, pageTemplate: "https://www.eporner.com/api/v2/video/search/?query={q}&per_page=30&page={page}&thumbsize=big&order=top-weekly&gay=0&lq=0&format=json"),
    SourceDef("fullporner.com", ["https://fullporner.com/search?q={q}"], primary: true, pageTemplate: "https://fullporner.com/search?q={q}&p={page}"),
    SourceDef("www.youjizz.com", ["https://www.youjizz.com/search/{slug}-1.html"], primary: true, pageTemplate: "https://www.youjizz.com/search/{slug}-{page}.html"),
    SourceDef("thotchicks.com", ["https://thotchicks.com/?s={q}"], pageTemplate: "https://thotchicks.com/search/{slug}/page/{page}/"),
    SourceDef("hornyleak.tv", ["https://www.hornyleak.tv/search/?q={q}"]),
    SourceDef("influencersgonewild.com", ["https://influencersgonewild.com/?s={q}"], pageTemplate: "https://influencersgonewild.com/page/{page}/?s={q}"),
    SourceDef("leakporner.com", ["https://tv.leakporner.com/?s={q}"], pageTemplate: "https://tv.leakporner.com/page/{page}/?s={q}"),
    SourceDef("leakslove.com", ["https://leakslove.com/?s={q}"], pageTemplate: "https://leakslove.com/page/{page}/?s={q}"),
    SourceDef("pornone.com", ["https://pornone.com/search?q={q}"], primary: true, pageTemplate: "https://pornone.com/search/{page}?q={q}", desktopUa: true, fallbackRule: .randomUnlessQueryMatch),
    SourceDef("www.fpo.xxx", ["https://www.fpo.xxx/search/{slug}/"], primary: true, pageTemplate: "https://www.fpo.xxx/search/{slug}/?from_videos={page}"),
    SourceDef("www.thepornbang.com", ["https://www.thepornbang.com/search/{slug}/"], primary: true, pageTemplate: "https://www.thepornbang.com/search/{slug}/{page}/", fallbackRule: .randomUnlessQueryMatch),
    SourceDef("allpornstream.com", ["https://allpornstream.com/posts?search={q}"], primary: true, pageTemplate: "https://allpornstream.com/posts?search={q}&page={page}"),
    SourceDef("feettube.net", ["https://feettube.net/tag/{slug}/"], primary: true, pageTemplate: "https://feettube.net/tag/{slug}/page/{page}/"),
    SourceDef("x-x-x.tube", ["https://x-x-x.tube/search/{slug}/"], primary: true, pageTemplate: "https://x-x-x.tube/search/{slug}/{page}/"),
]

func buildSources() -> [SourceDef] { kSources }

let kCategories: [String] = [
    "Feet",
    "Footjob",
    "Femdom",
    "Slave",
    "Spit",
    "MILF",
]
