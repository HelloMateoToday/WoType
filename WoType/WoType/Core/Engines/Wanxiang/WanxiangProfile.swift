//
//  WanxiangProfile.swift
//  WoType
//
//  万象拼音的 librime 方案：方案和预编译好的词库（scripts/copy-data.sh）在 App 包的 Data/rime/；
//  用户目录是 Application Support/WoType/rime/：学到的词（*.userdb）、改设置时生成的 *.custom.yaml、
//  更新的词库、更新的整句模型（nnlm/，WanxiangNnlmModel）。
//  整句：不用万象的语法模型，翻译器出多句整句，插件 wotype_nnlm_filter 用 WowType 的整句增强模型重排。
//
//  设置写成万象的补丁：模糊音、双拼方案（万象的拼写运算，只重建拼写表，0.3 秒）、纠错，还有关掉万象的「退格限制」；
//  自定义词和快捷短语写成万象的自定义短语（custom_phrase.dict.yaml，置顶，重新部署 0.2 秒）。
//  万象的 /flypy 这类切换双拼的命令改的也是这几个文件，下次设置一变就改回设置里的。
//

import Foundation

extension RimeEngine {
    /// 万象
    static let wanxiang = RimeEngine(profile: WanxiangProfile())
}

final class WanxiangProfile: RimeProfile {
    let id = "wanxiang"
    /// 万象标准版的 wanxiang.schema.yaml
    let schema = "wanxiang"
    var sharedDirectory: URL { Self.sharedDirectory }
    var userDirectory: URL { Self.userDirectory }

    /// 共享目录：万象方案和预编译的 build/（只读）。万象的 Lua 只认绝对路径，这里都是绝对路径
    nonisolated static var sharedDirectory: URL {
        Paths.bundledData.appendingPathComponent("rime", isDirectory: true)
    }

