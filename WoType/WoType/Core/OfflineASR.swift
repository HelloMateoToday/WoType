//
//  OfflineASR.swift
//  WoType
//
//  离线识别的模型：微信输入法、豆包输入法的官方离线语音模型。不随 App 带、WoType 也不下载，
//  用户自己拿到官方文件后在设置 › 模型管理里「导入…」，放到 ~/Library/Application Support/WoType/asr/<wechat|doubao>/。
//  识别在 wotype-asr 里跑（OfflineRecognizer.swift）。
//
//  导入时选什么都行（文件、几个文件、文件夹），往文件夹里找几层，按内容认出要的文件，不看文件名对不对、版本是不是我们测过的：
//  - 微信：.apk / .zip 里面有 ime_asr_decoder_model.zip 的就是语音包。wotype-asr import-wechat 解出 .xnet 模型和词表，试载一次；
//  - 豆包：按文件名找三个识别库（.so）和 model.flute，复制过来后 wotype-asr check 真的开一次识别会话。
//  能载入就导入。校验值只用来看是不是测过的那一版（OfflineModel.files）：不是的话目录里放一个 .untested，设置里标「版本未经测试」。
//

import CryptoKit
import Foundation
import os

/// 一个离线识别模型。
nonisolated enum OfflineModel: String, CaseIterable, Codable, Sendable {
    case wechat
    case doubao

    /// 测过的那一版的一个文件：文件名、大小、校验值（sha256 或 md5，十六进制）。
    struct File: Sendable {
        let name: String
        let size: Int64
        let sha256: String?
        let md5: String?
    }

    var title: String {
        switch self {
        case .wechat: "微信 · 离线语音"
        case .doubao: "豆包 · 离线语音"
        }
    }

    var shortTitle: String {
        switch self {
        case .wechat: "微信离线"
        case .doubao: "豆包离线"
        }
    }

    var detail: String {
        switch self {
        case .wechat: "微信输入法的离线模型，约 140 MB，占内存少"
        case .doubao: "豆包输入法的离线模型，约 190 MB"
        }
    }

    /// 测过的那一版（2026-11-29，和 sample/asr/README.md、scripts/install-asr-data.sh 一致）。
    var files: [File] {
        switch self {
        case .wechat:
            [File(name: "20260710220526250_ime_asr_decoder_model.apk", size: 102_920_639, sha256: nil,
                  md5: "28386481eb94ff73b28ee3949c0cf690")]
        case .doubao:
            [File(name: "libc++_shared.so", size: 911_696,
                  sha256: "e8373ee43274541efd2d34fe0588d55bf953612e1417ad47cfd2c4bd1aa383d0", md5: nil),
             File(name: "libiesapplogger.so", size: 67_616,
                  sha256: "08fc4396d0e80aafd83d646ed875289c5987f68a6b3f0827ba1605d2f12130f2", md5: nil),
             File(name: "libaudioeffect.so", size: 7_462_456,
                  sha256: "5303cab48de6ef5db6ace4d54779b0e64f9e2eb6a2600dd41638f6d9b67d110f", md5: nil),
             File(name: "model.flute", size: 185_377_526, sha256: nil, md5: "b78e55b937a6f7da432097d2d9dc7214")]
        }
    }

    /// 打开面板上的说明。
    var pickPrompt: String {
        switch self {
        case .wechat: "选微信输入法的离线语音包，或者放着它的文件夹"
        case .doubao: "选豆包的识别库和模型，或者放着它们的文件夹"
        }
    }

    /// 设置里「?」的说明。
    var help: String {
        switch self {
        case .wechat: "在本机识别，录音不上传。\n导入：微信输入法的离线语音包（.apk，103 MB）"
        case .doubao: "在本机识别，录音不上传。\n导入：3 个 .so 和 model.flute（共 194 MB）"
        }
    }

    /// 导入后放在这里。
    var directory: URL { OfflineModels.root.appendingPathComponent(rawValue, isDirectory: true) }

    /// 导入好了没有（带 10 秒内存缓存，导入/删除时立即失效，避免每次按键同步扫盘）。
    var installed: Bool {
        OfflineModels.isInstalled(self)
    }

    /// 直接查盘（不走缓存）。
    fileprivate var installedOnDisk: Bool {
        let fm = FileManager.default
        switch self {
        case .wechat:
            guard fm.fileExists(atPath: directory.appendingPathComponent("dict.decoder.utf8.txt").path),
                  let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return false }
            return names.contains { $0.hasSuffix(".xnet") }
        case .doubao:
            return files.allSatisfy { (OfflineModels.fileSize(directory.appendingPathComponent($0.name)) ?? 0) > 0 }
        }
    }

    /// 导入的不是测过的那一版（能载入，但识别效果没测过）。
    var untested: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(OfflineModels.untestedMarker).path)
    }

    /// 导入后的文件一共多大。
    var installedBytes: Int64 {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return 0 }
        return names.reduce(0) { $0 + (OfflineModels.fileSize(directory.appendingPathComponent($1)) ?? 0) }
    }
}

