//
//  WanxiangNnlmModel.swift
//  WoType
//
//  万象的整句增强模型：WowType 训练的字级 GPT-2（nnlm.bin，WTNN 格式，CC BY-SA 4.0，8.6 MB），
//  librime 插件 wotype_nnlm_filter（engine/nnlm/）用它给万象出的多句整句重排。代替了原来要另外下载的语法模型（约 400 MB）。
//
//  - 随 App 带一份（scripts/fetch-nnlm.sh → App 包的 Data/rime/nnlm/nnlm.bin）。
//  - 「检查更新」读 WowType 的发布列表（Gloridust/WowType，tag 是 nnlm-日期，WowType 把它标成预发布，所以预发布也算），
//    比现在用的新就能「更新」：下载 nnlm.bin.xz、解压、按发布说明里的 sha256 校验、查一遍文件结构，放 Rime 用户目录的 nnlm/。
//    插件按补丁里写的路径找模型（WanxiangProfile），用户目录有能用的就用它，换上时重新初始化 librime。
//  - 「恢复内置版本」删掉用户目录那份。
//  WTNN 换了版本（结构变了）的模型这一版插件读不了，不下载，提示要更新 WoType。
//

import CryptoKit
import Foundation
import os

final class WanxiangNnlmModel: NSObject, URLSessionDownloadDelegate {

    static let shared = WanxiangNnlmModel()

    /// 状态变了（设置页据此刷新）
    static let didChange = Notification.Name("WoTypeWanxiangNnlmModelDidChange")

    /// 发布里的一个版本
    struct Release: Equatable {
        let version: String
        let url: URL
        let bytes: Int64
        /// 解压后的 sha256（发布说明里写的）；没写是 nil，只查文件结构
        let sha256: String?
    }

    enum State: Equatable {
        case idle
        case checking
        case available(Release)
        case downloading(progress: Double)
        case upToDate
        case failed(String)
    }

