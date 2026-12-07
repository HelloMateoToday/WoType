//
//  SessionMiddleware.swift
//  WoType
//
//  统一中间调度层：包在任意 PinyinSession（水杉 / 万象 / Nova）外面，一次实现跨引擎的通用候选增强：
//  1. 实时日期 / 时间 / 星期动态候选（riqi、rq、jintian、shijian、sj、xingqi、xq、date、time）；
//  2. 未登录英文词兜底候选（如 figma、vercel：引擎吃不完且无英文候选时，把原样英文放进首位，空格即可上屏）。
//  选中注入的候选（空格、数字键、鼠标点击）直接调用底层 session.commitText(...)，不污染各引擎词库。
//

import Foundation

@MainActor
final class SessionMiddleware: PinyinSession {
    let base: PinyinSession

    /// 供单元测试注入固定时间，生产环境默认当前时间
    var now: () -> Date = { Date() }

    private enum Slot {
        case injected(String)
        case underlying(Int)
    }

    private struct Overlay {
        var slots: [Slot]
        var items: [Snapshot.Item]
        var cursor: Int
        var baseSnapshot: Snapshot
    }

    private var overlay: Overlay?

    init(wrapping base: PinyinSession) {
        self.base = base
    }

    // MARK: - PinyinSession

    var wantsContext: Bool { base.wantsContext }
    var contextLength: Int { base.contextLength }

    func setContext(_ text: String) {
        base.setContext(text)
    }

    func setFocused(_ focused: Bool) {
        if !focused { overlay = nil }
        base.setFocused(focused)
    }

    func spacedCommit(_ text: String, preceding: UInt32, application: String) -> String {
        base.spacedCommit(text, preceding: preceding, application: application)
    }

    func reset(commitPending: Bool) -> Snapshot? {
        overlay = nil
        return base.reset(commitPending: commitPending)
    }

    func commitText(_ text: String) -> Snapshot? {
        overlay = nil
        return base.commitText(text)
    }

    func commitRaw() -> Snapshot? {
        overlay = nil
        return base.commitRaw()
    }

    func toggleGrid() -> Snapshot? {
        overlay = nil
        return base.toggleGrid()
    }

    func scrollGrid(_ rows: Int) -> Snapshot? {
        overlay = nil
        return base.scrollGrid(rows)
    }

    func select(_ index: Int) -> Snapshot? {
        if let active = overlay, active.slots.indices.contains(index) {
            let slot = active.slots[index]
            overlay = nil
            switch slot {
            case .injected(let text):
                return base.commitText(text)
            case .underlying(let origIndex):
                return enhance(base.select(origIndex))
            }
        }
        overlay = nil
        return enhance(base.select(index))
    }

    func key(_ key: UInt32, modifiers: UInt32, preceding: UInt32) -> Snapshot? {
        let plain = modifiers & UInt32(WOTYPE_MOD_CONTROL | WOTYPE_MOD_OPTION | WOTYPE_MOD_COMMAND | WOTYPE_MOD_SHIFT) == 0

        if var active = overlay, plain {
            // 1. 空格：若当前高亮的是注入候选，直接上屏
            if key == 0x20, active.slots.indices.contains(active.cursor) {
                switch active.slots[active.cursor] {
                case .injected(let text):
                    overlay = nil
                    return base.commitText(text)
                case .underlying(let origIndex):
                    overlay = nil
                    return enhance(base.select(origIndex))
                }
            }
            // 2. 数字键 1–9：按增强后的顺位选词
            if (0x31...0x39).contains(key) {
                let idx = Int(key - 0x31)
                if active.slots.indices.contains(idx) {
                    let slot = active.slots[idx]
                    overlay = nil
                    switch slot {
                    case .injected(let text):
                        return base.commitText(text)
                    case .underlying(let origIndex):
                        return enhance(base.select(origIndex))
                    }
                }
            }
            // 3. 左右方向键在当前增强行内移动高亮；行尾再按 → 展开候选网格（照 RimeSession/MsimeSession）
            if key == UInt32(WOTYPE_KEY_RIGHT) {
                if active.cursor + 1 < active.slots.count {
                    active.cursor += 1
                    overlay = active
                    return render(active)
                }
                let hasMore = active.baseSnapshot.hasNext || active.items.count < active.baseSnapshot.candidates.count
                if hasMore {
                    overlay = nil
                    return base.toggleGrid()
                }
                return render(active)
            }
            if key == UInt32(WOTYPE_KEY_LEFT), active.cursor > 0 {
                active.cursor -= 1
                overlay = active
                return render(active)
            }
        }

        overlay = nil
        return enhance(base.key(key, modifiers: modifiers, preceding: preceding))
    }

