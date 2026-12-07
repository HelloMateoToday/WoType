//
//  EnglishTable.swift
//  WoType
//
//  整词英文候选用的表（lua/wotype_english.lua 读），万象和 Nova 共用一种格式、一条规则：
//
//    小写的字母串 \t 写法（逗号隔开，按显示顺序，最多 3 个）\t 英文词频 \t 拼音对得上的最常用中文词 \t 它的词频
//
//  按字母串排序（Lua 二分查找补全），# 开头的是说明。英文来自万象的英文词库 en.dict.yaml；「拼音对得上的中文词」是
//  全拼正好是这串字母，或者最后一个字只打声母（hand → 邯郸、bus → 不是，zh ch sh 也能只打 z c s）的词里词频最高的。
//  Nova 在装词库时生成（NovaLexicon，zrm-fuzhu 版的词库），万象由 WanxiangEnglish 用万象标准版的词库生成。
//

import Foundation

nonisolated enum EnglishTable {

    /// 英文词库的一个词：各种写法（按显示顺序）和最大的词频
    struct Word {
        var forms: [(text: String, weight: Int)] = []
        var weight: Int { forms.map(\.weight).max() ?? 0 }
    }

    /// 大小写混写的写法（Python、Docker：万象词库里这类技术名词词频都写成 5）不低于最高词频的 1/capitalRatio 时排第一，
    /// 照微信输入法（python → Python）；句中英文（lua/wotype_mixed.lua）对万象的词库用同一条规则
    static let capitalRatio = 25

    /// en.dict.yaml：写法\t编码\t词频。只收编码全是字母的，键是小写的编码。没有这个文件时是空的
    static func load(_ url: URL) -> [String: Word] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        var words: [String: Word] = [:]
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
            words[key, default: Word()].forms.append((String(parts[0]), weight))
        }
        return words
    }

    /// 一个中文词（无调全拼的音节）能对上哪些字母串：全拼；最后一个字只打声母；zh ch sh 也能只打 z c s（Nova 的全拼简拼）。
    /// 一个字的词不算（单字的拼音对得上的英文太多）
    static func keys(_ pinyin: [String]) -> [String] {
        guard pinyin.count >= 2 else { return [] }
        let last = pinyin[pinyin.count - 1]
        let head = pinyin.dropLast().joined()
        var keys = [pinyin.joined(), head + String(last.prefix(1))]
        if let retroflex = ["zh", "ch", "sh"].first(where: { last.hasPrefix($0) }) { keys.append(head + retroflex) }
        return keys
    }

    /// 记下每个英文键拼音对得上的、词频最高的中文词
    static func addRival(_ chinese: inout [String: (word: Substring, weight: Int)], english: [String: Word],
                         pinyin: [String], word: Substring, weight: Int) {
        for key in keys(pinyin) where english[key] != nil {
            if weight > chinese[key]?.weight ?? 0 { chinese[key] = (word, weight) }
        }
    }

    /// 写出表。写法的顺序：词频高的在前；一样高时首字母大写的（English）、小写的（ok）、全大写的（OK）；
    /// 大小写混写的照 capitalRatio 提到第一。header 是开头的说明（每行 # 开头）
    static func write(_ english: [String: Word], chinese: [String: (word: Substring, weight: Int)], header: String, to url: URL) throws {
        func rank(_ text: String) -> Int {
            if text == text.lowercased() { return 1 }
            if text == text.uppercased() { return 2 }
            return 0
        }
        var out = header
        for key in english.keys.sorted() {
            guard let word = english[key] else { continue }
            var seen = Set<String>()
            var sorted = word.forms.sorted { $0.weight != $1.weight ? $0.weight > $1.weight : rank($0.text) < rank($1.text) }
            // 只认和编码同样字母的写法，不认缩写挂的全称（api 的 Application Programming Interface）
            if let index = sorted.firstIndex(where: { rank($0.text) == 0 && $0.text.lowercased() == key }),
               sorted[index].weight * capitalRatio >= word.weight {
                sorted.insert(sorted.remove(at: index), at: 0)
            }
            let forms = sorted.map(\.text).filter { !$0.contains(",") && seen.insert($0).inserted }.prefix(3)
            let rival = chinese[key]
            out += "\(key)\t\(forms.joined(separator: ","))\t\(word.weight)\t\(rival.map { String($0.word) } ?? "")\t\(rival?.weight ?? 0)\n"
        }
        try out.write(to: url, atomically: true, encoding: .utf8)
    }
}
