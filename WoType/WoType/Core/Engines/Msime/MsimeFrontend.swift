//
//  MsimeFrontend.swift
//  WoType
//
//  水杉在界面上的部分：整句大模型、词库两样资源，模型大小、自动更新词库、云候选、搜表情、拆字这几行设置。
//  引擎本身是 MsimeHost / MsimeSession。
//

import Cocoa

// MARK: - 引擎接口（PinyinEngine.swift）

extension MsimeSession: PinyinSession {}

extension MsimeHost: PinyinEngine {
    func prepare() {
        prepareInBackground(again: false)
    }

    func settingsChanged(_ config: Config) {
        prepareInBackground(again: options != nil && preparedSettings != MsimeSettings(config))
    }

    var openSession: PinyinSession? { session }

    func session(idle: Bool) -> PinyinSession? {
        currentSession(idle: idle)
    }

    func stop() {}
}

// MARK: - 界面

final class MsimeFrontend: EngineFrontend {

    static let shared = MsimeFrontend()

    let info = EngineCatalog.msime
    var engine: PinyinEngine { MsimeHost.shared }
    lazy var resources: [EngineResource] = [settledModel, MsimeLexicon()]
    var notifications: [Notification.Name] {
        [MsimeHost.didBecomeReady, MsimeHost.lexiconDidChange, MsimeHost.settledModelDidChange]
    }

    private let settledModel = MsimeSettledModel(selectsLarge: false)

    func pageOpened() {
        MsimeHost.shared.refreshLexicon()
        MsimeHost.shared.refreshSettledModel()
    }

    func customWordsSaved(_ words: [CustomWord]) {
        MsimeHost.shared.syncCustomWords(words)
    }

    func quickPhrasesSaved(_ phrases: [QuickPhrase]) {
        MsimeHost.shared.syncQuickPhrases(phrases)
    }

    // MARK: - 设置「拼音引擎」页

    func engineSections(in page: SettingsPage) -> [EngineSection] {
        [
            ("整句模型", [modelRow(in: page), ResourceRow.make(settledModel, confirm: page.confirm)]),
            ("词库", [ResourceRow.make(resources[1], confirm: page.confirm), autoUpdateRow(in: page), cloudRow(in: page)]),
        ]
    }

    /// 整句模型：不用、小模型、大模型、流畅优先
    private func modelRow(in page: SettingsPage) -> NSView {
        let host = MsimeHost.shared
        let config = page.config
        let models = ["none", "small", "large", "fluent"]
        let detail: String
        switch config.msimeModel {
        case "none": detail = "不用模型排序，最快。"
        case "large": detail = host.settledModelInstalled ? "停顿时用大模型再排一遍，最准。" : "大模型还没下载，下载好之前和小模型一样。"
        case "fluent": detail = host.settledModelInstalled ? "按键时不跑模型，最跟手。" : "大模型还没下载，下载好之前和「不用」一样。"
        default: detail = "每次按键用小模型给整句排序。"
        }
        return SettingsKit.row(
            title: "整句模型", detail: detail,
            help: "不用：不用神经模型给整句排序，最快。\n"
                + "小模型：每次按键用小模型（随 App 带，4.5 MB）排序。\n"
                + "大模型：每次按键用小模型，打字停顿时再用大模型把整句排一遍，最准。\n"
                + "流畅优先：按键时不跑模型，停顿一下再用大模型排好；连打时首选可能在停下的瞬间换一次。\n\n"
                + "大模型和流畅优先要先下载大模型（约 24 MB）。",
            icon: SettingsIcon(symbol: "brain.head.profile", color: .systemPink),
            accessory: SettingPopUp(items: ["不用", "小模型", "大模型", "流畅优先"],
                                    selected: models.firstIndex(of: config.msimeModel) ?? 1) { [weak page] index in
                page?.update { $0.msimeModel = models[index] }
            })
    }

    private func autoUpdateRow(in page: SettingsPage) -> NSView {
        SettingsKit.row(title: "自动更新词库", detail: "每天检查一次，有新版自动换上。",
                        icon: SettingsIcon(symbol: "arrow.triangle.2.circlepath", color: .systemTeal),
                        accessory: SettingSwitch(isOn: page.config.engineSettings(info.id).autoUpdateLexicon) { [weak page] on in
                            page?.update { $0.engines[EngineCatalog.msime.id, default: EngineCatalog.msime.defaults].autoUpdateLexicon = on }
                            MsimeHost.shared.setLexiconAutoUpdate(on)
                        })
    }

