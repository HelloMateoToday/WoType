//
//  OfflineASRTests.swift
//  WoTypeTests
//
//  离线识别：识别方式的存法；模型装好了的话（scripts/install-asr-data.sh），用 say 合成一句话，
//  经 wotype-asr 边录边识别，看最终文字。
//

import Foundation
import Testing
@testable import WoType

// 一个接一个跑：wotype-asr 同一时刻只有一次识别，新的开始会顶掉旧的
@MainActor @Suite(.serialized)
struct OfflineASRTests {

    @Test func recognizerNames() {
        #expect(VoiceRecognizer(name: "offline.wechat") == .offline(.wechat))
        #expect(VoiceRecognizer(name: "offline.doubao") == .offline(.doubao))
        #expect(VoiceRecognizer.offline(.doubao).name == "offline.doubao")
        // 删掉的体验渠道、认不得的：读成本机
        #expect(VoiceRecognizer(name: "trial.qwen") == .local)
        #expect(VoiceRecognizer(name: "offline.gone") == .local)
    }

    // MARK: - 导入（装到临时目录，不动用户导入的模型）

    /// 仓库里的 sample/asr（Git LFS，要 git lfs pull 过）
    nonisolated static let sample = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("sample/asr")
    nonisolated static var hasSample: Bool {
        FileManager.default.fileExists(atPath: sample.appendingPathComponent("doubao/model.flute").path)
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wotype-asr-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 选整个 sample/asr：两个模型各自认出自己的文件，都是测过的那一版。
    @Test(.enabled(if: hasSample)) func importFindsFilesInFolder() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        for model in OfflineModel.allCases {
            #expect(try OfflineModels.install([Self.sample], for: model, root: root))
            let dir = root.appendingPathComponent(model.rawValue)
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(OfflineModels.untestedMarker).path))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("wechat").path)
        #expect(names.contains("dict.decoder.utf8.txt"))
        #expect(names.contains { $0.hasSuffix(".xnet") })
        // 临时目录都清掉了
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) == ["wechat", "doubao"])
    }

    /// 内容一样、校验值不一样的语音包（改了名、重新压缩）：照样导入，标成「版本未经测试」。
    @Test(.enabled(if: hasSample)) func importAcceptsUntestedVersion() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let unpacked = root.appendingPathComponent("unpacked")
        let repacked = root.appendingPathComponent("picked/其他名字.zip")
        try FileManager.default.createDirectory(at: repacked.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 只取里面的模型包，重新压一个（apk 的签名不要了）
        try Self.run("/usr/bin/unzip", ["-q", Self.sample.appendingPathComponent("wechat").path + "/20260710220526250_ime_asr_decoder_model.apk",
                                        "ime_asr_decoder_model.zip", "-d", unpacked.path])
        try Self.run("/usr/bin/ditto", ["-c", "-k", unpacked.path, repacked.path])
        let models = root.appendingPathComponent("models")
        #expect(try !OfflineModels.install([repacked.deletingLastPathComponent()], for: .wechat, root: models))
        #expect(FileManager.default.fileExists(atPath: models.appendingPathComponent("wechat/" + OfflineModels.untestedMarker).path))
    }

    /// 找不到、找不全：说清楚缺什么，不留下半个模型。
    @Test(.enabled(if: hasSample)) func importReportsMissingFiles() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models")
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(throws: OfflineModels.Failure.notFound("微信的离线语音包")) {
            try OfflineModels.install([empty], for: .wechat, root: models)
        }
        #expect(throws: OfflineModels.Failure.notFound("豆包的识别库和模型")) {
            try OfflineModels.install([empty], for: .doubao, root: models)
        }
        let libs = ["libc++_shared.so", "libiesapplogger.so", "libaudioeffect.so"].map {
            Self.sample.appendingPathComponent("doubao/" + $0)
        }
        #expect(throws: OfflineModels.Failure.missing(["model.flute"])) {
            try OfflineModels.install(libs, for: .doubao, root: models)
        }
        #expect(!FileManager.default.fileExists(atPath: models.appendingPathComponent("doubao").path))
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    // MARK: - 识别

    @Test(.enabled(if: OfflineModel.wechat.installed)) func wechatRecognizes() async throws {
        try await recognize(.wechat)
    }

    @Test(.enabled(if: OfflineModel.doubao.installed)) func doubaoRecognizes() async throws {
        try await recognize(.doubao)
    }

    private func recognize(_ model: OfflineModel) async throws {
        let samples = try Self.speech("今天天气不错，我们下午三点去公园散步吧。")
        let recognizer = OfflineRecognizer(model: model)
        var drafts = 0
        recognizer.onRevision = { drafts += 1 }
        // 照录音的节奏 20 ms 一帧地送，草稿才会出来
        for start in stride(from: 0, to: samples.count, by: 320) {
            try recognizer.accept(Array(samples[start..<min(start + 320, samples.count)]))
            try await Task.sleep(for: .milliseconds(20))
        }
        let text = try await recognizer.finish()
        recognizer.close()
        #expect(drafts > 0)
        #expect(text.contains("天气不错"))
        #expect(text.contains("公园散步"))
    }

    /// 用系统的 say 合成 16 kHz 单声道的声音。
    private static func speech(_ text: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wotype-offline-asr-test.wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Tingting", "-o", url.path, "--data-format=LEI16@16000", text]
        try say.run()
        say.waitUntilExit()
        let data = try Data(contentsOf: url)
        try? FileManager.default.removeItem(at: url)
        guard let range = data.range(of: Data("data".utf8)) else { throw CocoaError(.fileReadCorruptFile) }
        let body = data[(range.upperBound + 4)...]
        return stride(from: body.startIndex, to: body.endIndex - 1, by: 2).map { i in
            Float(Int16(bitPattern: UInt16(body[i]) | UInt16(body[i + 1]) << 8)) / 32768
        }
    }
}
