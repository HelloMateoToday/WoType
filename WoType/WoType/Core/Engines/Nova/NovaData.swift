//
//  NovaData.swift
//  WoType
//
//  Nova 引擎的词库和 GPT-2 模型：不打进 App，用户在设置里下载、检查更新、删除。
//
//  - 模型：nova-ime/nova-model 的发布（GPL-3.0），gpt2.gguf + charmap.tsv，按发布里的 SHA256SUMS 校验，
//    放 Application Support/WoType/nova/nova_lm/（GPT-2 插件先找用户目录）。
//  - 词库：万象拼音正式发布里的 rime-wanxiang-zrm-fuzhu.zip（CC BY 4.0），解出 7 张词表，
//    子进程（WoType --nova-convert、--nova-build，各一个）里转成 Nova 的编码再编译，编好的 nova_wx.table.bin 等放 nova/dict/build/，
//    librime 把它当 prebuilt_data_dir 用（RimeEngine），源文件不留。
//  换上时 librime 先结束再重新初始化（RimeEngine.replaceFiles），期间按键交给应用，不到一秒。
//  装好以前 Nova 用不了：没有词库时 RimeEngine.nova 不启动，设置里选 Nova 要先下载。
//  点「下载并启用」时词库和模型一起下，词库好了就切到 Nova（模型晚一点好也能打字，只是没有 GPT-2 重排）。
//
//  模型版本保护：模型要配得上 App 里的 GPT-2 插件。只下 supportedModel 认的版本（现在是 v1、v1.x），
//  更新的大版本（v2）提示要更新 WoType；下好以后、换上之前还用 NovaModelFile 查一遍文件头，不合格就留着旧的。
//

import CryptoKit
import Foundation
import os

final class NovaData: NSObject, URLSessionDownloadDelegate {

    static let shared = NovaData()

    /// 状态变了（设置页、引导据此刷新）
    static let didChange = Notification.Name("WoTypeNovaDataDidChange")

    enum Part: String, CaseIterable {
        case model, lexicon
    }

    /// 发布里的一个版本
    struct Release: Equatable {
        let version: String
        let date: Date
        /// 要下载的大小（模型是 gpt2.gguf，词库是 zip）
        let bytes: Int64
        /// 文件名 → 下载地址
        let files: [String: URL]
    }

    /// 装着的那份（目录里的 .wotype-version.json）
    struct Installed: Codable, Equatable {
        var version: String
        var date: Date
        /// 装好后占的空间
        var bytes: Int64
    }

    /// 正在做的事
    enum Activity: Equatable {
        case checking
        case downloading(Double)
        case processing
    }

    private(set) var activity: [Part: Activity] = [:] { didSet { changed() } }
    /// 查到的新版（比装着的新，或者还没装）
    private(set) var available: [Part: Release] = [:] { didSet { changed() } }
    /// 查过、已经是最新
    private(set) var upToDate: Set<Part> = [] { didSet { changed() } }
    private(set) var failure: [Part: String] = [:] { didSet { changed() } }
    /// 发布了这一版 App 用不了的模型（版本号）：要更新 WoType 才能用
    private(set) var unsupportedModel: String? { didSet { changed() } }

    /// 这一版 GPT-2 插件（engine/nova/lm/）能用的模型：v1、v1.x。上游 nova-ime/nova-model 发了新的大版本，
    /// 先合并上游的插件代码、试过能用，再改这里
    nonisolated static func supportedModel(_ version: String) -> Bool {
        version == "v1" || version.hasPrefix("v1.")
    }

    /// 点了「下载并启用」：词库装好就切到 Nova
    private(set) var enableWhenReady = false { didSet { changed() } }