    // MARK: 云候选

    /// 正在检查能不能连上 Google（开关先停在打开、不能点）
    private var checkingCloud = false

    private func cloudRow(in page: SettingsPage) -> NSView {
        let detail = checkingCloud ? "正在检查能不能连上 Google…" : "停顿时向 Google 要一个本地没有的新词，带 ☁️。"
        let toggle = SettingSwitch(isOn: page.config.cloudCandidates || checkingCloud) { [weak self, weak page] on in
            guard let page else { return }
            self?.cloudToggled(on, page: page)
        }
        toggle.isEnabled = !checkingCloud
        return SettingsKit.row(title: "云候选", detail: detail,
                               help: "打字停顿时，把还没上屏的拼音发给 Google 输入工具，拿回一个候选，补本地词库没有的新词、网络用语。\n\n"
                                   + "已经输入的文字、词库和输入记录不会发送。需要能访问 Google。",
                               icon: SettingsIcon(symbol: "cloud.fill", color: .systemCyan), accessory: toggle)
    }

    /// 打开时先试一次 Google：连不上就说用不了、开关退回去；连得上再确认一次数据要走网络。关掉直接关。
    private func cloudToggled(_ on: Bool, page: SettingsPage) {
        guard on else {
            page.update { $0.cloudCandidates = false }
            return
        }
        checkingCloud = true
        page.reload()
        CloudCandidates.checkGoogle { [weak self, weak page] reachable in
            guard let self, let page else { return }
            self.checkingCloud = false
            let alert = NSAlert()
            if reachable {
                alert.messageText = "开启云候选？"
                alert.informativeText = "开启后，打字停顿时会把还没上屏的拼音通过网络发给 Google 输入工具，候选里会多一个带 ☁️ 的云候选。"
                    + "已经输入的文字、词库和输入记录不会发送。网络慢或断开时照常用本地候选。"
                alert.addButton(withTitle: "开启")
                alert.addButton(withTitle: "取消")
            } else {
                alert.alertStyle = .warning
                alert.messageText = "无法使用云候选"
                alert.informativeText = "连不上 Google 输入工具（inputtools.google.com）。云候选的数据从 Google 获取，"
                    + "现在的网络访问不了它，开启了也不会出现云候选。请检查网络或代理后再试。"
                alert.addButton(withTitle: "好")
            }
            let finish = { [weak page] (response: NSApplication.ModalResponse) in
                guard let page else { return }
                if reachable, response == .alertFirstButtonReturn {
                    page.update { $0.cloudCandidates = true }
                } else {
                    page.reload()
                }
            }
            if let window = page.view.window {
                alert.beginSheetModal(for: window, completionHandler: finish)
            } else {
                finish(alert.runModal())
            }
        }
    }

    // MARK: - 「拼音设置」页

    func pinyinSections(in page: SettingsPage) -> [EngineSection] {
        [("水杉专属", [
            SettingsKit.row(title: "搜表情和符号", detail: "⇧E 表情、⇧M 颜文字、⇧S 符号。",
                            help: "先按 ⇧E（或 ⇧M、⇧S），再打拼音搜索，比如 ⇧E 后打 kaixin 找 😄。",
                            icon: SettingsIcon(symbol: "square.grid.2x2.fill", color: .systemPink),
                            accessory: KeyBadge("⇧E")),
            page.switchRow("拆字", "按 ⇧C 再打部件的拼音，找不认识的字。", \.chaizi, "square.split.2x1.fill", .systemBrown,
                           help: "按 ⇧C 再打各部件的拼音，比如 mumu 找「林」「相」。\n\n"
                               + "开着时，打大写 C 开头的英文也会进入拆字，打完按 ⏎ 原样上屏。"),
        ])]
    }

    // MARK: - 新手引导

    /// 引导里下载大模型时顺手把「整句模型」换成大模型（不然下了也不用）
    private let onboardingModel = MsimeSettledModel(selectsLarge: true)

