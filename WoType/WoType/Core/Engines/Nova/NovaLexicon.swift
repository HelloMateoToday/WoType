//
//  NovaLexicon.swift
//  WoType
//
//  把万象拼音 zrm-fuzhu 版的词库（CC BY 4.0）转成 Nova 的编码。照 engine/nova/tools/wx2nova.py 写，
//  输出和它逐条一样（scripts 里有比对的办法）：
//
//    万象：货号\thuò;bh hào;kk\t401    带声调全拼；一个字有几个辅助码时用逗号隔开
//    Nova：货号\tho;bh hk;kk\t401       自然码双拼;辅助码。一个词里有字带多个辅助码时展开成多条，每个词最多 4 条
//
//  另外生成简拼表 nova_wx_jp.dict.yaml（音节后面加 ~、不带辅助码），主词典用 import_tables 引入，全拼的简拼只查它。
//  还有英文候选用的 nova_english.txt（lua/wotype_english.lua 读）：万象的英文词库 en.dict.yaml 里每个词，
//  连同拼音正好是这串字母的最常用中文词（全拼，或者最后一个字只打声母：hand → 邯郸、bus → 不是）和它的词频，
//  照微信输入法的规则决定英文排第几。
//  在 WoType --nova-build 子进程里跑（NovaData 下载词库后），内存不留在输入法进程。
//

import Foundation

