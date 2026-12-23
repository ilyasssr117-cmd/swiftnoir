// Standalone logic harness for the NOIR Swift engine (Foundation
// only; NOT part of the app target). Ports the portable Dart tests
// (smart_score_test, pagination_test, sources_test,
// search_parser_test) plus HTML entity / attribute-parsing cases.
//
// Build + run on Linux, from ~/workspace/noir-swift:
//   swiftc -Onone -o /tmp/noir_logic_harness \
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

final class GateTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private(set) var maximum = 0

    func enter() {
        lock.lock()
        active += 1
        maximum = max(maximum, active)
        lock.unlock()
    }

    func leave() {
        lock.lock()
        active -= 1
        lock.unlock()
    }
}

@main
struct LogicHarness {
static func main() async {

// MARK: - Runtime performance contracts

eq("search request concurrency is 24", kMaxConcurrentPageRequests, 24)
eq("thumbnail request concurrency is isolated", kMaxConcurrentImageRequests, 6)
eq("progressive first paint deadline", SearchEngine.firstPaintDeadline, 2.5)
eq("app page size", SearchEngine.appPageSize, 30)
eq("page one native expansions are capped", SearchEngine.pageOneExpansionRounds, 1)
eq("raw search pool has a hard ceiling", SearchEngine.maxRawPoolItems, 2_400)
eq("source page results are bounded before merge", SearchEngine.maxSourcePageItems, 80)

let testGate = AsyncGate(3)
let gateCounter = GateTestCounter()
var gateWorkers = 0
await withTaskGroup(of: Bool.self) { group in
    for _ in 0..<12 {
        group.addTask {
            guard await testGate.acquire() else { return false }
            gateCounter.enter()
            try? await Task.sleep(nanoseconds: 30_000_000)
            gateCounter.leave()
            testGate.release()
            return true
        }
    }
    for await acquired in group where acquired { gateWorkers += 1 }
}
eq("all queued gate workers complete", gateWorkers, 12)
eq("gate respects max concurrent requests", gateCounter.maximum, 3)

let cancellationGate = AsyncGate(1)
let heldPermit = await cancellationGate.acquire()
check("gate initial permit acquired", heldPermit)
let cancelledWaiter = Task { await cancellationGate.acquire() }
try? await Task.sleep(nanoseconds: 30_000_000)
cancelledWaiter.cancel()
let cancelledPermit = await cancelledWaiter.value
check("cancelled queued request leaves gate", !cancelledPermit)
let timedWaiter = Task { await cancellationGate.acquire(timeout: 0.03) }
let timedPermit = await timedWaiter.value
check("timed-out queued request leaves gate", !timedPermit)
cancellationGate.release()

// MARK: - Search relevance, exact-name ranking and global pool

let channelOnly = v("Generic interview", channel: "Valerica Steele")
let urlOnly = v("Generic interview", url: "https://example.com/performer/Valerica-Steele/scene")
let tagsOnly = v("Generic interview", tags: "Valerica Steele")
check("exact full name in channel is relevant",
      SearchParser.relevant(channelOnly, query: "Valerica Steele"))
check("exact full name in URL is relevant",
      SearchParser.relevant(urlOnly, query: "Valerica Steele"))
check("exact full name in tags is relevant",
      SearchParser.relevant(tagsOnly, query: "Valerica Steele"))
check("title generic but exact channel ranks as exact",
      SearchParser.exactFullName(channelOnly, query: "Valerica Steele"))

let splitFields = v("Valerica interview", tags: "Steele")
check("both terms split across title and tags are relevant",
      SearchParser.relevant(splitFields, query: "Valerica Steele"))
check("single-term partial is rejected",
      !SearchParser.relevant(v("Valerica interview"), query: "Valerica Steele"))
check("gibberish with no metadata signal is rejected",
      !SearchParser.relevant(v("Random upload"), query: "xqzvkwjplm"))
eq("no-signal score is sentinel", SearchParser.smartScore(
    v("Random upload"), query: "xqzvkwjplm"), -100)

let nameRanked = SearchParser.rankBatch([
    v("Popular scene Valerica", channel: "Steele"),
    v("Valerica Steele official scene"),
    v("Popular scene Steele", channel: "Valerica"),
    v("Mia Steele special"),
], query: "Valerica Steele")
eq("exact full name beats split generic hits",
   nameRanked.first?.title, "Valerica Steele official scene")
eq("surname-only intruder is removed", nameRanked.count, 3)

let metadataRanked = SearchParser.rankBatch([
    v("Generic interview", channel: "Valerica Steele"),
    v("Generic interview", url: "https://example.com/Valerica-Steele/video"),
    v("Generic interview", tags: "Valerica Steele"),
], query: "Valerica Steele")
eq("channel/url/tags all count as exact evidence",
   metadataRanked.count, 3)
check("all metadata candidates are exact-name class",
      metadataRanked.allSatisfy { SearchParser.exactFullName($0, query: "Valerica Steele") })

let lateGlobal = StableResults(seed: [], query: "Valerica Steele")
lateGlobal.addBatch([
    v("Valerica Steele first", url: "https://a.example.com/1"),
    v("Generic split Valerica", url: "https://a.example.com/2", channel: "Steele"),
])
lateGlobal.addBatch([
    v("Valerica Steele late exact", url: "https://b.example.com/3",
      channel: "Valerica Steele"),
])
eq("late exact result globally reranks to first",
   lateGlobal.items.first?.title, "Valerica Steele late exact")
eq("unrelated items never enter stable results", lateGlobal.items.count, 3)

// Multi-word coverage: all terms may be split across fields, but exact
// ordered full-name evidence always precedes split-field evidence.
let coverage = SearchParser.rankBatch([
    v("Generic popular scene", url: "https://a.example.com/g1"),
    v("Hijabi only here", url: "https://a.example.com/h1"),
    v("Feet only here", url: "https://a.example.com/f1"),
    v("Split terms scene", url: "https://a.example.com/scene", tags: "feet hijabi"),
    v("Hijabi feet worship", url: "https://a.example.com/hf1"),
], query: "hijabi feet")
eq("exact two-word phrase first", coverage.first?.title, "Hijabi feet worship")
eq("split-field both-term match second", coverage.dropFirst().first?.title,
   "Split terms scene")
eq("partial and zero-term candidates rejected", coverage.count, 2)
eq("termCoverage feet/foot synonym",
   SearchParser.termCoverage(v("Hijabi foot worship"), query: "hijabi feet"), 2)

let singleName = SearchParser.rankBatch([
    v("Generic popular scene", url: "https://a.example.com/g1"),
    v("Melkoneko special", url: "https://a.example.com/m1"),
], query: "melkoneko")
eq("single-word exact name first", singleName.first?.title, "Melkoneko special")
eq("single-word unrelated result excluded", singleName.count, 1)
eq("cached seed revalidates relevance",
   SearchParser.prepareSeed([
       v("Valerica Steele exact"), v("Random unrelated upload")
   ], query: "Valerica Steele").map { $0.title },
   ["Valerica Steele exact"])

// Stable source tie-breaking is independent of task completion order; a
// global pool is sliced only after ranking.
let globalPool = (0..<65).map { i in
    v("Valerica Steele video \(i)", url: "https://pool.example.com/video/\(i)")
}
let globallyRanked = SearchParser.rankBatch(globalPool, query: "Valerica Steele")
let appPage1 = SearchParser.pageSlice(globallyRanked, page: 1)
let appPage2 = SearchParser.pageSlice(globallyRanked, page: 2)
let appPage3 = SearchParser.pageSlice(globallyRanked, page: 3)
eq("app page 1 is 30", appPage1.count, 30)
eq("app page 2 is next 30 from same pool", appPage2.count, 30)
eq("app page 3 is remainder", appPage3.count, 5)
eq("page 2 starts at global rank 31", appPage2.first?.title,
   globallyRanked[30].title)
check("app pages do not overlap",
      Set((appPage1 + appPage2 + appPage3).map { $0.key }).count == 65)

// Late source-page results can improve the unseen tail, but may not reorder
// pages that have already been committed to the UI.
let committedPage1 = Array(globallyRanked.prefix(30))
let committedPage2 = Array(globallyRanked.prefix(60))
let expandedPool = SearchParser.rankBatch(globalPool + [
    v("Valerica Steele late exact", url: "https://late.example.com/late")
], query: "Valerica Steele")
let stableAfterLateFetch = SearchParser.preserveCommittedPrefix(
    expandedPool, prefix: committedPage2)
eq("late fetch preserves committed page 1",
   Array(stableAfterLateFetch.prefix(30)).map { $0.key },
   committedPage1.map { $0.key })
eq("late fetch preserves committed page 2",
   Array(stableAfterLateFetch.dropFirst(30).prefix(30)).map { $0.key },
   Array(committedPage2.dropFirst(30)).map { $0.key })
check("late exact match enters only unseen tail",
      stableAfterLateFetch.dropFirst(60).contains {
          $0.title == "Valerica Steele late exact"
      })
eq("page 3 excludes committed identities",
   Set(SearchParser.pageSlice(stableAfterLateFetch, page: 3).map { $0.key })
       .intersection(Set(committedPage2.map { $0.key })).count, 0)

// Consensus remains a tie-breaker after exact relevance, and duplicate
// copies are counted before identity-based deduplication.
let consensusInput = [
    v("Shared scene", url: "https://a.example.com/Valerica-Steele/video"),
    v("Shared scene", url: "https://b.example.com/Valerica-Steele/video"),
    v("Solo title hit Valerica Steele", url: "https://a.example.com/3"),
]
let consensusCounts = SearchParser.consensusCounts(consensusInput)
let consensusRanked = SearchParser.rankBatch(
    StableResults.dedupeBatch(consensusInput, query: "Valerica Steele"),
    query: "Valerica Steele", countsOverride: consensusCounts)
check("consensus boosts matching item without overriding exactness",
      consensusRanked.allSatisfy { SearchParser.relevant($0, query: "Valerica Steele") })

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
eq("same title with different duration remains distinct",
   StableResults.dedupeBatch([
       v("Same Title Here", url: "https://a.example.com/1", seconds: 600),
       v("Same Title Here", url: "https://b.example.com/2", seconds: 900),
   ]).count, 2)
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

// MARK: - Search parser and fallback/relevance gates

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
let random = [card("Alpha video one", "alpha-one"),
              card("Beta clip two", "beta-two"),
              card("Gamma upload three", "gamma-three")]

eq("gibberish generic host returns zero",
   SearchParser.parse(body: page(random),
                      pageUrl: "https://example.com/search/xqzvkwjplm",
                      query: "xqzvkwjplm").count, 0)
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
eq("3movs empty-list marker",
   SearchParser.parse(
       body: page(random, banner: "<p>There is no data in this list.</p>"),
       pageUrl: "https://www.3movs.com/search_videos/?q=zzxqwvkj",
       query: "zzxqwvkj").count, 0)
eq("shareanynudes top-videos fallback",
   SearchParser.parse(body: page(random, banner: "<h2>Top Videos Today</h2>"),
       pageUrl: "https://shareanynudes.com/search/?q=zzxqwvkj",
       query: "zzxqwvkj").count, 0)
for banner in ["<p>No results for \u{201C}xqzvkwjplm\u{201D}</p>",
               "<p>No videos for \u{201C}xqzvkwjplm\u{201D} yet</p>",
               "<p>No video match with this search.</p>",
               "<p>Sorry, no results were found.</p>"] {
    eq("no-result banner \(banner.prefix(24))",
       SearchParser.parse(body: page(random, banner: banner),
                          pageUrl: "https://example.com/search/?q=xqzvkwjplm",
                          query: "xqzvkwjplm").count, 0)
}

let validFeet = SearchParser.parse(body: page([
    card("Beautiful feet worship", "beautiful-feet-worship"),
    card("Foot massage session", "foot-massage-session"),
    card("Cooking pasta at home", "cooking-pasta"),
]), pageUrl: "https://example.com/search/feet", query: "feet")
eq("irrelevant generic keyword candidates are filtered",
   validFeet.map { $0.title },
   ["Beautiful feet worship", "Foot massage session"])

eq("multiword query requires both terms",
   SearchParser.parse(body: page([
       card("Diva with a luxurious body", "diva-luxurious-body"),
       card("Nisrin interview session", "nisrin-interview"),
       card("Nisrin meets the diva", "nisrin-meets-diva"),
       card("Diva Nisrin special", "diva-nisrin-special"),
   ]), pageUrl: "https://example.com/search/diva-nisrin",
   query: "diva nisrin").map { $0.title },
   ["Nisrin meets the diva", "Diva Nisrin special"])

let metadataCard = """
<div class="card">
  <a href="/video/generic-interview" title="Generic interview">
    <img src="https://cdn.example.com/generic.jpg"><span>12:34</span>
  </a>
  <a href="/model/Valerica-Steele">Valerica Steele</a>
  <a href="/tag/Valerica-Steele">Valerica Steele tag</a>
</div>
"""
let metadataParsed = SearchParser.parse(
    body: page([metadataCard]),
    pageUrl: "https://example.com/search/Valerica-Steele",
    query: "Valerica Steele")
eq("HTML performer metadata rescues generic title", metadataParsed.count, 1)
check("HTML card extracts performer channel",
      metadataParsed.first?.channel.lowercased().contains("valerica steele") == true)
check("HTML card extracts tags",
      metadataParsed.first?.tags.lowercased().contains("valerica steele") == true)

eq("entity title parsed when query actually matches",
   SearchParser.parse(
       body: page([card("Don&rsquo;t stop caf&eacute; &amp; go", "entity-one")]),
       pageUrl: "https://example.com/search/stop-cafe",
       query: "stop café").first?.title,
   "Don\u{2019}t stop café & go")
eq("gt in title through parser",
   SearchParser.parse(
       body: page(["""
       <div class="card"><a href="/video/gt-one" title="Bigger > smaller title">
       <img src="https://cdn.example.com/gt-one.jpg"><span>10:00</span></a></div>
       """]),
       pageUrl: "https://example.com/search/bigger-smaller",
       query: "bigger smaller").first?.title,
   "Bigger > smaller title")

let jsonItem: [String: Any] = [
    "title": "Generic video title", "url": "https://example.com/video/1",
    "default_thumb": ["src": "https://example.com/thumb.jpg"],
    "length_min": "12:34", "channel": "Valerica Steele",
    "performer": "Valerica Steele Official", "tags": ["featured", "cast"],
]
let jsonBodyData = try! JSONSerialization.data(withJSONObject: ["videos": [jsonItem]])
let jsonBody = String(decoding: jsonBodyData, as: UTF8.self)
let jsonParsed = SearchParser.parse(body: jsonBody,
                                    pageUrl: "https://www.eporner.com/api/search",
                                    query: "Valerica Steele")
eq("JSON channel metadata keeps generic title", jsonParsed.count, 1)
check("JSON aliases are merged", jsonParsed.first?.channel.contains("Official") == true)
let jsonNoResults = """
{"notice":"No results found","results":[{"title":"Valerica Steele","url":"https://example.com/v/1","thumb":"https://example.com/t.jpg","duration":"12:34"}]}
"""
eq("JSON no-result marker blocks otherwise valid cards",
   SearchParser.parse(body: jsonNoResults,
                      pageUrl: "https://www.eporner.com/api/search",
                      query: "Valerica Steele").count, 0)

check("homepage redirect without query is rejected",
      SearchParser.isHomepageFallback(
        requestedURL: "https://site.example/search/valerica",
        finalURL: "https://site.example/", query: "Valerica Steele"))
check("root URL preserving search query is not rejected",
      !SearchParser.isHomepageFallback(
        requestedURL: "https://site.example/search/valerica",
        finalURL: "https://site.example/?q=Valerica+Steele",
        query: "Valerica Steele"))
check("relevant feet/foot synonym",
      SearchParser.relevant(title: "Foot worship",
                            url: "https://e.com/video/1", query: "feet worship"))
check("relevant rejects missing word",
      !SearchParser.relevant(title: "Foot massage",
                             url: "https://e.com/video/1", query: "feet worship"))
check("URL path is valid query evidence",
      SearchParser.relevant(title: "Generic video",
        url: "https://e.com/performer/Valerica-Steele/1",
        query: "Valerica Steele"))
check("hostname words are not relevance evidence",
      !SearchParser.relevant(title: "Generic video",
        url: "https://valerica-steele.example/video/1",
        query: "Valerica Steele"))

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
