//
//  WanxiangFrontend.swift
//  WoType
//
//  万象在界面上的部分：整句模型、词库两样资源，自动更新词库的开关，首页的日期快捷键（/rq）。
//  引擎本身是 RimeEngine.wanxiang（librime + 万象方案）。
//

import Cocoa

final class WanxiangFrontend: EngineFrontend {

    static let shared = WanxiangFrontend()

    let info = EngineCatalog.wanxiang
    var engine: PinyinEngine { RimeEngine.wanxiang }
    let resources: [EngineResource] = [WanxiangNnlm(), WanxiangLexicon()]
    var notifications: [Notification.Name] {
        [RimeEngine.didLoad, WanxiangNnlmModel.didChange, RimeLexiconUpdater.didChange]
    }

    func pageOpened() {}

    /// 自定义词、快捷短语写进自定义短语（RimeCustom），变了就重新部署；没在用时下次初始化再写
    func customWordsSaved(_ words: [CustomWord]) { RimeEngine.wanxiang.refreshCustom() }
    func quickPhrasesSaved(_ phrases: [QuickPhrase]) { RimeEngine.wanxiang.refreshCustom() }

    func engineSections(in page: SettingsPage) -> [EngineSection] {
        [
            ("整句模型", [ResourceRow.make(resources[0], confirm: page.confirm)]),
            ("词库", [
                ResourceRow.make(resources[1], confirm: page.confirm),
                SettingsKit.row(title: "自动更新词库", detail: "每天检查一次，有新版就自动下载并换上。",
                                icon: SettingsIcon(symbol: "arrow.triangle.2.circlepath", color: .systemTeal),
                                accessory: SettingSwitch(isOn: page.config.engineSettings(info.id).autoUpdateLexicon) { [weak page] on in
                                    page?.update { $0.engines[EngineCatalog.wanxiang.id, default: EngineCatalog.wanxiang.defaults].autoUpdateLexicon = on }
                                }),
            ]),
        ]
    }

    /// 万象不用下载东西：整句模型随 App 带
    func onboardingRows() -> (rows: [NSView], note: String) {
        let resource = resources[0]
        let row = SettingsKit.row(title: resource.title, detail: "随 App 带，不用下载。", help: resource.help,
                                  icon: SettingsIcon(symbol: resource.symbol, color: resource.tint),
                                  accessory: Status("已就绪", ok: true))
        return ([row], "选好就能用。")
    }

    func homeShortcuts(_ base: [Feature]) -> [Feature] {
        base.compactMap { feature in
            switch feature.title {
            case "搜表情和符号": nil
            case "日期时间": Feature(
                title: "日期时间", detail: "打 /rq 出今天的日期，/sj 出时间。",
                symbol: "calendar", color: .systemBlue, badge: "/rq", page: "pinyin",
                demo: DemoScript.make { s in
                    s.caption("打 /rq 出今天的日期")
                    s.type("/rq", Feature.todayCandidates)
                    s.choose(0)
                })
            default: feature
            }
        }
    }
}

// MARK: - 资源

/// 万象的整句模型：WowType 的整句增强模型，随 App 带；检查、更新到 WowType 新发布的版本，更新过可以恢复内置的（WanxiangNnlmModel）
final class WanxiangNnlm: EngineResource {
    let title = "整句增强模型"
    let symbol = "brain.head.profile"
    let tint = NSColor.systemPink
    let help = "WowType 训练的整句增强模型（CC BY-SA 4.0），随 App 带。给整句候选重新排序，长句的首选更准。"
        + "WowType 发布了新版时可以在这里更新；更新后觉得不好用，可以在「⋯」里退回随 App 发布的版本。"
    var installed: Bool { WanxiangNnlmModel.activeURL != nil }

    var state: ResourceState {
        let model = WanxiangNnlmModel.shared
        let updated = WanxiangNnlmModel.updated
        let version = [WanxiangNnlmModel.activeVersion.map { "\($0) 版" } ?? "没有模型", updated ? "已更新" : "随 App 发布"]
            .joined(separator: " · ")
        let check = ResourceAction(title: "检查更新") { model.check() }
        let more: [ResourceAction] = updated ? [
            ResourceAction(title: "恢复内置版本…",
                           confirm: ("恢复内置的整句模型？", "会删掉更新的那份，用回随 App 发布的版本。", "恢复")) {
                model.restoreBundled()
            },
        ] : []
        switch model.state {
        case .idle: return .idle(detail: version, primary: check, more: more)
        case .checking: return .busy(detail: "正在检查…", progress: nil, cancel: nil)
        case .upToDate: return .idle(detail: version + " · 已是最新", primary: check, more: more)
        case .available(let release):
            return .idle(detail: version + " · 有 \(release.version) 版（\(max(release.bytes / 1_048_576, 1)) MB）",
                         primary: ResourceAction(title: "更新") { model.update() }, more: more)
        case .downloading(let progress):
            return .busy(detail: "正在下载 \(Int(progress * 100))%", progress: progress) { model.cancel() }
        case .failed(let message):
            return .idle(detail: "更新失败：\(message)。现在的模型没有变。", primary: ResourceAction(title: "重试") { model.check() }, more: more)
        }
    }
}

/// 万象的词库：现在用的是哪天的、检查和更新；更新过以后可以恢复内置的（RimeLexiconUpdater）
final class WanxiangLexicon: EngineResource {
    let title = "万象词库"
    let symbol = "text.book.closed.fill"
    let tint = NSColor.systemOrange
    let help = "从万象拼音的数据仓库下载每天发布的词库。更新后觉得不好用，可以在「⋯」里退回随 App 发布的版本。学到的词、输入习惯不受影响。"
    var installed: Bool { true }

    var state: ResourceState {
        let updater = RimeLexiconUpdater.shared
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = { (date: Date) in formatter.string(from: date) }
        let updated = RimeLexiconUpdater.installed != nil
        let version = [RimeLexiconUpdater.currentDate.map { "\(day($0)) 版" }, updated ? "已更新" : "随 App 发布"]
            .compactMap { $0 }.joined(separator: " · ")
        let check = ResourceAction(title: "检查更新") { updater.check() }
        let more: [ResourceAction] = updated ? [
            ResourceAction(title: "恢复内置版本…",
                           confirm: ("恢复内置词库？", "会删掉更新的那份词库，用回随 App 发布的版本。学到的词和输入习惯不受影响。", "恢复")) {
                updater.restoreBundled()
            },
        ] : []
        switch updater.state {
        case .idle: return .idle(detail: version, primary: check, more: more)
        case .checking: return .busy(detail: "正在检查…", progress: nil, cancel: nil)
        case .upToDate: return .idle(detail: version + " · 已是最新", primary: check, more: more)
        case .available(let release):
            return .idle(detail: version + " · 有 \(day(release.updatedAt)) 版（\(release.bytes / 1_048_576) MB）",
                         primary: ResourceAction(title: "更新") { updater.update() }, more: more)
        case .downloading(let progress):
            return .busy(detail: "正在下载 \(Int(progress * 100))%", progress: progress) { updater.cancel() }
        case .processing: return .busy(detail: "正在编译词库，大约十几秒…", progress: nil, cancel: nil)
        case .failed(let message):
            return .idle(detail: "更新失败：\(message)。现在的词库没有变。", primary: ResourceAction(title: "重试") { updater.check() }, more: more)
        }
    }
}
