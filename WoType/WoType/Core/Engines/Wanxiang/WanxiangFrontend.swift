//
//  WanxiangFrontend.swift
//  WoType
//
//  万象在界面上的部分：语法模型、词库两样资源，自动更新词库的开关，首页的日期快捷键（/rq）。
//  引擎本身是 RimeEngine.wanxiang（librime + 万象方案）。
//

import Cocoa

final class WanxiangFrontend: EngineFrontend {

    static let shared = WanxiangFrontend()

    let info = EngineCatalog.wanxiang
    var engine: PinyinEngine { RimeEngine.wanxiang }
    let resources: [EngineResource] = [WanxiangGrammar(), WanxiangLexicon()]
    var notifications: [Notification.Name] {
        [RimeEngine.didLoad, WanxiangGrammarModel.didChange, RimeLexiconUpdater.didChange]
    }

    func pageOpened() {
        WanxiangGrammarModel.shared.refresh()
    }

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

    func onboardingRows() -> (rows: [NSView], note: String) {
        let grammar = WanxiangGrammarModel.shared
        let note: String
        switch grammar.state {
        case .installed: note = "已经在用了。"
        case .downloading: note = "下载在后台继续，可以先往下走。"
        default: note = "不下也能打字，以后可以在设置 › 拼音引擎里下载。"
        }
        return ([ResourceRow.make(WanxiangGrammar(onboarding: true), confirm: nil, onboarding: true)], note)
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

/// 万象的语法模型（约 400 MB，可选）：下载、检查更新、删除（WanxiangGrammarModel）
final class WanxiangGrammar: EngineResource {
    private let onboarding: Bool

    init(onboarding: Bool = false) {
        self.onboarding = onboarding
    }

    var title: String { onboarding ? "万象语法模型（可选）" : "语法模型" }
    var symbol: String { onboarding ? "arrow.down.circle.fill" : "brain.head.profile" }
    var tint: NSColor { onboarding ? .systemBlue : .systemPink }
    let help = "万象的语法模型（CC BY 4.0），不随 App 带，要另外下载（约 400 MB）。不下也能打字，整句没有下了准。"
    var installed: Bool {
        if case .installed = WanxiangGrammarModel.shared.state { return true }
        return false
    }

    var state: ResourceState {
        let model = WanxiangGrammarModel.shared
        switch model.state {
        case .installed(let bytes):
            let size = "\(bytes / 1_048_576) MB"
            let check = ResourceAction(title: "检查更新") { model.checkForUpdate() }
            let remove = ResourceAction(title: "删除…", confirm: ("删除语法模型？", "会释放约 \(bytes / 1_048_576) MB，整句没有现在准。以后可以重新下载。", "删除")) {
                model.remove()
            }
            switch model.update {
            case .available(let newBytes)?:
                // 有新版时「更新」（约 400 MB，点了还要再确认一次）
                return .idle(detail: "\(size) · 有新版（\(newBytes / 1_048_576) MB）",
                             primary: ResourceAction(title: "更新", confirm: ("更新语法模型？", "会重新下载约 \(newBytes / 1_048_576) MB。下载完成前照常使用现在的模型。", "下载")) {
                                 model.download()
                             }, more: [remove])
            case .checking?:
                return .busy(detail: "\(size) · 正在检查…", progress: nil, cancel: nil)
            case .upToDate?:
                return .idle(detail: "\(size) · 已是最新", primary: check, more: [remove])
            case .failed(let message)?:
                return .idle(detail: "\(size) · 检查失败：\(message)", primary: check, more: [remove])
            case nil:
                return .idle(detail: "\(size) · 已下载", primary: check, more: [remove])
            }
        case .downloading(let written, let total):
            return .busy(detail: total > 0 ? "正在下载 \(written * 100 / total)%（\(written / 1_048_576) / \(total / 1_048_576) MB）" : "正在连接…",
                         progress: total > 0 ? Double(written) / Double(total) : nil) { model.cancel() }
        case .missing:
            return .idle(detail: onboarding ? "约 400 MB，按前后文给候选排序。" : "约 400 MB，下载后按上下文选词，整句更准。",
                         primary: ResourceAction(title: "下载") { model.download() }, more: [])
        case .failed:
            return .idle(detail: "下载失败，请检查网络后重试。", primary: ResourceAction(title: "重试") { model.download() }, more: [])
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
