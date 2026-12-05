#!/usr/bin/env swift
import Foundation
import Darwin

func resid() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            _ = task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return info.resident_size
}
func mb(_ b: UInt64) -> Double { Double(b) / 1_048_576 }
func median(_ xs: [Double]) -> Double {
    let s = xs.sorted(); let n = s.count
    if n == 0 { return 0 }
    if n % 2 == 1 { return s[n/2] }
    return (s[n/2 - 1] + s[n/2]) / 2
}

let associationCap = 90
let associationIndexCap = 6000
let cimb = URL(fileURLWithPath: "Resources/tables/cht_cimb_VISTA.tsv")

enum Mode: String { case filter, presort }

let mode: Mode = CommandLine.arguments.contains("--presort") ? .presort : .filter

func loadPdPools() -> [String: [String]] {
    let data = try! String(contentsOf: cimb, encoding: .utf8)
    var acc: [String: [(Int, String)]] = [:]
    var first = true
    for line in data.split(whereSeparator: \.isNewline) {
        if first { first = false; continue }
        let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard cols.count >= 3 else { continue }
        let word = cols[1]
        guard word.count >= 2, let ch = word.first else { continue }
        acc[String(ch), default: []].append((Int(cols[2]) ?? 0, word))
    }
    var out: [String: [String]] = [:]
    for (key, pairs) in acc {
        var seen = Set<String>()
        var words: [String] = []
        for (_, w) in pairs.sorted(by: { $0.0 > $1.0 }) {
            if seen.insert(w).inserted {
                words.append(w)
                if words.count >= associationIndexCap { break }
            }
        }
        out[key] = words
    }
    return out
}

func lengthSort(_ words: [String]) -> [String] {
    words.enumerated().sorted { a, b in
        if a.element.count != b.element.count { return a.element.count < b.element.count }
        return a.offset < b.offset
    }.map(\.element)
}

// Current Mac DictionaryStore behavior
func phrasesFilter(_ index: [String: [String]], prefix: String, lim: Int = associationCap) -> [String] {
    guard !prefix.isEmpty, let ch = prefix.first else { return [] }
    let all = index[String(ch)] ?? []
    var filtered: [String]
    if prefix.count == 1 {
        filtered = all.filter { $0.count > 1 }
    } else {
        filtered = all.filter { $0.hasPrefix(prefix) && $0.count > prefix.count }
    }
    filtered = lengthSort(filtered)
    return Array(filtered.prefix(lim))
}

// Proposed: pools stored length-sorted; single-char prefix take; multi-char scan with early exit
func phrasesPresort(_ index: [String: [String]], prefix: String, lim: Int = associationCap) -> [String] {
    guard !prefix.isEmpty, let ch = prefix.first else { return [] }
    let all = index[String(ch)] ?? []
    if prefix.count == 1 {
        if all.count <= lim { return all }
        return Array(all.prefix(lim))
    }
    var out: [String] = []
    out.reserveCapacity(min(lim, 64))
    for w in all {
        if w.hasPrefix(prefix) && w.count > prefix.count {
            out.append(w)
            if out.count >= lim { break }
        }
    }
    return out
}

func nextCharContinuations(from phrases: [String], seed: String) -> [String] {
    let seedCount = seed.count
    var counts: [String: Int] = [:]
    var order: [String] = []
    for p in phrases {
        guard p.count > seedCount, p.hasPrefix(seed) else { continue }
        let idx = p.index(p.startIndex, offsetBy: seedCount)
        let ch = String(p[idx])
        if counts[ch] == nil { order.append(ch) }
        counts[ch, default: 0] += 1
    }
    return order.sorted { a, b in
        let ca = counts[a] ?? 0, cb = counts[b] ?? 0
        if ca != cb { return ca > cb }
        return (order.firstIndex(of: a) ?? 0) < (order.firstIndex(of: b) ?? 0)
    }
}

