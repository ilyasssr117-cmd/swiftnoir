# NOIR per-source search criteria (HAR evidence 2026-12-25)

Evidence: two phone HAR captures, queries "goddess grazi" and "beca barbie",
page 1+2 of every source. Exact = title carries the full name.

## Class A — strict: randomUnlessQueryMatch
Zero exact results in BOTH searches while returning dozens of cards.
Response kept only if a card matches every query term.
ultrathots (111/0), thothd (72-108/0), hornyfans (72/0), pornone (63/0),
x-tg (41/0), tsthots (45/0), xxbrits (41-148/0), ifuqyou (23/0),
tnaflix (5/0), thotslife (5/0), xxthots (60, 1 exact once),
sheeshfans (61/0, already strict), thepornbang (already strict).

## Class B — mixer: batch filter in rankBatch
Real results exist but one generic word ("goddess"/"barbie") or a namesake
(Grazi Mourao) floods the batch: 3movs, shareanynudes, hornyleak,
pimpbunny, porntrex, leak.xxx, whoreshub, viralxxxporn, findhername.
Rule: batch >=6 with zero full-name cards -> partial-only cards dropped,
identity-signal cards (given name in channel/tags) survive.

## Class C — clean: no extra rule
x-x-x, x-fetish (fetish specialist), watchporn, allpornstream, redtube,
fpo, leakporner, thotflix, thotchicks, xnxx, tube8, youporn, gotanynudes,
leakslove, hornyfap, porndd, porn4fans, influencersgonewild, feettube,
eporner, fullporner, youjizz (titles not in HAR HTML; unverified here).

## Broken in captures
porngo: no response (status 0) in both. porntn: 404 on beca, random on
grazi. Page-2 404s: tsthots, thotflix, shareanynudes, hornyfap,
gotanynudes, ifuqyou (first capture).