nonisolated enum NovaLexicon {

    /// 万象词库里转换的 7 张表（wx2nova.py 的调用参数，Nova 上游 setup-wanxiang.sh 的 TABLES）
    static let tables = ["zi.pro", "jichu.pro", "cuoyin.pro", "duoyin.pro", "diming.pro", "mingren.pro", "yiren.pro"]
    static let name = "nova_wx"
    private static let maxCombos = 4

    private static let finals: [String: String] = [
        "iu": "q", "ia": "w", "ua": "w", "uan": "r", "van": "r", "ue": "t", "ve": "t",
        "ing": "y", "uai": "y", "uo": "o", "o": "o", "un": "p", "vn": "p", "ong": "s",
        "iong": "s", "iang": "d", "uang": "d", "en": "f", "eng": "g", "ang": "h",
        "an": "j", "ao": "k", "ai": "l", "ei": "z", "ie": "x", "iao": "c", "ui": "v",
        "v": "v", "ou": "b", "in": "n", "ian": "m", "a": "a", "e": "e", "i": "i", "u": "u",
    ]
    /// 没有声母的音节。万象把「嗯」「呣」标成没有韵母的 n、ng、m，双拼里没有这种音节，按习惯的打法放
    private static let zero: [String: String] = [
        "a": "aa", "ai": "ai", "an": "an", "ang": "ah", "ao": "ao", "e": "ee", "ei": "ei",
        "en": "en", "eng": "eg", "er": "er", "o": "oo", "ou": "ou", "n": "en", "ng": "en", "m": "mu",
    ]

    /// 无调全拼（ü 写作 v）转自然码双拼；转不了是 nil
    static func shuangpin(_ py: String) -> String? {
        if let code = zero[py] { return code }
        for (initial, key) in [("zh", "v"), ("ch", "i"), ("sh", "u")] where py.hasPrefix(initial) {
            return finals[String(py.dropFirst(2))].map { key + $0 }
        }
        guard let initial = py.first else { return nil }
        // ju、que、yuan 里的 u 是 ü：自然码照样打 u，不用另外转
        return finals[String(py.dropFirst())].map { String(initial) + $0 }
    }

    /// 去掉声调，ü 写成 v，小写（Python 的 NFD 之后去掉组合字符）
    static func detone(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var afterU = false
        for scalar in text.decomposedStringWithCanonicalMapping.unicodeScalars {
            // 分解之后 ü 是 u 加组合分音符 U+0308
            if scalar == "\u{0308}", afterU {
                out.removeLast()
                out.append("v")
                afterU = false
                continue
            }
            afterU = scalar == "u" || scalar == "U"
            if scalar.properties.canonicalCombiningClass != .notReordered { continue }
            out.append(scalar)
        }
        return String(out).lowercased()
    }

    /// 一个词的编码转成 Nova 的几种写法（最多 4 种）；转不了是 nil。pinyin 里放每个字的无调全拼
    static func convert(_ code: Substring, pinyin: inout [String]) -> [String]? {
        var alternatives: [[String]] = []
        pinyin.removeAll(keepingCapacity: true)
        for syllable in code.split(separator: " ", omittingEmptySubsequences: false) {
            let parts = syllable.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            let py = detone(String(parts[0]))
            pinyin.append(py)
            guard let sp = shuangpin(py), sp.count == 2 else { return nil }
            let aux: [Substring] = parts.count > 1
                ? parts[1].split(separator: ",", omittingEmptySubsequences: false).filter { $0.count == 2 } : []
            alternatives.append(aux.isEmpty ? [sp] : aux.map { "\(sp);\($0)" })
        }
        // itertools.product 的顺序：最后一个音节变得最快
        var result: [String] = []
        var index = [Int](repeating: 0, count: alternatives.count)
        while result.count < maxCombos {
            result.append(zip(alternatives, index).map { $0[$1] }.joined(separator: " "))
            var k = alternatives.count - 1
            while k >= 0 {
                index[k] += 1
                if index[k] < alternatives[k].count { break }
                index[k] = 0
                k -= 1
            }
            if k < 0 { break }
        }
        return result
    }

    struct Counts {
        var entries = 0
        var skipped = 0
        var abbreviations = 0
    }

    /// dicts 是万象词库解出来的 dicts/ 目录；在 output 里写 nova_wx.dict.yaml、nova_wx_jp.dict.yaml
    static func convert(dicts: URL, into output: URL) throws -> Counts {
        var counts = Counts()
        let notice = "# 由 WoType（NovaLexicon.swift，照 Nova 的 wx2nova.py）从万象拼音 zrm-fuzhu 词库生成（CC-BY-4.0），不要手改。\n"
        let main = try Writer(output.appendingPathComponent("\(name).dict.yaml"))
        main.write("\(notice)---\nname: \(name)\nversion: \"wx\"\nsort: by_weight\nuse_preset_vocabulary: false\n"
                   + "import_tables:\n  - \(name)_jp\n...\n")
        var seen = Set<String>()
        // 英文词库：小写的字母串 → 各种写法和词频；拼音对得上的最常用中文词
        var english = loadEnglish(dicts.appendingPathComponent("en.dict.yaml"))
        var chinese: [String: (word: Substring, weight: Int)] = [:]
        var pinyin: [String] = []
        // 简拼表：词 + 不带辅助码的编码 → 这个词各条里最大的词频（词频是 0 的不收），按第一次出现的顺序写
        var abbreviated: [String: Int] = [:]
        var order: [String] = []
        for table in tables {
            let data = try Data(contentsOf: dicts.appendingPathComponent("\(table).dict.yaml"))
            let text = String(decoding: data, as: UTF8.self)
            var body = false
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if !body {
                    body = line.hasPrefix("...")
                    continue
                }
                if line.hasPrefix("#") || !line.contains("\t") { continue }
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                let word = parts[0], code = parts[1]
                let weight = parts.count > 2 ? parts[2] : "0"
                guard let codes = convert(code, pinyin: &pinyin), !codes.isEmpty else {
                    counts.skipped += 1
                    continue
                }
                // 万象有几条词频写成 6N 这样，librime 只读开头的数字，这里照做
                let count = Int(weight.prefix { $0.isASCII && $0.isNumber }) ?? 0
                if pinyin.count >= 2, !english.isEmpty {
                    let full = pinyin.joined()
                    let last = pinyin[pinyin.count - 1]
                    let head = pinyin.dropLast().joined()
                    // 最后一个字只打声母；zh ch sh 也能只打 z c s（Nova 的全拼简拼）：bus → 不是
                    var keys = [full, head + String(last.prefix(1))]
                    if let retroflex = ["zh", "ch", "sh"].first(where: { last.hasPrefix($0) }) { keys.append(head + retroflex) }
                    for key in keys where english[key] != nil {
                        if count > chinese[key]?.weight ?? 0 { chinese[key] = (word, count) }
                    }
                }
                for c in codes {
                    let key = "\(word)\t\(c)"
                    guard seen.insert(key).inserted else { continue }
                    main.write("\(key)\t\(weight)\n")
                    counts.entries += 1
                    // 只算写进主词典的条目，简拼表的词频才和主词典一致
                    let abbreviation = "\(word)\t" + c.split(separator: " ").map { $0.split(separator: ";")[0] + "~" }.joined(separator: " ")
                    if let old = abbreviated[abbreviation] {
                        if old < count { abbreviated[abbreviation] = count }
                    } else if count > 0 {
                        abbreviated[abbreviation] = count
                        order.append(abbreviation)
                    }
                }
            }
        }
        try main.close()
        let jp = try Writer(output.appendingPathComponent("\(name)_jp.dict.yaml"))
        jp.write("\(notice)---\nname: \(name)_jp\nversion: \"wx\"\nsort: by_weight\nuse_preset_vocabulary: false\n...\n")
        for key in order { jp.write("\(key)\t\(abbreviated[key] ?? 0)\n") }
        try jp.close()
        counts.abbreviations = order.count
        try writeEnglish(&english, chinese: chinese, to: output.appendingPathComponent("nova_english.txt"))
        return counts
    }

    /// 英文词库的一个词：各种写法（按显示顺序）和最大的词频
    struct EnglishWord {
        var forms: [(text: String, weight: Int)] = []
        var weight: Int { forms.map(\.weight).max() ?? 0 }
    }

    /// en.dict.yaml：写法\t编码\t词频。只收编码全是字母的，键是小写的编码。没有这个文件时是空的
    static func loadEnglish(_ url: URL) -> [String: EnglishWord] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        var words: [String: EnglishWord] = [:]
        var body = false
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if !body {
                body = line.hasPrefix("...")
                continue
            }
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 2, !parts[0].hasPrefix("#") else { continue }
            let key = parts[1].lowercased()
            guard key.count >= 2, key.allSatisfy({ $0 >= "a" && $0 <= "z" }) else { continue }
            let weight = parts.count > 2 ? Int(parts[2].prefix { $0.isASCII && $0.isNumber }) ?? 0 : 0
            words[key, default: EnglishWord()].forms.append((String(parts[0]), weight))
        }
        return words
    }

    /// nova_english.txt：小写的字母串\t写法（逗号隔开，按显示顺序，最多 3 个）\t英文词频\t中文词\t中文词频，按字母串排序（Lua 二分查找补全）。
    /// 写法的顺序：词频高的在前；一样高时首字母大写的（English）、小写的（ok）、全大写的（OK）
    static func writeEnglish(_ english: inout [String: EnglishWord], chinese: [String: (word: Substring, weight: Int)],
                             to url: URL) throws {
        func rank(_ text: String) -> Int {
            if text == text.lowercased() { return 1 }
            if text == text.uppercased() { return 2 }
            return 0
        }
        let out = try Writer(url)
        out.write("# 由 WoType（NovaLexicon.swift）从万象拼音的英文词库和 zrm-fuzhu 词库生成（CC-BY-4.0），不要手改。\n")
        for key in english.keys.sorted() {
            guard let word = english[key] else { continue }
            var seen = Set<String>()
            let forms = word.forms
                .sorted { $0.weight != $1.weight ? $0.weight > $1.weight : rank($0.text) < rank($1.text) }
                .map(\.text).filter { !$0.contains(",") && seen.insert($0).inserted }.prefix(3)
            let rival = chinese[key]
            out.write("\(key)\t\(forms.joined(separator: ","))\t\(word.weight)\t\(rival.map { String($0.word) } ?? "")\t\(rival?.weight ?? 0)\n")
        }
        try out.close()
    }

    /// 攒够 1 MB 写一次
    private final class Writer {
        private let handle: FileHandle
        private var buffer = Data()

        init(_ url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
        }

        func write(_ text: String) {
            buffer.append(contentsOf: text.utf8)
            if buffer.count >= 1 << 20 { flush() }
        }

        private func flush() {
            handle.write(buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        func close() throws {
            flush()
            try handle.close()
        }
    }
}