func bestAssoc(_ phrasesStarting: (String, Int) -> [String], context: String, maxLen: Int = 6, lim: Int = associationCap) -> (String, [String], [String])? {
    let chars = Array(context)
    guard !chars.isEmpty else { return nil }
    let upper = min(chars.count, max(1, maxLen))
    var primarySeed: String?
    var shortPhrases: [String] = []
    var longerPhrases: [String] = []
    var longerSeen = Set<String>()
    var nextChars: [String] = []
    var nextSeen = Set<String>()
    for len in 1...upper {
        let seed = String(chars[(chars.count - len)...])
        let phrases = phrasesStarting(seed, lim).filter { $0.count >= 2 }
        guard !phrases.isEmpty || len >= 2 else { continue }
        if primarySeed == nil {
            if !phrases.isEmpty { primarySeed = seed; shortPhrases = phrases }
        } else {
            for p in phrases where !shortPhrases.contains(p) && longerSeen.insert(p).inserted {
                longerPhrases.append(p)
            }
        }
        if len >= 2 {
            let wide = phrasesStarting(seed, max(lim * 3, 250))
            for ch in nextCharContinuations(from: wide, seed: seed) where nextSeen.insert(ch).inserted {
                nextChars.append(ch)
            }
        }
    }
    guard let seed = primarySeed, !shortPhrases.isEmpty else { return nil }
    var merged: [String]
    if longerPhrases.isEmpty {
        merged = shortPhrases
    } else {
        let reserve = min(20, max(1, lim / 3), longerPhrases.count)
        let shortKeep = max(0, lim - reserve)
        merged = Array(shortPhrases.prefix(shortKeep))
        for p in longerPhrases {
            if merged.count >= lim { break }
            if !merged.contains(p) { merged.append(p) }
        }
    }
    if merged.count > lim { merged = Array(merged.prefix(lim)) }
    return (seed, merged, Array(nextChars.prefix(45)))
}

print("mode=\(mode.rawValue)")
var pd = loadPdPools()
if mode == .presort {
    for (k, v) in pd { pd[k] = lengthSort(v) }
}
print(String(format: "first_chars=%d resid=%.2f", pd.count, mb(resid())))

// Correctness vs filter on pd-order pools
let pdRaw = loadPdPools()
let pdLen = pdRaw.mapValues(lengthSort)
var mismatch = 0
for seed in ["香","香港","中","中國","一","不","港","的","大"] {
    let a = phrasesFilter(pdRaw, prefix: seed)
    let b = phrasesPresort(pdLen, prefix: seed)
    if a != b {
        mismatch += 1
        let sa = Set(a), sb = Set(b)
        print("MISMATCH seed=\(seed) filter=\(a.count) presort=\(b.count) onlyF=\(sa.subtracting(sb).prefix(5)) onlyP=\(sb.subtracting(sa).prefix(5)) orderDiff=\(a != b && sa == sb)")
    }
}
print("mismatches=\(mismatch)")
if let hit = bestAssoc({ phrasesPresort(pd, prefix: $0, lim: $1) }, context: "香港") {
    print("best_香港 seed=\(hit.0) head=\(hit.1.prefix(5).joined(separator: ",")) next=\(hit.2.prefix(5).joined(separator: ","))")
}

func timeOne(_ label: String, seed: String, n: Int, body: () -> Int) {
    for _ in 0..<3 { _ = body() }
    var samples: [Double] = []
    for _ in 0..<n {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let c = body()
        let t1 = DispatchTime.now().uptimeNanoseconds
        samples.append(Double(t1 - t0) / 1e6)
        _ = c
    }
    print(String(format: "%@ seed=%@ n=%d median_ms=%.3f min=%.3f max=%.3f",
                 label, seed, n, median(samples), samples.min() ?? 0, samples.max() ?? 0))
}

let n = 9
let lookup: (String, Int) -> [String] = { prefix, lim in
    mode == .filter ? phrasesFilter(pd, prefix: prefix, lim: lim) : phrasesPresort(pd, prefix: prefix, lim: lim)
}
for seed in ["香","一","不","香港","中國"] {
    timeOne("phrases", seed: seed, n: n) { lookup(seed, associationCap).count }
}
for ctx in ["香港","中國人","不"] {
    timeOne("best", seed: ctx, n: n) { bestAssoc(lookup, context: ctx)?.1.count ?? 0 }
}

var samples: [Double] = []
let seeds = ["香","香港","中","中國","一","不"]
for _ in 0..<3 { for s in seeds { _ = lookup(s, associationCap) } }
for _ in 0..<n {
    let t0 = DispatchTime.now().uptimeNanoseconds
    for s in seeds { _ = lookup(s, associationCap) }
    let t1 = DispatchTime.now().uptimeNanoseconds
    samples.append(Double(t1 - t0) / 1e6)
}
print(String(format: "bundle6 n=%d median_ms=%.3f min=%.3f max=%.3f", n, median(samples), samples.min() ?? 0, samples.max() ?? 0))

let r0 = resid()
for _ in 0..<20 {
    for s in ["香","香港","中","中國","一","不","的","大","有"] {
        _ = bestAssoc(lookup, context: s)
    }
}
let r1 = resid()
print(String(format: "dresid_after_20x9=%.2f", mb(r1) - mb(r0)))
