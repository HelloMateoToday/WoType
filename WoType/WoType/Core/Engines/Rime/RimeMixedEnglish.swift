//
//  RimeMixedEnglish.swift
//  WoType
//
//  句子中间夹英文：woyongiphonedadianhua 出「我用 iPhone 打电话」。万象、Nova 共用一个 Lua 过滤器
//  （engine/rime/lua/wotype_mixed.lua，打包时拷进两边的共享目录），方案里接上它、告诉它用哪个翻译器和英文词表
//  （万象在 WanxiangProfile.customFiles 的补丁里，Nova 在 nova.schema.yaml 里）。
//  这里是两个会话开关，改设置不用重新部署：全拼时才出（双拼打的字母不是拼音），中英文之间加不加空格跟着设置。
//  水杉的引擎改不了切分，不出。
//

import Foundation

nonisolated enum RimeMixedEnglish {
    static func options(_ config: Config, quanpin: Bool) -> [(String, Bool)] {
        [("wotype_mixed", quanpin), ("wotype_mixed_space", config.spaceCJKLatin)]
    }
}