    func onboardingRows() -> (rows: [NSView], note: String) {
        let row = ResourceRow.make(onboardingModel, confirm: nil, onboarding: true)
        let note = onboardingModel.installed ? "已经在用了。"
            : MsimeHost.shared.settledModelState == "installing" ? "下载在后台继续，可以先往下走。"
            : "不下也能打字，以后可以在设置 › 拼音引擎里下载。"
        return ([row], note)
    }
}

// MARK: - 资源

/// 水杉的整句大模型（24 MB，可选）
final class MsimeSettledModel: EngineResource {
    /// 下载时把「整句模型」换成大模型（引导里用）
    private let selectsLarge: Bool

    init(selectsLarge: Bool) {
        self.selectsLarge = selectsLarge
    }

    var title: String { selectsLarge ? "水杉整句大模型（可选）" : "大模型" }
    let symbol = "arrow.down.circle.fill"
    let tint = NSColor.systemBlue
    let help = "停顿时用大模型把整句再排一遍（约 24 MB），选「大模型」「流畅优先」时要用。"
    var installed: Bool { MsimeHost.shared.settledModelState == "installed" }

    var state: ResourceState {
        let host = MsimeHost.shared
        switch host.settledModelState {
        case "installed":
            return .idle(detail: "24 MB · 已下载", primary: nil, more: [
                ResourceAction(title: "删除…", confirm: ("删除大模型？", "会释放约 24 MB，选「大模型」「流畅优先」时要重新下载。", "删除")) {
                    host.removeSettledModel()
                },
            ])
        case "installing":
            return .busy(detail: "正在下载 \(Int(host.settledModelProgress * 100))%", progress: host.settledModelProgress) {
                host.cancelSettledModelDownload()
            }
        default:
            let selectsLarge = selectsLarge
            return .idle(detail: selectsLarge ? "约 24 MB，打字停顿时把整句再排一遍。" : "约 24 MB，选「大模型」「流畅优先」要先下载。",
                         primary: ResourceAction(title: "下载") {
                             if selectsLarge, ["none", "small"].contains(Settings.shared.config.msimeModel) {
                                 Settings.shared.update { $0.msimeModel = "large" }
                             }
                             host.downloadSettledModel()
                         }, more: [])
        }
    }
}

/// 水杉的词库：版本、检查更新（水杉自己的在线更新），「⋯」里恢复随 App 的词库
final class MsimeLexicon: EngineResource {
    let title = "水杉词库"
    let symbol = "text.book.closed.fill"
    let tint = NSColor.systemOrange
    let help = "水杉词库从水杉的发布页更新。更新后觉得不好用，可以在「⋯」里退回随 App 发布的版本。"
    var installed: Bool { true }

    var state: ResourceState {
        let host = MsimeHost.shared
        let status = host.lexicon
        // 版本是发布名（dict-v2.1.2），只显示数字
        let version = status.map { $0.version.replacingOccurrences(of: "dict-v", with: "") + " 版" } ?? "随 App 发布"
        let check = ResourceAction(title: "检查更新") { host.refreshLexicon(command: "check") }
        var more: [ResourceAction] = []
        if status?.canRollback == true {
            more.append(ResourceAction(title: "恢复内置版本…", confirm: ("恢复内置词库？", "退回随 App 发布的版本。学到的词不受影响。", "恢复")) {
                host.refreshLexicon(command: "rollback")
            })
        }
        switch status?.phase {
        case "checking"?:
            return .busy(detail: "正在检查…", progress: nil, cancel: nil)
        case "downloading"?:
            let total = status?.totalBytes ?? 0, done = status?.downloadedBytes ?? 0
            return .busy(detail: total > 0 ? "正在下载 \(done * 100 / total)%（\(done / 1_048_576) / \(total / 1_048_576) MB）" : "正在下载…",
                         progress: total > 0 ? Double(done) / Double(total) : nil, cancel: nil)
        case "current"?:
            return .idle(detail: version + " · 已是最新", primary: check, more: more)
        case "ready"?:
            return .idle(detail: version + " · 已更新", primary: check, more: more)
        case "failed"?, "interrupted"?:
            return .idle(detail: "更新失败\(status?.error.map { "：\($0)" } ?? "")。现在的词库没有变。",
                         primary: ResourceAction(title: "重试") { host.refreshLexicon(command: "check") }, more: more)
        default:
            return .idle(detail: version, primary: check, more: more)
        }
    }
}
