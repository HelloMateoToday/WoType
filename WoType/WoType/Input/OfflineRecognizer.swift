//
//  OfflineRecognizer.swift
//  WoType
//
//  离线识别：微信、豆包的离线模型在 wotype-asr（App 包里的 Contents/MacOS/wotype-asr，engine/asr/）里跑。
//  WoType 按下语音键时把它拉起来，录音每 20 ms 一帧发过去，它边识别边回草稿，松键后回最终文字。
//  协议见 engine/asr/src/main.rs 开头：一行一条 JSON，每次识别一个编号，回来的都带着编号，过期的不理。
//  wotype-asr 闲置 5 分钟自己退出，模型占的内存还给系统；下次要用再拉起（微信载入几毫秒，豆包约 0.7 秒，录音同时在载入）。
//

import Foundation
import os

@MainActor
final class OfflineASRService {

    static let shared = OfflineASRService()

    enum Failure: LocalizedError {
        case unavailable
        case crashed
        case engine(String)
        case timeout

        var errorDescription: String? {
            switch self {
            case .unavailable: "App 包里没有离线识别程序"
            case .crashed: "离线识别程序意外退出"
            case .engine(let message): message
            case .timeout: "离线识别没有回应"
            }
        }
    }

    /// 一次识别收到的消息。
    enum Event {
        case ready
        case partial(String)
        case final(String)
        case failed(Error)
    }

    nonisolated static var executable: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/wotype-asr")
    }

    private var process: Process?
    private var input: FileHandle?
    private let ioQueue = DispatchQueue(label: "com.wotype.offline-asr.io", qos: .userInitiated)
    private var nextID: UInt64 = 0
    private var handlers: [UInt64: (Event) -> Void] = [:]

    /// 按下语音键时调：没在跑就先拉起来。
    func prepare() {
        if process == nil { start() }
    }

    /// 开始一次识别，返回编号。之后的消息都交给 handler。
    func begin(_ model: OfflineModel, handler: @escaping (Event) -> Void) -> UInt64 {
        nextID += 1
        let id = nextID
        if process == nil { start() }
        guard process != nil else {
            handler(.failed(Failure.unavailable))
            return id
        }
        handlers[id] = handler
        send(["op": "begin", "id": id, "engine": model.rawValue, "dir": model.directory.path])
        return id
    }

    func audio(_ id: UInt64, pcm: Data) {
        guard handlers[id] != nil, !pcm.isEmpty else { return }
        // 二进制音频帧：[0x01][id: UInt64 LE][pcmLen: UInt32 LE][raw Int16 LE PCM]
        // 避免每 20ms（50Hz）在主线程做 Base64 + JSONSerialization + 同步 write 系统调用
        var packet = Data(capacity: 13 + pcm.count)
        packet.append(0x01)
        var idLE = id.littleEndian
        var lenLE = UInt32(pcm.count).littleEndian
        withUnsafeBytes(of: &idLE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenLE) { packet.append(contentsOf: $0) }
        packet.append(pcm)
        write(packet)
    }

    func end(_ id: UInt64) {
        guard handlers[id] != nil else { return }
        send(["op": "end", "id": id])
    }

    /// 不要这次的结果了。
    func cancel(_ id: UInt64) {
        guard handlers.removeValue(forKey: id) != nil else { return }
        send(["op": "cancel", "id": id])
    }

    // MARK: - 进程

    private func start() {
        guard FileManager.default.isExecutableFile(atPath: Self.executable.path) else {
            Log.engine.error("App 包里没有 wotype-asr")
            return
        }
        let process = Process()
        process.executableURL = Self.executable
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // 对面退出后再写管道不要收 SIGPIPE（会把 WoType 一起结束），写失败就是了
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let reader = LineSplitter { line in
            Task { @MainActor in OfflineASRService.shared.received(line) }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                reader.append(data)
            }
        }
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            Task { @MainActor in OfflineASRService.shared.terminated(finished, status: status) }
        }
        do {
            try process.run()
        } catch {
            Log.engine.error("拉起 wotype-asr 失败：\(error.localizedDescription, privacy: .public)")
            return
        }
        self.process = process
        input = stdin.fileHandleForWriting
        Log.engine.info("拉起 wotype-asr")
    }

    private func send(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        write(data)
    }

    private func write(_ data: Data) {
        guard let handle = input else { return }
        ioQueue.async {
            do {
                try handle.write(contentsOf: data)
            } catch {
                Log.engine.error("发给 wotype-asr 失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func received(_ line: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let type = object["type"] as? String,
              let id = (object["id"] as? NSNumber)?.uint64Value,
              let handler = handlers[id] else { return }
        let text = object["text"] as? String ?? ""
        switch type {
        case "ready":
            handler(.ready)
        case "partial":
            handler(.partial(text))
        case "final":
            handlers[id] = nil
            handler(.final(text))
        case "error":
            handlers[id] = nil
            let message = object["message"] as? String ?? "识别失败"
            Log.engine.error("wotype-asr：\(message, privacy: .public)")
            handler(.failed(Failure.engine(message)))
        default:
            break
        }
    }

    private func terminated(_ finished: Process, status: Int32) {
        guard finished === process else { return }
        Log.engine.info("wotype-asr 退出（\(status)）")
        process = nil
        input = nil
        // 闲置退出时没有进行中的识别；有的话就是崩了
        let waiting = handlers
        handlers = [:]
        waiting.values.forEach { $0(.failed(Failure.crashed)) }
    }
}

/// 一次用离线模型的听写。
@MainActor
final class OfflineRecognizer: SpeechRecognizer {

    var onRevision: (() -> Void)?
    private(set) var partial = ""
    var recording: [Float]? { nil }

    private var id: UInt64 = 0
    private var failure: Error?
    private var result: String?
    private var waiting: CheckedContinuation<String, Error>?
    private var closed = false

    init(model: OfflineModel) {
        id = OfflineASRService.shared.begin(model) { [weak self] event in self?.handle(event) }
    }

    private func handle(_ event: OfflineASRService.Event) {
        switch event {
        case .ready:
            break
        case .partial(let text):
            guard !closed, text != partial else { return }
            partial = text
            onRevision?()
        case .final(let text):
            result = text
            waiting?.resume(returning: text)
            waiting = nil
        case .failed(let error):
            failure = error
            waiting?.resume(throwing: error)
            waiting = nil
        }
    }

    func accept(_ frame: [Float]) throws {
        if closed { throw VoiceService.Failure.rejected }
        if let failure { throw failure }
        OfflineASRService.shared.audio(id, pcm: VoicePCM.int16Data(frame))
    }

    func finish() async throws -> String {
        if closed { throw VoiceService.Failure.rejected }
        if let failure { throw failure }
        if let result { return result }
        OfflineASRService.shared.end(id)
        let id = id
        // 豆包收尾最多等 3 秒二遍结果，微信长录音整段重算几秒：15 秒没回就算失败
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.id == id else { return }
            self.handle(.failed(OfflineASRService.Failure.timeout))
            OfflineASRService.shared.cancel(id)
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }

    func close() {
        guard !closed else { return }
        closed = true
        OfflineASRService.shared.cancel(id)
        waiting?.resume(throwing: CancellationError())
        waiting = nil
    }
}
