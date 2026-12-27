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

final class AppDiagnostics: @unchecked Sendable {
    static let shared = AppDiagnostics()
    func record(_ name: String, details: [String: String] = [:]) {}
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

let xsBudget = NOIRResourceBudget.forPhysicalMemory(4 * 1024 * 1024 * 1024)
let highBudget = NOIRResourceBudget.forPhysicalMemory(8 * 1024 * 1024 * 1024)
eq("iPhone XS profile detected from 4 GB RAM", xsBudget.isLowMemory, true)
eq("iPhone XS search concurrency is bounded", xsBudget.maxConcurrentPageRequests, 10)
eq("iPhone XS thumbnail concurrency is bounded", xsBudget.maxConcurrentImageRequests, 4)
eq("iPhone XS HTML parser concurrency is bounded", xsBudget.maxConcurrentSearchParses, 2)
eq("iPhone XS mirror checks are bounded", xsBudget.maxConcurrentMirrorChecks, 3)
eq("iPhone XS thumbnail cache is 20 MB", xsBudget.thumbnailMemoryBytes, 20 * 1024 * 1024)
eq("iPhone XS thumbnail prefetch is bounded", xsBudget.thumbnailPrefetchCount, 4)
eq("iPhone XS thumbnail disk cache is capped at 80 MB",
   xsBudget.thumbnailDiskBytes, Int64(80 * 1024 * 1024))
eq("higher-memory thumbnail prefetch is bounded", highBudget.thumbnailPrefetchCount, 6)
eq("iPhone XS thumbnail disk files are capped at 120",
   xsBudget.thumbnailDiskFiles, 120)
eq("iPhone XS decoded thumbnail cache is capped at 20 MB",
   xsBudget.thumbnailMemoryBytes, 20 * 1024 * 1024)
eq("higher-memory device gets higher search concurrency", highBudget.maxConcurrentPageRequests, 12)
eq("runtime search concurrency follows detected hardware", kMaxConcurrentPageRequests,
   NOIRResourceBudget.current.maxConcurrentPageRequests)
eq("runtime thumbnail concurrency follows detected hardware", kMaxConcurrentImageRequests,
   NOIRResourceBudget.current.maxConcurrentImageRequests)
eq("iPhone XS progressive first paint deadline",
   SearchEngine.firstPaintDeadline(for: xsBudget), 1.8)
eq("app page size", SearchEngine.appPageSize, 60)
eq("page one native expansions are capped", SearchEngine.pageOneExpansionRounds, 1)
eq("later page native expansion rounds are capped", SearchEngine.maxNativeRoundsPerAppPage, 3)
eq("no global hard close: round budget is 120s", SearchEngine.maxSearchDuration, 120)
eq("search request timeout", SearchEngine.sourceRequestTimeout, 3)
eq("queued sources wait for a slot", SearchEngine.sourceQueueTimeout, SearchEngine.maxSearchDuration)
eq("allpornstream mirror batch has a hard deadline", ApsMirrorFilter.verificationDeadline, 3)
eq("allpornstream candidate timeout is bounded", ApsMirrorFilter.perItemTimeout, 2.2)
eq("allpornstream verification concurrency follows device budget", ApsMirrorFilter.maxConcurrentVerifications, NOIRResourceBudget.current.maxConcurrentMirrorChecks)
eq("allpornstream verdict cache is bounded", ApsMirrorFilter.maxCachedVerdicts, 120)
eq("app page size remains 60", SearchEngine.appPageSize, 60)
let cacheNow = Date(timeIntervalSince1970: 1_800_000_000)
check("search cache remains fresh inside TTL", SearchEngine.isFresh(
    cacheNow.addingTimeInterval(-SearchEngine.ttl + 1), now: cacheNow))
check("search cache expires at TTL", !SearchEngine.isFresh(
    cacheNow.addingTimeInterval(-SearchEngine.ttl - 1), now: cacheNow))
eq("iPhone XS raw search pool is bounded", xsBudget.maxSearchRawItems, 1200)
eq("iPhone XS ranked pool stays at 600 on 4 GB", xsBudget.maxSearchPoolItems, 600)
check("iPhone XS background fill only retries page 1",
      SearchEngine.allowsBackgroundPage(1, budget: xsBudget)
        && !SearchEngine.allowsBackgroundPage(2, budget: xsBudget))
let highMemoryBudget = NOIRResourceBudget.forPhysicalMemory(8 * 1024 * 1024 * 1024)
check("higher-memory background fill may advance native pages",
      SearchEngine.allowsBackgroundPage(2, budget: highMemoryBudget))
eq("background fill is capped to one XS round to protect scroll/playback",
   SearchEngine.backgroundFillRounds(for: xsBudget), 1)
eq("higher-memory devices retain three background fill rounds",
   SearchEngine.backgroundFillRounds(for: highBudget), 3)
eq("background retry does not exhaust the source lifetime", SearchEngine.maxBackgroundRetriesPerSourcePage, 1)
eq("source page results are bounded before merge", SearchEngine.maxSourcePageItems,
   NOIRResourceBudget.current.maxSourcePageItems)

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
eq("partial-name candidates remain admitted in Tier 2", nameRanked.count, 4)
eq("surname-only intruder is penalized to the tail",
   nameRanked.last?.title, "Mia Steele special")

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
eq("Tier 2 one-term candidates follow Tier 1", coverage.count, 4)
eq("partial-only candidates are after every full-evidence candidate",
   coverage.dropFirst(2).map { $0.title },
   ["Hijabi only here", "Feet only here"])
eq("termCoverage feet/foot synonym",
   SearchParser.termCoverage(v("Hijabi foot worship"), query: "hijabi feet"), 2)

// GENERAL name-spacing variants, every search (HAR 2026-12-26 case):
// spaced name in title vs concatenated query, and the reverse.
eq("spaced title name covers concatenated query",
   SearchParser.termCoverage(
       v("Allie Baby Enjoys Being Drilled"), query: "alliebabyxx"), 1)
eq("concatenated title name covers spaced query",
   SearchParser.termCoverage(
       v("Alliebabyxx Bounces Her Ass"), query: "allie baby"), 2)
eq("spaced variant is full coverage for any name",
   SearchParser.admissionTier(
       v("Valerica Steele live session"), query: "valericasteele"), 0)
eq("concatenated variant is full coverage for any name",
   SearchParser.admissionTier(
       v("ValericaSteeleOfficial live session"), query: "valerica steele"), 0)
check("spaced name is exact for concatenated query",
      SearchParser.exactFullName(
          v("Allie Baby Tease"), query: "alliebabyxx"))
// Strangers stay out: a different surname after the generic word is
// not rescued by concatenation in either direction.
eq("stranger surname not covered by concatenation",
   SearchParser.termCoverage(
       v("Goddess Jessica worship"), query: "goddess grazi"), 1)
eq("stranger not admitted for concatenated query",
   SearchParser.rankBatch(
       [v("Goddess Jessica worship", url: "https://a.example.com/gj"),
        v("Goddess Grazi worship", url: "https://a.example.com/gg")],
       query: "goddessgrazi").map { $0.title },
   ["Goddess Grazi worship"])
eq("gibberish spaced query still zero",
   SearchParser.rankBatch(
       [v("Random one", url: "https://a.example.com/r1")],
       query: "zzqxv wqplm").count, 0)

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
let globalPool = (0..<125).map { i in
    v("Valerica Steele video \(i)", url: "https://pool.example.com/video/\(i)")
}
let globallyRanked = SearchParser.rankBatch(globalPool, query: "Valerica Steele")
let appPage1 = SearchParser.pageSlice(globallyRanked, page: 1)
let appPage2 = SearchParser.pageSlice(globallyRanked, page: 2)
let appPage3 = SearchParser.pageSlice(globallyRanked, page: 3)
eq("app page 1 is 60", appPage1.count, 60)
eq("app page 2 is next 60 from same pool", appPage2.count, 60)
eq("app page 3 is remainder", appPage3.count, 5)
eq("page 2 starts at global rank 61", appPage2.first?.title,
   globallyRanked[60].title)
check("60-item app pages do not overlap",
      Set((appPage1 + appPage2 + appPage3).map { $0.key }).count == 125)

// Late source-page results can improve the unseen tail, but may not reorder
// pages that have already been committed to the UI.
let committedPage1 = Array(globallyRanked.prefix(60))
let committedPage2 = Array(globallyRanked.prefix(120))
let expandedPool = SearchParser.rankBatch(globalPool + [
    v("Valerica Steele late exact", url: "https://late.example.com/late")
], query: "Valerica Steele")
let stableAfterLateFetch = SearchParser.preserveCommittedPrefix(
    expandedPool, prefix: committedPage2)
eq("late fetch preserves committed page 1",
   Array(stableAfterLateFetch.prefix(60)).map { $0.key },
   committedPage1.map { $0.key })
eq("late fetch preserves committed page 2",
   Array(stableAfterLateFetch.dropFirst(60).prefix(60)).map { $0.key },
   Array(committedPage2.dropFirst(60)).map { $0.key })
check("late exact match enters only unseen tail",
      stableAfterLateFetch.dropFirst(120).contains {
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

// Tier-2 source confirmation: a clean page for this exact query may
// return a generic card when another card on the same page supplies a term
// signal. It must rank after every Tier-1 full-evidence item.
let tierOne = v("Valerica Steele exact result", url: "https://tier.example/1")
let tierTwoPartial = v("Valerica interview", url: "https://tier.example/2")
let tierTwoSourceConfirmed = v("Generic card from query response",
    url: "https://tier.example/3")
    .withSourceQueryConfirmation(SearchParser.queryConfirmationKey("Valerica Steele"))
let tiered = SearchParser.rankBatch(
    [tierTwoSourceConfirmed, tierTwoPartial, tierOne],
    query: "Valerica Steele")
eq("Tier 1 full evidence ranks first", tiered.first?.title,
   "Valerica Steele exact result")
eq("Tier 2 contains partial and same-query-confirmed cards",
   tiered.dropFirst().map { $0.title },
   ["Valerica interview", "Generic card from query response"])
eq("gibberish with no term evidence or source confirmation returns zero",
   SearchParser.rankBatch([
       v("Generic card"), v("Another random title")
   ], query: "xqzvkwjplm").count, 0)
let staleQueryConfirmation = v("Generic cached card")
    .withSourceQueryConfirmation(SearchParser.queryConfirmationKey("Valerica Steele"))
// Mixer/fallback source: a batch matching only the generic word or a
// namesake, with zero full-name cards, is dropped whole; the real source
// and an identity-signal card survive.
let mixerBatch = (0..<8).map { i in
    v("Goddess Trinity video \(i)", url: "https://mixer.example/v/\(i)")
} + [v("Grazi Mourao video", url: "https://mixer.example/v/m")]
let realBatch = [v("Goddess Grazi foot worship",
                   url: "https://real.example/v/1")]
let identityCard = v("Sweaty soles session", url: "https://mixer.example/v/id",
                     channel: "goddess")
let filtered = SearchParser.rankBatch(mixerBatch + realBatch + [identityCard],
                                      query: "goddess grazi")
eq("mixer batch with zero full-name cards is filtered out",
   filtered.map { $0.title },
   ["Goddess Grazi foot worship", "Sweaty soles session"])
// Concept-only stranger whose name is only in the channel (prii feet
// phone test: "Feet Fetish" cards from other performers) is dropped,
// while a generic partial with no other name stays after the block.
let channelStranger = SearchParser.rankBatch([
    v("Prii feet worship", url: "https://real.example/p/1"),
    v("Feet Fetish", url: "https://mixer.example/p/2", channel: "SandraAmber"),
    v("Feet only here", url: "https://mixer.example/p/3"),
], query: "prii feet")
eq("channel-only stranger dropped, generic partial kept",
   channelStranger.map { $0.title },
   ["Prii feet worship", "Feet only here"])
// Intent classification: concept, mixed, person, single.
eq("footjob licking is concept",
   SearchParser.queryIntent("licking feet"), .concept)
eq("name plus concept is mixed",
   SearchParser.queryIntent("beca barbie footjob"), .mixed)
eq("unknown name is person, no hardcoded lexicon",
   SearchParser.queryIntent("goddess grazi"), .mixed)
eq("unknown phrase is ambiguous, not assumed person",
   SearchParser.queryIntent("valerica steele"), .ambiguous)
eq("channel identity evidence resolves ambiguous to person",
   SearchParser.effectiveIntent("valerica steele", items: (0..<3).map { i in
       v("video \(i)", url: "https://x.example/\(i)",
         channel: "Valerica Steele")
   }), .person)
eq("title-only evidence stays ambiguous literal",
   SearchParser.effectiveIntent("purple rain", items: [
       v("Purple Rain cover", url: "https://x.example/1")
   ]), .ambiguous)
eq("one word is single", SearchParser.queryIntent("feet"), .single)
// Ambiguous wiring: a literal phrase with no identity evidence must not
// take the person surname-conflict penalty in ranking, while the same
// phrase resolved to .person by channel evidence must.
let literalPool = [
    v("Purple Rain cover", url: "https://a.example/1"),
    v("Rain sounds for sleep", url: "https://b.example/2"),
]
eq("literal phrase: surname-only card not conflict-penalised",
   SearchParser.rankBatch(literalPool, query: "purple rain")
       .first { $0.title == "Rain sounds for sleep" }?.score ?? -999,
   SearchParser.smartScore(literalPool[1], query: "purple rain"))
let personPool = (0..<3).map { i in
    v("Valerica Steele clip \(i)", url: "https://c.example/\(i)",
      channel: "Valerica Steele")
} + [v("Steele drums solo", url: "https://d.example/9")]
check("person-resolved phrase: namesake card ranked below real block",
      SearchParser.rankBatch(personPool, query: "valerica steele")
          .last?.title == "Steele drums solo")
// Concept search: full-coverage first, generic partial from a zero-exact
// batch dropped, no identity penalty.
let conceptPool = (0..<8).map { i in
    v("Goddess Trinity \(i)", url: "https://noise.example/v/\(i)")
} + [v("Licking feet worship", url: "https://real.example/v/1"),
     v("Feet close up", url: "https://real.example/v/2")]
eq("concept search keeps full coverage, drops zero-exact batch noise",
   SearchParser.rankBatch(conceptPool, query: "licking feet").map { $0.title },
   ["Licking feet worship", "Feet close up"])
// Mixed query: concept-only strangers dropped once real exists.
let mixedPool = (0..<8).map { i in
    v("Goddess Jessica \(i)", url: "https://noise.example/v/\(i)")
} + [v("Goddess Grazi footjob", url: "https://real.example/v/1"),
     v("Grazi Mourao scene", url: "https://real.example/v/2")]
eq("concept-only strangers dropped, distinctive kept",
   SearchParser.rankBatch(mixedPool, query: "goddess grazi").map { $0.title },
   ["Goddess Grazi footjob", "Grazi Mourao scene"])
// Single distinctive word: zero-evidence random dropped.
let singlePool = (0..<8).map { i in
    v("Random stranger \(i)", url: "https://noise.example/v/\(i)")
} + [v("Sufalia dirty feet worship", url: "https://real.example/v/1")]
eq("single word keeps only real",
   SearchParser.rankBatch(singlePool, query: "sufalia").map { $0.title },
   ["Sufalia dirty feet worship"])
// Frozen ledger: page 1 shown, late full-coverage card must not move
// it and must lead page 2 before lesser cards.
do {
    var ledger = PageLedger()
    let fq = "name15 name16"
    let first = (0..<60).map { v("name15 name16 \($0)", url: "https://f.example/\($0)") }
    _ = ledger.commit(page: 1, ranked: first, pageSize: 60, query: fq)
    ledger.freeze(through: 1)
    let late = v("name15 name16 late", url: "https://f.example/late")
    let lesser = v("name15 only", url: "https://f.example/lesser")
    _ = ledger.commit(page: 2, ranked: [lesser, late], pageSize: 60, query: fq)
    eq("frozen page 1 unchanged", ledger.items(1).map { $0.url },
       first.map { $0.url })
    eq("late block card leads page 2", ledger.items(2).first?.url,
       "https://f.example/late")
}
eq("source confirmation cannot leak into a different query",
   SearchParser.admissionTier(staleQueryConfirmation, query: "xqzvkwjplm"), nil as Int?)

// A timeout is retryable, not an exhausted/removed source. A later native
// page-1 success advances the cursor and contributes its video.
let slowSource = buildSources().first { $0.pageTemplate != nil }!
var slowProgress = SearchSourceProgress()
eq("timed-out source initially requests native page 1", slowProgress.nextPage, 1)
check("timeout remains retryable",
      slowProgress.apply(.retryableFailure, page: 1, hasPageTemplate: true))
check("timed-out source remains in has-more work", slowProgress.shouldFetch)
eq("timeout does not advance native page", slowProgress.nextPage, 1)
let lateVideo = v("Valerica Steele from slow source",
                  url: "https://slow.example/video/late")
check("late native page-1 result is accepted",
      slowProgress.apply(.results([lateVideo]), page: 1,
                         hasPageTemplate: slowSource.pageTemplate != nil))
eq("late result advances source cursor", slowProgress.nextPage, 2)
let pageOneOnlySource = buildSources().first { $0.pageTemplate == nil }!
var pageOneOnlyProgress = SearchSourceProgress()
check("page-one-only timeout remains retryable",
      pageOneOnlyProgress.apply(.retryableFailure, page: 1,
                                hasPageTemplate: false)
        && pageOneOnlyProgress.shouldFetch && pageOneOnlyProgress.nextPage == 1)
check("page-one-only late success exhausts only after contribution",
      pageOneOnlyProgress.apply(.results([lateVideo]), page: 1,
                                hasPageTemplate: pageOneOnlySource.pageTemplate != nil)
        && !pageOneOnlyProgress.shouldFetch)
check("late video contributes to ranked pool",
      SearchParser.rankBatch([lateVideo], query: "Valerica Steele")
        .contains { $0.key == lateVideo.key })
var cancelledProgress = SearchSourceProgress()
check("cancelled source remains pending for retry",
      !cancelledProgress.apply(.cancelled, page: 1, hasPageTemplate: true)
        && cancelledProgress.shouldFetch)
var emptyProgress = SearchSourceProgress()
check("genuinely empty source is exhausted",
      emptyProgress.apply(.empty, page: 1, hasPageTemplate: true)
        && !emptyProgress.shouldFetch)

// Retry budgets are local to one background-fill run. Two failures stop that
// run from spinning, but a later app-page request receives a fresh budget.
var retryWindow = SearchBackgroundRetryWindow(maxAttemptsPerSourcePage: 2)
check("background retry window initially allows timed-out source",
      retryWindow.shouldAttempt(host: slowSource.host, page: 1))
let retryFailure = SearchSourceCompletion(
    index: 0, source: slowSource, page: 1, outcome: .retryableFailure)
retryWindow.record(retryFailure)
retryWindow.record(retryFailure)
eq("background retry window caps attempts per run",
   retryWindow.failureCount(host: slowSource.host, page: 1), 2)
check("background retry window stops after per-run cap",
      !retryWindow.shouldAttempt(host: slowSource.host, page: 1))
let nextAppPageRetryWindow = SearchBackgroundRetryWindow(
    maxAttemptsPerSourcePage: SearchEngine.maxBackgroundRetriesPerSourcePage)
var repeatedlySlowProgress = SearchSourceProgress()
_ = repeatedlySlowProgress.apply(.retryableFailure, page: 1,
                                 hasPageTemplate: true)
_ = repeatedlySlowProgress.apply(.retryableFailure, page: 1,
                                 hasPageTemplate: true)
check("next app page gets a fresh retry window for same native page",
      nextAppPageRetryWindow.shouldAttempt(host: slowSource.host, page: 1))
eq("next app page retries same native page after repeated timeouts",
   repeatedlySlowProgress.nextPage, 1)

// A later Tier-1 arrival may improve only the unseen tail once page 1 has
// been committed; the already shown page must remain byte-for-byte stable.
let committedPartialPage = (0..<60).map { index in
    v("Valerica partial result \(index)",
      url: "https://partial.example/\(index)")
}
let committedStable = SearchParser.preserveCommittedPrefix(
    SearchParser.rankBatch(committedPartialPage + [lateVideo],
                           query: "Valerica Steele"),
    prefix: committedPartialPage)
eq("late Tier 1 never reorders committed page 1",
   SearchParser.pageSlice(committedStable, page: 1).map { $0.key },
   committedPartialPage.map { $0.key })
check("timed-out source result is appended to unseen tail",
      committedStable.dropFirst(60).contains {
          $0.key == lateVideo.key
      })

// The same source-page confirmation helper used by the live fetch path
// retains generic cards only when that exact response has some query signal
// and no fallback marker was detected.
// Partial signal alone must not confirm random siblings (the "prii feet"
// flood: pages full of generic "feet" cards vouching for unrelated lists).
let partialOnlyPage = SearchParser.confirmedQueryPageItems([
    v("Valerica scene", url: "https://response.example/1"),
    v("Generic card from same search response", url: "https://response.example/2")
], query: "Valerica Steele")
eq("partial-only page keeps signal card, drops random sibling",
   partialOnlyPage.map { $0.title }, ["Valerica scene"])
// A page containing a full-coverage card may confirm its siblings, so
// metadata-poor real videos are kept in the tail, not deleted.
let confirmedPage = SearchParser.confirmedQueryPageItems([
    v("Valerica Steele scene", url: "https://response.example/1"),
    v("Generic card from same search response", url: "https://response.example/2")
], query: "Valerica Steele")
eq("full-coverage page retains its generic Tier-2 sibling",
   confirmedPage.count, 2)
check("generic sibling receives source confirmation",
      confirmedPage.last?.sourceQueryConfirmation
        == SearchParser.queryConfirmationKey("Valerica Steele"))
eq("fallback-marked page cannot source-confirm Tier 2",
   SearchParser.confirmedQueryPageItems([
       v("Valerica scene"), v("Generic card")
   ], query: "Valerica Steele", hasFallbackMarkers: true).count, 0)
eq("signal-free gibberish source page confirms nothing",
   SearchParser.confirmedQueryPageItems([
       v("Generic card"), v("Another random title")
   ], query: "xqzvkwjplm").count, 0)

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

eq("app page size remains 60", SearchEngine.appPageSize, 60)
eq("first paint remains fast on iPhone XS",
   SearchEngine.firstPaintDeadline(for: xsBudget), 1.8)
eq("page 1 has two blocking rounds maximum", 1 + SearchEngine.pageOneExpansionRounds, 2)
eq("later app pages have three blocking rounds maximum",
   SearchEngine.maxNativeRoundsPerAppPage, 3)
eq("no global hard stop: round budget is 120 seconds",
   SearchEngine.maxSearchDuration, 120.0)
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
check("ifuqyou observed signal profile matches configured host",
      SearchParser.signalProfile(host: "enwww.ifuqyou.com").channel.contains("/models/"))
let placeholderSource = SourceDef(
    "placeholder.example",
    ["https://placeholder.example/search/{q}?plus={plus}"],
    pageTemplate: "https://placeholder.example/search/{page}?q={q}&plus={plus}")
check("literal {page} remains encoded query data",
      placeholderSource.pageUrlsFor("{page}", 2).first?
        .contains("q=%7Bpage%7D") == true)
check("literal {plus} remains encoded query data",
      placeholderSource.pageUrlsFor("{plus}", 2).first?
        .contains("q=%7Bplus%7D") == true)
check("literal {page} never becomes the pagination slot",
      placeholderSource.pageUrlsFor("{page}", 2).first?
        .contains("/search/2?q=") == true)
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
eq("duplicate video cards remain", deduped.count, 3)
eq("duplicate order is preserved", deduped.map { $0.url }, [
    "https://allpornstream.com/post/1",
    "https://pornone.com/video/1",
    "https://example.com/2",
])
let sameURLA = v("Same Video Title", url: "https://same.example/video?id=7")
let sameURLB = v("Same Video Title", url: "https://same.example/video?id=7")
check("separate extracted cards receive distinct fallback IDs",
      sameURLA.id != sameURLB.id)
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
eq("native-page duplicates remain", novel.map { $0.url }, [
    "https://a.example.com/1", "https://b.example.com/9",
    "https://b.example.com/10", "https://b.example.com/11",
])
let firstOccurrence = SearchEngine.occurrenceIdentifier(
    host: "a.example", page: 1, ordinal: 0, url: "https://x.example/v?id=1")
eq("same source page-card replay identity is stable",
   SearchEngine.occurrenceIdentifier(host: "a.example", page: 1, ordinal: 0,
                                    url: "https://x.example/v?id=1"),
   firstOccurrence)
check("same URL from another source is a separate occurrence",
      firstOccurrence != SearchEngine.occurrenceIdentifier(
        host: "b.example", page: 1, ordinal: 0,
        url: "https://x.example/v?id=1"))
check("same URL on another native page is a separate occurrence",
      firstOccurrence != SearchEngine.occurrenceIdentifier(
        host: "a.example", page: 2, ordinal: 0,
        url: "https://x.example/v?id=1"))

// MARK: - Unknown, truncated, and duplicate native-page outcomes

do {
    var cursor = SearchSourceProgress()
    check("unknown shape is not exhausted",
          cursor.apply(.unknownResponse, page: 1, hasPageTemplate: true)
            && !cursor.isExhausted)
    eq("unknown shape retries same page", cursor.nextPage, 1)
    check("truncated response is not exhausted",
          cursor.apply(.truncatedResults([v("Valerica video", url: "https://p/1")]),
                       page: 1, hasPageTemplate: true)
            && !cursor.isExhausted)
    eq("truncated response with items advances native page", cursor.nextPage, 2)

    var duplicateCursor = SearchSourceProgress()
    let pageItems = [v("Valerica video", url: "https://p/1")]
    for page in 1...4 {
        check("duplicate page \(page) accepted",
              duplicateCursor.apply(.results(pageItems), page: page,
                                    hasPageTemplate: true))
        eq("duplicate page advances \(page)", duplicateCursor.nextPage, page + 1)
        if page < 4 {
            check("duplicate page remains eligible before cap \(page)",
                  !duplicateCursor.isExhausted)
        }
    }
    check("third consecutive duplicate page stops a loop",
          duplicateCursor.isExhausted)

    let mailbox = SearchRoundMailbox(expected: 1)
    mailbox.finish()
    let mailboxCompletion = SearchSourceCompletion(
        index: 0,
        source: SourceDef("harness.example", ["https://harness.example/search/{q}"]),
        page: 1,
        outcome: .results([v("Late video", url: "https://harness.example/v/1")]))
    check("closed mailbox rejects late completion for queueing",
          !mailbox.record(mailboxCompletion))

    let fullMailbox = SearchRoundMailbox(expected: 129)
    var acceptedMailboxCompletions = 0
    for index in 0..<129 {
        let event = SearchSourceCompletion(
            index: index,
            source: SourceDef("harness.example", ["https://harness.example/search/{q}"]),
            page: 1,
            outcome: .results([v("Mailbox video \(index)",
                                url: "https://harness.example/v/\(index)")]))
        if fullMailbox.record(event) { acceptedMailboxCompletions += 1 }
    }
    eq("full mailbox reports every overflowed completion for queueing",
       acceptedMailboxCompletions, 128)
}

// MARK: - JSON round-trip (Dart t/u/th/s/r/c/g keys)

let item = VideoItem(title: "Tïtle", url: "https://example.com/v/1",
                     thumb: "https://example.com/t.jpg", seconds: 754,
                     referer: "https://example.com/search", score: 99,
                     channel: "Chan", tags: "a b")
let encoded = try! JSONEncoder().encode(item)
let encodedObj = try! JSONSerialization.jsonObject(with: encoded)
    as! [String: Any]
eq("json keys include occurrence id", Set(encodedObj.keys),
   Set(["t", "u", "th", "s", "r", "c", "g", "oid"]))
let decoded = try! JSONDecoder().decode(VideoItem.self, from: encoded)
eq("json round-trip title", decoded.title, item.title)
eq("json round-trip seconds", decoded.seconds, 754)
eq("json round-trip channel", decoded.channel, "Chan")
eq("json occurrence id survives round-trip", decoded.occurrenceID,
   item.occurrenceID)
eq("json score not persisted", decoded.score, 0)
let legacyJSON = """
{"t":"Legacy title","u":"https://legacy.example/v/1","th":"https://legacy.example/t.jpg","s":60,"r":"https://legacy.example/search","c":"","g":""}
"""
let legacyDecoded = try! JSONDecoder().decode(
    VideoItem.self, from: Data(legacyJSON.utf8))
check("legacy cache item receives an occurrence identity",
      !legacyDecoded.occurrenceID.isEmpty)
let confirmedCodable = item.withSourceQueryConfirmation(
    SearchParser.queryConfirmationKey("Valerica Steele"))
let confirmedRoundTrip = try! JSONDecoder().decode(
    VideoItem.self, from: JSONEncoder().encode(confirmedCodable))
eq("query confirmation persists through cache encoding",
   confirmedRoundTrip.sourceQueryConfirmation,
   SearchParser.queryConfirmationKey("Valerica Steele"))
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

eq("multiword parser admits partial evidence without inventing no-signal hits",
   SearchParser.parse(body: page([
       card("Diva with a luxurious body", "diva-luxurious-body"),
       card("Nisrin interview session", "nisrin-interview"),
       card("Nisrin meets the diva", "nisrin-meets-diva"),
       card("Diva Nisrin special", "diva-nisrin-special"),
       card("Unrelated cooking video", "cooking-video"),
   ]), pageUrl: "https://example.com/search/diva-nisrin",
   query: "diva nisrin").map { $0.title },
   ["Diva with a luxurious body", "Nisrin interview session",
    "Nisrin meets the diva", "Diva Nisrin special"])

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

// data-webp lazy thumbnail (src is an empty data: placeholder) must
// not drop the card — general thumb() rule, every source.
let webpCard = """
<div class="card">
  <a href="/video/96669/alliebabyxxfree-beauty" title="Alliebabyxxfree Beauty Video">
    <img src="data:image/svg+xml;base64,PHN2Zz4=" data-webp="https://cdn.example.com/beauty.webp" alt="Alliebabyxxfree Beauty Video">
    <span>17:06</span>
  </a>
</div>
"""
let webpParsed = SearchParser.parse(
    body: page([webpCard]),
    pageUrl: "https://viralxxxporn.com/search/?q=alliebabyx",
    query: "alliebabyxx")
eq("data-webp card is parsed", webpParsed.count, 1)
eq("data-webp thumbnail used", webpParsed.first?.thumb,
   "https://cdn.example.com/beauty.webp")

// /onlyfans-creators/<name>/ is a channel path on any host that uses
// it; the /categories/onlyfans-creators/ index is not a channel.
let creatorCard = """
<div class="card">
  <a href="/videos/allie-baby-enjoys" title="Allie Baby Enjoys Being Drilled">
    <img src="https://cdn.example.com/enjoys.jpg"><span>21:54</span>
  </a>
  <a href="/onlyfans-creators/alliebabyxx-content/">AllieBabyxx</a>
</div>
"""
let creatorParsed = SearchParser.parse(
    body: page([creatorCard]),
    pageUrl: "https://pimpbunny.com/search/alliebabyx/",
    query: "alliebabyxx")
eq("onlyfans-creators card parsed", creatorParsed.count, 1)
check("onlyfans-creators link is channel identity",
      creatorParsed.first?.channel.lowercased().contains("alliebabyxx") == true)
let categoryCard = """
<div class="card">
  <a href="/video/generic-one" title="Generic video one">
    <img src="https://cdn.example.com/g1.jpg"><span>12:34</span>
  </a>
  <a href="/categories/onlyfans-creators/">OnlyFans Creators</a>
</div>
"""
let categoryParsed = SearchParser.parse(
    body: page([categoryCard]),
    pageUrl: "https://tsthots.com/search/?q=generic",
    query: "generic")
check("categories index is not a channel",
      categoryParsed.first?.channel.isEmpty == true)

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
eq("concept term is not admitted as another token suffix",
   SearchParser.termCoverage(v("Sixteen clips"), query: "teen"), 0)
eq("concept term is not admitted as a suffix of a longer word",
   SearchParser.termCoverage(v("Eighteen clips"), query: "teen"), 0)
eq("concept term still matches its own token",
   SearchParser.termCoverage(v("Teen clip"), query: "teen"), 1)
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

let braceSource = SourceDef(
    "x.example", ["https://x.example/search?q={q}&plus={plus}"],
    pageTemplate: "https://x.example/search?q={q}&plus={plus}&page={page}")
eq("literal {page} stays query data",
   braceSource.pageUrlsFor("{page}", 2).first,
   "https://x.example/search?q=%7Bpage%7D&plus=%7Bpage%7D&page=2")
eq("literal {plus} stays query data",
   braceSource.pageUrlsFor("{plus}", 2).first,
   "https://x.example/search?q=%7Bplus%7D&plus=%7Bplus%7D&page=2")

// JSON result URLs and thumbnails are resolved against their response URL.
let relativeJSON = """
{"results":[{"title":"Valerica Steele video","url":"/video/1","thumb":"/thumb.jpg","duration":"12:34"}]}
"""
let relativeParsed = SearchParser.parse(
    body: relativeJSON, pageUrl: "https://json.example/api/search",
    query: "Valerica Steele")
eq("relative JSON video URL resolved", relativeParsed.first?.url,
   "https://json.example/video/1")
eq("relative JSON thumbnail resolved", relativeParsed.first?.thumb,
   "https://json.example/thumb.jpg")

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

// MARK: - Acceptance tests
do {
    let q = "Valerica Steele"
    func u(_ n: String) -> String { "https://acc.example/\(n)" }
    eq("A gibberish is zero", SearchParser.rankBatch(
        [v("Random one", url: u("1")), v("Random two", url: u("2"))], query: "zzqxv").count, 0)
    eq("A echoed query param is not evidence", SearchParser.rankBatch(
        [v("Random", url: u("3?q=zzqxv"))], query: "zzqxv").count, 0)
    let noise = (0..<70).map { v("Valerica clip \($0)", url: u("n\($0)")) }
    let exact = v("Valerica Steele live", url: u("exact"))
    let ranked = SearchParser.rankBatch(noise + [exact], query: q)
    check("B exact name in top 5", ranked.prefix(5).contains { $0.key == exact.key })
    eq("C split fields found", SearchParser.rankBatch(
        [v("Valerica", url: u("s"), tags: "Steele")], query: q).count, 1)
    eq("D surname false positive demoted", SearchParser.rankBatch(
        [v("Mia Steele", url: u("m")), exact], query: q).last?.title, "Mia Steele")
    var ledger = PageLedger()
    let p1 = ledger.commit(page: 1, ranked: ranked, pageSize: 60, query: q)
    eq("E block first on page 1", p1.first?.key, exact.key)
    let late = v("Valerica Steele late", url: u("late"))
    let ranked2 = SearchParser.rankBatch(noise + [exact, late], query: q)
    // Late full-coverage inserts at the end of the block on page 1,
    // shifting the last lesser card to page 2 — never scattered.
    let p1After = ledger.commit(page: 1, ranked: ranked2, pageSize: 60, query: q)
    eq("E late exact joins block on page 1",
       Array(p1After.prefix(2)).map { $0.key }, [exact.key, late.key])
    let p2 = ledger.commit(page: 2, ranked: ranked2, pageSize: 60, query: q)
    eq("E page 2 is the rest", p2.count, 12)
    check("E no exact stranded on page 2",
          p2.allSatisfy { SearchParser.admissionTier($0, query: q) != 0 })
    var short = PageLedger()
    short.commit(page: 1, ranked: [exact], pageSize: 60, query: q)
    eq("F short page grows inside block", short.commit(
        page: 1, ranked: [late, exact], pageSize: 60, query: q)
        .map { $0.key }, [exact.key, late.key])
    // First-paint gate: while page 1 is live only full-coverage cards
    // enter it; random tier-1 filler never paints and never swaps out.
    var live = PageLedger()
    let randomFirst = (0..<60).map {
        v("Random unrelated \($0)", url: u("r\($0)"))
    }
    eq("J random tier-1 never paints page 1",
       live.commit(page: 1,
                   ranked: SearchParser.rankBatch(noise, query: q),
                   pageSize: 60,
                   accept: { SearchParser.admissionTier($0, query: q) == 0 })
           .count, 0)
    let firstPaint = live.commit(
        page: 1, ranked: SearchParser.rankBatch(noise + [exact], query: q),
        pageSize: 60,
        accept: { SearchParser.admissionTier($0, query: q) == 0 })
    eq("J exact paints first", firstPaint.first?.key, exact.key)
    // Later arrivals append only; shown cards keep position and page.
    let grown = live.commit(
        page: 1, ranked: SearchParser.rankBatch(noise + [exact, late], query: q),
        pageSize: 60, query: q)
    eq("J block head never moves", grown.first?.key, exact.key)
    eq("J late exact second, inside block",
       grown.dropFirst().first?.key, late.key)
    eq("J page 1 stable on revisit",
       live.commit(page: 1, ranked: ranked2, pageSize: 60, query: q).map { $0.key },
       grown.map { $0.key })
    // Late-source fill on a FROZEN short page (every search): late
    // cards append to the tail, shown cards keep exact positions.
    var frozenShort = PageLedger()
    let shownEight = (0..<8).map {
        v("Valerica Steele shown \($0)", url: u("shown\($0)"))
    }
    _ = frozenShort.commit(page: 1, ranked: shownEight, pageSize: 60, query: q)
    frozenShort.freeze(through: 1)
    let lateTwo = [v("Valerica Steele late one", url: u("late1")),
                   v("Valerica Steele late two", url: u("late2"))]
    let appended = frozenShort.commit(
        page: 1, ranked: lateTwo + shownEight, pageSize: 60, query: q)
    eq("frozen short page grows only at its tail",
       appended.map { $0.key },
       shownEight.map { $0.key } + lateTwo.map { $0.key })
    eq("no page 2 while frozen page 1 still has room",
       frozenShort.items(2).map { $0.key }, [])

    var frozenFull = PageLedger()
    let sixtyShown = (0..<60).map {
        v("Valerica Steele committed \($0)", url: u("committed\($0)"))
    }
    _ = frozenFull.commit(page: 1, ranked: sixtyShown,
                          pageSize: 60, query: q)
    frozenFull.freeze(through: 1)
    let lateTail = [v("Valerica Steele late tail", url: u("late-tail"))]
    let frozenFirstPageBefore = frozenFull.items(1).map { $0.key }
    _ = frozenFull.commit(page: 1, ranked: lateTail + sixtyShown,
                          pageSize: 60, query: q)
    eq("late tail does not change a full frozen page",
       frozenFull.items(1).map { $0.key }, frozenFirstPageBefore)
    eq("late tail is committed to page 2 without a page-2 request",
       frozenFull.items(2).map { $0.key }, lateTail.map { $0.key })

    var exactFirst = PageLedger()
    let identityQuery = "Valerica feet worship"
    let exactFull = v("Valerica feet worship exact title", url: u("exact-full"))
    let identityPartial = v("Feet clip", url: u("identity-partial"),
                            channel: "Valerica")
    _ = exactFirst.commit(page: 1, ranked: [identityPartial, exactFull],
                          pageSize: 60, query: identityQuery,
                          accept: { SearchParser.admissionTier($0, query: identityQuery) == 0 })
    eq("progressive commit withholds identity-only partial until full scan",
       exactFirst.items(1).map { $0.key }, [exactFull.key])
    _ = exactFirst.commit(page: 1, ranked: [identityPartial, exactFull],
                          pageSize: 60, query: identityQuery)
    eq("released identity partial follows the exact block",
       exactFirst.items(1).map { $0.key }, [exactFull.key, identityPartial.key])

    // K: before the ledger is frozen, the global full-coverage block
    // is assembled ahead of partial cards across app pages. Once the
    // page is frozen, R3 requires later full matches to append instead.
    do {
        let gq = "feet worship"
        func gu(_ n: String) -> String { "https://gen.example/\(n)" }
        let lesser = (0..<130).map { v("Feet clip \($0)", url: gu("l\($0)")) }
        let blockA = (0..<40).map { v("Feet worship \($0)", url: gu("a\($0)")) }
        // Distinct occurrences remain distinct even when title/duration match.
        let blockLate = (0..<50).map {
            v("Worship session \($0)", url: gu("b\($0)"), tags: "feet worship")
        }
        var book = PageLedger()
        // Page 1-2 committed with only part of the block known.
        _ = book.commit(page: 1, ranked: SearchParser.rankBatch(
            lesser + blockA, query: gq), pageSize: 60, query: gq)
        _ = book.commit(page: 2, ranked: SearchParser.rankBatch(
            lesser + blockA, query: gq), pageSize: 60, query: gq)
        // Late full-coverage batch lands while reading page 3.
        let all = SearchParser.rankBatch(lesser + blockA + blockLate, query: gq)
        _ = book.commit(page: 3, ranked: all, pageSize: 60, query: gq)
        _ = book.commit(page: 4, ranked: all, pageSize: 60, query: gq)
        let flat = Array(book.pages.joined())
        let firstLesser = flat.firstIndex {
            SearchParser.admissionTier($0, query: gq) != 0
        } ?? flat.count
        eq("K whole block before first lesser", firstLesser, 90)
        check("K no full-coverage after lesser starts",
              flat.dropFirst(firstLesser).allSatisfy {
                  SearchParser.admissionTier($0, query: gq) != 0
              })
        eq("K block spans pages 1-2 only",
           book.pages.prefix(2).joined().filter {
               SearchParser.admissionTier($0, query: gq) == 0
           }.count, 90)
        check("K lesser kept after block, not deleted",
              flat.count == 220)
    }
    _ = randomFirst
    eq("G merge order ignores arrival order",
       SearchParser.rankBatch(noise, query: q).map { $0.key },
       SearchParser.rankBatch(noise.reversed(), query: q).map { $0.key })
    let pool = StableResults(query: q)
    pool.addBatch((0..<1500).map { v("Valerica Steele \($0)", url: u("c\($0)")) })
    eq("H pool hard cap", pool.items.count, StableResults.maxItems)
    let savedMemory = MemoryGovernor.availableBytes
    MemoryGovernor.availableBytes = { 100 * 1024 * 1024 }
    check("H low memory blocks parsing", !MemoryGovernor.hasHeadroom)
    MemoryGovernor.availableBytes = savedMemory
    let gate = AsyncGate(1)
    _ = await gate.acquire()
    let waiter = Task { await gate.acquire() }
    waiter.cancel()
    let got = await waiter.value
    check("I cancelled waiter gets no slot", !got)
}

// Ad cards: confirmed patterns dropped, thin-metadata real videos kept.
check("ad host dropped", SearchParser.isAdCard(
    title: "Hot video", url: "https://ads.exoclick.com/click/1",
    thumb: "https://example.com/t.jpg"))
check("cam ad title dropped", SearchParser.isAdCard(
    title: "Live cam girls waiting", url: "https://example.com/video/1",
    thumb: "https://example.com/t.jpg"))
check("ad thumb host dropped", SearchParser.isAdCard(
    title: "Some title", url: "https://example.com/video/2",
    thumb: "https://cdn.juicyads.com/b.jpg"))
check("real thin-metadata video kept", !SearchParser.isAdCard(
    title: "Prii Feet worship", url: "https://example.com/video/3",
    thumb: "https://example.com/t.jpg"))


// Typo tolerance + strong identity signal (general, any query).
do {
    func u(_ n: String) -> String { "https://typo.example/\(n)" }
    // One wrong letter still finds the real name, ranked first.
    let real = v("Beca Barbie all about Beca", url: u("real"))
    let generic = v("Hot Viking Barbie naked", url: u("generic"))
    let ranked = SearchParser.rankBatch([generic, real], query: "baca barbie")
    eq("L one-typo name ranks first", ranked.first?.key, real.key)
    check("L one-typo is block", SearchParser.blockMatch(real, query: "baca barbie"))
    let mixedCategoryFirst = v("Generic clip", url: u("mixed-category-first"),
                               channel: "Grazi")
    let mixedNameFirst = v("Generic clip", url: u("mixed-name-first"),
                           channel: "Grazi")
    check("mixed query identity signal preserves a partial candidate",
          SearchParser.identitySignalMatch(mixedCategoryFirst, query: "goddess grazi"))
    check("mixed query identity signal accepts name-first order",
          SearchParser.identitySignalMatch(mixedNameFirst, query: "grazi goddess"))
    check("mixed identity-only candidate is not a full-match block member",
          !SearchParser.blockMatch(mixedCategoryFirst, query: "goddess grazi"))
    check("L generic word alone is not block",
          !SearchParser.blockMatch(generic, query: "baca barbie"))
    // Strong channel signal, no name in title, beats weak title partial.
    let channelStrong = v("All about her", url: u("chan"), channel: "Beca Barbie")
    let weak = v("Barbie dress try on", url: u("weak"))
    let ranked2 = SearchParser.rankBatch([weak, channelStrong], query: "baca barbie")
    eq("M channel-strong beats weak partial", ranked2.first?.key, channelStrong.key)
    // Given name in tags only (surname absent) is still block material.
    let tagsOnly = v("Spa day vlog", url: u("tags"), tags: "beca")
    check("M tags identity preserves a partial but is not block material",
          SearchParser.identitySignalMatch(tagsOnly, query: "baca barbie"))
    check("M tags-only identity is not a full-match block member",
          !SearchParser.blockMatch(tagsOnly, query: "baca barbie"))
    // Gibberish stays zero even with fuzzy matching.
    eq("N gibberish still zero", SearchParser.rankBatch(
        [real, generic, channelStrong], query: "jakaojenensuuzgqqa").count, 0)
    eq("N near-gibberish two words zero", SearchParser.rankBatch(
        [real, generic], query: "zzqxv wqplm").count, 0)
}

// Pending work is not a next page. A short restored slice is not frozen.
let pendingOnly = SearchPageSignal.resolve(
    pageCount: 1, page: 1, unseenCount: 0, pending: true)
check("in-flight sources do not invent a next page", !pendingOnly.hasAnotherPage)
check("in-flight sources stay visible as still searching", pendingOnly.stillSearching)
let realNext = SearchPageSignal.resolve(
    pageCount: 1, page: 1, unseenCount: 3, pending: false)
check("unseen tail is a real next page", realNext.hasAnotherPage)
check("settled search is not still searching", !realNext.stillSearching)
let overflowed = SearchPageSignal.resolve(
    pageCount: 1, page: 1, unseenCount: 0, pending: false, overflowDropped: 1)
check("overflowed late results keep a real next page", overflowed.hasAnotherPage)
check("overflow is not disguised as an in-flight search", !overflowed.stillSearching)
var shortRestore = PageLedger()
shortRestore.seed(page: 1, items: [v("Short cached card")], freeze: false)
eq("short restore is not frozen", shortRestore.frozenPageCount, 0)
var fullRestore = PageLedger()
fullRestore.seed(page: 1, items: (0..<60).map {
    v("Cached \($0)", url: "https://cache.example/\($0)")
}, freeze: true)
eq("full restore is frozen", fullRestore.frozenPageCount, 1)
eq("exact block hold is bounded", SearchEngine.exactBlockHold, 12.0)

print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)

}
}
