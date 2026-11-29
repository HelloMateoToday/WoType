//
//  NovaModelFile.swift
//  WoType
//
//  检查下载的 GPT-2 模型（gpt2.gguf）这一版 GPT-2 插件能不能用：读 GGUF 的文件头，
//  看是不是 GPT-2、插件要的元数据和每一层的权重都在（照 engine/nova/lm/tree_lm.h 的 load() 和 eval() 用到的名字）。
//  NovaData 换上新模型之前查，不合格就留着旧的。文件用内存映射读，只看文件头，不占内存。
//

import Foundation

nonisolated enum NovaModelFile {

    /// 插件要的元数据
    static let requiredKeys = ["gpt2.block_count", "gpt2.embedding_length", "gpt2.attention.head_count", "tokenizer.ggml.tokens"]
    /// 整个模型的权重（output.weight 可以没有：和 token_embd 共用）
    static let requiredTensors = ["token_embd.weight", "position_embd.weight", "output_norm.weight", "output_norm.bias"]
    /// 每一层的权重
    static let layerTensors = ["attn_norm.weight", "attn_norm.bias", "attn_qkv.weight", "attn_qkv.bias",
                               "attn_output.weight", "attn_output.bias", "ffn_norm.weight", "ffn_norm.bias",
                               "ffn_up.weight", "ffn_up.bias", "ffn_down.weight", "ffn_down.bias"]

    /// 不能用的原因；能用是 nil
    static func problem(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return "读不了模型文件" }
        var reader = Reader(data: data)
        do {
            guard try reader.bytes(4) == Data("GGUF".utf8) else { return "不是 GGUF 格式" }
            let version = try reader.u32()
            guard version == 2 || version == 3 else { return "GGUF 版本 \(version) 不认识" }
            let tensorCount = try reader.u64(), keyCount = try reader.u64()
            var keys: [String: UInt64] = [:]  // 只记整数值（层数）；别的只记有没有
            var architecture: String?
            for _ in 0..<keyCount {
                let key = try reader.string()
                let type = try reader.u32()
                if key == "general.architecture", type == 8 {
                    architecture = try reader.string()
                    keys[key] = 0
                } else {
                    keys[key] = try reader.value(type)
                }
            }
            if let architecture, architecture != "gpt2" { return "模型结构是 \(architecture)，不是 GPT-2" }
            for key in requiredKeys where keys[key] == nil { return "缺少 \(key)" }
            guard let layers = keys["gpt2.block_count"], layers > 0, layers < 1000 else { return "层数不对" }
            var tensors = Set<String>()
            var lastOffset: UInt64 = 0
            for _ in 0..<tensorCount {
                tensors.insert(try reader.string())
                let dims = try reader.u32()
                try reader.skip(Int(dims) * 8 + 4)  // 每维的大小、类型
                lastOffset = max(lastOffset, try reader.u64())
            }
            // 权重从文件头后面（按 32 字节对齐）开始；最后一份的起点要在文件里，不然是没下完或被截断
            let alignment = UInt64(keys["general.alignment"].flatMap { $0 > 0 ? $0 : nil } ?? 32)
            let start = (UInt64(reader.offset) + alignment - 1) / alignment * alignment
            guard start + lastOffset < UInt64(data.count) else { return "文件不完整" }
            for name in requiredTensors where !tensors.contains(name) { return "缺少 \(name)" }
            for layer in 0..<layers {
                for name in layerTensors where !tensors.contains("blk.\(layer).\(name)") { return "缺少 blk.\(layer).\(name)" }
            }
            return nil
        } catch {
            return "文件头读不全"
        }
    }

    /// GGUF 文件头的小端读取
    private struct Reader {
        let data: Data
        var offset = 0

        struct End: Error {}

        mutating func bytes(_ count: Int) throws -> Data {
            guard count >= 0, offset + count <= data.count else { throw End() }
            defer { offset += count }
            return data.subdata(in: data.startIndex + offset..<data.startIndex + offset + count)
        }

        mutating func skip(_ count: Int) throws {
            guard count >= 0, offset + count <= data.count else { throw End() }
            offset += count
        }

        mutating func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let raw = try bytes(MemoryLayout<T>.size)
            return raw.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(as: T.self)) }
        }

        mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
        mutating func u64() throws -> UInt64 { try integer(UInt64.self) }

        mutating func string() throws -> String {
            let length = try u64()
            guard length < 1 << 20 else { throw End() }
            return String(decoding: try bytes(Int(length)), as: UTF8.self)
        }

        /// 读一个值：整数返回它的值（UInt64），别的返回 0（只表示有这个键）
        mutating func value(_ type: UInt32) throws -> UInt64 {
            switch type {
            case 0, 1, 7: return UInt64(try integer(UInt8.self))
            case 2, 3: return UInt64(try integer(UInt16.self))
            case 4, 5: return UInt64(try u32())
            case 6: try skip(4); return 0
            case 10, 11: return try u64()
            case 12: try skip(8); return 0
            case 8:
                _ = try string()
                return 0
            case 9:
                let element = try u32(), count = try u64()
                guard count < 1 << 24 else { throw End() }
                for _ in 0..<count { _ = try value(element) }
                return 0
            default:
                throw End()
            }
        }

    }
}
