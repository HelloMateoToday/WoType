//
//  NovaFrontend.swift
//  WoType
//
//  Nova 在界面上的部分：词库、GPT-2 模型两样资源（要下载，NovaData），「下载并启用」，首页的日期快捷键（orq）。
//  引擎本身是 RimeEngine.nova（librime + Nova 方案 + GPT-2 插件）。
//

import Cocoa

final class NovaFrontend: EngineFrontend {

    static let shared = NovaFrontend()

    let info = EngineCatalog.nova
    var engine: PinyinEngine { RimeEngine.nova }
    let resources: [EngineResource] = [NovaResource(.model), NovaResource(.lexicon)]
    var notifications: [Notification.Name] { [NovaData.didChange, RimeEngine.didLoad] }

    /// 词库装好了才能启用；没装时「选它」是开始下载，好了自动切过去
    var ready: Bool { NovaData.lexiconInstalled }

    func select() {
        if NovaData.lexiconInstalled {
            Settings.shared.update { $0.pinyinEngine = info.id }
            if NovaData.installed(.model) == nil { NovaData.shared.download(.model) }
        } else {
            NovaData.shared.installAndEnable()
        }
    }

    var selecting: Bool { NovaData.shared.enableWhenReady }

    func cancelSelect() {
        NovaData.shared.stopEnabling()
    }

    /// 「选择引擎」里 Nova 那一行：词库没下载时是「下载并启用」，下载、编译时显示进度
    func selectRow(in page: SettingsPage) -> (detail: String, accessory: NSView)? {
        guard !NovaData.lexiconInstalled else { return nil }
        let data = NovaData.shared
        switch data.activity[.lexicon] {
        case .downloading(let progress)?:
            return ("正在下载词库 \(Int(progress * 100))%", SettingsKit.progress(progress) { data.cancel(.lexicon); data.cancel(.model) })
        case .processing?:
            return ("正在转换、编译词库（约半分钟），好了自动启用", SettingsKit.spinner())
        case .checking?:
            return ("正在连接 GitHub…", SettingsKit.spinner())
        case nil:
            let failure = data.failure[.lexicon]
            let button = SettingButton(title: failure == nil ? "下载并启用" : "重试") { [weak page] in
                page?.confirm("下载 Nova 的词库和模型？",
                              "要下载约 150 MB（词库 31 MB、GPT-2 模型 116 MB），词库下好后在本机转换、编译约半分钟（这时会多用约 2 GB 内存），"
                                  + "然后自动切到 Nova。模型晚一点下完也能先打字。", "下载") { data.installAndEnable() }
            }
            return (failure.map { "\($0)。请检查网络后重试。" } ?? info.summary, button)
        }
    }

    /// 自定义词、快捷短语写进自定义短语（RimeCustom），变了就重新部署；没在用时下次初始化再写
    func customWordsSaved(_ words: [CustomWord]) { RimeEngine.nova.refreshCustom() }
    func quickPhrasesSaved(_ phrases: [QuickPhrase]) { RimeEngine.nova.refreshCustom() }

    func engineSections(in page: SettingsPage) -> [EngineSection] {
        [("整句模型", [ResourceRow.make(resources[0], confirm: page.confirm)]),
         ("词库", [ResourceRow.make(resources[1], confirm: page.confirm)])]
    }

    func onboardingRows() -> (rows: [NSView], note: String) {
        let rows = [NovaResource(.lexicon, onboarding: true), NovaResource(.model, onboarding: true)]
            .map { ResourceRow.make($0, confirm: nil, onboarding: true) }
        let data = NovaData.shared
        let downloading = [NovaData.Part.lexicon, .model].contains { data.activity[$0] != nil }
        let note = NovaData.lexiconInstalled && NovaData.installed(.model) != nil ? "已经在用了。"
            : downloading ? "下载在后台继续，可以先往下走；词库好了自动切到 Nova，在这之前用水杉打字。"
            : NovaData.lexiconInstalled ? "模型晚一点下也能先打字，首选没那么准。"
            : "词库下好以前用水杉打字，下好了自动切到 Nova。"
        return (rows, note)
    }

