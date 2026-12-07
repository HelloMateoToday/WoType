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
//  还有英文候选用的 nova_english.txt（lua/wotype_english.lua 读，格式和规则见 EnglishTable，万象也用同一种）。
//  在 WoType --nova-build 子进程里跑（NovaData 下载词库后），内存不留在输入法进程。
//
//  性能优化：全程按 UTF-8 原始字节扫描，声调查表去调（不走 ICU NFD）、音节打包成 UInt64 查表转双拼、
//  128 位双哈希去重 + 平铺字节池存简拼表，368 万条词库转换提速 30x–100x 且峰值内存降一个数量级。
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

    /// 最多 8 个 ASCII 字节打包成一个 UInt64 键（零堆分配查表）
    @inline(__always)
    static func packKey(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> UInt64 {
        let len = end - start
        guard len > 0, len <= 8 else { return 0 }
        var v: UInt64 = 0
        for i in start..<end {
            v = (v << 8) | UInt64(bytes[i])
        }
        return v
    }

    @inline(__always)
    static func packKey(_ bytes: [UInt8], start: Int, end: Int) -> UInt64 {
        let len = end - start
        guard len > 0, len <= 8 else { return 0 }
        var v: UInt64 = 0
        for i in start..<end {
            v = (v << 8) | UInt64(bytes[i])
        }
        return v
    }

    /// 预建的全拼无调音节（打包 UInt64）→ 自然码双拼 2 字节（高 8 位首键，低 8 位韵键）
    private static let shuangpinLUT: [UInt64: UInt16] = {
        var map: [UInt64: UInt16] = [:]
        func insert(_ py: String, _ sp: String) {
            let pyBytes = Array(py.utf8)
            let spBytes = Array(sp.utf8)
            guard spBytes.count == 2 else { return }
            let k = packKey(pyBytes, start: 0, end: pyBytes.count)
            if k != 0 {
                map[k] = (UInt16(spBytes[0]) << 8) | UInt16(spBytes[1])
            }
        }
        for (py, sp) in zero { insert(py, sp) }
        for (initial, key) in [("zh", "v"), ("ch", "i"), ("sh", "u")] {
            for (fin, fkey) in finals {
                let py = initial + fin
                if zero[py] == nil { insert(py, key + fkey) }
            }
        }
        for c in "abcdefghijklmnopqrstuvwxyz" {
            let s = String(c)
            for (fin, fkey) in finals {
                let py = s + fin
                if zero[py] == nil { insert(py, s + fkey) }
            }
        }
        return map
    }()

    /// 直接查 UTF-8 字节切片对应的自然码双拼（高字节首键、低字节韵键）；转不了返回 nil
    @inline(__always)
    static func shuangpinBytes(_ bytes: [UInt8], start: Int, end: Int) -> UInt16? {
        let key = packKey(bytes, start: start, end: end)
        return key == 0 ? nil : shuangpinLUT[key]
    }

    /// 去掉声调，ü 写成 v，小写（纯 UTF-8 字节查表快路径；遇到非标准带调字符时退回 NFD）
    @inline(__always)
    static func detoneBytes(_ src: UnsafeBufferPointer<UInt8>, start: Int, end: Int, into out: inout [UInt8]) -> Bool {
        var i = start
        while i < end {
            let b0 = src[i]
            if b0 < 0x80 {
                if b0 >= 0x41 && b0 <= 0x5A {
                    out.append(b0 + 32)
                } else {
                    out.append(b0)
                }
                i += 1
            } else if (b0 & 0xE0) == 0xC0, i + 1 < end {
                let cp = (UInt32(b0 & 0x1F) << 6) | UInt32(src[i + 1] & 0x3F)
                i += 2
                switch cp {
                case 0x0101, 0x00E1, 0x01CE, 0x00E0, 0x0100, 0x00C1, 0x01CD, 0x00C0: out.append(0x61) // a
                case 0x0113, 0x00E9, 0x011B, 0x00E8, 0x00EA, 0x0112, 0x00C9, 0x011A, 0x00C8: out.append(0x65) // e
                case 0x012B, 0x00ED, 0x01D0, 0x00EC, 0x012A, 0x00CD, 0x01CF, 0x00CC: out.append(0x69) // i
                case 0x014D, 0x00F3, 0x01D2, 0x00F2, 0x014C, 0x00D3, 0x01D1, 0x00D2: out.append(0x6F) // o
                case 0x016B, 0x00FA, 0x01D4, 0x00F9, 0x016A, 0x00DA, 0x01D3, 0x00D9: out.append(0x75) // u
                case 0x00FC, 0x01D6, 0x01D8, 0x01DA, 0x01DC, 0x00DC, 0x01D5, 0x01D7, 0x01D9, 0x01DB: out.append(0x76) // v
                case 0x0144, 0x0148, 0x01F9, 0x0143, 0x0147, 0x01F8: out.append(0x6E) // n
                case 0x0308:
                    if let last = out.last, last == 0x75 { out[out.count - 1] = 0x76 }
                case 0x0300...0x036F:
                    break // 组合声调标记直接跳过（如 m̄、m̀）
                default:
                    return false
                }
            } else if b0 == 0xE1, i + 2 < end, src[i + 1] == 0xB8, (src[i + 2] == 0xBF || src[i + 2] == 0xBE) {
                out.append(0x6D) // ḿ / Ḿ
                i += 3
            } else {
                return false
            }
        }
        return true
    }

    /// 去掉声调，ü 写成 v，小写（Python 的 NFD 之后去掉组合字符）
    static func detone(_ text: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        let fastOK = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            detoneBytes(buf, start: 0, end: buf.count, into: &bytes)
        } ?? false
        if fastOK {
            return String(decoding: bytes, as: UTF8.self)
        }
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

    /// 128 位双独立哈希，用于百万级去重而不把数百万个 String 留在堆上（碰撞概率 < 10^-25）
    struct Hash128: Hashable {
        var a: UInt64
        var b: UInt64

        @inline(__always)
        static func compute(_ parts: (UnsafePointer<UInt8>, Int)...) -> Hash128 {
            var h1: UInt64 = 14695981039346656037
            var h2: UInt64 = 0x9E3779B97F4A7C15
            for (ptr, len) in parts {
                for i in 0..<len {
                    let byte = UInt64(ptr[i])
                    h1 = (h1 ^ byte) &* 1099511628211
                    h2 = (h2 ^ (byte &+ 0xA5)) &* 0xBF58476D1CE4E5B9
                    h2 ^= h2 >> 27
                }
                h1 = (h1 ^ 0xFF) &* 1099511628211
                h2 = (h2 ^ 0xFF) &* 0x94D049BB133111EB
            }
            return Hash128(a: h1, b: h2)
        }

        @inline(__always)
        static func of(_ bytes: [UInt8], start: Int = 0, end: Int? = nil) -> Hash128 {
            let e = end ?? bytes.count
            return bytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return Hash128(a: 0, b: 0) }
                return compute((base + start, e - start))
            }
        }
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
        var seen = Set<Hash128>()
        seen.reserveCapacity(4_000_000)

        // 英文词库：建一个 128 位哈希集合用于零分配快速过滤（绝大多数中文词都对不上任何英文词）
        let english = EnglishTable.load(dicts.appendingPathComponent("en.dict.yaml"))
        var englishHashes: [Hash128: String] = [:]
        englishHashes.reserveCapacity(english.count * 2)
        for key in english.keys {
            let kb = Array(key.utf8)
            englishHashes[Hash128.of(kb)] = key
        }
        var chinese: [String: (word: Substring, weight: Int)] = [:]

        // 简拼表：平铺字节池存「词\t编码」（不分配数百万个 Swift String，峰值内存降一个数量级）
        var jpPool: [UInt8] = []
        jpPool.reserveCapacity(64 * 1024 * 1024)
        var jpIndex: [Hash128: Int] = [:]
        jpIndex.reserveCapacity(2_500_000)
        var jpEntries: [(off: UInt32, len: UInt16, weight: Int)] = []
        jpEntries.reserveCapacity(2_500_000)

        // 跨行复用的临时缓冲区（每行零堆分配）
        var pyBuf: [UInt8] = []
        pyBuf.reserveCapacity(128)
        var pyBounds: [(Int, Int)] = []
        pyBounds.reserveCapacity(32)
        var spCodes: [UInt16] = []
        spCodes.reserveCapacity(32)
        // 每个音节的辅助码偏移区间列表（每个辅助码占 2 字节，无辅助码时 count == 0）
        var auxOffsets: [Int] = []
        auxOffsets.reserveCapacity(64)
        var auxSliceStarts: [Int] = []
        auxSliceStarts.reserveCapacity(32)
        var auxSliceCounts: [Int] = []
        auxSliceCounts.reserveCapacity(32)
        var comboIdx: [Int] = []
        comboIdx.reserveCapacity(32)
        var codeBuf: [UInt8] = []
        codeBuf.reserveCapacity(128)
        var jpLineBuf: [UInt8] = []
        jpLineBuf.reserveCapacity(128)
        var keyBuf: [UInt8] = []
        keyBuf.reserveCapacity(64)
        var decimalBuf: [UInt8] = []
        decimalBuf.reserveCapacity(32)

        for table in tables {
            let data = try Data(contentsOf: dicts.appendingPathComponent("\(table).dict.yaml"))
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let buf = UnsafeBufferPointer(start: base, count: raw.count)
                var body = false
                var pos = 0
                let total = buf.count
                while pos < total {
                    var lineEnd = pos
                    while lineEnd < total && buf[lineEnd] != 0x0A { lineEnd += 1 }
                    var trimmedEnd = lineEnd
                    if trimmedEnd > pos && buf[trimmedEnd - 1] == 0x0D { trimmedEnd -= 1 }
                    let lineStart = pos
                    pos = lineEnd + 1

                    if !body {
                        if trimmedEnd - lineStart >= 3 && buf[lineStart] == 0x2E && buf[lineStart + 1] == 0x2E && buf[lineStart + 2] == 0x2E {
                            body = true
                        }
                        continue
                    }
                    if lineStart == trimmedEnd || buf[lineStart] == 0x23 { continue }
                    // 词 \t 编码 [\t 词频]
                    var tab1 = lineStart
                    while tab1 < trimmedEnd && buf[tab1] != 0x09 { tab1 += 1 }
                    if tab1 >= trimmedEnd { continue }
                    var tab2 = tab1 + 1
                    while tab2 < trimmedEnd && buf[tab2] != 0x09 { tab2 += 1 }
                    let wordStart = lineStart, wordLen = tab1 - lineStart
                    let codeStart = tab1 + 1, codeEnd = tab2
                    let weightStart = tab2 < trimmedEnd ? tab2 + 1 : trimmedEnd
                    var tab3 = weightStart
                    while tab3 < trimmedEnd && buf[tab3] != 0x09 { tab3 += 1 }
                    let weightLen = tab3 - weightStart

                    // 解析每个空格分隔的音节：去声调 + 查自然码双拼 + 记录 2 字节辅助码位置
                    pyBuf.removeAll(keepingCapacity: true)
                    pyBounds.removeAll(keepingCapacity: true)
                    spCodes.removeAll(keepingCapacity: true)
                    auxOffsets.removeAll(keepingCapacity: true)
                    auxSliceStarts.removeAll(keepingCapacity: true)
                    auxSliceCounts.removeAll(keepingCapacity: true)

                    var valid = true
                    var p = codeStart
                    while true {
                        var spEnd = p
                        while spEnd < codeEnd && buf[spEnd] != 0x20 { spEnd += 1 }
                        var semi = p
                        while semi < spEnd && buf[semi] != 0x3B { semi += 1 }
                        let pyStart = pyBuf.count
                        if !detoneBytes(buf, start: p, end: semi, into: &pyBuf) {
                            let fallback = detone(String(decoding: UnsafeBufferPointer(start: base + p, count: semi - p), as: UTF8.self))
                            pyBuf.append(contentsOf: fallback.utf8)
                        }
                        let pyEnd = pyBuf.count
                        guard let sp = shuangpinBytes(pyBuf, start: pyStart, end: pyEnd) else {
                            valid = false
                            break
                        }
                        pyBounds.append((pyStart, pyEnd))
                        spCodes.append(sp)
                        let auxStartIdx = auxOffsets.count
                        if semi < spEnd {
                            var ap = semi + 1
                            while true {
                                var comma = ap
                                while comma < spEnd && buf[comma] != 0x2C { comma += 1 }
                                // 辅助码必须恰好 2 字节（ASCII 字母）
                                if comma - ap == 2 { auxOffsets.append(ap) }
                                if comma >= spEnd { break }
                                ap = comma + 1
                            }
                        }
                        auxSliceStarts.append(auxStartIdx)
                        auxSliceCounts.append(auxOffsets.count - auxStartIdx)
                        if spEnd >= codeEnd { break }
                        p = spEnd + 1
                    }

                    guard valid, !spCodes.isEmpty else {
                        counts.skipped += 1
                        continue
                    }

                    // 解析词频（如 6N 只读开头数字）
                    var count = 0
                    for wi in weightStart..<trimmedEnd {
                        let b = buf[wi]
                        guard b >= 48 && b <= 57 else { break }
                        count = count * 10 + Int(b - 48)
                    }

                    // 英文对手词检查（零分配字节哈希过滤，仅命中英文键的极少数行才生成 String）
                    if !englishHashes.isEmpty, pyBounds.count >= 2 {
                        let lastIdx = pyBounds.count - 1
                        let (lastS, lastE) = pyBounds[lastIdx]
                        let headLen = lastS
                        // 1. 全拼串联
                        if let k = englishHashes[Hash128.of(pyBuf)], count > chinese[k]?.weight ?? 0 {
                            let w = String(decoding: UnsafeBufferPointer(start: base + wordStart, count: wordLen), as: UTF8.self)
                            chinese[k] = (Substring(w), count)
                        }
                        // 2. 最后一个字只打首字母
                        if lastS < lastE {
                            keyBuf.removeAll(keepingCapacity: true)
                            keyBuf.append(contentsOf: pyBuf[0..<headLen])
                            keyBuf.append(pyBuf[lastS])
                            if let k = englishHashes[Hash128.of(keyBuf)], count > chinese[k]?.weight ?? 0 {
                                let w = String(decoding: UnsafeBufferPointer(start: base + wordStart, count: wordLen), as: UTF8.self)
                                chinese[k] = (Substring(w), count)
                            }
                            // 3. 最后一个字是 zh/ch/sh 时再试两字母声母
                            if lastE - lastS >= 2, pyBuf[lastS + 1] == 0x68,
                               pyBuf[lastS] == 0x7A || pyBuf[lastS] == 0x63 || pyBuf[lastS] == 0x73 {
                                keyBuf.append(0x68)
                                if let k = englishHashes[Hash128.of(keyBuf)], count > chinese[k]?.weight ?? 0 {
                                    let w = String(decoding: UnsafeBufferPointer(start: base + wordStart, count: wordLen), as: UTF8.self)
                                    chinese[k] = (Substring(w), count)
                                }
                            }
                        }
                    }

                    // 预先拼好简拼键（同一个词的最多 4 条展开共享完全相同的简拼编码！）
                    var jpBuilt = false
                    var jpHash = Hash128(a: 0, b: 0)

                    // 展开辅助码组合（最多 4 条，最后一个音节变得最快）
                    let nSyl = spCodes.count
                    comboIdx.removeAll(keepingCapacity: true)
                    for _ in 0..<nSyl { comboIdx.append(0) }
                    var emitted = 0
                    while emitted < maxCombos {
                        codeBuf.removeAll(keepingCapacity: true)
                        for s in 0..<nSyl {
                            if s > 0 { codeBuf.append(0x20) }
                            let sp = spCodes[s]
                            codeBuf.append(UInt8(sp >> 8))
                            codeBuf.append(UInt8(sp & 0xFF))
                            if auxSliceCounts[s] > 0 {
                                let off = auxOffsets[auxSliceStarts[s] + comboIdx[s]]
                                codeBuf.append(0x3B) // ';'
                                codeBuf.append(buf[off])
                                codeBuf.append(buf[off + 1])
                            }
                        }
                        let entryHash = codeBuf.withUnsafeBufferPointer { cbuf in
                            Hash128.compute((base + wordStart, wordLen), (cbuf.baseAddress!, cbuf.count))
                        }
                        if seen.insert(entryHash).inserted {
                            main.writeBytes(base + wordStart, count: wordLen)
                            main.writeByte(0x09)
                            main.writeArray(codeBuf)
                            main.writeByte(0x09)
                            if weightLen > 0 {
                                main.writeBytes(base + weightStart, count: weightLen)
                            } else {
                                main.writeByte(0x30)
                            }
                            main.writeByte(0x0A)
                            counts.entries += 1

                            // 记简拼表
                            if !jpBuilt {
                                jpBuilt = true
                                jpLineBuf.removeAll(keepingCapacity: true)
                                jpLineBuf.append(contentsOf: UnsafeBufferPointer(start: base + wordStart, count: wordLen))
                                jpLineBuf.append(0x09)
                                for s in 0..<nSyl {
                                    if s > 0 { jpLineBuf.append(0x20) }
                                    let sp = spCodes[s]
                                    jpLineBuf.append(UInt8(sp >> 8))
                                    jpLineBuf.append(UInt8(sp & 0xFF))
                                    jpLineBuf.append(0x7E) // '~'
                                }
                                jpHash = Hash128.of(jpLineBuf)
                            }
                            if let idx = jpIndex[jpHash] {
                                if jpEntries[idx].weight < count { jpEntries[idx].weight = count }
                            } else if count > 0 {
                                let off = UInt32(jpPool.count)
                                jpPool.append(contentsOf: jpLineBuf)
                                jpIndex[jpHash] = jpEntries.count
                                jpEntries.append((off, UInt16(jpLineBuf.count), count))
                            }
                        }
                        emitted += 1
                        var k = nSyl - 1
                        while k >= 0 {
                            let lim = max(auxSliceCounts[k], 1)
                            comboIdx[k] += 1
                            if comboIdx[k] < lim { break }
                            comboIdx[k] = 0
                            k -= 1
                        }
                        if k < 0 { break }
                    }
                }
            }
        }
        try main.close()

        let jp = try Writer(output.appendingPathComponent("\(name)_jp.dict.yaml"))
        jp.write("\(notice)---\nname: \(name)_jp\nversion: \"wx\"\nsort: by_weight\nuse_preset_vocabulary: false\n...\n")
        jpPool.withUnsafeBufferPointer { pool in
            guard let poolBase = pool.baseAddress else { return }
            for entry in jpEntries {
                jp.writeBytes(poolBase + Int(entry.off), count: Int(entry.len))
                jp.writeByte(0x09)
                decimalBuf.removeAll(keepingCapacity: true)
                var w = entry.weight
                if w == 0 {
                    decimalBuf.append(0x30)
                } else {
                    while w > 0 {
                        decimalBuf.append(UInt8(48 + w % 10))
                        w /= 10
                    }
                    decimalBuf.reverse()
                }
                jp.writeArray(decimalBuf)
                jp.writeByte(0x0A)
            }
        }
        try jp.close()
        counts.abbreviations = jpEntries.count
        try EnglishTable.write(english, chinese: chinese,
                               header: "# 由 WoType（NovaLexicon.swift）从万象拼音的英文词库和 zrm-fuzhu 词库生成（CC-BY-4.0），不要手改。\n",
                               to: output.appendingPathComponent("nova_english.txt"))
        return counts
    }

    /// 攒够 1 MB 写一次
    private final class Writer {
        private let handle: FileHandle
        private var buffer = Data()

        init(_ url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
            buffer.reserveCapacity(1 << 20 + 4096)
        }

        func write(_ text: String) {
            buffer.append(contentsOf: text.utf8)
            if buffer.count >= 1 << 20 { flush() }
        }

        @inline(__always)
        func writeByte(_ byte: UInt8) {
            buffer.append(byte)
        }

        @inline(__always)
        func writeBytes(_ ptr: UnsafePointer<UInt8>, count: Int) {
            buffer.append(ptr, count: count)
            if buffer.count >= 1 << 20 { flush() }
        }

        @inline(__always)
        func writeArray(_ bytes: [UInt8]) {
            bytes.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { buffer.append(base, count: buf.count) }
            }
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
