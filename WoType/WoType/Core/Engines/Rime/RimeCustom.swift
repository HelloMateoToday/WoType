//
//  RimeCustom.swift
//  WoType
//
//  WoType 的设置写成 librime 方案的补丁文件（*.custom.yaml 等），放在方案的用户目录。
//  改的是要重新部署才生效的（模糊音、双拼、纠错）和自定义词、快捷短语；写什么由方案的 RimeProfile.customFiles 定，
//  这里只收集自定义词和快捷短语、写文件，还有各方案共用的 Lua 过滤器（lua/wotype_learned.lua）：标出纯学出来的词，候选窗画小圆点。
//  不用重新部署的开关在会话上直接设（RimeProfile.options）。
//  文件由 WoType 管：手改会被覆盖。
//

import Foundation
import os

nonisolated struct RimeCustom: Equatable {
    /// 要写的文件（RimeProfile.customFiles 给）：文件名 → 内容；nil 是这个文件不该有（WoType 以前写过的要删掉）
    let files: [String: String?]
    /// 带光标位置的快捷短语：上屏的文字 → 光标要往左退几个字（UTF-16）
    let cursors: [String: Int]

    /// 自定义短语的一条：已经转义好的文字、编码
    struct Phrase: Equatable {
        let text: String
        let code: String
    }

    /// words、quickPhrases 默认读 WoType 的 custom.tsv、quick-phrases.tsv（设置里关了快捷短语就不要）。在主线程建
    @MainActor init(_ config: Config, profile: RimeProfile, words: [CustomWord]? = nil, quickPhrases: [QuickPhrase]? = nil) {
        var phrases: [Phrase] = []
        var cursors: [String: Int] = [:]
        // 自定义词：全拼和简拼都排第一（照水杉）；一个字的不加简拼，免得单个字母就出它
        for word in words ?? CustomWords.load() {
            let syllables = word.pinyin.split(whereSeparator: { $0 == " " || $0 == "'" }).map { $0.lowercased() }
            guard !syllables.isEmpty, !word.word.isEmpty else { continue }
            phrases.append(Phrase(text: Self.escape(word.word), code: syllables.joined()))
            if syllables.count > 1 {
                phrases.append(Phrase(text: Self.escape(word.word), code: String(syllables.compactMap(\.first))))
            }
        }
        for phrase in quickPhrases ?? (config.quickPhraseCandidates ? QuickPhrases.load() : []) {
            let (text, suffix) = Self.expandCursor(phrase.text)
            guard !text.isEmpty else { continue }
            phrases.append(Phrase(text: Self.escape(text), code: phrase.code))
            if let suffix, suffix > 0 { cursors[text] = suffix }
        }
        self.cursors = cursors
        files = profile.customFiles(config: config, settings: config.engineSettings(profile.id), phrases: phrases)
    }

    /// 快捷短语的光标标记（照水杉的 expand_quick_phrase）：第一个 ${cursor} 是上屏后光标停的地方，
    /// $${cursor} 是字面的 ${cursor}。返回去掉标记的文字和光标后面还有几个字（UTF-16；没有标记是 nil）
    static func expandCursor(_ text: String) -> (text: String, suffix: Int?) {
        let marker = "${cursor}", placeholder = "\u{F8FF}"
        let masked = text.replacingOccurrences(of: "$" + marker, with: placeholder)
        let restore = { (part: Substring) in part.replacingOccurrences(of: placeholder, with: marker) }
        guard let range = masked.range(of: marker) else { return (restore(masked[...]), nil) }
        let after = restore(masked[range.upperBound...])
        return (restore(masked[..<range.lowerBound]) + after, after.utf16.count)
    }

    /// 自定义短语里的转义（万象 super_filter）：\n 换行、\t 制表、\s 空格、字\3 重复，[[…]] 里不转义。
    /// 原文的反斜杠放进 [[ ]]，换行、制表写成转义（制表符是文件的分隔符）
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "[[\\]]")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// 文件头：认得出哪些是 WoType 写的（双拼关掉时只删这些）
    static let header = "# 由 WoType 按设置生成，手改会被覆盖\n"
    /// 认 WoType 写的文件只看这半句：以前的文件头带过文档编号（「生成，」）
    private static let headerMark = "# 由 WoType 按设置生成"

    /// 纯学出来的词的标记（写在候选的注释里，RimeSession.isLearned 认）
    static let learnedMark = "wotype:learned"

    /// 标出纯学出来的词：用户词库里有、系统词库里没有的（分段选拼出来的「提价哦」这类），按 ⇧⌫ 能整个删掉。
    /// 学过的系统词（提交、你好）不标：它们删不掉，只会回到原来的排位，常用词都带标识就看不出哪个有问题了。
    /// librime 只告诉 App 候选的文字和注释，来源只有 Lua 看得到（类型 user_phrase）；系统词库有没有这个词，
    /// 用另一个不带用户词库的翻译器 wotype_system 查同一段拼音（librime-lua 的 Memory:dict_lookup 查不到东西，
    /// ReverseLookup 只认单字，2026-11-15 实测）。只有出现 user_phrase 时才查，一段拼音查一次
    static let learnedFilter = """
        -- 由 WoType 生成（RimeCustom.swift），手改会被覆盖
        local MARK = "\(learnedMark)"
        local LIMIT = 1000
        local CACHE_CAP = 512

        local function init(env)
          local ok, system = pcall(Component.Translator, env.engine, "", "script_translator@wotype_system")
          env.system = ok and system or nil
          env.cache = {}
          env.cache_n = 0
        end

        -- 查系统词库里有没有 target：只拉满跨度候选（c._end == #sub），找到立即早停，并按拼音串跨按键缓存
        local function in_system(env, cand, target)
          local context = env.engine.context
          local input = context.input
          local sub = input:sub(cand.start + 1, cand._end)
          local seg = context.composition:back()
          local entry = env.cache[sub]
          if entry then
            if entry.words[target] then return true end
            if entry.done then return false end
          else
            if env.cache_n >= CACHE_CAP then
              env.cache = {}
              env.cache_n = 0
            end
            entry = { words = {}, done = false }
            env.cache[sub] = entry
            env.cache_n = env.cache_n + 1
          end
          local range = Segment(0, #sub)
          range.tags = seg.tags
          local translation = env.system:query(sub, range)
          if not translation then
            entry.done = true
            return false
          end
          local n = 0
          for c in translation:iter() do
            -- script_translator 按跨度从长到短输出；跨度短于整段后不可能再命中整词，直接终止
            if c._end < #sub then
              entry.done = true
              return false
            end
            entry.words[c.text] = true
            if c.text == target then return true end
            n = n + 1
            if n >= LIMIT then
              entry.done = true
              return false
            end
          end
          entry.done = true
          return false
        end

        local function func(translation, env)
          for cand in translation:iter() do
            local genuine = cand:get_genuine()
            if env.system and genuine.type == "user_phrase" then
              local ok, found = pcall(in_system, env, cand, genuine.text)
              if ok and not found then cand.comment = MARK end
            end
            yield(cand)
          end
        end

        return { init = init, func = func }

        """

    /// 写进 Rime 用户目录。内容没变的文件不碰：librime 按修改时间判断要不要重新部署
    func write(to directory: URL) {
        let fm = FileManager.default
        for (name, content) in files {
            let url = directory.appendingPathComponent(name)
            let old = try? String(contentsOf: url, encoding: .utf8)
            guard let content else {
                if old?.hasPrefix(Self.headerMark) == true { try? fm.removeItem(at: url) }
                continue
            }
            guard old != content else { continue }
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                Log.engine.error("写不了 \(name, privacy: .public)：\(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