@MainActor
final class OfflineModels {

    static let shared = OfflineModels()

    /// 某个模型导入了、删了、正在导入（设置页、新手引导据此刷新）。
    static let didChange = Notification.Name("WoTypeOfflineModelsDidChange")

    nonisolated static var root: URL { Paths.userData.appendingPathComponent("asr", isDirectory: true) }
    nonisolated static let untestedMarker = ".untested"

    nonisolated private static let installedCache = OSAllocatedUnfairLock(
        initialState: [OfflineModel: (checked: ContinuousClock.Instant, installed: Bool)]()
    )
    nonisolated private static let installedCacheTTL: Duration = .seconds(10)

    nonisolated static func invalidateCache(_ model: OfflineModel? = nil) {
        installedCache.withLock { cache in
            if let model {
                cache.removeValue(forKey: model)
            } else {
                cache.removeAll()
            }
        }
    }

    nonisolated static func isInstalled(_ model: OfflineModel, forceRefresh: Bool = false) -> Bool {
        let now = ContinuousClock.now
        if !forceRefresh {
            let hit: Bool? = installedCache.withLock { cache in
                guard let entry = cache[model], now - entry.checked < installedCacheTTL else { return nil }
                return entry.installed
            }
            if let hit { return hit }
        }
        let value = model.installedOnDisk
        installedCache.withLock { $0[model] = (now, value) }
        return value
    }

    /// 往选的文件夹里找几层、最多看多少个文件（选了整个「下载」也不会找太久）
    nonisolated private static let searchDepth = 4
    nonisolated private static let searchLimit = 20_000
    /// import-wechat 认不出语音包时的说法（engine/asr/src/wechat/pack.rs）
    nonisolated private static let notWeChatPack = "不是微信的离线语音包"

