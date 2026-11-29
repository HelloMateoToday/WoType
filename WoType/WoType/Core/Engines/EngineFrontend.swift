//
//  EngineFrontend.swift
//  WoType
//
//  拼音引擎在界面上的部分：每个引擎一个 EngineFrontend，放在它自己的文件夹（Engines/Msime、Engines/Nova、
//  Engines/Wanxiang）。设置页、引导、首页只照这里画，不认识具体的引擎。
//
//  - 资源（词库、模型）统一成 EngineResource：状态（空闲：说明 + 主按钮 + 「⋯」；忙：说明 + 进度），ResourceRow 画成一行
//  - 引擎自己才有的设置行（水杉的模型大小、云候选，万象的自动更新……）由引擎的 EngineFrontend 给
//  - EngineRegistry 列出所有引擎；加、删引擎改这里一行（和 EngineCatalog.all）
//

import Cocoa

// MARK: - 资源

/// 资源行上的一个操作。confirm 有值时先弹确认框（设置页里；引导里直接做）
struct ResourceAction {
    let title: String
    var confirm: (message: String, info: String, button: String)?
    let run: () -> Void
}

enum ResourceState {
    /// 空闲：说明，右边的主操作（nil 是没有按钮），「⋯」里的操作
    case idle(detail: String, primary: ResourceAction?, more: [ResourceAction])
    /// 忙：说明，进度（nil 是转圈），取消（nil 是不能取消）
    case busy(detail: String, progress: Double?, cancel: (() -> Void)?)
}

/// 一样要下载、更新、删除的东西（词库、模型）
protocol EngineResource: AnyObject {
    var title: String { get }
    var symbol: String { get }
    var tint: NSColor { get }
    var help: String { get }
    var state: ResourceState { get }
    /// 装好了（引导里显示「已下载」）
    var installed: Bool { get }
}

enum ResourceRow {
    /// 画成设置里的一行。confirm：弹确认框的地方（设置页）；nil 时操作直接做（引导）。
    /// onboarding：引导里的样子：装好了是「已下载」，忙的时候只有进度条，没有「⋯」
    static func make(_ resource: EngineResource, confirm: ((String, String, String, @escaping () -> Void) -> Void)?,
                     onboarding: Bool = false) -> NSView {
        let detail: String
        let accessory: NSView
        switch resource.state {
        case let .idle(text, primary, more):
            detail = onboarding && resource.installed ? "已下载" : text
            if onboarding {
                accessory = resource.installed ? Status("已下载", ok: true) : primary.map { button($0, confirm) } ?? NSView()
            } else {
                accessory = SettingsKit.resourceAccessory(primary.map { button($0, confirm) },
                                                          more: more.map { action in (action.title, { run(action, confirm) }) })
            }
        case let .busy(text, progress, cancel):
            detail = text
            if let cancel, !onboarding {
                accessory = SettingsKit.progress(progress, cancel: cancel)
            } else if let progress {
                accessory = bar(progress)
            } else {
                accessory = SettingsKit.spinner()
            }
        }
        return SettingsKit.row(title: resource.title, detail: detail, help: resource.help,
                               icon: SettingsIcon(symbol: resource.symbol, color: resource.tint), accessory: accessory)
    }

    /// 没有取消按钮的进度条
    private static func bar(_ fraction: Double) -> NSView {
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = fraction <= 0
        bar.doubleValue = fraction * 100
        bar.widthAnchor.constraint(equalToConstant: 110).isActive = true
        if fraction <= 0 { bar.startAnimation(nil) }
        return bar
    }

    private static func button(_ action: ResourceAction, _ confirm: ((String, String, String, @escaping () -> Void) -> Void)?) -> NSView {
        SettingButton(title: action.title) { run(action, confirm) }
    }

    private static func run(_ action: ResourceAction, _ confirm: ((String, String, String, @escaping () -> Void) -> Void)?) {
        if let ask = action.confirm, let confirm {
            confirm(ask.message, ask.info, ask.button, action.run)
        } else {
            action.run()
        }
    }
}

// MARK: - 引擎的界面

/// 设置页上的一个分组：标题和行
typealias EngineSection = (title: String, rows: [NSView])

protocol EngineFrontend: AnyObject {
    var info: EngineInfo { get }
    var engine: PinyinEngine { get }
    /// 词库、模型
    var resources: [EngineResource] { get }
    /// 这些通知来了，设置页、引导里这个引擎的部分要重画（资源状态变了）
    var notifications: [Notification.Name] { get }

