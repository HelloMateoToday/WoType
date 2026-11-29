//
//  EngineInfo.swift
//  WoType
//
//  拼音引擎的声明：每个引擎是什么、能做什么、默认怎么设。设置页、引导、首页、配置都照这里来，
//  不再在用到的地方写 if 引擎名。界面上的部分（资源行、引擎自己的设置行）在各引擎的 EngineFrontend 里。
//  加一个引擎：在 EngineCatalog.declared 里加一份声明，再写它的 EngineFrontend（EngineRegistry 里注册）、
//  打包步骤 scripts/engines/<id>/engine.sh，engines.list 里加一行。
//
//  只放数据（不碰界面），哪里都能读（配置解码在主线程之外）。
//

import Foundation

/// 一个引擎自己的设置（Config.engines[引擎 id]）。没存过的引擎用它声明里的默认值
nonisolated struct EngineSettings: Codable, Equatable {
    /// 开着的模糊音规则（按设置面板的顺序）；空表示不用模糊音
    var fuzzyRules: [String] = []
    var typoCorrection = true
    /// 每天检查一次词库，有新版自动下载换上（引擎支持时才有这一项）
    var autoUpdateLexicon = false

    init(fuzzyRules: [String] = [], typoCorrection: Bool = true, autoUpdateLexicon: Bool = false) {
        self.fuzzyRules = fuzzyRules
        self.typoCorrection = typoCorrection
        self.autoUpdateLexicon = autoUpdateLexicon
    }

    /// 少了哪一项用默认值，不让一项读不出来把所有引擎的设置都丢掉
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fuzzyRules = try c.decodeIfPresent([String].self, forKey: .fuzzyRules) ?? []
        typoCorrection = try c.decodeIfPresent(Bool.self, forKey: .typoCorrection) ?? true
        autoUpdateLexicon = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateLexicon) ?? false
    }
}

nonisolated struct EngineInfo {
    /// 存在配置里的 id：msime、nova、wanxiang
    let id: String
    let name: String
    /// 图标（SF Symbols）和颜色（EngineFrontend.tint 换成 NSColor）
    let symbol: String
    let tint: String
    /// 设置「拼音引擎」页那一行的一句话、问号里的说明
    let summary: String
    let help: String
    /// 新手引导「选择拼音引擎」的卡片说明（一行放得下，三张卡片加下载行要在一页里）、插图下面的一句话
    let onboarding: String
    let tagline: String
    /// 随 App 带（装好就能用）；false 是要先下载词库（Nova）
    let bundled: Bool

    // MARK: 能力

    /// 模糊音规则（按设置面板分组）
    let fuzzyGroups: [(FuzzyRule.Group, [FuzzyRule])]
    /// 模糊音说明里补的一句（这个引擎的做法）
    let fuzzyNote: String
    /// 按错键纠正那一行的说明、问号里的说明
    let correctionDetail: String
    let correctionHelp: String
    /// 支持的双拼方案（id，显示的名字）；双拼方案是全局共用的设置，当前引擎不支持时它照全拼打
    let shuangpinProfiles: [(String, String)]
    /// 能转繁体
    let traditional: Bool
    /// 有「学到的词」可删（⇧⌫）：说明文字；nil 是没有
    let learnedWordsHelp: String?
    /// / 键被引擎拿去做别的（这时「按 / 输入顿号」不起作用）：说明；nil 是 / 照常
    let slashNote: String?
    /// 有 ⇧K 快捷短语模式（没有的话关掉「出现在候选里」快捷短语就不出现）
    let quickPhraseKey: Bool
    /// 支持自动更新词库
    let autoUpdatesLexicon: Bool

    let defaults: EngineSettings

    var fuzzyRuleIDs: [String] { fuzzyGroups.flatMap(\.1).map(\.id) }
}

