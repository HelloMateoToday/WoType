//
//  NovaProfile.swift
//  WoType
//
//  Nova 的 librime 方案：方案、Lua 在 App 包的 Data/nova/，用户目录 Application Support/WoType/nova/
//  （学到的词、nova.custom.yaml、nova_phrases.txt；和万象的分开，学到的词不互通）。
//  词库和 GPT-2 模型不在 App 里，用户下载（NovaData）：编好的词库在 nova/dict/build/（librime 的 prebuilt_data_dir），
//  模型在 nova/nova_lm/。没有词库时不启动。GPT-2 插件 librime-nova-lm.dylib 和别的 librime 插件放在一起。
//
//  librime 里的输入是 Nova 换成的自然码双拼编码：组字区、打了一半上屏的文字用 Nova 记下的原始拼音
//  （会话属性 nova_qp_raw、nova_qp_map、nova_cursor）；光标前的文字交给 GPT-2 当上文（nova_lm_history）。
//

import Foundation

extension RimeEngine {
    /// Nova
    static let nova = RimeEngine(profile: NovaProfile())
}

final class NovaProfile: RimeProfile {
    let id = "nova"
    let schema = "nova"
    var sharedDirectory: URL { Self.sharedDirectory }
    var userDirectory: URL { Self.userDirectory }
    var prebuiltDirectory: URL? { NovaData.lexiconBuildDirectory }
    var unavailable: String? { NovaData.lexiconInstalled ? nil : "Nova 的词库还没下载" }

    /// 共享目录：方案、Lua（只读）
    nonisolated static var sharedDirectory: URL {
        Paths.bundledData.appendingPathComponent("nova", isDirectory: true)
    }

    /// 用户目录：学到的词、nova.custom.yaml、nova_phrases.txt，下载的词库和模型（NovaData）
    nonisolated static var userDirectory: URL {
        let url = Paths.userData.appendingPathComponent("nova", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    let typedInput: RimeTypedInput? = RimeTypedInput(raw: "nova_qp_raw", map: "nova_qp_map", cursor: "nova_cursor")
    /// 删完刷新候选时整段重新解码，不然输入没变、首选还挂着删掉的词（nova_sentences.lua 读）
    let reopenProperty: String? = "wotype_reopen"
    /// GPT-2 插件在出候选时读走；上文取 30 个字（方案里 nova_lm/context）
    let contextProperty: String? = "nova_lm_history"
    let contextLength = 30

    /// WoType 的双拼方案 → Nova 方案里的打法开关（一组单选：zrm flypy mspy sogou quanpin）。
    /// Nova 没有的方案（首道）当全拼。切打法不用重新部署
    static let layouts = ["ziranma": "zrm", "xiaohe": "flypy", "microsoft": "mspy", "sogou": "sogou"]

    func options(_ config: Config) -> [(String, Bool)] {
        let layout = config.shuangpin ? Self.layouts[config.shuangpinProfile] ?? "quanpin" : "quanpin"
        return ["zrm", "flypy", "mspy", "sogou", "quanpin"].map { ($0, $0 == layout) }
            + RimeMixedEnglish.options(config, quanpin: layout == "quanpin")
    }

    // MARK: - 补丁

    /// 面板的模糊音 → engine/nova/schema/nova_algebra.yaml 里的那一组
    static let fuzzyNames: [String: String] = [
        "z=zh": "fuzzy_z_zh", "c=ch": "fuzzy_c_ch", "s=sh": "fuzzy_s_sh", "g=k": "fuzzy_g_k", "h=f": "fuzzy_h_f",
        "n=l": "fuzzy_n_l", "r=l": "fuzzy_r_l", "r=y": "fuzzy_r_y", "an=ang": "fuzzy_an_ang", "en=eng": "fuzzy_en_eng",
        "in=ing": "fuzzy_in_ing", "ian=iang": "fuzzy_ian_iang", "uan=uang": "fuzzy_uan_uang",
    ]

    /// 模糊音排在 base 前面（先派生模糊的编码，再照 base 加简拼、辅助码），纠错是 nova_quanpin.lua 读的开关。
    /// 双拼是会话上的开关（options），这里不写
    func customFiles(config: Config, settings: EngineSettings, phrases: [RimeCustom.Phrase]) -> [String: String?] {
        var main = RimeCustom.header + "patch:\n"
        let algebra = settings.fuzzyRules.compactMap { Self.fuzzyNames[$0] } + ["base"]
        main += "  speller/algebra:\n    __patch:\n" + algebra.map { "      - nova_algebra:/\($0)\n" }.joined()
        main += "  nova_quanpin/correction: \(settings.typoCorrection)\n"
        main += "  punctuator/digit_separators: \"\"\n"
        main += "  engine/filters/+:\n    - lua_filter@*wotype_learned\n"
        main += "  wotype_system/dictionary: nova_wx\n  wotype_system/prism: nova\n  wotype_system/enable_user_dict: false\n"
        // nova_phrases.lua 一行「文字<Tab>编码」，# 开头的行不算；改了不用重新部署，打字时最多每 2 秒看一次
        let phraseFile = RimeCustom.header + phrases.map { "\($0.text)\t\($0.code)\n" }.joined()
        return [
            "nova.custom.yaml": main,
            "lua/wotype_learned.lua": RimeCustom.learnedFilter,
            "nova_phrases.txt": phraseFile,
        ]
    }

    // MARK: - 编译下载的词库（NovaData 起的子进程）

    /// WoType --nova-convert <目录>：目录里 dicts/ 是万象 zrm-fuzhu 词库解出来的词表，
    /// 转成 Nova 的编码放进 src/（连同 App 包里的 Nova 方案，下一步当共享目录）。峰值约 1.1 GB。
    /// 和编译分成两个子进程：放在一个进程里转换的内存还不回去，峰值叠到 2.3 GB
    static func convert(work: URL) -> Bool {
        let fm = FileManager.default
        let source = work.appendingPathComponent("src", isDirectory: true)
        try? fm.removeItem(at: source)
        do {
            try fm.copyItem(at: sharedDirectory, to: source)
            let started = Date()
            let counts = try NovaLexicon.convert(dicts: work.appendingPathComponent("dicts", isDirectory: true), into: source)
            FileHandle.standardError.write(Data("转换 \(counts.entries) 条，跳过 \(counts.skipped) 条，简拼 \(counts.abbreviations) 条，\(Int(Date().timeIntervalSince(started))) 秒\n".utf8))
            // 少于 300 万条多半是万象改了格式（v18.1.8 是 368 万条）
            return counts.entries > 3_000_000
        } catch {
            FileHandle.standardError.write(Data("转换失败：\(error.localizedDescription)\n".utf8))
            return false
        }
    }

    /// WoType --nova-build <目录>：拿 convert 准备好的 src/ 当共享目录、user/ 当用户目录全面部署一次，
    /// 词库编到 user/build/。峰值约 1.9 GB。成功返回 true
    static func build(work: URL) -> Bool {
        let fm = FileManager.default
        let user = work.appendingPathComponent("user", isDirectory: true)
        try? fm.removeItem(at: user)
        try? fm.createDirectory(at: user, withIntermediateDirectories: true)
        return RimeEngine.deploy(sharedDirectory: work.appendingPathComponent("src", isDirectory: true), userDirectory: user)
            && fm.fileExists(atPath: user.appendingPathComponent("build/nova_wx.table.bin").path)
    }
}
