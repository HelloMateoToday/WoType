//
//  EnginePage.swift
//  WoType
//
//  设置里的「拼音引擎」页：所有引擎（EngineRegistry）同一时间用一个，在第一个分组「选择引擎」里启用。
//  下面只显示在用的那个引擎自己的分组（整句模型、词库……，由它的 EngineFrontend.engineSections 给）。
//  这一页不认识具体的引擎：加、删引擎不用改这里。
//

import Cocoa

final class EnginePage: SettingsPage {
    override var pageTitle: String { "拼音引擎" }
    override var pageSubtitle: String { "\(EngineRegistry.frontends.count) 个引擎同一时间用一个，各自的词库分开记。" }

    /// 引擎准备好、词库更新进度、模型下载进度：刷新这一页
    private var observers: [NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        observers = EngineRegistry.notifications.map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in self?.reload() }
        }
        EngineRegistry.frontends.forEach { $0.pageOpened() }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    override func build() -> [NSView] {
        let current = EngineRegistry.current
        var views: [NSView] = [
            SettingsKit.sectionTitle("选择引擎"),
            SettingsKit.card(EngineRegistry.frontends.map(engineRow)),
        ]
        for section in current.engineSections(in: self) {
            views.append(SettingsKit.sectionTitle(section.title))
            views.append(SettingsKit.card(section.rows))
        }
        return views
    }

    /// 「选择引擎」里的一行：名字、长处，右边「启用」（在用的是「✓ 使用中」，不能点）；
    /// 要先下载的引擎没装好时由它自己给（「下载并启用」、进度）
    private func engineRow(_ engine: EngineFrontend) -> NSView {
        let info = engine.info
        if let custom = engine.selectRow(in: self) {
            return SettingsKit.row(title: info.name, detail: custom.detail, help: info.help, icon: engine.icon, accessory: custom.accessory)
        }
        let inUse = config.pinyinEngine == info.id
        let button = SettingButton(title: inUse ? "✓ 使用中" : "启用") { engine.select() }
        button.isEnabled = !inUse
        return SettingsKit.row(title: info.name, detail: info.summary, help: info.help, icon: engine.icon, accessory: button)
    }
}
