//
//  WanxiangEnglish.swift
//  WoType
//
//  万象的整词英文候选表：打一整个英文单词（main）时英文排第几，和 Nova 用同一个 lua/wotype_english.lua、
//  同一种表（EnglishTable）。表用万象现在的词库生成：在线更新过的（用户目录的 dicts/）优先，没有就用随 App 带的，
//  放 Rime 用户目录的 wotype_english.txt。
//
//  表头第二行记着用的哪几个词库文件（大小、修改时间）。万象启动时、词库更新或恢复内置后对一下，对不上就在后台重新生成
//  （子进程 WoType --wanxiang-english：要读 50 MB 的基础词库，内存不留在输入法进程）。Lua 看到文件变了自己重读。
//

import Foundation
import os

nonisolated enum WanxiangEnglish {

    /// 找「拼音对得上的中文词」的表（万象方案的 import_tables，不含单字表）
    static let tables = ["jichu", "cuoyin", "duoyin", "diming", "mingren", "yiren"]
    /// 生成规则改了时加一，让旧表重新生成
    static let version = 1

    static var tableURL: URL { WanxiangProfile.userDirectory.appendingPathComponent("wotype_english.txt") }

    /// 一张词库现在用的是哪个文件：在线更新过的优先
    static func source(_ name: String) -> URL {
        let updated = RimeLexiconUpdater.dictsDirectory.appendingPathComponent("\(name).dict.yaml")
        if FileManager.default.fileExists(atPath: updated.path) { return updated }
        return WanxiangProfile.sharedDirectory.appendingPathComponent("dicts/\(name).dict.yaml")
    }

    /// 来源：用到的词库文件的大小和修改时间
    static func stamp() -> String {
        let parts = (["en"] + tables).map { name -> String in
            let attributes = try? FileManager.default.attributesOfItem(atPath: source(name).path)
            let size = attributes?[.size] as? Int64 ?? 0
            let modified = Int((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            return "\(name):\(size):\(modified)"
        }
        return "v\(version) " + parts.joined(separator: " ")
    }

    private static let stampPrefix = "# 来源："

    /// 表在、和现在的词库对得上
    static var current: Bool {
        guard let handle = try? FileHandle(forReadingFrom: tableURL) else { return false }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
        return head.split(separator: "\n").dropFirst().first.map(String.init) == stampPrefix + stamp()
    }

    /// 生成表（在子进程里调）：全程 UTF-8 原始字节扫描 + 128 位哈希零分配过滤，跳过 >99% 不对任何英文词的行。
    static func generate() -> Bool {
        let english = EnglishTable.load(source("en"))
        guard !english.isEmpty else { return false }
        var englishHashes: [NovaLexicon.Hash128: String] = [:]
        englishHashes.reserveCapacity(english.count * 2)
        for key in english.keys {
            let kb = Array(key.utf8)
            englishHashes[NovaLexicon.Hash128.of(kb)] = key
        }
        var chinese: [String: (word: Substring, weight: Int)] = [:]
        var letters: [UInt8] = []
        letters.reserveCapacity(128)
        var sylBounds: [(Int, Int)] = []
        sylBounds.reserveCapacity(32)
        var keyBuf: [UInt8] = []
        keyBuf.reserveCapacity(64)

        for table in tables {
            guard let data = try? Data(contentsOf: source(table)) else { continue }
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
                    // 词 \t 编码 \t 词频
                    var tab1 = lineStart
                    while tab1 < trimmedEnd && buf[tab1] != 0x09 { tab1 += 1 }
                    if tab1 >= trimmedEnd { continue }
                    var tab2 = tab1 + 1
                    while tab2 < trimmedEnd && buf[tab2] != 0x09 { tab2 += 1 }
                    let codeStart = tab1 + 1, codeEnd = tab2

                    // 去声调并切出各音节范围（单遍字节扫描，零 String 分配）
                    letters.removeAll(keepingCapacity: true)
                    sylBounds.removeAll(keepingCapacity: true)
                    var valid = true
                    var p = codeStart
                    while p < codeEnd {
                        var spEnd = p
                        while spEnd < codeEnd && buf[spEnd] != 0x20 { spEnd += 1 }
                        for k in p..<spEnd {
                            let c = buf[k]
                            if c >= 0x41 && c <= 0x5A { valid = false; break }
                        }
                        if !valid { break }
                        let sStart = letters.count
                        if !NovaLexicon.detoneBytes(buf, start: p, end: spEnd, into: &letters) {
                            valid = false
                            break
                        }
                        let sEnd = letters.count
                        // 只收纯小写字母（排除带数字、符号的非拼音编码）
                        for k in sStart..<sEnd {
                            let c = letters[k]
                            if c < 0x61 || c > 0x7A { valid = false; break }
                        }
                        if !valid || sEnd == sStart { valid = false; break }
                        sylBounds.append((sStart, sEnd))
                        p = spEnd + 1
                    }
                    guard valid, sylBounds.count >= 2 else { continue }

                    // 零分配检查最多 3 个候选英文键是否命中英文词表
                    let (lastS, lastE) = sylBounds[sylBounds.count - 1]
                    let kFull = englishHashes[NovaLexicon.Hash128.of(letters)]
                    var kInit: String? = nil
                    var kRetro: String? = nil
                    keyBuf.removeAll(keepingCapacity: true)
                    keyBuf.append(contentsOf: letters[0..<lastS])
                    keyBuf.append(letters[lastS])
                    kInit = englishHashes[NovaLexicon.Hash128.of(keyBuf)]
                    if lastE - lastS >= 2, letters[lastS + 1] == 0x68,
                       letters[lastS] == 0x7A || letters[lastS] == 0x63 || letters[lastS] == 0x73 {
                        keyBuf.append(0x68)
                        kRetro = englishHashes[NovaLexicon.Hash128.of(keyBuf)]
                    }
                    guard kFull != nil || kInit != nil || kRetro != nil else { continue }

                    // 只对极少数命中英文词表的行验证是否每个音节都是合法双拼（和 Nova 一致）
                    var allValid = true
                    for (sStart, sEnd) in sylBounds {
                        if NovaLexicon.shuangpinBytes(letters, start: sStart, end: sEnd) == nil {
                            allValid = false
                            break
                        }
                    }
                    guard allValid else { continue }

                    var weight = 0
                    if tab2 < trimmedEnd {
                        for wi in (tab2 + 1)..<trimmedEnd {
                            let byte = buf[wi]
                            guard byte >= 48 && byte <= 57 else { break }
                            weight = weight * 10 + Int(byte - 48)
                        }
                    }
                    var wordSub: Substring?
                    func record(_ key: String?) {
                        guard let key, weight > chinese[key]?.weight ?? 0 else { return }
                        if wordSub == nil {
                            wordSub = Substring(String(decoding: UnsafeBufferPointer(start: base + lineStart, count: tab1 - lineStart), as: UTF8.self))
                        }
                        chinese[key] = (wordSub!, weight)
                    }
                    record(kFull)
                    record(kInit)
                    record(kRetro)
                }
            }
        }
        do {
            try EnglishTable.write(english, chinese: chinese,
                                   header: "# 由 WoType（WanxiangEnglish.swift）从万象拼音的英文词库和标准版词库生成（CC-BY-4.0），不要手改。\n"
                                       + stampPrefix + stamp() + "\n",
                                   to: tableURL)
            return true
        } catch {
            return false
        }
    }

    /// 带声调的韵母字母 → 无调的（ü 写作 v）
    private static let plain: [Unicode.Scalar: UInt8] = {
        var map: [Unicode.Scalar: UInt8] = [:]
        for (letter, toned) in [("a", "āáǎà"), ("e", "ēéěè"), ("i", "īíǐì"), ("o", "ōóǒò"), ("u", "ūúǔù"),
                                ("v", "üǖǘǚǜ"), ("n", "ńňǹ"), ("m", "ḿ")] {
            for scalar in toned.unicodeScalars { map[scalar] = letter.utf8.first! }
        }
        return map
    }()

    /// 编码（带声调全拼，空格隔开）粗算出的字母串，规则同 EnglishTable.keys；不是全拼的是空
    static func quickKeys(_ code: Substring) -> [String] {
        var letters: [UInt8] = []
        var lastStart = 0, syllables = 1
        for scalar in code.unicodeScalars {
            if scalar == " " {
                syllables += 1
                lastStart = letters.count
            } else if scalar.isASCII, scalar.properties.isLowercase {
                letters.append(UInt8(scalar.value))
            } else if let letter = plain[scalar] {
                letters.append(letter)
            } else {
                return []
            }
        }
        guard syllables >= 2, lastStart < letters.count else { return [] }
        let full = String(decoding: letters, as: UTF8.self)
        let head = letters[..<lastStart]
        var keys = [full, String(decoding: head + [letters[lastStart]], as: UTF8.self)]
        let last = String(decoding: letters[lastStart...], as: UTF8.self)
        if let retroflex = ["zh", "ch", "sh"].first(where: { last.hasPrefix($0) }) {
            keys.append(String(decoding: head, as: UTF8.self) + retroflex)
        }
        return keys
    }

    /// 只在主线程用。again：正在生成时又要求了一次（词库刚换），做完再查一遍
    @MainActor private static var running = false
    @MainActor private static var again = false

    /// 表不在或者和词库对不上：后台起子进程重新生成
    @MainActor static func refresh() {
        guard !running else {
            again = true
            return
        }
        running = true
        DispatchQueue.global(qos: .utility).async {
            defer {
                DispatchQueue.main.async {
                    running = false
                    if again {
                        again = false
                        refresh()
                    }
                }
            }
            guard !current, let executable = Bundle.main.executableURL else { return }
            let started = Date()
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--wanxiang-english"]
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                Log.engine.error("生成万象的英文表失败：\(error.localizedDescription, privacy: .public)")
                return
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if process.terminationStatus == 0 {
                Log.engine.info("生成了万象的英文表，用时 \(ms) ms")
            } else {
                Log.engine.error("生成万象的英文表失败（退出码 \(process.terminationStatus)）")
            }
        }
    }
}
