// Standalone logic harness for the NOIR Swift engine (Foundation
// only; NOT part of the app target). Ports the portable Dart tests
// (smart_score_test, pagination_test, sources_test,
// search_parser_test) plus HTML entity / attribute-parsing cases.
//
// Build + run on Linux, from ~/workspace/noir-swift:
//   ~/workspace/.swift-tmp/swift-6.0.3-RELEASE-ubuntu24.04/usr/bin/swiftc \
//     -O -o /tmp/noir_logic_harness \
//     NOIR/Models.swift NOIR/Sources.swift NOIR/Net.swift \
//     NOIR/Search.swift scripts/logic_harness.swift \
//     && /tmp/noir_logic_harness
//
// Cache.swift is excluded (UIKit); the DiskCache stub below stands
// in for it — SearchEngine only touches read/write/clear.

import Foundation
#if canImport(Glibc)
import Glibc
#endif

enum DiskCache {
    static func read(key: String) async -> (items: [VideoItem], at: Date)? { nil }
    static func write(key: String, items: [VideoItem]) async {}
    static func clear() async {}
}

var passed = 0
var failed = 0
func check(_ name: String, _ cond: Bool) {
    if cond { passed += 1 } else { failed += 1; print("FAIL \(name)") }
}
func eq<T: Equatable>(_ name: String, _ got: T, _ want: T) {
    if got == want { passed += 1 }
    else { failed += 1; print("FAIL \(name): got \(got), want \(want)") }
}

func v(_ title: String, url: String = "https://example.com/video/x",
       channel: String = "", tags: String = "",
       seconds: Int = 600) -> VideoItem {
    VideoItem(title: title, url: url, thumb: "https://example.com/t.jpg",
              seconds: seconds, channel: channel, tags: tags)
}

