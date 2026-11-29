//
//  WanxiangProfile.swift
//  WoType
//
//  万象拼音的 librime 方案：方案和预编译好的词库（scripts/copy-data.sh）在 App 包的 Data/rime/；
//  用户目录是 Application Support/WoType/rime/：学到的词（*.userdb）、改设置时生成的 *.custom.yaml、
//  语法模型（WanxiangGrammarModel 下载到这里，octagram 按 grammar/language 在这里找，有就用）、更新的词库。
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
        "，语法模型\(WanxiangGrammarModel.isValid(WanxiangGrammarModel.fileURL) ? "有" : "无")"
    }

    func prepare() {
        RimeLexiconUpdater.shared.startAutoUpdate()
    }

    /// 繁体（万象的 s2s / s2t 一组）、候选里出表情
    func options(_ config: Config) -> [(String, Bool)] {
        [(config.traditional ? "s2t" : "s2s", true), ("emoji", config.emojiSuggest)]
    }

    // MARK: - 补丁

    /// 面板的模糊音 → wanxiang_algebra.yaml 里的那一组
    static let fuzzyNames = [
        "z=zh": "模糊音_z_zh", "c=ch": "模糊音_c_ch", "s=sh": "模糊音_s_sh", "g=k": "模糊音_kg",
        "h=f": "模糊音_hf", "n=l": "模糊音_nl", "r=l": "模糊音_rl", "r=y": "模糊音_ry",
        "en=eng": "模糊音_en_eng", "in=ing": "模糊音_in_ing",
    ]

    /// 设置里的双拼方案（Config.shuangpinProfile，各引擎共用）→ 万象的方案名。这 4 种万象的主方案、英文、
    /// 混合编码、反查都有
    static let shuangpinNames = ["xiaohe": "小鹤双拼", "ziranma": "自然码", "microsoft": "微软双拼", "shoudao": "首道双拼"]

    func customFiles(config: Config, settings: EngineSettings, phrases: [RimeCustom.Phrase]) -> [String: String?] {
        let header = RimeCustom.header
        let shuangpin = config.shuangpin ? Self.shuangpinNames[config.shuangpinProfile] ?? "自然码" : nil
        let scheme = shuangpin ?? "全拼"
        let algebra = settings.fuzzyRules.compactMap { Self.fuzzyNames[$0] } + ["base/\(scheme)", "26jian"]
        var main = header + "patch:\n" + Self.algebraPatch(algebra)
        main += "  translator/enable_correction: \(settings.typoCorrection)\n"
        // 退格限制靠按键松开判断一串退格结束了：macOS 的输入法拿不到松开，状态会卡住，删不了已上屏的字。
        // 万象对鼠须管也是关掉的（wanxiang.is_special_desktop）
        main += "  super_processor/enable_backspace_limit: false\n"
        // 数字后的 , . : 不当数字分隔符挂进组字区（挂着时后面打的拼音也原样上屏：1,ni → ,ni）。
        // 数字后的标点由 InputController、RimeSession 照微信输入法处理
        main += "  punctuator/digit_separators: \"\"\n"
        // 标出纯学出来的词（RimeCustom.learnedFilter）：放在最后，查系统词库用一个不带用户词库的翻译器
        main += "  engine/filters/+:\n    - lua_filter@*wotype_learned\n"
        main += "  wotype_system/dictionary: wanxiang\n  wotype_system/prism: wanxiang\n  wotype_system/enable_user_dict: false\n"
        // 英文、混合编码、反查也跟着换双拼（照万象的 set_schema.lua）；全拼时用万象默认的，不写
        let follow: ([String]) -> String? = { items in
            shuangpin == nil ? nil : header + "patch:\n" + Self.algebraPatch(items)
        }
        return [
            "wanxiang.custom.yaml": main,
            "lua/wotype_learned.lua": RimeCustom.learnedFilter,
            "wanxiang_english.custom.yaml": follow(["english/混合派生", "english/\(scheme)", "26jian"]),
            "wanxiang_mixedcode.custom.yaml": follow(["mixed/混合派生", "mixed/\(scheme)", "26jian"]),
            "wanxiang_reverse.custom.yaml": follow(["reverse/\(scheme)", "reverse/hspzn", "26jian"]),
            // 一直写（没有条目也写）：盖掉万象自带的示例（b → 吧、jys → 静夜思……）
            "custom_phrase.dict.yaml": header + "---\nname: custom_phrase\nversion: \"wotype\"\nsort: by_weight\n"
                + "use_preset_vocabulary: false\n...\n" + phrases.map { "\($0.text)\t\($0.code)\t100\n" }.joined(),
        ]
    }

    private static func algebraPatch(_ items: [String]) -> String {
        "  speller/algebra:\n    __patch:\n" + items.map { "      - wanxiang_algebra:/\($0)\n" }.joined()
    }

    // MARK: - 编译更新的词库

    /// WoType --rime-build <目录>（RimeLexiconUpdater 起的子进程）：拿这个目录当用户目录全面部署一次，
    /// 目录里 dicts/ 的新词表编译到它的 build/。编完 build/ 里有万象主词库就算成功
    static func build(userDirectory: URL) -> Bool {
        RimeEngine.deploy(sharedDirectory: sharedDirectory, userDirectory: userDirectory)
            && FileManager.default.fileExists(atPath: userDirectory.appendingPathComponent("build/wanxiang.table.bin").path)
    }
}