    // MARK: - 候选增强

    private func enhance(_ snapshot: Snapshot?) -> Snapshot? {
        guard let snap = snapshot else { return nil }
        // 只在刚打完字、高亮位于第 0 位时做候选增强；用户用 →/← 移走高亮后绝不再中途劫持列表或重置光标
        guard snap.mode == .list, snap.first == 0, snap.cursor == 0, snap.selected.isEmpty, snap.numbered,
              snap.caret == nil, snap.commit.isEmpty else {
            return snap
        }
        guard let raw = Self.pureLowercaseASCII(snap.remaining), raw.count >= 2 else {
            return snap
        }

        var insertions: [(at: Int, item: Snapshot.Item)] = []

        // 1. 实时日期 / 时间 / 星期动态候选
        let dynamic = Self.dynamicItems(for: raw, date: now())
        if !dynamic.isEmpty {
            let existing = Set(snap.candidates.map(\.text))
            var offset = 1 // 紧跟首选之后，不抢占「日期 / 时间 / 今天 / 星期」本身
            for item in dynamic where !existing.contains(item.text) {
                insertions.append((at: min(offset, snap.candidates.count + insertions.count), item: item))
                offset += 1
            }
        }

        // 2. 未登录英文词兜底（如 figma、vercel）：引擎未吃掉整串且无任何英文匹配时，把原样词放到第 1 位
        if insertions.isEmpty, let fallback = Self.unknownEnglishFallback(raw: raw, snapshot: snap) {
            insertions.append((at: 0, item: fallback))
        }

        guard !insertions.isEmpty else { return snap }

        // 合并槽位，并按候选窗宽度裁切，确保绝不撑爆一行
        var slots: [Slot] = (0..<snap.candidates.count).map { .underlying($0) }
        var items: [Snapshot.Item] = snap.candidates
        for ins in insertions {
            let pos = min(ins.at, items.count)
            slots.insert(.injected(ins.item.text), at: pos)
            items.insert(ins.item, at: pos)
        }

        let (fittedSlots, fittedItems) = Self.fitRow(slots: slots, items: items)
        guard !fittedItems.isEmpty else { return snap }

        let active = Overlay(slots: fittedSlots, items: fittedItems, cursor: 0, baseSnapshot: snap)
        overlay = active
        return render(active)
    }

    private func render(_ active: Overlay) -> Snapshot {
        let base = active.baseSnapshot
        let cursor = min(active.cursor, active.items.count - 1)
        let highlight = base.selected + active.items[cursor].text
        let complete: Bool
        switch active.slots[cursor] {
        case .injected: complete = true
        case .underlying(let i): complete = (i == base.cursor) ? base.highlightComplete : true
        }
        return Snapshot(
            handled: base.handled, commit: base.commit, mode: base.mode,
            selected: base.selected, remaining: base.remaining, horizontal: base.horizontal,
            columns: active.items.count, first: base.first, cursor: cursor,
            total: max(base.total, active.items.count),
            hasPrev: base.hasPrev, hasNext: base.hasNext || active.items.count < base.candidates.count,
            candidates: active.items, caretBack: base.caretBack,
            numbered: base.numbered, caret: base.caret, rows: base.rows, spans: base.spans,
            highlight: highlight, highlightComplete: complete, translation: base.translation
        )
    }

    // MARK: - 规则实现

    /// 去掉拼音分隔空格和撇号，若是纯 ASCII 小写字母则返回拼接串
    static func pureLowercaseASCII(_ remaining: String) -> String? {
        var out = ""
        out.reserveCapacity(remaining.count)
        for u in remaining.unicodeScalars {
            if u == " " || u == "'" { continue }
            guard u.value >= 0x61 && u.value <= 0x7A else { return nil }
            out.unicodeScalars.append(u)
        }
        return out.isEmpty ? nil : out
    }

