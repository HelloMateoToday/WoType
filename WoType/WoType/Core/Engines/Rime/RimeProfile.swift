//
//  RimeProfile.swift
//  WoType
//
//  librime 上的一个方案：RimeEngine、RimeSession、RimeCustom 只认这个，不认识具体的引擎。
//  万象是 WanxiangProfile，Nova 是 NovaProfile。再接一个 librime 方案：写一个 Profile，
//  在它的文件里加一个 `extension RimeEngine { static let xxx = RimeEngine(profile: …) }`，再写它的 EngineFrontend。
//

import Foundation

/// 方案把打的拼音换成了别的编码（Nova 把全拼换成自然码双拼）时，原样输入记在哪几个会话属性里：
/// 组字区、回车上屏、打了一半上屏都用原样的字母，不用 librime 里的编码
nonisolated struct RimeTypedInput {
    /// 原样输入的字母
    let raw: String
    /// 编码每个位置（0...编码长度）对应原样输入的位置，逗号分开
    let map: String
    /// 原样输入里的光标（编码位置）；空是在末尾
    let cursor: String
}

protocol RimeProfile: AnyObject {
    /// 引擎 id（EngineCatalog、Config.engines 的键）
    var id: String { get }
    /// 方案名（*.schema.yaml）
    var schema: String { get }
    /// 共享目录（只读，App 包里）、用户目录（学到的词、生成的补丁）。绝对路径
    var sharedDirectory: URL { get }
    var userDirectory: URL { get }
    /// 编好的词库在哪（librime 的 prebuilt_data_dir）；nil 是共享目录的 build/
    var prebuiltDirectory: URL? { get }
    /// 现在启动不了的原因（Nova 的词库还没下载）；nil 是能启动
    var unavailable: String? { get }

    /// 按设置写进用户目录的文件：文件名 → 内容；nil 是这个文件不该有（WoType 以前写过的要删掉）。
    /// phrases 是自定义词和快捷短语（已经转义好）。文件开头要有 RimeCustom.header
    func customFiles(config: Config, settings: EngineSettings, phrases: [RimeCustom.Phrase]) -> [String: String?]
    /// 不用重新部署的会话开关（繁体、表情、双拼打法……），按顺序设
    func options(_ config: Config) -> [(String, Bool)]

    var typedInput: RimeTypedInput? { get }
    /// ⇧⌫ 删词前设成 "1"、删完清空的会话属性（让方案删完整段重新解码）；nil 是不用
    var reopenProperty: String? { get }
    /// 光标前的文字写进哪个会话属性（"-" 是没有上文）、取几个字；nil 是方案不要上文
    var contextProperty: String? { get }
    var contextLength: Int { get }

    /// 初始化好了，日志里补一句（万象：有没有语法模型）
    func loadedNote() -> String
    /// 选了这个引擎、开始用（万象：开始每天检查词库更新）
    func prepare()
}

extension RimeProfile {
    var name: String { EngineCatalog.info(id).name }
    var prebuiltDirectory: URL? { nil }
    var unavailable: String? { nil }
    var typedInput: RimeTypedInput? { nil }
    var reopenProperty: String? { nil }
    var contextProperty: String? { nil }
    var contextLength: Int { 8 }
    func loadedNote() -> String { "" }
    func prepare() {}
}
