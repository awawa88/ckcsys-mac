import Foundation
import AppKit

/// Loads CKC code→candidate mappings from original Windows TSV tables,
/// plus user-defined phrases under Application Support.
final class DictionaryStore {
    static let shared = DictionaryStore()

    /// code -> ordered unique candidates (chars and phrases)
    private(set) var exact: [String: [String]] = [:]
    /// prefix (1..codeLen) -> exact keys with that prefix (sorted). Built once at load.
    private var prefixIndex: [String: [String]] = [:]
    /// Cap prefix-expansion candidates so UI stays snappy on short codes.
    private let prefixResultCap = 120
    /// Wildcard exact-length 選字 can exceed `prefixResultCap` (e.g. `4?99` → ~71;
    /// single-`?` worst cases ~560). Dedicated ceiling so ALL exact-length character
    /// matches stay reachable via CandidateWindow paging (pageSize 9); longer-prefix
    /// pass still fills only remaining slots under this same ceiling. Mirrors iOS
    /// `wildcardResultCap` (0.1.8).
    private let wildcardResultCap = 600
    /// Cap phrases shown for 聯想 / association (after one or more committed chars).
    private let associationCap = 90
    /// Per-first-char pool size in the association index. Larger than `associationCap` so
    /// multi-char seeds (e.g. 香港/中國) keep mid-pd hits like 香港人/中國人; densest first-char ~5k
    /// after long high-pd names fill the display cap.
    private let associationIndexCap = 6000
    /// firstChar → phrases starting with that char (length-asc, pd/user-stable, capped). Built at load.
    private var phrasesByFirstChar: [String: [String]] = [:]
    /// Accumulator during table load: firstChar → [(pd, phrase)].
    private var associationAcc: [String: [(Int, String)]] = [:]
    /// User phrases only (also merged into exact with priority).
    private(set) var userExact: [String: [String]] = [:]
    /// Character → primary full code (from zimb; non-简码, prefer 4-digit, lower/earlier xh on ties).
    private(set) var charPrimaryCode: [String: String] = [:]
    private(set) var sourceDescription: String = "unloaded"
    /// Windows cht_punctuation.tsv order (xh sorted) — keypad "-" picker pages of 9.
    private(set) var punctuationList: [String] = []

    private(set) var systemEntryCount: Int = 0
    private(set) var userEntryCount: Int = 0

    private init() {}

    // MARK: - Paths