    /// 能直接启用（不用先下载）
    var ready: Bool { get }
    /// 选这个引擎：能用就切过去；要先下载的开始下载，好了自动切（引导里点卡片、设置里点启用）
    func select()
    /// 正在为「选它」做准备（下载中）：引导里卡片显示成选中
    var selecting: Bool { get }
    /// 不再「好了自动切」（引导里改选了别的）
    func cancelSelect()

    /// 设置「拼音引擎」页：「选择引擎」里这一行右边的东西（说明、按钮）；nil 用默认的「启用 / ✓ 使用中」
    func selectRow(in page: SettingsPage) -> (detail: String, accessory: NSView)?
    /// 设置「拼音引擎」页：选中这个引擎时下面的分组（资源、引擎自己的开关）
    func engineSections(in page: SettingsPage) -> [EngineSection]
    /// 「拼音设置」页这个引擎专属的分组
    func pinyinSections(in page: SettingsPage) -> [EngineSection]
    /// 新手引导「选择拼音引擎」：选了这个引擎时下面显示的行和一句提示
    func onboardingRows() -> (rows: [NSView], note: String)
    /// 首页的快捷键：在通用的那份上改（日期怎么打、有没有 ⇧E 搜表情）
    func homeShortcuts(_ base: [Feature]) -> [Feature]
    /// 设置「拼音引擎」页、引导打开了：顺手查一下资源的状态
    func pageOpened()
    /// 自定义词、快捷短语存了（每个引擎都会收到，不管在不在用）：引擎自己的那份跟着改
    func customWordsSaved(_ words: [CustomWord])
    func quickPhrasesSaved(_ phrases: [QuickPhrase])
}

extension EngineFrontend {
    var tint: NSColor { EngineFrontendStyle.color(info.tint) }
    var icon: SettingsIcon { SettingsIcon(symbol: info.symbol, color: tint) }
    var ready: Bool { true }
    func select() { Settings.shared.update { $0.pinyinEngine = info.id } }
    var selecting: Bool { false }
    func cancelSelect() {}
    func selectRow(in page: SettingsPage) -> (detail: String, accessory: NSView)? { nil }
    func pinyinSections(in page: SettingsPage) -> [EngineSection] { [] }
    func homeShortcuts(_ base: [Feature]) -> [Feature] { base }
    func pageOpened() {}
    func customWordsSaved(_ words: [CustomWord]) {}
    func quickPhrasesSaved(_ phrases: [QuickPhrase]) {}

    /// 资源都画成设置页的行（带确认框）
    func resourceRows(in page: SettingsPage) -> [NSView] {
        resources.map { ResourceRow.make($0, confirm: page.confirm) }
    }
}

enum EngineFrontendStyle {
    static func color(_ name: String) -> NSColor {
        switch name {
        case "purple": .systemPurple
        case "green": .systemGreen
        case "teal": .systemTeal
        case "orange": .systemOrange
        case "blue": .systemBlue
        case "pink": .systemPink
        default: .systemGray
        }
    }
}

// MARK: - 注册表

enum EngineRegistry {
    /// 所有引擎的界面部分，顺序照 EngineCatalog.all
    static let frontends: [EngineFrontend] = EngineCatalog.all.map(make)

    private static func make(_ info: EngineInfo) -> EngineFrontend {
        switch info.id {
        case "nova": NovaFrontend.shared
        case "wanxiang": WanxiangFrontend.shared
        default: MsimeFrontend.shared
        }
    }

    static func frontend(_ id: String) -> EngineFrontend {
        frontends.first { $0.info.id == id } ?? frontends.first { $0.info.id == EngineCatalog.defaultID } ?? frontends[0]
    }

    static var current: EngineFrontend { frontend(Settings.shared.config.pinyinEngine) }

    /// 所有引擎资源变化的通知（设置页、引导订阅）
    static var notifications: [Notification.Name] { frontends.flatMap(\.notifications) }

    static func customWordsSaved(_ words: [CustomWord]) {
        frontends.forEach { $0.customWordsSaved(words) }
    }

    static func quickPhrasesSaved(_ phrases: [QuickPhrase]) {
        frontends.forEach { $0.quickPhrasesSaved(phrases) }
    }
}
