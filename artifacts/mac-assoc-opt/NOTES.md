# Mac 聯想 association lookup — baseline + length-presort fix

Date: 2026-12-05 Asia/Hong_Kong

## Goal
Apply the same kind of 聯想 speed/memory win as ckcsys-ios PR #15 to the Mac IME.

## Hotspot (not the iOS SQLite LIKE scan)
Mac already builds an in-memory `phrasesByFirstChar` index (cap 6000 per first 字) from `cht_cimb_VISTA.tsv` (~403k phrase rows, 6070 first-chars). It does **not** full-scan the TSV or run `LIKE` on each 聯想.

What it did do: on every `phrasesStarting` call, filter that first-char pool then **re-sort by length**. Densest pools: 不 5242, 一 4329, 中 2148, 香 803 (after dedupe/cap).

Limiter (from -O harness timings): repeated length-sort of hundreds to thousands of strings per lookup. `bestAssociation` calls `phrasesStarting` multiple times per context.

## What was measured
Process: Mac CLI harness (`scripts/measure_mac_assoc.swift`), compiled `swiftc -O`, not the live IMK process.
Machine load during runs: ~1.6–2.2 on 10 cores (busy but interleaved A/B).
Correctness: `mismatches=0` for seeds 香/香港/中/中國/一/不/港/的/大 vs old filter+sort. `scripts/prove_association_seed.py` PASS. `scripts/build.sh` BUILD OK (ad-hoc).

### Latency (median of n=9 samples per run; 5 alternating process runs)

| Path | filter (old) median_ms | presort (new) median_ms | runs |
|------|------------------------|-------------------------|------|
| phrasesStarting 香 | 1.53–1.58 | 0.000–0.001 | 5 |
| phrasesStarting 一 | 2.49–2.54 | 0.000 | 5 |
| phrasesStarting 不 | 2.49–2.54 | 0.000 | 5 |
| phrasesStarting 香港 | 0.92–0.98 | 0.018 | 5 |
| phrasesStarting 中國 | 1.40–1.46 | 0.047–0.048 | 5 |
| bestAssociation 香港 | 3.05–3.12 | 0.90–0.94 | 5 |
| bestAssociation 中國人 | 2.34–2.38 | 0.49–0.51 | 5 |
| bestAssociation 不 | 2.49–2.64 | 0.002 | 5 |
| 6-seed phrases bundle | 10.3–10.9 | 0.067–0.070 | 5 |

Primary ship number: **6-seed `phrasesStarting` bundle median ~10.7 ms → ~0.068 ms** (-O harness).

### Resident after 20×9 bestAssociation queries
filter dresid ≈ 0.00–0.09 MB; presort dresid ≈ 0.00 MB. Index already resident after load (~70–74 MB resid in harness including TSV parse). No LIKE-style +10 MB page-fault pattern (that was iOS sqlite).

## Fix
1. `rebuildAssociationIndex` stores each pool length-ascending (pd/user order stable within a length).
2. `phrasesStarting`: single-char = `prefix(lim)`; multi-char = hasPrefix scan with early exit (order already correct).
3. `addUserPhrase` inserts into the matching length group (user leads that group) instead of index 0.

## Tradeoffs
- No second lex-sorted index (avoids extra RAM). Multi-char still scans the first-char pool but skips the re-sort and exits early at `lim`.
- If a first-char pool ever exceeds `associationIndexCap` (6000), the cap now trims the length-sorted tail (longest) rather than lowest-pd before sort. Current densest first-char is under 6000, so unused today.
- Live IMK process not re-timed; harness mirrors `DictionaryStore` association logic under `-O`.

## Files
- `Sources/DictionaryStore.swift`
- `scripts/measure_mac_assoc.swift`
- `artifacts/mac-assoc-opt/presort-*.txt`, `opt-*.txt`, `build.txt`
