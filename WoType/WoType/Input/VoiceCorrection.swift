//
//  VoiceCorrection.swift
//  WoType
//
//  识别结果的整理和热词复读检测，照 Arion@d2108fe（AGPL-3.0-only）移植：
//  - 整理：packages/core/domain/correction.go 的 Correct（合并空格 → 拼字母缩写 → 换错误写法 → 去掉中文间的空格），
//    quotes.go 的 transformUnquoted（引号里的原样留着）。只改空格、拼缩写和用户认可的替换，不加词。
//    Qwen3-ASR 出的英文大小写本来就对，Arion 只对全大写的识别模型做的 naturalizeUppercaseLatin 不移植。
//  - 复读：apps/desktop/infrastructure/asr/echo.go 的 hotwordEcho。
//

import Foundation

nonisolated enum VoiceCorrection {

    /// 整理一段识别结果；返回整理后的文字和生效了的错误写法（用来记次数）。
    static func correct(_ raw: String, vocabulary: VocabularyIndex) -> (text: String, recalled: [VocabularyReplacement]) {
        var text = collapseWhitespace(raw)
        text = transformUnquoted(text, joinUnquotedAcronyms)
        var recalled: [VocabularyReplacement] = []
        if !vocabulary.isEmpty {
            (text, recalled) = vocabulary.apply(text)
        }
        return (joinCJKSpacing(text), recalled)
    }

    static func collapseWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// 识别模型逐个念出来的大写字母拼回去（「A P I」→「API」）；单独一个大写字母不动，一串「I」也不动。
    static func joinUnquotedAcronyms(_ s: String) -> String {
        let fields = s.components(separatedBy: " ")
        func single(_ f: String) -> Bool {
            f.unicodeScalars.count == 1 && ("A"..."Z").contains(f.unicodeScalars.first!)
        }
        var out: [String] = []
        var i = 0
        while i < fields.count {
            var j = i
            while j < fields.count, single(fields[j]) { j += 1 }
            let firstPerson = j > i && fields[i..<j].allSatisfy { $0 == "I" }
            if j - i >= 2, !firstPerson {
                out.append(fields[i..<j].joined())
                i = j
                continue
            }
            out.append(fields[i])
            i += 1
        }
        return out.joined(separator: " ")
    }

    /// 去掉中文之间、右标点前、中文标点后的空格（识别模型拿空格分词）。
    static func joinCJKSpacing(_ s: String) -> String {
        let scalars = Array(collapseWhitespace(s).unicodeScalars)
        var out = String.UnicodeScalarView()
        for (i, r) in scalars.enumerated() {
            if r == " ", i > 0, i + 1 < scalars.count {
                let prev = scalars[i - 1], next = scalars[i + 1]
                if (VoicePCM.isCJKText(prev) && VoicePCM.isCJKText(next)) || isClosingPunct(next) || isCJKPunct(prev) {
                    continue
                }
            }
            out.append(r)
        }
        return String(out)
    }

    private static func isCJKPunct(_ r: Unicode.Scalar) -> Bool {
        (0x3000...0x303F).contains(r.value) || (0xFF00...0xFFEF).contains(r.value)
    }

    private static func isClosingPunct(_ r: Unicode.Scalar) -> Bool {
        ",.!?;:%)]}".unicodeScalars.contains(r) || isCJKPunct(r) && !"「『（【《〈".unicodeScalars.contains(r)
    }

    /// 引号里的是原话，不整理；没合上的引号保护到结尾。直的单引号只在非字母后面才算开引号（不当成 don't 的撇号）。
    private static let quoted = try! NSRegularExpression(
        pattern: "“[^”]*(?:”|$)|「[^」]*(?:」|$)|『[^』]*(?:』|$)|‘[^’]*(?:’|$)|\"[^\"]*(?:\"|$)|`[^`]*(?:`|$)|(?:^|[^\\p{L}\\p{N}])'[^']*(?:'|$)")

    static func transformUnquoted(_ text: String, _ transform: (String) -> String) -> String {
        let ns = text as NSString
        var out = ""
        var start = 0
        for m in quoted.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += transform(ns.substring(with: NSRange(location: start, length: m.range.location - start)))
            out += ns.substring(with: m.range)
            start = m.range.location + m.range.length
        }
        out += transform(ns.substring(from: start))
        return out
    }

    // MARK: - 热词复读（echo.go）

    /// Qwen3 是不是把这次的热词表念了出来。只出现一个热词是热词在起作用，留着；
    /// 连着两个以上热词、占了整句或句首或句尾才算。标点不管，开头的「气声：」不算词。
    /// 按首字分桶 + 预计算标量表 O(L + H)，避免原 O(H³ × L²) 嵌套枚举和逐字 String 分配。
    static func hotwordEcho(_ text: String, hotwords: [String]) -> Bool {
        guard hotwords.count >= 2, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let body = Array(stripBreathLabel(text).unicodeScalars)
        let n = body.count
        guard n > 0 else { return false }

        var gap = [Bool](repeating: false, count: n)
        var lowerBody = [Unicode.Scalar](repeating: " ", count: n)
        for i in 0..<n {
            gap[i] = isGap(body[i])
            lowerBody[i] = lowerScalar(body[i])
        }
        var nextSpeech = [Int](repeating: n, count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            nextSpeech[i] = gap[i] ? nextSpeech[i + 1] : i
        }
        let firstSpeech = nextSpeech[0]
        guard firstSpeech < n else { return false }

        struct PreparedTerm {
            let scalars: [Unicode.Scalar]
            let isCJK: Bool
        }
        var terms: [PreparedTerm] = []
        terms.reserveCapacity(hotwords.count)
        var buckets: [Unicode.Scalar: [Int]] = [:]
        for (idx, hw) in hotwords.enumerated() {
            let raw = Array(hw.unicodeScalars)
            let lowered = raw.map(lowerScalar)
            let isCJK = raw.first.map { VoicePCM.isCJKText($0) && !isCJKPunct($0) } ?? false
            terms.append(PreparedTerm(scalars: lowered, isCJK: isCJK))
            if let first = lowered.first {
                buckets[first, default: []].append(idx)
            }
        }

        func matchTerm(at start: Int, term: [Unicode.Scalar]) -> Int? {
            var si = start, ti = 0
            while ti < term.count {
                if term[ti].properties.isWhitespace {
                    guard si < n, body[si].properties.isWhitespace else { return nil }
                    while ti < term.count, term[ti].properties.isWhitespace { ti += 1 }
                    while si < n, body[si].properties.isWhitespace { si += 1 }
                    continue
                }
                guard si < n, lowerBody[si] == term[ti] else { return nil }
                si += 1
                ti += 1
            }
            return si
        }

        /// 从 start 起尝试连续匹配 terms[firstIdx], terms[firstIdx + 1], ...
        /// suffixOnly 为 true 时要求匹配到整句语音末尾（不再有非 gap 字符）。
        func matchChain(at start: Int, firstIdx: Int, suffixOnly: Bool) -> Bool {
            var pos = start
            var idx = firstIdx
            var matched = 0
            while idx < terms.count {
                let term = terms[idx]
                if term.scalars.isEmpty { return false }
                if matched > 0 {
                    let afterGap = nextSpeech[pos]
                    if afterGap != pos {
                        pos = afterGap
                    } else if !terms[idx - 1].isCJK || !term.isCJK {
                        return false
                    }
                }
                guard let nextPos = matchTerm(at: pos, term: term.scalars) else { return false }
                matched += 1
                pos = nextPos
                let atBoundary = pos == n || gap[pos]
                if matched >= 2, atBoundary {
                    if !suffixOnly || nextSpeech[pos] == n { return true }
                }
                if !atBoundary {
                    // 没遇到边界时，只有紧接着的下一个热词也是 CJK 且能直接接上，链条才能继续
                    guard idx + 1 < terms.count, term.isCJK, terms[idx + 1].isCJK else { return false }
                }
                idx += 1
            }
            return false
        }

        // 1. 整句或句首复读（从第一个非标点空白处起）
        if let candidates = buckets[lowerBody[firstSpeech]] {
            for idx in candidates where idx + 1 < terms.count {
                if matchChain(at: firstSpeech, firstIdx: idx, suffixOnly: false) { return true }
            }
        }
        // 2. 句尾复读（start 之前至少有一个非标点空白字符，且匹配到句尾）
        if firstSpeech + 1 < n {
            for start in (firstSpeech + 1)..<n {
                guard let candidates = buckets[lowerBody[start]] else { continue }
                for idx in candidates where idx + 1 < terms.count {
                    if matchChain(at: start, firstIdx: idx, suffixOnly: true) { return true }
                }
            }
        }
        return false
    }

    private static func lowerScalar(_ s: Unicode.Scalar) -> Unicode.Scalar {
        let v = s.value
        if v >= 0x41 && v <= 0x5A { return Unicode.Scalar(v + 32)! }
        if v < 0x80 { return s }
        let mapped = s.properties.lowercaseMapping.unicodeScalars
        return mapped.count == 1 ? mapped.first! : s
    }

    private static func stripBreathLabel(_ text: String) -> String {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while body.hasPrefix("气声") {
            let after = body.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let r = after.first, r == "：" || r == ":" else { return body }
            body = after.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return body
    }

    /// 空白、标点、符号
    private static func isGap(_ r: Unicode.Scalar) -> Bool {
        if r.properties.isWhitespace { return true }
        switch r.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }
}
