//
//  RimeEngine.swift
//  WoType
//
//  librime 上的拼音引擎：一个方案（RimeProfile）一个 RimeEngine，万象、Nova 各一个
//  （RimeEngine.wanxiang、.nova，在各自的 Profile 文件里）。这里不认识具体的方案。只在主线程用；
//  初始化、部署、结束在一条后台串行队列上做。会话见 RimeSession.swift。
//
//  librime 不在编译时链接：运行时从 Contents/Frameworks/librime.1.dylib 载入（scripts/embed-librime.sh 放进去），
//  插件在它旁边的 rime-plugins/。载入失败时 librime 的引擎用不了，水杉照常。
//  所有 librime 引擎共用进程里的一份 librime 和同一条队列：一个进程只能有一套目录，换引擎时前一个结束、后一个按自己的目录初始化。
//

import Foundation
import os

final class RimeEngine {

    let profile: RimeProfile

    /// 建过的所有 librime 引擎（同时只能有一个在用）
    private static var all: [RimeEngine] = []

    init(profile: RimeProfile) {
        self.profile = profile
        Self.all.append(self)
    }

    /// librime 的函数表；库没载入时为 nil
    private(set) var api: UnsafeMutablePointer<RimeApi>?
    /// 初始化好、可以建会话了。之前会话为 nil，按键交给应用
    private(set) var ready = false
    private var loading = false
    /// 要不要用：start 时设上，unload（切回水杉）时清掉。初始化期间切走了，好了就马上结束
    private var wanted = false
    /// 现在这次初始化用的哪份补丁（设置里模糊音、双拼、纠错，自定义词、快捷短语一变就重来）。
    /// 会话从这里查快捷短语上屏后光标停在哪
    private(set) var loadedCustom: RimeCustom?

    /// 初始化、部署、结束都在这条队列上，前后不交叠。所有 librime 引擎共用：librime 进程里只有一份
    private static let queue = DispatchQueue(label: "WoType.rime", qos: .userInitiated)
    private var queue: DispatchQueue { Self.queue }

    /// 初始化好了、重新初始化好了（设置页据此刷新）
    static let didLoad = Notification.Name("WoTypeRimeEngineDidLoad")

    // MARK: - 启动、结束

    /// librime 现在归哪个引擎：最后一次初始化的那个。结束 librime 只由它来做：
    /// 一个引擎还在初始化时切到另一个，前一个初始化完发现不用了，不能把 Nova 刚初始化好的那份结束掉。只在主线程用
    private static var owner: RimeEngine?

    /// 载入库、后台初始化；好了以后 session(idle:) 才给会话。已经好了或正在做就什么都不做。
    /// 另一个 librime 引擎在用就先让它停下（进程里只有一份 librime）
    func start() {
        // 方案要的数据还没有（Nova 的词库还没下载）：不启动
        if let reason = profile.unavailable {
            Log.engine.error("\(reason, privacy: .public)，不启动")
            return
        }
        for other in Self.all where other !== self && other.wanted { other.unload() }
        wanted = true
        guard !ready, !loading else { return }
        guard let api = api ?? Self.loadLibrary() else { return }
        self.api = api
        boot(api, finalizeFirst: false)
    }

    /// 换了语法模型（下载、删除）、补丁（模糊音、双拼、纠错）、词库：结束再重新初始化。期间按键交给应用，不到一秒
    func reload() {
        guard let api, wanted else { return }
        guard ready else {
            // 正在初始化：等它好了再来一遍
            if loading { queue.async { DispatchQueue.main.async { self.reload() } } }
            return
        }
        session = nil
        ready = false
        boot(api, finalizeFirst: true)
    }

    /// 换用户目录里的文件（词库更新、恢复内置）：librime 结束以后在它的队列上做 work，再重新初始化。
    /// 没在用这个引擎时直接做
    /// done：文件换好以后在主线程调（重新初始化排在它后面）
    func replaceFiles(_ work: @escaping @Sendable () -> Void, done: (@MainActor () -> Void)? = nil) {
        let finish: @Sendable () -> Void = {
            work()
            if let done { DispatchQueue.main.async { done() } }
        }
        guard let api, wanted else {
            queue.async(execute: finish)
            return
        }
        guard ready else {
            // 正在初始化：等它好了再来
            if loading { queue.async { DispatchQueue.main.async { self.replaceFiles(work, done: done) } } }
            else { queue.async(execute: finish) }
            return
        }
        session = nil
        ready = false
        queue.async {
            Self.shutdown(api)
            finish()
        }
        boot(api, finalizeFirst: false)
    }

    /// 自定义词、快捷短语存了：变了就重新部署（只重编自定义短语，0.2 秒）。没在用时下次初始化再写
    func refreshCustom() {
        guard ready, RimeCustom(Settings.shared.config, profile: profile) != loadedCustom else { return }
        reload()
    }

    /// 切到别的引擎：关掉会话、结束 librime（放掉映射进来的词库和语法模型）
    func unload() {
        wanted = false
        session = nil
        guard ready, let api else { return }
        ready = false
        guard Self.owner === self else { return }
        Self.owner = nil
        queue.async { Self.shutdown(api) }
    }