    /// 日期 / 时间 / 星期动态候选
    static func dynamicItems(for raw: String, date: Date) -> [Snapshot.Item] {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        guard let y = comps.year, let m = comps.month, let d = comps.day,
              let h = comps.hour, let min = comps.minute, let sec = comps.second,
              let wd = comps.weekday else { return [] }

        let isoDate = String(format: "%04d-%02d-%02d", y, m, d)
        let cnDate = "\(y)年\(m)月\(d)日"
        let hm = String(format: "%02d:%02d", h, min)
        let hms = String(format: "%02d:%02d:%02d", h, min, sec)
        let weekdays = ["日", "一", "二", "三", "四", "五", "六"]
        let w = weekdays[(wd - 1) % 7]

        switch raw {
        case "riqi", "rq", "date":
            return [
                Snapshot.Item(text: isoDate, icon: "calendar"),
                Snapshot.Item(text: cnDate, icon: "calendar"),
            ]
        case "jintian":
            return [
                Snapshot.Item(text: isoDate, icon: "calendar"),
                Snapshot.Item(text: cnDate, icon: "calendar"),
            ]
        case "shijian", "sj", "time":
            return [
                Snapshot.Item(text: hm, icon: "clock"),
                Snapshot.Item(text: hms, icon: "clock"),
            ]
        case "xingqi", "xq":
            return [
                Snapshot.Item(text: "星期\(w)", icon: "calendar"),
                Snapshot.Item(text: "周\(w)", icon: "calendar"),
            ]
        default:
            return []
        }
    }

    /// 常见未登录品牌名大小写表（兜底时优先给规范大小写）
    private static let knownBrands: [String: String] = [
        "figma": "Figma",
        "vercel": "Vercel",
        "supabase": "Supabase",
        "nextjs": "Next.js",
        "nodejs": "Node.js",
        "tailwind": "Tailwind",
        "antigravity": "Antigravity",
        "obsidian": "Obsidian",
        "raycast": "Raycast",
        "linear": "Linear",
        "ollama": "Ollama",
        "langchain": "LangChain",
        "qwen": "Qwen",
        "kimi": "Kimi",
        "doubao": "Doubao",
        "gemini": "Gemini",
    ]

    /// 当引擎无法把纯字母串解析成完整拼音（例如 figma 只吃掉 f 出「分」），自动补一个英文兜底候选
    static func unknownEnglishFallback(raw: String, snapshot: Snapshot) -> Snapshot.Item? {
        guard snapshot.cursor == 0, raw.count >= 3, raw.count <= 14, !snapshot.highlightComplete else { return nil }
        // 已有大小写相同的英文候选就不再重复补
        if snapshot.candidates.contains(where: { $0.text.lowercased() == raw }) { return nil }
        // 必须同时满足：未切出多音节空格且首位候选最多 1 个字（排除高亮单字候选时 librime 返回无空格 preedit 的场景）
        let firstLen = snapshot.candidates.first?.text.count ?? 0
        guard !snapshot.remaining.contains(" ") && firstLen <= 1 else { return nil }
        return Snapshot.Item(text: knownBrands[raw] ?? raw)
    }

    /// 按候选窗宽度裁切一行（最多 9 个，和 RimeSession/MsimeSession 一致）
    private static func fitRow(slots: [Slot], items: [Snapshot.Item]) -> ([Slot], [Snapshot.Item]) {
        let available = CandidateView.rowWidth
        let gap = CandidateView.candidateGap
        var used: CGFloat = 0
        var count = 0
        for i in 0..<min(items.count, 9) {
            let iconW: CGFloat = items[i].icon != nil ? 16 : 0
            let w = CandidateView.candidateWidth(items[i].text, number: i + 1) + iconW
            if i > 0, used + gap + w > available { break }
            used += (i > 0 ? gap : 0) + w
            count = i + 1
        }
        return (Array(slots.prefix(count)), Array(items.prefix(count)))
    }
}