@main
struct LogicHarness {
static func main() {

// MARK: - Smart score (smart_score_test.dart)

eq("score channel only 47",
   SearchParser.smartScore(v("Sensual practice", channel: "mewslut"),
                           query: "mewslut"), 47)
eq("tier 47", SearchParser.tierOf(47), 1)
eq("score channel+url 77",
   SearchParser.smartScore(
       v("Sensual practice", url: "https://example.com/mewslut/video",
         channel: "mewslut"), query: "mewslut"), 77)
eq("tier 77", SearchParser.tierOf(77), 0)
eq("score intruder -48 (one term, missing penalized)",
   SearchParser.smartScore(v("Mia Steele special"),
                           query: "valerica steele"), -48)
eq("score real 67 (all terms + exact phrase)",
   SearchParser.smartScore(v("Valerica Steele special"),
                           query: "valerica steele"), 67)
let ranked = SearchParser.rankBatch(
    [v("Mia Steele special"), v("Valerica Steele special")],
    query: "valerica steele")
eq("rank order", ranked.map { $0.title },
   ["Valerica Steele special", "Mia Steele special"])
eq("rank keeps intruder", ranked.count, 2)
eq("conflict excused by channel 77 (all terms via channel)",
   SearchParser.smartScore(v("Mia Steele special", channel: "Valerica Steele"),
                           query: "valerica steele"), 77)
eq("no signal -18",
   SearchParser.smartScore(v("Reagan Foxx makes a deal"), query: "mewslut"),
   -18)
eq("tier -18", SearchParser.tierOf(-18), 2)
eq("norm mew_slut vs 'mew slut' 67 (both terms in url)",
   SearchParser.smartScore(
       v("Virtual classes", url: "https://example.com/mew_slut/classes"),
       query: "mew slut"), 67)
eq("norm mew_slut vs mewslut 37",
   SearchParser.smartScore(
       v("Virtual classes", url: "https://example.com/mew_slut/classes"),
       query: "mewslut"), 37)
eq("consensus 2 hosts 82",
   SearchParser.smartScore(v("Valerica Steele special"),
                           query: "valerica steele", sourcesCount: 2), 82)
eq("consensus capped 97",
   SearchParser.smartScore(v("Valerica Steele special"),
                           query: "valerica steele", sourcesCount: 9), 97)
eq("trust clamped high 70",
   SearchParser.smartScore(v("Valerica Steele special"),
                           query: "valerica steele", trust: 5), 70)
eq("trust clamped low 60",
   SearchParser.smartScore(v("Valerica Steele special"),
                           query: "valerica steele", trust: -2), 60)

let stable = StableResults(seed: [], query: "valerica steele")
stable.addBatch([
    v("Random intruder title", url: "https://a.example.com/1"),
    v("Valerica Steele one", url: "https://a.example.com/2"),
])
eq("addBatch tiers inside batch", stable.items.map { $0.title },
   ["Valerica Steele one", "Random intruder title"])
stable.addBatch([
    v("Late real hit", url: "https://b.example.com/valerica-steele",
      channel: "Valerica Steele"),
])
eq("late batch appends below", stable.items.map { $0.title },
   ["Valerica Steele one", "Random intruder title", "Late real hit"])

let consensus = StableResults(seed: [], query: "valerica steele")
consensus.addBatch([
    v("Shared scene", url: "https://a.example.com/valerica-steele-x"),
    v("Shared scene", url: "https://b.example.com/valerica-steele-x"),
    v("Solo title hit Valerica Steele", url: "https://a.example.com/3"),
])
eq("consensus dedupes to 2", consensus.items.count, 2)
eq("consensus shared first", consensus.items.first?.title, "Shared scene")
eq("consensus shared score 82", consensus.items.first?.score, 82)

// Multi-word coverage (2026-12-23 phone review): both-term items
// outrank one-term and zero-term items regardless of consensus.
let coverage = SearchParser.rankBatch([
    v("Generic popular scene", url: "https://a.example.com/g1"),
    v("Generic popular scene", url: "https://b.example.com/g2"),
    v("Generic popular scene", url: "https://c.example.com/g3"),
    v("Hijabi only here", url: "https://a.example.com/h1"),
    v("Feet only here", url: "https://a.example.com/f1"),
    v("Split terms scene", url: "https://a.example.com/hijabi-x",
      tags: "feet"),
    v("Hijabi feet worship", url: "https://a.example.com/hf1"),
], query: "hijabi feet")
eq("coverage both-term first (exact phrase)",
   coverage.first?.title, "Hijabi feet worship")
eq("coverage split-field both-term second",
   coverage.dropFirst().first?.title, "Split terms scene")
eq("coverage one-term below both-term",
   Set(coverage.dropFirst(2).prefix(2).map { $0.title }),
   Set(["Hijabi only here", "Feet only here"]))
eq("coverage zero-term last despite consensus",
   coverage.last?.title, "Generic popular scene")
eq("coverage keeps everything", coverage.count, 7)
eq("termCoverage feet/foot synonym",
   SearchParser.termCoverage(v("Hijabi foot worship"),
                             query: "hijabi feet"), 2)
// Single-word exact name must not regress.
let singleName = SearchParser.rankBatch([
    v("Generic popular scene", url: "https://a.example.com/g1"),
    v("Generic popular scene", url: "https://b.example.com/g2"),
    v("Melkoneko special", url: "https://a.example.com/m1"),
], query: "melkoneko")
eq("single-word exact name first", singleName.first?.title,
   "Melkoneko special")

// MARK: - Duration parsing

eq("duration 12:46", parseDuration("12:46"), 766)
eq("duration 1:02:03", parseDuration("1:02:03"), 3723)
eq("duration 25 min", parseDuration("25 min"), 1500)
eq("duration bare minutes", parseDuration("25"), 1500)
eq("duration 12.5 min", parseDuration("12.5 minutes"), 750)
eq("duration 1h 30m", parseDuration("1h 30m"), 5400)
eq("duration garbage", parseDuration("soon"), 0)
eq("duration empty", parseDuration(""), 0)
eq("duration in text", parseDuration("HD 08:20 views"), 500)

// MARK: - Sources (sources_test.dart + pagination_test.dart)

eq("46 sources", kSources.count, 46)
eq("43 page templates", kSources.filter { $0.pageTemplate != nil }.count, 43)
for s in kSources {
    eq("page1 urls \(s.host)", s.pageUrlsFor("feet", 1), s.urlsFor("feet"))
    let p2 = s.pageUrlsFor("feet", 2)
    if s.pageTemplate == nil {
        check("page2 empty \(s.host)", p2.isEmpty)
    } else {
        check("page2 has 2 \(s.host)",
              p2.count == 1 && p2[0].contains("2") && !p2[0].contains("{page}"))
    }
}
let byHost = Dictionary(uniqueKeysWithValues: kSources.map { ($0.host, $0) })
for h in ["www.eporner.com", "fullporner.com", "thotchicks.com",
          "www.youjizz.com", "hornyleak.tv", "influencersgonewild.com",
          "leakporner.com", "leakslove.com", "pornone.com", "www.fpo.xxx",
          "www.thepornbang.com", "allpornstream.com", "feettube.net"] {
    check("source present \(h)", byHost[h] != nil)
}
for h in ["www.pornhub.com", "x-video.com", "www.xvideos.com",
          "xx-videos.com", "thothub.to"] {
    check("source absent \(h)", byHost[h] == nil)
}
check("pornone desktopUa", byHost["pornone.com"]?.desktopUa == true)
eq("pornone page2", byHost["pornone.com"]?.pageUrlsFor("feet", 2).first,
   "https://pornone.com/search/2?q=feet")
eq("feettube url", byHost["feettube.net"]?.urlsFor("footjob").first,
   "https://feettube.net/tag/footjob/")
eq("igw url", byHost["influencersgonewild.com"]?.urlsFor("test").first,
   "https://influencersgonewild.com/?s=test")
eq("leakporner url", byHost["leakporner.com"]?.urlsFor("test").first,
   "https://tv.leakporner.com/?s=test")
check("findhername from_videos",
      byHost["findhername.net"]?.pageUrlsFor("feet", 3).first?
          .contains("from_videos=3") == true)
eq("porngo page3", byHost["www.porngo.com"]?.pageUrlsFor("feet", 3).first,
   "https://www.porngo.com/search/feet/3/")
eq("youjizz page3", byHost["www.youjizz.com"]?.pageUrlsFor("feet", 3).first,
   "https://www.youjizz.com/search/feet-3.html")
eq("x-tg page2", byHost["x-tg.tube"]?.pageUrlsFor("feet", 2).first,
   "https://x-tg.tube/search/feet/2/")
eq("x-x-x page2", byHost["x-x-x.tube"]?.pageUrlsFor("feet", 2).first,
   "https://x-x-x.tube/search/feet/2/")

// MARK: - Dedupe + pagination onlyNew

let deduped = StableResults.dedupeBatch([
    v("Same Title Here", url: "https://allpornstream.com/post/1"),
    v("Same Title Here", url: "https://pornone.com/video/1"),
    v("Other Title Here", url: "https://example.com/2"),
])
eq("dedupe count", deduped.count, 2)
eq("dedupe keeps direct copy", deduped.first?.url,
   "https://pornone.com/video/1")
eq("dedupe 100% title diff duration",
   StableResults.dedupeBatch([
       v("Same Title Here", url: "https://a.example.com/1", seconds: 600),
       v("Same Title Here", url: "https://b.example.com/2", seconds: 900),
   ]).count, 1)
eq("dedupe keeps empty-titleKey items",
   StableResults.dedupeBatch([
       v("!!!", url: "https://a.example.com/1"),
       v("???", url: "https://b.example.com/2"),
   ]).count, 2)

let prevPage = [v("Alpha Video One", url: "https://a.example.com/1"),
                v("Beta Video Two", url: "https://a.example.com/2")]
let novel = SearchParser.onlyNewPageItems(previouslySeen: prevPage, current: [
    v("Alpha Video One", url: "https://a.example.com/1"), // same URL
    v("Beta Video Two", url: "https://b.example.com/9"),  // title+duration
    v("Beta Video Two", url: "https://b.example.com/10", seconds: 900),
    v("Gamma Video Three", url: "https://b.example.com/11"),
])
eq("onlyNew keeps novel only", novel.map { $0.url },
   ["https://b.example.com/10", "https://b.example.com/11"])

// MARK: - JSON round-trip (Dart t/u/th/s/r/c/g keys)

let item = VideoItem(title: "Tïtle", url: "https://example.com/v/1",
                     thumb: "https://example.com/t.jpg", seconds: 754,
                     referer: "https://example.com/search", score: 99,
                     channel: "Chan", tags: "a b")
let encoded = try! JSONEncoder().encode(item)
let encodedObj = try! JSONSerialization.jsonObject(with: encoded)
    as! [String: Any]
eq("json keys", Set(encodedObj.keys), Set(["t", "u", "th", "s", "r", "c", "g"]))
let decoded = try! JSONDecoder().decode(VideoItem.self, from: encoded)
eq("json round-trip title", decoded.title, item.title)
eq("json round-trip seconds", decoded.seconds, 754)
eq("json round-trip channel", decoded.channel, "Chan")
eq("json score not persisted", decoded.score, 0)
let dartLong = try! JSONDecoder().decode(
    VideoItem.self,
    from: Data(#"{"title":"X","url":"https://e.com/1","thumb":"https://e.com/t.jpg","duration":"12:34"}"#.utf8))
eq("json long keys + duration fallback", dartLong.seconds, 754)
check("displayable", isDisplayableResult(item))
check("not displayable <30s",
      !isDisplayableResult(v("Short One", seconds: 20)))

// MARK: - HTML entities

eq("entity rsquo", decodeHTMLEntities("don&rsquo;t"), "don\u{2019}t")
eq("entity eacute", decodeHTMLEntities("caf&eacute;"), "café")
eq("entity amp", decodeHTMLEntities("fish &amp; chips"), "fish & chips")
eq("entity numeric dec", decodeHTMLEntities("&#8217;"), "\u{2019}")
eq("entity numeric hex", decodeHTMLEntities("&#x2019;"), "\u{2019}")
eq("entity numeric hex upper X", decodeHTMLEntities("&#X41;"), "A")
eq("entity no double decode", decodeHTMLEntities("&amp;lt;"), "&lt;")
eq("entity unknown literal", decodeHTMLEntities("&nosuch;"), "&nosuch;")
eq("entity bare amp", decodeHTMLEntities("AT&T"), "AT&T")
eq("entity nbsp", decodeHTMLEntities("a&nbsp;b"), "a b")
eq("entity copy/reg/trade",
   decodeHTMLEntities("&copy;&reg;&trade;"), "©®™")
eq("entity deg/middot", decodeHTMLEntities("90&deg; &middot; x"), "90° · x")
eq("entity laquo/raquo", decodeHTMLEntities("&laquo;x&raquo;"), "«x»")
eq("entity hellip/mdash/ndash",
   decodeHTMLEntities("a&hellip;b&mdash;c&ndash;d"), "a…b—c–d")
eq("entity ldquo/rdquo", decodeHTMLEntities("&ldquo;x&rdquo;"), "“x”")
eq("entity lt/gt/quot/apos",
   decodeHTMLEntities("&lt;a&gt; &quot;b&quot; &apos;c&apos;"),
   "<a> \"b\" 'c'")
eq("entity Agrave/szlig/yuml",
   decodeHTMLEntities("&Agrave;&szlig;&yuml;"), "Àßÿ")
eq("entity C1 remap &#150;", decodeHTMLEntities("a&#150;b"), "a–b")
eq("entity invalid &#0;", decodeHTMLEntities("&#0;"), "\u{FFFD}")
eq("entity no amp fast path", decodeHTMLEntities("plain"), "plain")

// MARK: - HTML parsing: '>' inside quoted attributes

let gtDoc = parseHTML("""
<div class="card">
  <a href="/video/abc" title="a > b &rsquo; caf&eacute;">
    <img src="https://cdn.example.com/abc.jpg" alt='x > y'>
    <span>12:34</span>
  </a>
  <a href="/video/def" title=don't>
    <img src="https://cdn.example.com/def.jpg">
    <span>08:20</span>
  </a>
</div>
""")
let anchors = gtDoc.descendants("a")
eq("gt-in-attr anchor count", anchors.count, 2)
eq("gt-in-attr href", anchors.first?.attrs["href"], "/video/abc")
eq("gt-in-attr title decoded", anchors.first?.attrs["title"],
   "a > b \u{2019} café")
eq("gt-in-single-quote alt",
   anchors.first?.descendants("img").first?.attrs["alt"], "x > y")
eq("apostrophe unquoted value", anchors.last?.attrs["title"], "don't")
eq("text after gt attr", anchors.first?.text.contains("12:34"), true)

let ltDoc = parseHTML("<p>1 < 2 and 3 > 2</p>")
check("literal < in text", ltDoc.text.contains("1 < 2 and 3 > 2"))

// MARK: - Search parser (search_parser_test.dart)

func card(_ title: String, _ slug: String) -> String {
    """
    <div class="card">
      <a href="/video/\(slug)" title="\(title)">
        <img src="https://cdn.example.com/\(slug).jpg" alt="\(title)">
        <span>12:34</span>
      </a>
    </div>
    """
}
func page(_ cards: [String], banner: String = "") -> String {
    "<html><body>\(banner)\(cards.joined())</body></html>"
}
// NOTE: Dart's fixture titles ("Popular video one", "Trending
// clip two", "Random upload three") all start with junk-title
// prefixes in BOTH Dart and Swift, so that fixture parses to 0 —
// renamed here to keep the test's intent (trust/fallback rules).
let random = [card("Alpha video one", "alpha-one"),
              card("Beta clip two", "beta-two"),
              card("Gamma upload three", "gamma-three")]

eq("gibberish generic host trusted",
   SearchParser.parse(body: page(random),
                      pageUrl: "https://example.com/search/xqzvkwjplm",
                      query: "xqzvkwjplm").count, 3)
for host in ["sheeshfans.com", "www.thepornbang.com"] {
    eq("gibberish fallback host \(host)",
       SearchParser.parse(body: page(random),
                          pageUrl: "https://\(host)/search/?q=zzxqwvkj",
                          query: "zzxqwvkj").count, 0)
}
eq("hornyfap top-videos fallback",
   SearchParser.parse(body: page(random, banner: "<h2>Top Videos Today</h2>"),
                      pageUrl: "https://hornyfap.tv/search/?q=zzxqwvkj",
                      query: "zzxqwvkj").count, 0)
eq("leak.xxx empty-list marker",
   SearchParser.parse(
       body: page(random, banner: "<p>There is no data in this list.</p>"),
       pageUrl: "https://leak.xxx/search/?q=zzxqwvkj",
       query: "zzxqwvkj").count, 0)
eq("arab mistress titles kept",
   SearchParser.parse(body: page([
       card("Mistress Sophia Sahara - Part 3", "mistress-sophia-3"),
       card("Mistress Sophia Sahara - Part 2", "mistress-sophia-2"),
       card("Young Goddess Club - Arabian Goddess", "ygc-arabian"),
       card("Young Goddess Club - Goddess Domination", "ygc-dom"),
       card("Mistress Cleopatra aka Mistresscleo", "mistress-cleo"),
   ]), pageUrl: "https://x-fetish.tube/search/arab-mistress/",
   query: "arab mistress").count, 5)
for banner in ["<p>No results for \u{201C}xqzvkwjplm\u{201D}</p>",
               "<p>No videos for \u{201C}xqzvkwjplm\u{201D} yet</p>",
               "<p>No video match with this search.</p>",
               "<p>Sorry, no results were found.</p>"] {
    eq("no-result banner \(banner.prefix(24))",
       SearchParser.parse(body: page(random, banner: banner),
                          pageUrl: "https://example.com/search/?q=xqzvkwjplm",
                          query: "xqzvkwjplm").count, 0)
}
eq("trust site results order",
   SearchParser.parse(body: page([
       card("Beautiful feet worship", "beautiful-feet-worship"),
       card("Foot massage session", "foot-massage-session"),
       card("Cooking pasta at home", "cooking-pasta"),
   ]), pageUrl: "https://example.com/search/feet", query: "feet")
       .map { $0.title },
   ["Beautiful feet worship", "Foot massage session", "Cooking pasta at home"])
eq("two-word query trusts site",
   SearchParser.parse(body: page([
       card("Diva with a luxurious body", "diva-luxurious-body"),
       card("Nisrin interview session", "nisrin-interview"),
       card("Nisrin meets the diva", "nisrin-meets-diva"),
       card("Diva Nisrin special", "diva-nisrin-special"),
   ]), pageUrl: "https://example.com/search/diva-nisrin",
   query: "diva nisrin").count, 4)
eq("entity title through parser",
   SearchParser.parse(
       body: page([card("Don&rsquo;t stop caf&eacute; &amp; go", "entity-one")]),
       pageUrl: "https://example.com/search/x", query: "x").first?.title,
   "Don\u{2019}t stop café & go")
eq("gt in title through parser",
   SearchParser.parse(
       body: page(["""
       <div class="card"><a href="/video/gt-one" title="Bigger > smaller title">
       <img src="https://cdn.example.com/gt-one.jpg"><span>10:00</span></a></div>
       """]),
       pageUrl: "https://example.com/search/x", query: "x").first?.title,
   "Bigger > smaller title")
check("relevant feet/foot synonym",
      SearchParser.relevant(title: "Foot worship",
                            url: "https://e.com/1", query: "feet worship"))
check("relevant rejects missing word",
      !SearchParser.relevant(title: "Foot massage",
                             url: "https://e.com/1", query: "feet worship"))

// Slug never empty for a non-Latin query.
let slugSource = SourceDef("x", ["https://x/search/{slug}/"])
let slugUrl = slugSource.urlsFor("حجتكهرىختتكحك").first ?? ""
check("non-latin slug not empty", slugUrl != "https://x/search//")
check("non-latin slug encoded", slugUrl.contains("%D8%AD"))
eq("latin slug", slugSource.urlsFor("feet worship").first,
   "https://x/search/feet-worship/")

// MARK: - Cookie jar scoping (Net)

clearCookiesForTest()
storeCookiesForTest("https://cdn.example.com/v/1", "sid=abc; Path=/")
eq("cookie same host", cookieHeaderFor("https://cdn.example.com/v/2"),
   "sid=abc")
check("host-only cookie not to parent",
      cookieHeaderFor("https://example.com/") == nil)
clearCookiesForTest()
storeCookiesForTest("https://cdn.example.com/", "sid=abc; Domain=example.com; Path=/")
eq("domain cookie to subdomain",
   cookieHeaderFor("https://www.example.com/"), "sid=abc")
clearCookiesForTest()
storeCookiesForTest("https://example.com/", "sid=abc; Secure; Path=/")
check("secure cookie not over http",
      cookieHeaderFor("http://example.com/") == nil)
eq("secure cookie over https",
   cookieHeaderFor("https://example.com/"), "sid=abc")
clearCookiesForTest()
storeCookiesForTest("https://example.com/", "sid=abc; Max-Age=0; Path=/")
check("expired cookie dropped", cookieHeaderFor("https://example.com/") == nil)
clearCookiesForTest()

// MARK: - Magic bytes / APS providers

check("image magic jpeg", hasImageMagic([0xFF, 0xD8, 0xFF, 0xE0]))
check("image magic gif", hasImageMagic(Array("GIF89a".utf8)))
check("video magic ftyp",
      hasVideoMagic([0, 0, 0, 24] + Array("ftypisom".utf8)))
check("video magic hls", hasVideoMagic(Array("#EXTM3U\n".utf8)))
check("aps playable provider",
      ApsMirrorFilter.playableBody(#"{"hosting_provider":"mixdrop"}"#))
check("aps doodstream only rejected",
      !ApsMirrorFilter.playableBody(#"{"hosting_provider":"doodstream"}"#))

print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)

}
}
