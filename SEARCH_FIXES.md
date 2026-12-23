# Search pipeline fixes

## Behavior

- Every non-empty query must be evidenced in full across title, performer/channel, URL path/query, or tags. A result with no complete query signal is dropped before caching, ranking, and display.
- Ordered full-name matches in any searchable field rank above multi-field matches. Source trust and cross-site consensus are capped tie-breakers, not relevance evidence.
- Surname-only title matches are penalized when the given name is absent and no complete performer identity appears in channel, URL, or tags.
- Search responses are checked for no-result markers, configured source-specific fallback fingerprints, and redirects to an unqualified homepage. HTML, JSON and the dedicated allpornstream parser share the rejection path.
- All 46 sources are fetched for native page 1, merged in configured source order, filtered, deduplicated by normalized title plus duration, and globally ranked. The UI receives slices of at most 30 items. Additional native source pages are fetched only when the current global pool cannot fill the requested app page.
- Previously committed app-page prefixes are kept stable as later native pages arrive. Cached pages are revalidated before being shown; cache keys use a new search version so old unfiltered result sets are not reused.

## Source-specific fallback rules

The configured response fingerprints are limited to the patterns supported by the existing project code: sheeshfans.com and thepornbang.com random-list behavior; the empty-list phrase on leak.xxx and 3movs.com; and the `Top Videos Today` heading without a `videos for:` search heading on hornyfap.tv and shareanynudes.com. All other sources still receive the universal query-evidence gate and homepage-redirect validation; no unsupported host-specific body markers have been invented.

## Portable logic tests

From the project root:

```sh
swiftc -Onone -o /tmp/noir_logic_harness \
  NOIR/Models.swift NOIR/Sources.swift NOIR/Net.swift \
  NOIR/Search.swift scripts/logic_harness.swift
/tmp/noir_logic_harness
```

The harness covers relevance admission, exact-name ranking, channel/URL/tag signals, surname false positives, random/no-result fallback fixtures, JSON metadata and no-result handling, deduplication, global 30-item slices, and stable committed pages.

The portable harness does not replace the iOS app build or live HTTP/device validation. Build the `NOIR` scheme with Xcode on macOS and exercise each live source against captured search and homepage-fallback responses before treating every host fingerprint as production-verified.