    /// 不再「装好就切过去」（引导里改选了别的引擎）；下载照常
    func stopEnabling() {
        enableWhenReady = false
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    // MARK: - 路径

    private nonisolated static var base: URL { NovaProfile.userDirectory }
    nonisolated static var modelDirectory: URL { base.appendingPathComponent("nova_lm", isDirectory: true) }
    /// 编好的词库（librime 的 prebuilt_data_dir）
    nonisolated static var lexiconBuildDirectory: URL { base.appendingPathComponent("dict/build", isDirectory: true) }
    private nonisolated static func versionFile(_ part: Part) -> URL {
        part == .model ? modelDirectory.appendingPathComponent(".wotype-version.json")
            : base.appendingPathComponent("dict/.wotype-version.json")
    }

    /// 装着的那份；没装是 nil
    nonisolated static func installed(_ part: Part) -> Installed? {
        guard let data = try? Data(contentsOf: versionFile(part)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let installed = try? decoder.decode(Installed.self, from: data) else { return nil }
        // 版本文件在、文件被删了也算没装
        let required = part == .model
            ? [modelDirectory.appendingPathComponent("gpt2.gguf"), modelDirectory.appendingPathComponent("charmap.tsv")]
            : [lexiconBuildDirectory.appendingPathComponent("nova_wx.table.bin")]
        return required.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } ? installed : nil
    }

    /// 词库装好了：Nova 能用
    nonisolated static var lexiconInstalled: Bool { installed(.lexicon) != nil }

    private func workDirectory(_ part: Part) -> URL {
        Paths.caches.appendingPathComponent("nova-\(part.rawValue)", isDirectory: true)
    }

    // MARK: - 来源

    private static let api: [Part: URL] = [
        // 模型读发布列表（不只是最新的）：最新的要是这一版用不了，挑能用的里面最新的
        .model: URL(string: "https://api.github.com/repos/nova-ime/nova-model/releases?per_page=30")!,
        .lexicon: URL(string: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/latest")!,
    ]
    /// 每样要下的文件；第一个是大头（进度条按它算）
    private static let assets: [Part: [String]] = [
        .model: ["gpt2.gguf", "SHA256SUMS", "charmap.tsv"],
        .lexicon: ["rime-wanxiang-zrm-fuzhu.zip"],
    ]

    nonisolated static func parseRelease(_ data: Data, part: Part) -> Release? {
        struct Payload: Decodable {
            struct Asset: Decodable {
                let name: String
                let size: Int64
                let browser_download_url: URL
            }
            let tag_name: String
            let published_at: Date
            let assets: [Asset]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: data), let names = assets[part] else { return nil }
        var files: [String: URL] = [:]
        for name in names {
            guard let asset = payload.assets.first(where: { $0.name == name }) else { return nil }
            files[name] = asset.browser_download_url
        }
        let bytes = payload.assets.first { $0.name == names[0] }?.size ?? 0
        return Release(version: payload.tag_name, date: payload.published_at, bytes: bytes, files: files)
    }

    /// 模型的发布列表：能用的里面最新的一个，和比它新、但这一版用不了的版本号（草稿、预发布不算）
    nonisolated static func parseModelReleases(_ data: Data) -> (release: Release?, unsupported: String?)? {
        struct Item: Decodable {
            let draft: Bool
            let prerelease: Bool
        }
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let items = try? JSONDecoder().decode([Item].self, from: data) else { return nil }
        let releases: [Release] = zip(array, items).compactMap { raw, item in
            guard !item.draft, !item.prerelease, let one = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
            return parseRelease(one, part: .model)
        }.sorted { $0.date > $1.date }
        let release = releases.first { supportedModel($0.version) }
        let newer = releases.first { !supportedModel($0.version) && $0.date > (release?.date ?? .distantPast) }
        return (release, newer?.version)
    }

    // MARK: - 检查、下载

    /// 下载并启用：没装的都下，词库装好就切到 Nova。都装好了直接切
    func installAndEnable() {
        if Self.lexiconInstalled {
            Settings.shared.update { $0.pinyinEngine = "nova" }
            if Self.installed(.model) == nil { download(.model) }
            return
        }
        enableWhenReady = true
        for part in Part.allCases where Self.installed(part) == nil { download(part) }
    }

    /// 查有没有新版。then：有新版时接着做什么
    func check(_ part: Part, then: ((Release) -> Void)? = nil) {
        guard activity[part] == nil, let url = Self.api[part] else { return }
        activity[part] = .checking
        failure[part] = nil
        upToDate.remove(part)
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, _, error in
            var unsupported: String?
            var listed = false
            let release: Release?
            if part == .model {
                let parsed = data.flatMap(Self.parseModelReleases)
                release = parsed?.release
                unsupported = parsed?.unsupported
                listed = parsed != nil
            } else {
                release = data.flatMap { Self.parseRelease($0, part: part) }
            }
            DispatchQueue.main.async {
                self.activity[part] = nil
                if part == .model { self.unsupportedModel = unsupported }
                guard let release else {
                    // 读到了发布列表，只是没有这一版能用的模型
                    if listed, let unsupported {
                        self.failure[part] = "只有 \(unsupported)，要更新 WoType 才能用"
                        return
                    }
                    self.failure[part] = error == nil ? "读不到发布信息" : "连不上 GitHub"
                    Log.engine.error("查 Nova \(part.rawValue, privacy: .public) 的新版失败：\(error?.localizedDescription ?? "格式不对", privacy: .public)")
                    return
                }
                // 查的是最新的正式发布：版本号和装着的不一样就是有新版
                if let installed = Self.installed(part), installed.version == release.version {
                    self.available[part] = nil
                    self.upToDate.insert(part)
                } else {
                    self.available[part] = release
                    then?(release)
                }
            }
        }.resume()
    }

    /// 下载最新版（先查）。装着的照常用，换上之前不动
    func download(_ part: Part) {
        if let release = available[part] {
            start(part, release)
        } else {
            check(part) { [weak self] release in self?.start(part, release) }
        }
    }

    func cancel(_ part: Part) {
        for (id, owner) in owners where owner.part == part {
            tasks[id]?.cancel()
            tasks[id] = nil
            owners[id] = nil
        }
        activity[part] = nil
        if part == .lexicon { enableWhenReady = false }
        try? FileManager.default.removeItem(at: workDirectory(part))
    }

    /// 启动时：选着 Nova、词库却没了（删掉了、还没下载）就退回水杉
    static func fallBackIfMissing() {
        guard Settings.shared.config.pinyinEngine == "nova", !lexiconInstalled else { return }
        Log.engine.error("Nova 的词库没了，换回水杉")
        Settings.shared.update { $0.pinyinEngine = "msime" }
    }

    /// 删掉词库和模型。在用 Nova 时先切回水杉
    func remove() {
        for part in Part.allCases { cancel(part) }
        if Settings.shared.config.pinyinEngine == "nova" {
            Settings.shared.update { $0.pinyinEngine = "msime" }
        }
        RimeEngine.nova.replaceFiles {
            try? FileManager.default.removeItem(at: Self.modelDirectory)
            try? FileManager.default.removeItem(at: Self.lexiconBuildDirectory.deletingLastPathComponent())
        }
        available = [:]
        upToDate = []
        Log.engine.info("删除了 Nova 的词库和模型")
    }

    // MARK: - 下载任务（回调在主线程）

    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    private var tasks: [Int: URLSessionTask] = [:]
    /// 下载任务 → 哪一样的哪个文件
    private var owners: [Int: (part: Part, file: String, release: Release)] = [:]
    /// 这一样还剩几个文件没下完
    private var pending: [Part: Set<String>] = [:]

    private func start(_ part: Part, _ release: Release) {
        guard activity[part] == nil || activity[part] == .checking else { return }
        let work = workDirectory(part)
        try? FileManager.default.removeItem(at: work)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        failure[part] = nil
        activity[part] = .downloading(0)
        pending[part] = Set(release.files.keys)
        for (name, url) in release.files {
            let task = session.downloadTask(with: url)
            tasks[task.taskIdentifier] = task
            owners[task.taskIdentifier] = (part, name, release)
            task.resume()
        }
        Log.engine.info("开始下载 Nova \(part.rawValue, privacy: .public) \(release.version, privacy: .public)")
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                                totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        MainActor.assumeIsolated {
            guard let owner = owners[downloadTask.taskIdentifier], owner.file == Self.assets[owner.part]?.first else { return }
            let total = expected > 0 ? expected : owner.release.bytes
            guard total > 0 else { return }
            let progress = min(Double(written) / Double(total), 1)
            if case .downloading(let old) = activity[owner.part], Int(old * 100) == Int(progress * 100) { return }
            activity[owner.part] = .downloading(progress)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // 临时文件出了这个回调就没了，先挪走
        MainActor.assumeIsolated {
            let id = downloadTask.taskIdentifier
            guard let owner = owners[id] else { return }
            tasks[id] = nil
            owners[id] = nil
            let target = workDirectory(owner.part).appendingPathComponent(owner.file)
            try? FileManager.default.removeItem(at: target)
            let ok = (downloadTask.response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? true
            guard ok, (try? FileManager.default.moveItem(at: location, to: target)) != nil else {
                fail(owner.part, "下载失败")
                return
            }
            pending[owner.part]?.remove(owner.file)
            if pending[owner.part]?.isEmpty == true { install(owner.part, owner.release) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        MainActor.assumeIsolated {
            guard let owner = owners[task.taskIdentifier] else { return }
            tasks[task.taskIdentifier] = nil
            owners[task.taskIdentifier] = nil
            if (error as NSError).code == NSURLErrorCancelled { return }
            fail(owner.part, "下载失败：\(error.localizedDescription)")
        }
    }

    private func fail(_ part: Part, _ message: String) {
        for (id, owner) in owners where owner.part == part {
            tasks[id]?.cancel()
            tasks[id] = nil
            owners[id] = nil
        }
        try? FileManager.default.removeItem(at: workDirectory(part))
        activity[part] = nil
        failure[part] = message
        if part == .lexicon { enableWhenReady = false }
        Log.engine.error("Nova \(part.rawValue, privacy: .public)：\(message, privacy: .public)")
    }

    // MARK: - 换上

    private func install(_ part: Part, _ release: Release) {
        activity[part] = .processing
        let work = workDirectory(part)
        DispatchQueue.global(qos: .utility).async {
            let result = part == .model ? Self.prepareModel(in: work) : Self.prepareLexicon(in: work)
            DispatchQueue.main.async {
                switch result {
                case .failure(let message):
                    self.fail(part, message)
                case .success(let bytes):
                    let installed = Installed(version: release.version, date: release.date, bytes: bytes)
                    // 在 librime 的队列上挪文件（在用 Nova 时先结束、挪完重新初始化），挪好了再切引擎
                    RimeEngine.nova.replaceFiles({
                        Self.moveIn(part, from: work, installed: installed)
                        try? FileManager.default.removeItem(at: work)
                    }, done: {
                        self.activity[part] = nil
                        self.available[part] = nil
                        self.upToDate.insert(part)
                        Log.engine.info("Nova \(part.rawValue, privacy: .public) \(release.version, privacy: .public) 装好了")
                        if part == .lexicon, self.enableWhenReady {
                            self.enableWhenReady = false
                            Settings.shared.update { $0.pinyinEngine = "nova" }
                        }
                    })
                }
            }
        }
    }

    private enum Prepared {
        case success(Int64)
        case failure(String)
    }

    /// 模型：按 SHA256SUMS 校验两个文件
    private nonisolated static func prepareModel(in work: URL) -> Prepared {
        guard let sums = try? String(contentsOf: work.appendingPathComponent("SHA256SUMS"), encoding: .utf8) else {
            return .failure("下载的模型缺少校验文件")
        }
        var expected: [String: String] = [:]
        for line in sums.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 2 { expected[String(fields[1])] = String(fields[0]).lowercased() }
        }
        var bytes: Int64 = 0
        for name in ["gpt2.gguf", "charmap.tsv"] {
            let file = work.appendingPathComponent(name)
            guard let sum = expected[name], let actual = sha256(file), actual == sum else {
                return .failure("模型文件校验不对（\(name)）")
            }
            bytes += size(file)
        }
        // 这一版插件读不读得了（模型版本保护）：读不了就不换上，留着旧的
        if let problem = NovaModelFile.problem(work.appendingPathComponent("gpt2.gguf")) {
            Log.engine.error("下载的 Nova 模型这一版用不了：\(problem, privacy: .public)")
            return .failure("这一版 WoType 用不了这个模型（\(problem)），请更新 WoType")
        }
        return .success(bytes)
    }

    /// 词库：解出 7 张词表，子进程里转换、编译
    private nonisolated static func prepareLexicon(in work: URL) -> Prepared {
        let zip = work.appendingPathComponent("rime-wanxiang-zrm-fuzhu.zip")
        guard run("/usr/bin/unzip", ["-q", "-o", zip.path, "dicts/*", "-d", work.path]).status == 0 else {
            return .failure("解压词库失败")
        }
        guard let executable = Bundle.main.executableURL else { return .failure("找不到 WoType") }
        let started = Date()
        let converted = run(executable.path, ["--nova-convert", work.path])
        guard converted.status == 0 else {
            Log.engine.error("转换 Nova 词库失败（退出码 \(converted.status)）：\(converted.error.suffix(2000), privacy: .public)")
            return .failure("转换词库失败（万象的词表格式可能变了）")
        }
        let result = run(executable.path, ["--nova-build", work.path])
        let table = work.appendingPathComponent("user/build/nova_wx.table.bin")
        guard result.status == 0, size(table) > 50_000_000 else {
            Log.engine.error("编译 Nova 词库失败（退出码 \(result.status)）：\(result.error.suffix(2000), privacy: .public)")
            return .failure("编译词库失败")
        }
        Log.engine.info("Nova 词库转换、编译用时 \(Int(Date().timeIntervalSince(started))) 秒")
        let built = work.appendingPathComponent("user/build", isDirectory: true)
        return .success(builtFiles.reduce(0) { $0 + size(built.appendingPathComponent($1)) })
    }

    /// 编好的词库里留下的文件
    private nonisolated static let builtFiles = ["nova_wx.table.bin", "nova_wx.reverse.bin", "nova.prism.bin"]

    /// librime 结束之后、重新初始化之前做：挪进去、写版本文件。词库连同英文候选的表（nova_english.txt，放 dict/）
    private nonisolated static func moveIn(_ part: Part, from work: URL, installed: Installed) {
        let fm = FileManager.default
        if part == .lexicon {
            let english = lexiconBuildDirectory.deletingLastPathComponent().appendingPathComponent("nova_english.txt")
            try? fm.createDirectory(at: english.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: english)
            try? fm.moveItem(at: work.appendingPathComponent("src/nova_english.txt"), to: english)
        }
        let (target, files, source): (URL, [String], URL) = part == .model
            ? (modelDirectory, ["gpt2.gguf", "charmap.tsv"], work)
            : (lexiconBuildDirectory, builtFiles, work.appendingPathComponent("user/build", isDirectory: true))
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        for name in files {
            let destination = target.appendingPathComponent(name)
            try? fm.removeItem(at: destination)
            try? fm.moveItem(at: source.appendingPathComponent(name), to: destination)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(installed).write(to: versionFile(part))
    }

    // MARK: - 小工具

    private nonisolated static func sha256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
    }

    /// 跑一个子进程，等它结束。只收 stderr，stdout 丢掉
    private nonisolated static func run(_ path: String, _ arguments: [String]) -> (status: Int32, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let err = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = err
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let error = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: error, as: UTF8.self))
    }
}