    private(set) var state: State = .idle {
        didSet { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }

    // MARK: - 文件

    nonisolated static var bundledURL: URL {
        WanxiangProfile.sharedDirectory.appendingPathComponent("nnlm/nnlm.bin")
    }

    nonisolated static var userURL: URL {
        WanxiangProfile.userDirectory.appendingPathComponent("nnlm/nnlm.bin")
    }

    /// 更新过（用户目录里有能用的一份）
    nonisolated static var updated: Bool { version(of: userURL) != nil }

    /// 插件用哪个文件：用户目录有能用的用它，不然用 App 带的；都没有（没打包进来）是 nil
    nonisolated static var activeURL: URL? {
        if updated { return userURL }
        return version(of: bundledURL) != nil ? bundledURL : nil
    }

    nonisolated static var activeVersion: String? { activeURL.flatMap(version(of:)) }

    /// 这一版插件读得了的模型的版本（说明第一行 `wowtype-data: nnlm.bin <版本> <来源>` 里的）；读不了是 nil
    nonisolated static func version(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return check(data).version
    }

    /// 查 WTNN 文件：结构对不对（和 engine/nnlm/nnlm_model.h 读的一样：版本 1、3 层、宽 256、前馈 1024、512 个位置、
    /// float16 权重，文件长度要正好对上）。返回版本，或者不对的原因
    nonisolated static func check(_ data: Data) -> (version: String?, problem: String?) {
        func u32(_ at: Int) -> Int? {
            guard at + 4 <= data.count else { return nil }
            let bytes = data[data.startIndex + at..<data.startIndex + at + 4].map { Int($0) }
            let low: Int = bytes[0] | bytes[1] << 8
            let high: Int = bytes[2] << 16 | bytes[3] << 24
            return low | high
        }
        guard data.count > 12, data.prefix(4) == Data("WTNN".utf8) else { return (nil, "不是 WowType 的模型文件") }
        guard u32(4) == 1 else { return (nil, "模型格式更新了，这一版 WoType 用不了，请更新 WoType") }
        guard let metaLength = u32(8), 12 + metaLength + 8 <= data.count,
              let vocab = u32(12 + metaLength), let chars = u32(16 + metaLength),
              (1000..<65536).contains(vocab), chars <= vocab else { return (nil, "模型文件损坏") }
        let d = 256, ff = 1024, positions = 512, layers = 3
        let perLayer = 2 * d + 3 * d * d + 3 * d + d * d + d + 2 * d + ff * d + ff + d * ff + d
        let weights = vocab * d + positions * d + layers * perLayer + 2 * d
        guard data.count == 20 + metaLength + 8 * chars + 2 * weights else { return (nil, "模型文件不完整或结构变了") }
        let meta = String(decoding: data[(data.startIndex + 12)..<(data.startIndex + 12 + metaLength)], as: UTF8.self)
        let mark = "wowtype-data: nnlm.bin "
        guard let line = meta.split(separator: "\n").first, line.hasPrefix(mark),
              let version = line.dropFirst(mark.count).split(separator: " ").first else { return (nil, "模型文件没有版本") }
        return (String(version), nil)
    }

    /// 版本号按数字逐段比（2026.11.17.0）
    nonisolated static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    // MARK: - 检查

    private static let releasesAPI = URL(string: "https://api.github.com/repos/Gloridust/WowType/releases?per_page=100")!
    private static let assetName = "nnlm.bin.xz"

    /// 发布列表里最新的整句模型（tag 是 nnlm-日期，草稿不算）
    nonisolated static func parseReleases(_ data: Data) -> Release? {
        struct Item: Decodable {
            struct Asset: Decodable {
                let name: String
                let size: Int64
                let browser_download_url: URL
            }
            let tag_name: String
            let draft: Bool
            let body: String?
            let assets: [Asset]
        }
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else { return nil }
        let releases: [Release] = items.compactMap { item in
            guard !item.draft, item.tag_name.hasPrefix("nnlm-"),
                  let asset = item.assets.first(where: { $0.name == assetName }) else { return nil }
            let body = item.body ?? ""
            // 发布说明里写着「数据版本：`2026.11.17.0`」和「sha256：`…`」；没写版本时按 tag 的日期
            let version = firstMatch(#"数据版本[^`]*`([0-9.]+)`"#, in: body)
                ?? String(item.tag_name.dropFirst("nnlm-".count)) + ".0"
            return Release(version: version, url: asset.browser_download_url, bytes: asset.size,
                           sha256: firstMatch(#"sha256[^`]*`([0-9a-f]{64})`"#, in: body))
        }
        return releases.max { newer($1.version, than: $0.version) }
    }

    private nonisolated static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    func check() {
        switch state {
        case .checking, .downloading: return
        default: break
        }
        state = .checking
        var request = URLRequest(url: Self.releasesAPI, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, _, error in
            let release = data.flatMap(Self.parseReleases)
            DispatchQueue.main.async {
                guard let release else {
                    self.state = .failed(error?.localizedDescription ?? "读不到模型的发布信息")
                    return
                }
                if let current = Self.activeVersion, !Self.newer(release.version, than: current) {
                    self.state = .upToDate
                } else {
                    self.state = .available(release)
                }
            }
        }.resume()
    }

    // MARK: - 下载、换上

    private var task: URLSessionDownloadTask?
    private var release: Release?
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)

    func update() {
        guard case .available(let release) = state else { return }
        download(release)
    }

    /// 下载这一版、换上（测试里直接调）
    func download(_ release: Release) {
        guard task == nil else { return }
        self.release = release
        state = .downloading(progress: 0)
        task = session.downloadTask(with: release.url)
        task?.resume()
        Log.engine.info("开始下载整句模型 \(release.version, privacy: .public)")
    }

    func cancel() {
        task?.cancel()
        task = nil
        state = .idle
    }

    /// 删掉更新的那份，用回 App 带的。补丁里的模型路径跟着换（重新初始化时按现在的文件生成，所以先删再初始化）；
    /// 插件读模型时整个读进内存，librime 开着时删文件不要紧
    func restoreBundled() {
        state = .idle
        try? FileManager.default.removeItem(at: Self.userURL.deletingLastPathComponent())
        RimeEngine.wanxiang.reload()
        Log.engine.info("恢复内置的整句模型")
    }

    private func fail(_ message: String) {
        task = nil
        state = .failed(message)
        Log.engine.error("整句模型更新失败：\(message, privacy: .public)")
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                                totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        MainActor.assumeIsolated {
            let total = expected > 0 ? expected : (release?.bytes ?? 0)
            guard total > 0, task === downloadTask else { return }
            let progress = min(Double(written) / Double(total), 1)
            if case .downloading(let old) = state, Int(old * 100) == Int(progress * 100) { return }
            state = .downloading(progress: progress)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // 临时文件出了这个回调就没了，先读进来（7.7 MB）
        let compressed = try? Data(contentsOf: location)
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        MainActor.assumeIsolated {
            guard task === downloadTask, let release else { return }
            task = nil
            guard status == 200, let compressed else { return fail("下载失败（HTTP \(status)）") }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.prepare(compressed, release: release)
                DispatchQueue.main.async { self.install(result, release: release) }
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        MainActor.assumeIsolated {
            guard self.task === task else { return }
            if (error as NSError).code == NSURLErrorCancelled { return }
            fail("下载失败：\(error.localizedDescription)")
        }
    }

    /// 解压、校验、查结构：好了返回解压后的数据，不然返回原因
    private nonisolated static func prepare(_ compressed: Data, release: Release) -> Result<Data, NnlmError> {
        guard let data = try? (compressed as NSData).decompressed(using: .lzma) as Data else {
            return .failure(NnlmError("解压失败"))
        }
        if let expected = release.sha256 {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { return .failure(NnlmError("校验不对，文件可能下坏了")) }
        }
        let checked = check(data)
        if let problem = checked.problem { return .failure(NnlmError(problem)) }
        return .success(data)
    }

    /// 写进用户目录再重新初始化 librime：补丁按初始化时的文件生成（RimeEngine.replaceFiles 是先生成补丁再换文件，这里不能用）
    private func install(_ result: Result<Data, NnlmError>, release: Release) {
        switch result {
        case .failure(let error):
            fail(error.message)
        case .success(let data):
            let url = Self.userURL
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                return fail("写不进用户目录：\(error.localizedDescription)")
            }
            state = .upToDate
            RimeEngine.wanxiang.reload()
            Log.engine.info("整句模型更新到 \(release.version, privacy: .public)")
        }
    }
}

struct NnlmError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