/// 所有引擎的声明，按设置页、引导里的顺序
nonisolated enum EngineCatalog {

    /// 没选过、或者配置里的引擎没了时用的引擎：随 App 带、装好就能用（水杉；没打包水杉时是第一个）
    static var defaultID: String { known(msime.id) ? msime.id : all[0].id }

    /// 编进 App 的所有引擎，按设置页、引导里的顺序
    static let declared: [EngineInfo] = [nova, msime, wanxiang]

    /// 这次打包了的引擎（App 包里的 Data/engines.list，scripts/copy-data.sh 照仓库的 engines.list 写）。
    /// 设置、引导、配置都只认这些；没有这个文件时（直接跑没打包数据的测试）全部
    static let all = packaged(try? String(contentsOf: Paths.bundledData.appendingPathComponent("engines.list"), encoding: .utf8))

    /// engines.list 的内容 → 打包了的引擎（顺序照 declared）。一行一个 id，# 后面是注释
    static func packaged(_ list: String?) -> [EngineInfo] {
        guard let list else { return declared }
        let ids = Set(list.split(whereSeparator: \.isNewline).map {
            ($0.split(separator: "#", omittingEmptySubsequences: false).first ?? "").trimmingCharacters(in: .whitespaces)
        })
        let engines = declared.filter { ids.contains($0.id) }
        return engines.isEmpty ? declared : engines
    }

    static func info(_ id: String) -> EngineInfo {
        all.first { $0.id == id } ?? all.first { $0.id == defaultID } ?? msime
    }

    static func known(_ id: String) -> Bool {
        all.contains { $0.id == id }
    }

    private static let msimeProfiles = [("xiaohe", "小鹤"), ("ziranma", "自然码"), ("microsoft", "微软"), ("shoudao", "首道")]

    static let msime = EngineInfo(
        id: "msime", name: "水杉", symbol: "leaf.fill", tint: "teal",
        summary: "词准，打字最快，跟着水杉更新词库和模型。",
        help: "水杉输入法的引擎、词库和神经模型，每次按键几乎没有延迟。",
        onboarding: "默认。随 App 带，装好就能用，按键最跟手。",
        tagline: "默认引擎，轻快跟手",
        bundled: true,
        fuzzyGroups: [
            // 水杉支持的 11 条（client-core 的 FuzzyPinyinRule，MsimeSettings.fuzzyRuleNames 换成水杉的名字）
            (.initial, ["z=zh", "c=ch", "s=sh", "h=f", "n=l", "r=l"].map(FuzzyRule.init)),
            (.final, ["an=ang", "en=eng", "in=ing", "ian=iang", "uan=uang"].map(FuzzyRule.init)),
        ],
        fuzzyNote: "",
        correctionDetail: "zhognguo 也能打出「中国」。",
        correctionHelp: "按成相邻的键、两个键按反、多按或漏按一个键，都能认出你想打的拼音。",
        shuangpinProfiles: msimeProfiles,
        traditional: true,
        learnedWordsHelp: nil,
        slashNote: nil,
        quickPhraseKey: true,
        autoUpdatesLexicon: true,
        defaults: EngineSettings(fuzzyRules: [], typoCorrection: true, autoUpdateLexicon: false))

    static let wanxiang = EngineInfo(
        id: "wanxiang", name: "万象", symbol: "character.book.closed.fill", tint: "green",
        summary: "整句更准，常用词靠前，选过的往前排。",
        help: "万象拼音的 Rime 方案（librime），词库、学词和整句都照万象。语法模型要另外下载（约 400 MB）。",
        onboarding: "整句准，选过的词往前排，日期、符号等玩法多。",
        tagline: "词库大，按前后文给候选排序",
        bundled: true,
        fuzzyGroups: [
            // 万象方案自带的 10 组（wanxiang_algebra.yaml 的 模糊音_*，WanxiangProfile.fuzzyNames）
            (.initial, ["z=zh", "c=ch", "s=sh", "g=k", "h=f", "n=l", "r=l", "r=y"].map(FuzzyRule.init)),
            (.final, ["en=eng", "in=ing"].map(FuzzyRule.init)),
        ],
        fuzzyNote: "模糊得来的字和本来的字按词频混排，不降低排序（开了 z = zh 后打 zi，首选是「只」）。",
        correctionDetail: "zhognguo 也能打出「中国」，整句会没有关着准。",
        correctionHelp: "万象的纠错：按成相邻的键、两个键按反，也能认出你想打的拼音。\n\n代价是整句首选准确率低一些、打字稍慢，所以默认关。",
        shuangpinProfiles: msimeProfiles,
        traditional: true,
        learnedWordsHelp: "万象会记住你选过的词，常用的排到前面。一串拼音分几段选（比如 tijiao 先选「提价」再选「哦」），"
            + "会记成一个新词「提价哦」，下次排在「提交」前面。\n\n"
            + "这种词库里没有、纯学出来的词，候选右上角有个小圆点。按 ⇧⌫（或 ⇧⌦）删掉高亮的这个词，以后就不再出现。\n\n"
            + "没有小圆点的是词库里本来就有的词：按 ⇧⌫ 只是把学到的排位清掉，词还在原来的位置。",
        slashNote: "万象里 / 用来打 /sj 时间、/sym 符号，这一项不起作用。",
        quickPhraseKey: false,
        autoUpdatesLexicon: true,
        // 纠错默认关：开了整句首选掉 6～7 个点、每键慢一倍
        defaults: EngineSettings(fuzzyRules: [], typoCorrection: false, autoUpdateLexicon: false))

    static let nova = EngineInfo(
        id: "nova", name: "Nova", symbol: "sparkles", tint: "purple",
        summary: "整句最准，一整句连着打，按空格就对。",
        help: "Nova 星语输入法的引擎（librime + GPT-2 中文模型）：每按一个键，模型结合前面的字给整句重新打分。\n\n"
            + "词库和模型不随 App 带，第一次用要下载（约 150 MB），之后打字不联网。",
        onboarding: "推荐。整句最准，词库和模型要下载约 150 MB。",
        tagline: "整句最准",
        bundled: false,
        fuzzyGroups: [
            // 写在 Nova 的双拼编码上（engine/nova/schema/nova_algebra.yaml 的 fuzzy_*，NovaProfile.fuzzyNames）：
            // 声母照万象的 8 条，韵母照水杉的 5 条
            (.initial, ["z=zh", "c=ch", "s=sh", "g=k", "h=f", "n=l", "r=l", "r=y"].map(FuzzyRule.init)),
            (.final, ["an=ang", "en=eng", "in=ing", "ian=iang", "uan=uang"].map(FuzzyRule.init)),
        ],
        fuzzyNote: "模糊得来的字和本来的字按词频混排，不降低排序（开了 z = zh 后打 zi，首选是「只」）。",
        correctionDetail: "zhognguo 也能打出「中国」（全拼）。",
        correctionHelp: "Nova 的全拼纠错：按成相邻的键、两个字母颠倒、多打或漏打一个字母，都能认出你想打的拼音。"
            + "正在打的最后一个音节不纠正。双拼不用这一项。",
        shuangpinProfiles: [("xiaohe", "小鹤"), ("ziranma", "自然码"), ("microsoft", "微软"), ("sogou", "搜狗")],
        traditional: false,
        learnedWordsHelp: "Nova 会记住你选过的词，常用的排到前面。按空格上屏整句不算选词，不会学。\n\n"
            + "词库里没有、纯学出来的词，候选右上角有个小圆点。按 ⇧⌫（或 ⇧⌦）删掉高亮的这个词，以后就不再出现。",
        slashNote: "Nova 里 / 用来打 /fh 这类符号表，这一项暂时不起作用。",
        quickPhraseKey: false,
        autoUpdatesLexicon: false,
        // 纠错默认开：Nova 的评测数字是开着测的
        defaults: EngineSettings(fuzzyRules: [], typoCorrection: true, autoUpdateLexicon: false))
}