    nonisolated static var userDirectory: URL {
        let url = Paths.userData.appendingPathComponent("rime", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func loadedNote() -> String {
        "，整句模型 \(WanxiangNnlmModel.activeVersion ?? "无")\(WanxiangNnlmModel.updated ? "（已更新）" : "")"
    }

    func prepare() {
        RimeLexiconUpdater.shared.startAutoUpdate()
        WanxiangEnglish.refresh()
    }

    /// 繁体（万象的 s2s / s2t 一组）、候选里出表情；句中英文只在全拼时出（RimeMixedEnglish）
    func options(_ config: Config) -> [(String, Bool)] {
        [(config.traditional ? "s2t" : "s2s", true), ("emoji", config.emojiSuggest)]
            + RimeMixedEnglish.options(config, quanpin: !config.shuangpin)
    }

    // MARK: - 补丁

    /// 面板的模糊音 → wotype_fuzzy.yaml 里的那一组（全部用 fuzz 降权，并补齐 an=ang、ian=iang、uan=uang）
    static let fuzzyNames = [
        "z=zh": "z_zh", "c=ch": "c_ch", "s=sh": "s_sh", "g=k": "g_k",
        "h=f": "h_f", "n=l": "n_l", "r=l": "r_l", "r=y": "r_y",
        "an=ang": "an_ang", "en=eng": "en_eng", "in=ing": "in_ing",
        "ian=iang": "ian_iang", "uan=uang": "uan_uang",
    ]

    /// 模糊音拼写规则文件（wotype_fuzzy.yaml）：用 fuzz 而非 derive，使 librime 标记为模糊拼写并自带可信度罚分；
    /// 配合 wotype_nnlm_filter 的精确优先重排，保证单字、词组和整句精确拼音优先。
    static let fuzzyYAML = RimeCustom.header + """
        z_zh:
          __append:
            - fuzz/^zh/z
            - fuzz/^z([^h]*)/zh$1
        c_ch:
          __append:
            - fuzz/^ch/c
            - fuzz/^c([^h]*)/ch$1
        s_sh:
          __append:
            - fuzz/^sh/s
            - fuzz/^s([^h]*)/sh$1
        g_k:
          __append:
            - fuzz/^k/g
            - fuzz/^g/k
        h_f:
          __append:
            - fuzz/^h/f
            - fuzz/^f/h
        n_l:
          __append:
            - fuzz/^l/n
            - fuzz/^n/l
        r_l:
          __append:
            - fuzz/^r/l
            - fuzz/^l/r
        r_y:
          __append:
            - fuzz/^y/r
            - fuzz/^r/y
        an_ang:
          __append:
            - fuzz/^([bpmfdtnlgkhzcsyw]|zh|ch|sh)?(ā|á|ǎ|à|a)ng(.*)$/$1$2n$3
            - fuzz/^([bpmfdtnlgkhzcsyw]|zh|ch|sh)?(ā|á|ǎ|à|a)n([^g].*)?$/$1$2ng$3
        en_eng:
          __append:
            - fuzz/(ē|é|ě|è|e)ng(.*)$/$1n$2
            - fuzz/(ē|é|ě|è|e)n([^g].*)?$/$1ng$2
        in_ing:
          __append:
            - fuzz/(ī|í|ǐ|ì|i)ng(.*)$/$1n$2
            - fuzz/(ī|í|ǐ|ì|i)n([^g].*)?$/$1ng$2
        ian_iang:
          __append:
            - fuzz/^([nljqx])i(ā|á|ǎ|à|a)ng(.*)$/$1i$2n$3
            - fuzz/^([nljqx])i(ā|á|ǎ|à|a)n([^g].*)?$/$1i$2ng$3
        uan_uang:
          __append:
            - fuzz/^([gkh]|[zcs]h)u(ā|á|ǎ|à|a)ng(.*)$/$1u$2n$3
            - fuzz/^([gkh]|[zcs]h)u(ā|á|ǎ|à|a)n([^g].*)?$/$1u$2ng$3
        # 全拼高频手滑颠倒与邻键轻量纠错（编译进拼写表，运行时零开销、fuzz 降权不抢精确词）
        typo_transposition:
          __append:
            - fuzz/^([bpmfdtnljqx])ian$/$1ain
            - fuzz/^([dtngkhzcsr]|[zcs]h)uan$/$1aun
            - fuzz/^([nljqx])iang$/$1iagn
            - fuzz/^([zcs]h|[bpmfdtnlgkhzcsyw])ang$/$1agn
            - fuzz/^([zcs]h|[bpmfdtnlgkhzcsr])eng$/$1egn
            - fuzz/^([bpmfdtnljqxy])ing$/$1ign
            - fuzz/^([dtngkhzcsr]|[zcs]h)ong$/$1ogn
            - fuzz/^([bfpmgkhzcsrw]|[zcs]h)en$/$1ne
            - fuzz/^([zcs]h)en$/$1em
            - fuzz/^yi$/iy
            - fuzz/^hao$/hiao
            - fuzz/^hao$/hap
            - fuzz/^men$/mrn
        """

    /// 设置里的双拼方案（Config.shuangpinProfile，各引擎共用）→ 万象的方案名。这 4 种万象的主方案、英文、
    /// 混合编码、反查都有
    static let shuangpinNames = ["xiaohe": "小鹤双拼", "ziranma": "自然码", "microsoft": "微软双拼", "shoudao": "首道双拼"]

    func customFiles(config: Config, settings: EngineSettings, phrases: [RimeCustom.Phrase]) -> [String: String?] {
        let header = RimeCustom.header
        let shuangpin = config.shuangpin ? Self.shuangpinNames[config.shuangpinProfile] ?? "自然码" : nil
        let scheme = shuangpin ?? "全拼"
        let fuzzyRefs = settings.fuzzyRules.compactMap { Self.fuzzyNames[$0] }.map { "wotype_fuzzy:/\($0)" }
        let typoRefs = shuangpin == nil ? ["wotype_fuzzy:/typo_transposition"] : []
        let algebra = fuzzyRefs + ["wanxiang_algebra:/base/\(scheme)"] + typoRefs + ["wanxiang_algebra:/26jian"]
        var main = header + "patch:\n" + Self.algebraPatchRefs(algebra)
        main += "  translator/enable_correction: \(settings.typoCorrection)\n"
        // 退格限制靠按键松开判断一串退格结束了：macOS 的输入法拿不到松开，状态会卡住，删不了已上屏的字。
        // 万象对鼠须管也是关掉的（wanxiang.is_special_desktop）
        main += "  super_processor/enable_backspace_limit: false\n"
        // 数字后的 , . : 不当数字分隔符挂进组字区（挂着时后面打的拼音也原样上屏：1,ni → ,ni）。
        // 数字后的标点由 InputController、RimeSession 照微信输入法处理
        main += "  punctuator/digit_separators: \"\"\n"
        // 标出纯学出来的词（RimeCustom.learnedFilter）：放在最后，查系统词库用一个不带用户词库的翻译器
        // 句中英文（RimeMixedEnglish）也接在最后，拼音段用同一个 wotype_system 查
        // 整词英文候选（main 排第几，照微信，和 Nova 同一个 Lua）：表是 WanxiangEnglish 用万象现在的词库生成的
        main += "  engine/filters/+:\n    - lua_filter@*wotype_mixed\n    - lua_filter@*wotype_english\n    - lua_filter@*wotype_learned\n"
        main += "  wotype_system/dictionary: wanxiang\n  wotype_system/prism: wanxiang\n  wotype_system/enable_user_dict: false\n  wotype_system/spelling_hints: 100\n"
        main += "  wotype_mixed/translator: wotype_system\n  wotype_mixed/english: dicts/en.dict.yaml\n"
        main += "  wotype_english/table: wotype_english.txt\n"
        // 不用万象的语法模型：指向一个没有的文件，和没下载时一样（整句模型的参数是这样量的）；
        // 以前下载过的 wanxiang-lts-zh-hans.gram 留在用户目录里也不会载入
        main += "  grammar/language: wotype-no-grammar\n"
        main += Self.nnlmPatch(model: WanxiangNnlmModel.activeURL, fuzzy: !fuzzyRefs.isEmpty && shuangpin == nil)
        // 英文、混合编码、反查也跟着换双拼（照万象的 set_schema.lua）；全拼时用万象默认的，不写
        let follow: ([String]) -> String? = { items in
            shuangpin == nil ? nil : header + "patch:\n" + Self.algebraPatch(items)
        }
        return [
            "wanxiang.custom.yaml": main,
            "wotype_fuzzy.yaml": (!fuzzyRefs.isEmpty || !typoRefs.isEmpty) ? Self.fuzzyYAML : nil,
            "lua/wotype_learned.lua": RimeCustom.learnedFilter,
            "wanxiang_english.custom.yaml": follow(["english/混合派生", "english/\(scheme)", "26jian"]),
            "wanxiang_mixedcode.custom.yaml": follow(["mixed/混合派生", "mixed/\(scheme)", "26jian"]),
            "wanxiang_reverse.custom.yaml": follow(["reverse/\(scheme)", "reverse/hspzn", "26jian"]),
            // 一直写（没有条目也写）：盖掉万象自带的示例（b → 吧、jys → 静夜思……）
            "custom_phrase.dict.yaml": header + "---\nname: custom_phrase\nversion: \"wotype\"\nsort: by_weight\n"
                + "use_preset_vocabulary: false\n...\n" + phrases.map { "\($0.text)\t\($0.code)\t100\n" }.joined(),
        ]
    }

    /// 整句模型与模糊音精确优先重排：翻译器出多句整句（普通 24 句，开模糊音时 32 句以容纳更多精确路径），
    /// 插件 wotype_nnlm_filter 在滤镜最前面重排整句与首屏词组并只留下最优整句。
    static func nnlmPatch(model: URL?, fuzzy: Bool = false) -> String {
        guard model != nil || fuzzy else { return "" }
        var patch = "  \"engine/filters/@before 0\": wotype_nnlm_filter\n"
        if let model {
            let path = model.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let maxSentences = fuzzy ? 32 : 24
            patch += "  translator/max_sentences: \(maxSentences)\n  translator/sentence_cutoff_threshold: 100\n"
            patch += "  wotype_nnlm/model: \"\(path)\"\n"
        }
        if fuzzy {
            patch += "  wotype_nnlm/fuzzy: true\n"
        }
        return patch
    }

    private static func algebraPatch(_ items: [String]) -> String {
        algebraPatchRefs(items.map { "wanxiang_algebra:/\($0)" })
    }

    private static func algebraPatchRefs(_ refs: [String]) -> String {
        "  speller/algebra:\n    __patch:\n" + refs.map { "      - \($0)\n" }.joined()
    }

    // MARK: - 编译更新的词库

    /// WoType --rime-build <目录>（RimeLexiconUpdater 起的子进程）：拿这个目录当用户目录全面部署一次，
    /// 目录里 dicts/ 的新词表编译到它的 build/。编完 build/ 里有万象主词库就算成功
    static func build(userDirectory: URL) -> Bool {
        RimeEngine.deploy(sharedDirectory: sharedDirectory, userDirectory: userDirectory)
            && FileManager.default.fileExists(atPath: userDirectory.appendingPathComponent("build/wanxiang.table.bin").path)
    }
}