    func homeShortcuts(_ base: [Feature]) -> [Feature] {
        base.compactMap { feature in
            switch feature.title {
            case "搜表情和符号": nil
            case "日期时间": Feature(
                title: "日期时间", detail: "打 orq 出今天的日期，osj 出时间，oxq 出星期。",
                symbol: "calendar", color: .systemBlue, badge: "orq", page: "pinyin",
                demo: DemoScript.make { s in
                    s.caption("打 orq 出今天的日期")
                    s.type("orq", Feature.todayCandidates)
                    s.choose(0)
                })
            default: feature
            }
        }
    }
}

/// Nova 的词库或模型（NovaData）：版本和大小，「检查更新」/「更新」，「⋯」里删除（删了 Nova 用不了，换回水杉）
final class NovaResource: EngineResource {
    let part: NovaData.Part
    /// 引导里的样子：没装时按钮是「下载」并且装好就切到 Nova
    private let onboarding: Bool

    init(_ part: NovaData.Part, onboarding: Bool = false) {
        self.part = part
        self.onboarding = onboarding
    }

    var title: String { part == .model ? "GPT-2 中文模型" : "Nova 词库" }
    var symbol: String { part == .model ? "cpu" : "character.book.closed.fill" }
    let tint = NSColor.systemPurple
    var help: String {
        part == .model
            ? "Nova 的整句模型（nova-ime/nova-model，GPL-3.0），每按一个键给整句重新打分。没有它也能打字，只是首选没那么准。"
            : "万象拼音正式发布的词库（CC BY 4.0），下载后在本机转成 Nova 的编码再编译。学到的词记在 Nova 自己的用户词库里，换词库不会丢。"
    }
    var installed: Bool { NovaData.installed(part) != nil }

    var state: ResourceState {
        let data = NovaData.shared
        let part = part
        let model = part == .model
        switch data.activity[part] {
        case .downloading(let progress)?:
            return .busy(detail: "正在下载 \(Int(progress * 100))%", progress: progress) { data.cancel(part) }
        case .processing?:
            return .busy(detail: model ? "正在校验…" : "正在转换、编译（约半分钟）…", progress: nil, cancel: nil)
        case .checking?:
            return .busy(detail: onboarding ? "正在连接…" : "正在检查…", progress: nil, cancel: nil)
        case nil:
            break
        }
        guard let installed = NovaData.installed(part) else {
            let failure = data.failure[part]
            let detail = failure.map { "\($0)。请检查网络后重试。" }
                ?? (onboarding ? "还没下载。" : model ? "约 116 MB。没有它也能打字，首选没那么准。" : "没有词库 Nova 用不了。")
            let onboarding = onboarding
            return .idle(detail: detail, primary: ResourceAction(title: failure == nil ? "下载" : "重试") {
                if onboarding { data.installAndEnable() } else { data.download(part) }
            }, more: [])
        }
        var detail = "\(model ? installed.version : "万象 \(installed.version)") · \(installed.bytes / 1_048_576) MB"
        var primary = ResourceAction(title: "检查更新") { data.check(part) }
        if let release = data.available[part] {
            detail += " · 有新版 \(release.version)"
            primary = ResourceAction(title: "更新", confirm: ("更新\(title)？",
                                                            "会下载约 \(max(release.bytes / 1_048_576, 1)) MB\(model ? "" : "，在本机转换、编译约半分钟")。更新好以前照常用现在的。",
                                                            "下载")) { data.download(part) }
        } else if let failure = data.failure[part] {
            detail += " · 检查失败：\(failure)"
        } else if data.upToDate.contains(part) {
            detail += " · 已是最新"
        }
        // 模型版本保护：更新的大版本这一版 App 用不了
        if model, let unsupported = data.unsupportedModel, data.failure[part] == nil {
            detail += " · 有 \(unsupported)，要更新 WoType 才能用"
        }
        return .idle(detail: detail, primary: primary, more: [
            ResourceAction(title: "删除…", confirm: ("删除 Nova 的词库和模型？", "删掉以后 Nova 用不了，会换回水杉。以后可以重新下载。", "删除")) {
                data.remove()
            },
        ])
    }
}