    private func boot(_ api: UnsafeMutablePointer<RimeApi>, finalizeFirst: Bool) {
        loading = true
        Self.owner = self
        let custom = RimeCustom(Settings.shared.config, profile: profile)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let shared = profile.sharedDirectory, user = profile.userDirectory, prebuilt = profile.prebuiltDirectory
        queue.async {
            let started = Date()
            // 另一个引擎（或这个引擎上一次）的 librime 还开着就先结束：一个进程同时只能有一份
            if finalizeFirst || Self.live { Self.shutdown(api) }
            custom.write(to: user)
            var traits = Self.traits(sharedDirectory: shared, userDirectory: user, version: version, prebuilt: prebuilt)
            if !Self.didSetup {
                // setup 一个进程只能调一次（注册模块、载入插件）
                api.pointee.setup!(&traits)
                Self.didSetup = true
            }
            api.pointee.initialize!(&traits)
            Self.live = true
            // 每次都全面检查：不全面的那种发现不了 *.custom.yaml 改了。什么都没变时 0.2 秒；
            // 装好或升级后第一次用 App 包里预编译好的词库，也是 0.2 秒；补丁改了重建拼写表 0.3 秒
            if api.pointee.start_maintenance!(1) != 0 {
                api.pointee.join_maintenance_thread!()
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            DispatchQueue.main.async {
                self.loading = false
                guard self.wanted else {
                    // 初始化期间切走了。另一个引擎已经接着初始化了的话，librime 归它，不结束
                    if Self.owner === self {
                        Self.owner = nil
                        self.queue.async { Self.shutdown(api) }
                    }
                    return
                }
                self.loadedCustom = custom
                self.ready = true
                Log.engine.info("librime（\(self.profile.name, privacy: .public)）初始化完成，用时 \(ms) ms\(self.profile.loadedNote(), privacy: .public)")
                NotificationCenter.default.post(name: Self.didLoad, object: self)
            }
        }
    }

    /// 只在 queue 上读写
    private nonisolated(unsafe) static var didSetup = false
    /// librime 初始化着（还没结束）。只在 queue 上读写
    private nonisolated(unsafe) static var live = false

    /// 结束 librime（开着才结束）。只在 queue 上调
    private nonisolated static func shutdown(_ api: UnsafeMutablePointer<RimeApi>) {
        guard live else { return }
        api.pointee.finalize!()
        live = false
    }

    /// prebuilt：编好的词库在哪（RimeProfile.prebuiltDirectory）；nil 是共享目录的 build/
    private nonisolated static func traits(sharedDirectory: URL, userDirectory: URL, version: String,
                                           prebuilt: URL? = nil) -> RimeTraits {
        var traits = RimeTraits()
        traits.data_size = Int32(MemoryLayout<RimeTraits>.stride - MemoryLayout<Int32>.stride)
        traits.shared_data_dir = keep(sharedDirectory.path)
        if let prebuilt { traits.prebuilt_data_dir = keep(prebuilt.path) }
        traits.user_data_dir = keep(userDirectory.path)
        traits.distribution_name = keep("WoType")
        traits.distribution_code_name = keep("WoType")
        traits.distribution_version = keep(version)
        traits.app_name = keep("rime.wotype")
        // 只记错误；空字符串是只写 stderr（输入法进程的 stderr 没人看，不在磁盘上攒日志）
        traits.min_log_level = 2
        traits.log_dir = keep("")
        return traits
    }

    /// librime 可能留着 traits 里的指针，给它一份不释放的拷贝（几个短字符串，每次初始化一份）
    private nonisolated static func keep(_ string: String) -> UnsafePointer<CChar> {
        UnsafePointer(strdup(string)!)
    }

    /// 编译词库的子进程用（WanxiangProfile.build、NovaProfile.build）：拿这两个目录全面部署一次，编好的放在用户目录的 build/。
    /// librime 载不进来返回 false
    static func deploy(sharedDirectory: URL, userDirectory: URL) -> Bool {
        guard let api = loadLibrary() else { return false }
        var traits = Self.traits(sharedDirectory: sharedDirectory, userDirectory: userDirectory, version: "build")
        api.pointee.setup!(&traits)
        api.pointee.initialize!(&traits)
        if api.pointee.start_maintenance!(1) != 0 {
            api.pointee.join_maintenance_thread!()
        }
        api.pointee.finalize!()
        return true
    }

    private typealias GetApi = @convention(c) () -> UnsafeMutablePointer<RimeApi>?

    /// 从 Contents/Frameworks/ 载入 librime，取函数表
    private static func loadLibrary() -> UnsafeMutablePointer<RimeApi>? {
        let path = Bundle.main.privateFrameworksURL?.appendingPathComponent("librime.1.dylib").path ?? ""
        guard let handle = dlopen(path, RTLD_NOW) else {
            let reason = dlerror().map { String(cString: $0) } ?? "unknown"
            Log.engine.fault("载入不了 librime：\(reason, privacy: .public)")
            return nil
        }
        guard let symbol = dlsym(handle, "rime_get_api") else {
            Log.engine.fault("librime 里没有 rime_get_api")
            return nil
        }
        return unsafeBitCast(symbol, to: GetApi.self)()
    }

    // MARK: - 会话（整个进程一个，切输入框只清空）

    private(set) var session: RimeSession?

    var onSettled: ((Snapshot) -> Void)?
}

extension RimeEngine: PinyinEngine {
    func prepare() {
        start()
        profile.prepare()
    }

    func settingsChanged(_ config: Config) {
        // 模糊音、双拼、纠错、快捷短语开关变了：重新初始化（补丁在初始化前写）
        if ready, RimeCustom(config, profile: profile) != loadedCustom {
            reload()
        }
        session?.apply(config)
        // 刚切到这个引擎：还没初始化就开始（好了是空操作）
        start()
    }

    var openSession: PinyinSession? { session }

    func stop() {
        unload()
    }

    func session(idle: Bool) -> PinyinSession? {
        guard ready, let api else { return nil }
        if session == nil {
            session = RimeSession(api: api, engine: self)
            session?.apply(Settings.shared.config)
        }
        return session
    }
}