    enum Failure: LocalizedError, Equatable {
        case notFound(String)
        case missing([String])
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .notFound(let what): "没找到\(what)"
            case .missing(let names): "缺少 " + names.joined(separator: "、")
            case .invalid(let message): message
            }
        }
    }

    /// 正在导入的
    private(set) var importing: Set<OfflineModel> = []
    /// 上次导入失败的原因
    private(set) var failures: [OfflineModel: String] = [:]

    /// 导入用户选的文件或文件夹。成功后 installed 为真。
    func importFiles(_ urls: [URL], for model: OfflineModel) {
        guard !importing.contains(model) else { return }
        importing.insert(model)
        failures[model] = nil
        post()
        Task {
            do {
                let tested = try await Task.detached(priority: .userInitiated) { try Self.install(urls, for: model) }.value
                Log.engine.info("离线识别：导入了 \(model.rawValue, privacy: .public)（\(tested ? "测过的版本" : "版本未经测试", privacy: .public)）")
            } catch {
                Log.engine.error("离线识别：导入 \(model.rawValue, privacy: .public) 失败：\(error.localizedDescription, privacy: .public)")
                failures[model] = error.localizedDescription
            }
            importing.remove(model)
            Self.invalidateCache(model)
            post()
        }
    }

    func remove(_ model: OfflineModel) {
        try? FileManager.default.removeItem(at: model.directory)
        failures[model] = nil
        Self.invalidateCache(model)
        post()
    }

    private func post() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    // MARK: - 导入（后台线程）

    /// 找出要的文件，装进临时目录并验证能载入，好了整个换成 <root>/<模型>。返回是不是测过的那一版。
    /// root 平时是用户目录里的 asr/，测试时换成临时目录。
    nonisolated static func install(_ urls: [URL], for model: OfflineModel, root: URL = OfflineModels.root) throws -> Bool {
        let fm = FileManager.default
        let candidates = collect(urls)
        let destination = root.appendingPathComponent(model.rawValue, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let temp = root.appendingPathComponent(model.rawValue + ".importing", isDirectory: true)
        let scratch = temp.appendingPathExtension("tmp")  // import-wechat 解包时先写这里
        defer {
            try? fm.removeItem(at: temp)
            try? fm.removeItem(at: scratch)
        }
        try? fm.removeItem(at: temp)

        let tested = switch model {
        case .wechat: try installWeChat(candidates, into: temp)
        case .doubao: try installDoubao(candidates, into: temp)
        }
        if !tested {
            fm.createFile(atPath: temp.appendingPathComponent(untestedMarker).path, contents: nil)
        }
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: temp, to: destination)
        return tested
    }

    /// 选中的文件，加上选中的文件夹往下几层里的文件（跳过隐藏文件和 App 这类包的内部）。
    nonisolated private static func collect(_ urls: [URL]) -> [URL] {
        let fm = FileManager.default
        var files: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            guard isDir.boolValue else {
                files.append(url)
                continue
            }
            guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let file as URL in walker {
                if walker.level > searchDepth {
                    walker.skipDescendants()
                    continue
                }
                if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    files.append(file)
                    if files.count >= searchLimit { return files }
                }
            }
        }
        return files
    }

    /// 微信：.apk / .zip 一个个试着解包（测过的那一版、文件名带 asr 的先试），第一个解得开、载得进的就是。
    nonisolated private static func installWeChat(_ candidates: [URL], into dir: URL) throws -> Bool {
        let known = OfflineModel.wechat.files[0]
        let packs = candidates
            .filter { ["apk", "zip"].contains($0.pathExtension.lowercased()) && (fileSize($0) ?? 0) > 1_000_000 }
            .sorted { rank($0, known) < rank($1, known) }
        for pack in packs.prefix(30) {
            do {
                try runHelper(["import-wechat", pack.path, dir.path])
            } catch Failure.invalid(notWeChatPack) {
                continue
            }
            // 解得开、载得进；载不进（格式变了）的上面直接抛出去，不再试别的
            return fileSize(pack) == known.size && (try? checksumMatches(pack, known)) == true
        }
        throw Failure.notFound("微信的离线语音包")
    }

    /// 测过的那一版排前面，其次文件名里带 asr 的。
    nonisolated private static func rank(_ url: URL, _ known: OfflineModel.File) -> Int {
        if url.lastPathComponent == known.name || fileSize(url) == known.size { return 0 }
        return url.lastPathComponent.lowercased().contains("asr") ? 1 : 2
    }

    /// 豆包：按文件名找齐 4 个（同名的有几个时，优先大小和测过的一样的），复制过来，真的开一次识别会话验证。
    nonisolated private static func installDoubao(_ candidates: [URL], into dir: URL) throws -> Bool {
        let fm = FileManager.default
        var found: [(OfflineModel.File, URL)] = []
        var missing: [String] = []
        for file in OfflineModel.doubao.files {
            let named = candidates.filter { $0.lastPathComponent == file.name }
            if let url = named.first(where: { fileSize($0) == file.size }) ?? named.first {
                found.append((file, url))
            } else {
                missing.append(file.name)
            }
        }
        if found.isEmpty { throw Failure.notFound("豆包的识别库和模型") }
        if !missing.isEmpty { throw Failure.missing(missing) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (file, url) in found {
            try fm.copyItem(at: url, to: dir.appendingPathComponent(file.name))
        }
        try runHelper(["check", "doubao", dir.path])
        return try found.allSatisfy { file, url in try fileSize(url) == file.size && checksumMatches(url, file) }
    }

    /// 跑 wotype-asr 的命令行，失败时把它 stderr 的最后一行当原因。被系统杀掉（豆包的库崩了）也算失败。
    nonisolated private static func runHelper(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = OfflineASRService.executable
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationReason == .exit else { throw Failure.invalid("识别库载入时出错退出") }
        guard process.terminationStatus == 0 else {
            // 豆包的库自己也往 stderr 写日志（[hanbao] 开头的），原因是 wotype-asr 最后写的那一行
            let reason = output.split(separator: "\n").last { !$0.hasPrefix("[") }.map(String.init)
            throw Failure.invalid(reason ?? "载入失败")
        }
    }

    nonisolated private static func checksumMatches(_ url: URL, _ file: OfflineModel.File) throws -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var sha = SHA256()
        var md5 = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            if file.sha256 != nil { sha.update(data: chunk) }
            if file.md5 != nil { md5.update(data: chunk) }
        }
        let hex = { (digest: any Digest) in digest.map { String(format: "%02x", $0) }.joined() }
        if let expected = file.sha256, hex(sha.finalize()) != expected { return false }
        if let expected = file.md5, hex(md5.finalize()) != expected { return false }
        return true
    }

    nonisolated static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    }
}