    var userPhrasesURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("CKC縱橫", isDirectory: true)
            .appendingPathComponent("user_phrases.tsv")
    }

    /// True when only the tiny built-in proof set is active (tables failed to load).
    var needsLexiconReload: Bool {
        sourceDescription.contains("hardcoded minimal") || systemEntryCount < 1000
    }

    // MARK: - Bundle / paths

    /// Resolve the IM app bundle even if Bundle.main is briefly wrong during install races.
    private func lexiconBundle() -> Bundle {
        let main = Bundle.main
        if let id = main.bundleIdentifier, id.contains("inputmethod.ckc") {
            return main
        }
        if main.bundleURL.path.hasSuffix("Ckcsys.app") || main.bundleURL.path.contains("CKC縱橫.app") {
            return main
        }
        let candidates = [
            NSHomeDirectory() + "/Library/Input Methods/Ckcsys.app",
            NSHomeDirectory() + "/Library/Input Methods/CKC縱橫.app"
        ]
        for path in candidates {
            if let b = Bundle(path: path) { return b }
        }
        return main
    }

    private func appendLog(_ line: String) {
        let path = "/tmp/ckc-ime.log"
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: path), let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(data); h.closeFile()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    // MARK: - Load

    func load() {
        exact.removeAll()
        prefixIndex.removeAll()
        userExact.removeAll()
        charPrimaryCode.removeAll()
        phrasesByFirstChar.removeAll()
        associationAcc.removeAll()
        systemEntryCount = 0
        userEntryCount = 0
        sourceDescription = "unloaded"

        let bundle = lexiconBundle()
        var loaded = 0
        let resPath = bundle.resourceURL?.path ?? "nil"
        appendLog("Dictionary load begin bundle=\(bundle.bundlePath) resources=\(resPath)")

        if let tablesURL = bundle.resourceURL?.appendingPathComponent("tables", isDirectory: true) {
            if FileManager.default.fileExists(atPath: tablesURL.path) {
                loaded = loadWindowsTables(from: tablesURL)
                if loaded == 0 {
                    appendLog("Dictionary tables dir present but 0 rows from \(tablesURL.path)")
                }
            } else {
                appendLog("Dictionary tables missing at \(tablesURL.path)")
            }
        } else {
            appendLog("Dictionary resourceURL nil for bundle \(bundle.bundlePath)")
        }

        // Also try the installed IM path if Bundle.main pointed at a half-deleted tree.
        if loaded == 0 {
            let fallback = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Input Methods/Ckcsys.app/Contents/Resources/tables", isDirectory: true)
            if FileManager.default.fileExists(atPath: fallback.path) {
                loaded = loadWindowsTables(from: fallback)
                if loaded > 0 {
                    appendLog("Dictionary loaded via installed-path fallback \(fallback.path)")
                }
            }
        }

        if loaded == 0, let seedURL = bundle.url(forResource: "ckc_seed", withExtension: "txt") {
            loaded = loadPlainTextTable(seedURL, buildCharIndex: true)
            sourceDescription = "ckc_seed.txt fallback (\(loaded) entries)"
        }

        if loaded == 0 {
            addSystem("0307", "我")
            addSystem("289449", "縱橫")
            accumulateAssociation(word: "縱橫", pd: 1)
            addSystem("0", "的")
            addSystem("0", "香港")
            accumulateAssociation(word: "香港", pd: 1)
            addSystem("1", "要")
            addSystem("6", "是")
            addSystem("9", "小")
            charPrimaryCode["我"] = "0307"
            charPrimaryCode["縱"] = "2838"
            charPrimaryCode["橫"] = "4498"
            charPrimaryCode["的"] = "0760"
            charPrimaryCode["小"] = "9"
            loaded = 7
            sourceDescription = "hardcoded minimal proofs"
            appendLog("Dictionary FALLBACK hardcoded — tables/seed unavailable (install race or missing Resources/tables)")
        }

        systemEntryCount = loaded
        let userN = loadUserPhrases()
        userEntryCount = userN
        if sourceDescription.isEmpty || sourceDescription == "unloaded" {
            sourceDescription = "tables/ (\(systemEntryCount) system + \(userEntryCount) user)"
        } else if userN > 0 {
            sourceDescription += " + \(userN) user"
        }
        loadPunctuationTable()
        rebuildPrefixIndex()
        rebuildAssociationIndex()
        NSLog("[CKC] Dictionary loaded: %@ punct=%d assocChars=%d", sourceDescription, punctuationList.count, phrasesByFirstChar.count)
        appendLog(String(format: "Dictionary loaded punct=%d desc=%@", punctuationList.count, sourceDescription))
    }

    /// Build prefix → sorted exact keys once. Lookup avoids O(n) key scan per keystroke.
    private func rebuildPrefixIndex() {
        prefixIndex.removeAll(keepingCapacity: true)
        var buckets: [String: [String]] = [:]
        let allKeys = Set(exact.keys).union(userExact.keys)
        for key in allKeys {
            // Index every non-empty prefix of the key
            let chars = Array(key)
            for i in 1...chars.count {
                let p = String(chars[..<i])
                buckets[p, default: []].append(key)
            }
        }
        for (p, keys) in buckets {
            prefixIndex[p] = keys.sorted()
        }
    }

    private func accumulateAssociation(word: String, pd: Int) {
        guard word.count >= 2, let ch = word.first else { return }
        let key = String(ch)
        associationAcc[key, default: []].append((pd, word))
    }

    /// Build first-character → common phrases (聯想). User phrases first (highest pd), then pd desc.
    /// Each pool is stored length-ascending (pd/user order stable within a length) so
    /// `phrasesStarting` can prefix-take / early-exit without re-sorting on every 聯想.
    private func rebuildAssociationIndex() {
        var merged = associationAcc
        for (_, words) in userExact {
            for w in words where w.count >= 2 {
                guard let ch = w.first else { continue }
                merged[String(ch), default: []].append((Int.max / 2, w))
            }
        }
        phrasesByFirstChar.removeAll(keepingCapacity: true)
        for (key, pairs) in merged {
            var seen = Set<String>()
            var out: [String] = []
            for (_, w) in pairs.sorted(by: { $0.0 > $1.0 }) {
                if seen.insert(w).inserted {
                    out.append(w)
                    if out.count >= associationIndexCap { break }
                }
            }
            if !out.isEmpty {
                phrasesByFirstChar[key] = lengthStableSort(out)
            }
        }
        associationAcc.removeAll(keepingCapacity: true)
        NSLog("[CKC] Association index first-chars=%d indexCap=%d showCap=%d", phrasesByFirstChar.count, associationIndexCap, associationCap)
    }

    /// Shorter phrases first; stable within the same length (preserves pd / user priority).
    private func lengthStableSort(_ words: [String]) -> [String] {
        words.enumerated().sorted { a, b in
            if a.element.count != b.element.count { return a.element.count < b.element.count }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Lexicon phrases that start with `prefix` (1+ chars). Continuations only (`word.count > prefix.count`).
    /// Pools are length-presorted at index build; single-char is a prefix take, multi-char scans
    /// with early exit so 聯想 does not re-sort thousands of strings per keystroke.
    func phrasesStarting(with prefix: String, limit: Int? = nil) -> [String] {
        guard !prefix.isEmpty, let ch = prefix.first else { return [] }
        let all = phrasesByFirstChar[String(ch)] ?? []
        let lim = limit ?? associationCap
        if prefix.count == 1 {
            // Index only stores count >= 2; already length-ascending.
            if lim >= all.count { return all }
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

    /// Single-character next steps after `seed` from lexicon continuations
    /// (e.g. seed 中國 + phrase 中國人 → 人). Ranked by how often that 字 continues
    /// `seed` across the given phrases (table frequency only; no invented linguistics).
    func nextCharContinuations(from phrases: [String], seed: String) -> [String] {
        guard !seed.isEmpty else { return [] }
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
            let ca = counts[a] ?? 0
            let cb = counts[b] ?? 0
            if ca != cb { return ca > cb }
            return (order.firstIndex(of: a) ?? 0) < (order.firstIndex(of: b) ?? 0)
        }
    }

    /// Prefer shortest viable suffix of `context` (esp. last 字) for 選詞 (multi-char
    /// phrases only), plus separate single-字 next-char guesses for 選字 (中國→人).
    /// No invented linguistics — only lexicon hits. `seed` is the primary (shortest) hit.
    func bestAssociation(for context: String, maxLen: Int = 6, limit: Int? = nil) -> (seed: String, phrases: [String], nextChars: [String])? {
        let chars = Array(context)
        guard !chars.isEmpty else { return nil }
        let upper = min(chars.count, max(1, maxLen))

        let lim = limit ?? associationCap
        var primarySeed: String?
        var shortPhrases: [String] = []
        var longerPhrases: [String] = []
        var longerSeen = Set<String>()
        var nextChars: [String] = []
        var nextSeen = Set<String>()
        // Shortest → longest so 港… leads before 香港… when context is 香港.
        for len in 1...upper {
            let seed = String(chars[(chars.count - len)...])
            let phrases = phrasesStarting(with: seed, limit: lim).filter { $0.count >= 2 }
            guard !phrases.isEmpty || len >= 2 else { continue }
            if primarySeed == nil {
                if !phrases.isEmpty {
                    primarySeed = seed
                    shortPhrases = phrases
                }
            } else {
                for p in phrases where !shortPhrases.contains(p) && longerSeen.insert(p).inserted {
                    longerPhrases.append(p)
                }
            }
            // Multi-char seeds: next 字 by lexicon continuation frequency (中國→人) → 選字.
            if len >= 2 {
                let wide = phrasesStarting(with: seed, limit: max(lim * 3, 250))
                for ch in nextCharContinuations(from: wide, seed: seed) where nextSeen.insert(ch).inserted {
                    nextChars.append(ch)
                }
            }
        }
        guard let seed = primarySeed, !shortPhrases.isEmpty else { return nil }
        // 選詞: short last-字 phrases, then longer multi-char context (no single 字).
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
        let nc = Array(nextChars.prefix(45))
        return (seed, merged, nc)
    }

    /// Prefer known Windows exports: zimb (singles) before cimb (phrases).
    private func loadWindowsTables(from dir: URL) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return 0
        }
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.lastPathComponent.lowercased(), $0) })

        var total = 0
        let preferredOrder = [
            "cht_zimb_vista.tsv",
            "cht_cimb_vista.tsv",
            "cht_allzi_vista.tsv"
        ]
        var consumed = Set<String>()
        for name in preferredOrder {
            if let url = byName[name] {
                let isZimb = name.contains("zimb")
                total += loadPlainTextTable(url, buildCharIndex: isZimb || name.contains("allzi"))
                consumed.insert(name)
            }
        }
        // Any other .tsv/.txt/.cin
        for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent.lowercased()
            if name.hasPrefix(".") || name == "readme.txt" { continue }
            if consumed.contains(name) { continue }
            if name.hasSuffix(".cin") {
                total += loadCIN(url)
            } else if name.hasSuffix(".txt") || name.hasSuffix(".tsv") || name.hasSuffix(".table") || name.hasSuffix(".dic") {
                total += loadPlainTextTable(url, buildCharIndex: false)
            }
        }
        if total > 0 {
            sourceDescription = "tables/ (\(total) system entries; zimb+cimb Windows)"
        }
        return total
    }

    @discardableResult
    private func loadPlainTextTable(_ url: URL, buildCharIndex: Bool) -> Int {
        guard let data = try? String(contentsOf: url, encoding: .utf8) else {
            NSLog("[CKC] Failed to read %@", url.path)
            return 0
        }
        var n = 0
        var isHeaderChecked = false
        var codeIdx = 0
        var wordIdx = 1
        // For char primary: track best (len4 preferred, then longer, then lower xh)
        var bestMeta: [String: (code: String, len: Int, xh: Int, jm: Bool)] = [:]

        for line in data.split(whereSeparator: \.isNewline) {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            if s.isEmpty || s.hasPrefix("#") || s.hasPrefix("//") { continue }

            let cols: [String]
            if s.contains("\t") {
                cols = s.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            } else {
                cols = s.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            }
            guard cols.count >= 2 else { continue }

            if !isHeaderChecked {
                isHeaderChecked = true
                let lower = cols.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let si = lower.firstIndex(of: "srm"), let hi = lower.firstIndex(of: "hz") {
                    codeIdx = si
                    wordIdx = hi
                    continue // skip header
                }
                // No header — fall through and parse this line
            }

            guard codeIdx < cols.count, wordIdx < cols.count else { continue }
            let code = cols[codeIdx].trimmingCharacters(in: .whitespaces)
            let word = cols[wordIdx].trimmingCharacters(in: .whitespaces)
            guard !code.isEmpty, !word.isEmpty, code.allSatisfy({ $0.isNumber }) else { continue }

            let pd: Int
            if cols.count > 2, let v = Int(cols[2].trimmingCharacters(in: .whitespaces)) {
                pd = v
            } else {
                pd = 0
            }
            addSystem(code, word)
            if word.count >= 2 {
                accumulateAssociation(word: word, pd: pd)
            }
            n += 1

            if buildCharIndex, word.count == 1 {
                let jm: Bool
                if cols.count > 5 {
                    jm = cols[5].trimmingCharacters(in: .whitespaces) == "1"
                } else {
                    jm = code.count <= 2
                }
                let xh: Int
                if cols.count > 3, let v = Int(cols[3].trimmingCharacters(in: .whitespaces)) {
                    xh = v
                } else {
                    xh = n
                }
                let len = code.count
                if let cur = bestMeta[word] {
                    // Prefer non-简码; then length==4; then longer; then lower xh (→ 2838 for 縱, 333 for 意)
                    let better: Bool
                    if cur.jm && !jm {
                        better = true
                    } else if cur.jm == jm {
                        if !jm && len == 4 && cur.len != 4 {
                            better = true
                        } else if !jm && cur.len == 4 && len != 4 {
                            better = false
                        } else if len > cur.len && cur.len != 4 {
                            better = true
                        } else if len == cur.len && xh < cur.xh {
                            better = true
                        } else {
                            better = false
                        }
                    } else {
                        better = false
                    }
                    if better {
                        bestMeta[word] = (code, len, xh, jm)
                    }
                } else {
                    bestMeta[word] = (code, len, xh, jm)
                }
            }
        }

        if buildCharIndex {
            for (ch, meta) in bestMeta {
                // Only overwrite if we don't have a non-jm yet, or this is better
                if let existing = charPrimaryCode[ch] {
                    let existJm = existing.count <= 2
                    if existJm && !meta.jm {
                        charPrimaryCode[ch] = meta.code
                    } else if !existJm && !meta.jm && meta.len == 4 && existing.count != 4 {
                        charPrimaryCode[ch] = meta.code
                    } else if !existJm && !meta.jm && meta.len == existing.count {
                        // keep lower xh already chosen in bestMeta pass — replace
                        charPrimaryCode[ch] = meta.code
                    }
                } else {
                    charPrimaryCode[ch] = meta.code
                }
            }
            // Direct assign from bestMeta (authoritative for this file)
            for (ch, meta) in bestMeta {
                charPrimaryCode[ch] = meta.code
            }
        }

        NSLog("[CKC] Loaded %d rows from %@ (charIndex=%d)", n, url.lastPathComponent, buildCharIndex ? charPrimaryCode.count : -1)
        return n
    }

    @discardableResult
    private func loadCIN(_ url: URL) -> Int {
        guard let data = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        var inCharDef = false
        var n = 0
        for line in data.split(whereSeparator: \.isNewline) {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            if s.isEmpty || s.hasPrefix("#") { continue }
            let lower = s.lowercased()
            if lower.hasPrefix("%chardef") {
                inCharDef = lower.contains("begin")
                continue
            }
            if !inCharDef { continue }
            let parts = s.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 2 else { continue }
            let code = parts[0]
            let word = parts[1]
            guard code.allSatisfy({ $0.isNumber }) else { continue }
            addSystem(code, word)
            if word.count >= 2 { accumulateAssociation(word: word, pd: 0) }
            n += 1
        }
        NSLog("[CKC] Loaded %d .cin chardef rows from %@", n, url.lastPathComponent)
        return n
    }

    // MARK: - User phrases

    @discardableResult
    func loadUserPhrases() -> Int {
        let url = userPhrasesURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? String(contentsOf: url, encoding: .utf8) else {
            return 0
        }
        userExact.removeAll()
        var n = 0
        for line in data.split(whereSeparator: \.isNewline) {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            if s.isEmpty || s.hasPrefix("#") { continue }
            let parts = s.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let code = parts[0].trimmingCharacters(in: .whitespaces)
            let phrase = parts[1].trimmingCharacters(in: .whitespaces)
            guard !code.isEmpty, !phrase.isEmpty, code.allSatisfy({ $0.isNumber }), code.count <= 6 else { continue }
            addUser(code, phrase)
            n += 1
        }
        NSLog("[CKC] Loaded %d user phrases from %@", n, url.path)
        return n
    }

    /// Append/update user phrase and persist. Returns nil on success, or error message.
    @discardableResult
    func addUserPhrase(code: String, phrase: String) -> String? {
        let code = code.trimmingCharacters(in: .whitespaces)
        let phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return "詞語不能為空" }
        guard !code.isEmpty, code.allSatisfy({ $0.isNumber }), code.count <= 6 else {
            return "編碼須為 1–6 位數字"
        }
        addUser(code, phrase)
        if let err = persistUserPhrases() { return err }
        // Association: keep length-ascending pool; user phrase leads its length group.
        if phrase.count >= 2, let ch = phrase.first {
            let key = String(ch)
            var list = phrasesByFirstChar[key] ?? []
            if let idx = list.firstIndex(of: phrase) { list.remove(at: idx) }
            let insertAt = list.firstIndex { $0.count >= phrase.count } ?? list.count
            list.insert(phrase, at: insertAt)
            if list.count > associationIndexCap {
                // Cap must drop longest/lowest-priority tail while staying length-sorted.
                list = Array(list.prefix(associationIndexCap))
            }
            phrasesByFirstChar[key] = list
        }
        // Cheap incremental prefix index update for this code
        let chars = Array(code)
        for i in 1...chars.count {
            let p = String(chars[..<i])
            var keys = prefixIndex[p] ?? []
            if !keys.contains(code) {
                keys.append(code)
                keys.sort()
                prefixIndex[p] = keys
            }
        }
        userEntryCount = userExact.values.reduce(0) { $0 + $1.count }
        NSLog("[CKC] User phrase saved %@ → %@", code, phrase)
        return nil
    }

    private func persistUserPhrases() -> String? {
        let url = userPhrasesURL
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var lines: [String] = [
                "# CKC 縱橫 user phrases — code<TAB>phrase",
                "# Edit/remove lines here; restart input source or re-Add to reload.",
                "# Auto-coding: 1→full; 2→3+3; 3→2+2+2; 4→2+1+1+2; 5+→2+1+1+1+1 (max 6)."
            ]
            for code in userExact.keys.sorted() {
                for phrase in userExact[code] ?? [] {
                    lines.append("\(code)\t\(phrase)")
                }
            }
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return "無法寫入 \(url.path): \(error.localizedDescription)"
        }
    }

    func revealUserPhrasesInFinder() {
        let url = userPhrasesURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = persistUserPhrases()
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Phrase auto-code (Windows CKC rules)

    /// Compute CKC code for a phrase from per-character primary codes.
    /// Rules: 1→full; 2→3+3; 3→2+2+2; 4→2+1+1+2; 5+→2+1+1+1+1; max 6 digits.
    /// Missing characters return nil and list them in `missing`.
    func computeCode(forPhrase phrase: String, missing: inout [String]) -> String? {
        missing.removeAll()
        let chars = phrase.map { String($0) }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !chars.isEmpty else { return nil }

        var primaries: [String] = []
        for ch in chars {
            if let c = charPrimaryCode[ch] {
                primaries.append(c)
            } else {
                missing.append(ch)
            }
        }
        if !missing.isEmpty { return nil }

        let n = primaries.count
        let slices: [Int]
        switch n {
        case 1: slices = [6]
        case 2: slices = [3, 3]
        case 3: slices = [2, 2, 2]
        case 4: slices = [2, 1, 1, 2]
        default: slices = [2, 1, 1, 1, 1] // first 5 chars
        }

        var out = ""
        let take = min(slices.count, primaries.count)
        for i in 0..<take {
            let code = primaries[i]
            let need = slices[i]
            let chunk = String(code.prefix(need)) // short codes: take all available, no zero-pad
            out += chunk
        }
        if out.count > 6 { out = String(out.prefix(6)) }
        return out.isEmpty ? nil : out
    }

    func computeCode(forPhrase phrase: String) -> String? {
        var missing: [String] = []
        return computeCode(forPhrase: phrase, missing: &missing)
    }

    // MARK: - Lookup

    enum CandidateKind {
        case all
        case characters  // 單字 — Windows "/"
        case phrases     // 詞組 — Windows "*"
    }

    /// True when some lexicon key is strictly longer than `code` and shares that prefix
    /// (i.e. typing another digit can still narrow toward a longer code).
    func hasLongerCode(for code: String) -> Bool {
        guard !code.isEmpty else { return true }
        guard let keys = prefixIndex[code] else { return false }
        return keys.contains { $0.count > code.count }
    }

    /// True when a **user-added** phrase key is strictly longer than `code` and shares
    /// that prefix. Stock longer keys (e.g. 061770 under 06177) do NOT count — only
    /// userExact overrides shorter auto-選詞 (Andrew 0.2.25).
    func hasLongerUserCode(for code: String) -> Bool {
        guard !code.isEmpty else { return true }
        for key in userExact.keys where key.count > code.count && key.hasPrefix(code) {
            return true
        }
        return false
    }

    /// True when any user/system key equals `prefix` or starts with it (prefix index hit).
    /// Used while *composing* (lookKind == .all) so a digit that continues a longer code
    /// (5883+4 → 58834) appends. Never consulted once 選詞/選字 is armed — pick wins.
    func hasCode(withPrefix prefix: String) -> Bool {
        guard !prefix.isEmpty else { return true }
        guard let keys = prefixIndex[prefix] else { return false }
        return !keys.isEmpty
    }

    /// True when a **user-added** key equals `prefix` or starts with it.
    /// Compose-over-pick while still in .all (before 選詞) may use this so stock longer
    /// keys like 061771 under 06177 do not block one-shot auto pick of 自己.
    func hasUserCode(withPrefix prefix: String) -> Bool {
        guard !prefix.isEmpty else { return true }
        for key in userExact.keys where key == prefix || key.hasPrefix(prefix) {
            return true
        }
        return false
    }

    /// True when `code` itself has at least one multi-character (詞) entry in user or system lexicon.
    /// Auto-選詞 uses this when stock longer keys exist but no user longer code
    /// (e.g. 06177 → 自己). User longer codes override via hasLongerUserCode.
    func hasExactPhrase(for code: String) -> Bool {
        guard !code.isEmpty else { return false }
        if let userHits = userExact[code], userHits.contains(where: { $0.count >= 2 }) {
            return true
        }
        if let sysHits = exact[code], sysHits.contains(where: { $0.count >= 2 }) {
            return true
        }
        return false
    }

    /// True when `phrase` is a 詞 stored exactly at `code` (not a longer-key prefix hit in the UI list).
    func isListedExactPhrase(_ phrase: String, atCode code: String) -> Bool {
        guard phrase.count >= 2 else { return false }
        if let userHits = userExact[code], userHits.contains(phrase) { return true }
        if let sysHits = exact[code], sysHits.contains(phrase) { return true }
        return false
    }

    /// Proper shorter prefixes of `code` that already have an exact 詞 (≥2 chars) in user or system.
    /// Save-time awareness only — shorter 詞 are normal CKC; typing still composes past them
    /// when `hasCode(withPrefix:)` says the longer code exists (see 0.2.22).
    func shorterExactPhrases(for code: String) -> [(code: String, samples: [String])] {
        let code = code.trimmingCharacters(in: .whitespaces)
        guard code.count >= 2, code.allSatisfy({ $0.isNumber }) else { return [] }
        var out: [(code: String, samples: [String])] = []
        let chars = Array(code)
        for i in 1..<chars.count {
            let p = String(chars[..<i])
            var samples: [String] = []
            var seen = Set<String>()
            for w in (userExact[p] ?? []) where w.count >= 2 {
                if seen.insert(w).inserted { samples.append(w) }
            }
            for w in (exact[p] ?? []) where w.count >= 2 {
                if seen.insert(w).inserted { samples.append(w) }
            }
            if !samples.isEmpty {
                out.append((code: p, samples: Array(samples.prefix(3))))
            }
        }
        return out
    }

    /// Candidates: user phrases first, then exact system, then prefix matches.
    func candidates(for code: String, kind: CandidateKind = .all) -> [String] {
        guard !code.isEmpty else { return [] }
        var seen = Set<String>()
        var out: [String] = []

        func accept(_ word: String) -> Bool {
            switch kind {
            case .all: return true
            case .characters: return word.count == 1
            case .phrases: return word.count >= 2
            }
        }

        if let userHits = userExact[code] {
            for c in userHits where accept(c) && seen.insert(c).inserted { out.append(c) }
        }
        if let exactHits = exact[code] {
            for c in exactHits where accept(c) && seen.insert(c).inserted { out.append(c) }
        }
        // Prefix association via prebuilt index (skip exact key itself)
        if let keys = prefixIndex[code] {
            for key in keys where key != code {
                if out.count >= prefixResultCap { break }
                if let uh = userExact[key] {
                    for c in uh where accept(c) && seen.insert(c).inserted {
                        out.append(c)
                        if out.count >= prefixResultCap { break }
                    }
                }
                if out.count >= prefixResultCap { break }
                for c in exact[key] ?? [] where accept(c) && seen.insert(c).inserted {
                    out.append(c)
                    if out.count >= prefixResultCap { break }
                }
            }
        }
        return out
    }

    // MARK: - Internals

    private func addSystem(_ code: String, _ word: String) {
        var list = exact[code] ?? []
        if !list.contains(word) {
            list.append(word)
            exact[code] = list
        }
    }

    private func addUser(_ code: String, _ word: String) {
        var ulist = userExact[code] ?? []
        if !ulist.contains(word) {
            ulist.insert(word, at: 0)
            userExact[code] = ulist
        }
        // Also surface in exact for prefix enumeration, but candidates() already prefers userExact
        var list = exact[code] ?? []
        if let idx = list.firstIndex(of: word) {
            list.remove(at: idx)
        }
        list.insert(word, at: 0)
        exact[code] = list
    }

    /// Load Resources/tables/cht_punctuation.tsv (xh\thz), sorted by xh.
    func loadPunctuationTable() {
        punctuationList = []
        let bundle = lexiconBundle()
        var url = bundle.resourceURL?
            .appendingPathComponent("tables", isDirectory: true)
            .appendingPathComponent("cht_punctuation.tsv")
        if url == nil || !FileManager.default.fileExists(atPath: url!.path) {
            url = bundle.url(forResource: "cht_punctuation", withExtension: "tsv", subdirectory: "tables")
        }
        if url == nil || !FileManager.default.fileExists(atPath: url!.path) {
            let fb = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Input Methods/Ckcsys.app/Contents/Resources/tables/cht_punctuation.tsv")
            if FileManager.default.fileExists(atPath: fb.path) { url = fb }
        }
        guard let url = url, let text = try? String(contentsOf: url, encoding: .utf8) else {
            punctuationList = ["，", "。", "、", "：", "；", "？", "「", "」", "！",
                               "…", "‘", "’", "（", "）", "〔", "〕", "｛", "｝",
                               "《", "》", "─", "‧", "“", "”", "『", "』", "〈", "〉", "【", "】"]
            NSLog("[CKC] punctuation fallback (%d)", punctuationList.count)
            return
        }
        var pairs: [(Int, String)] = []
        for (i, line) in text.split(whereSeparator: \.isNewline).enumerated() {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            if s.isEmpty { continue }
            if i == 0 && s.lowercased().hasPrefix("xh") { continue }
            let cols = s.split(separator: "\t", maxSplits: 1).map(String.init)
            guard cols.count >= 2, let n = Int(cols[0].trimmingCharacters(in: .whitespaces)) else { continue }
            let hz = cols[1].trimmingCharacters(in: .whitespaces)
            if !hz.isEmpty { pairs.append((n, hz)) }
        }
        pairs.sort { $0.0 < $1.0 }
        punctuationList = pairs.map { $0.1 }
        NSLog("[CKC] punctuation loaded %d from %@", punctuationList.count, url.lastPathComponent)
    }

    /// Wildcard "?" matches any single digit in code (Windows 萬能鍵 / Num Lock).
    /// Exact-length keys first (`8?9` → 819/849/879/889/899 incl. 策…), then longer
    /// codes that share the pattern as a prefix. Cap is on *candidates*, not raw keys —
    /// otherwise phrase keys like 809xxx starve 選字 (889 was index ~547 of 768).
    /// Uses `wildcardResultCap` (not `prefixResultCap`) so busy patterns like `4?` /
    /// `3?3` still return every exact-length 選字 for paging.
    func candidatesWildcard(for pattern: String, kind: CandidateKind = .all) -> [String] {
        if !pattern.contains("?") {
            return candidates(for: pattern, kind: kind)
        }
        let pats = Array(pattern)
        let plen = pats.count
        guard plen > 0 else { return [] }

        func matches(_ key: String) -> Bool {
            let ks = Array(key)
            guard ks.count >= plen else { return false }
            for i in 0..<plen {
                if pats[i] != "?" && pats[i] != ks[i] { return false }
            }
            return true
        }

        let allKeys = Set(exact.keys).union(userExact.keys)
        let exactLen = allKeys.filter { $0.count == plen && matches($0) }.sorted()
        let longer = allKeys.filter { $0.count > plen && matches($0) }.sorted {
            if $0.count != $1.count { return $0.count < $1.count }
            return $0 < $1
        }

        var out: [String] = []
        var seen = Set<String>()
        for k in exactLen + longer {
            let merged = (userExact[k] ?? []) + (exact[k] ?? [])
            let list: [String]
            switch kind {
            case .all: list = merged
            case .characters: list = merged.filter { $0.count == 1 }
            case .phrases: list = merged.filter { $0.count > 1 }
            }
            for c in list where seen.insert(c).inserted {
                out.append(c)
                if out.count >= wildcardResultCap { return out }
            }
        }
        return out
    }

}
