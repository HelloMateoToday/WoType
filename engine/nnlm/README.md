# wotype-nnlm：万象的整句重排插件

librime 滤镜 `wotype_nnlm_filter`。万象的补丁让翻译器出 24 句整句，这个滤镜用 WowType 的整句增强模型
（`nnlm.bin`，字级 GPT-2，CC BY-SA 4.0）给每句打分，和词频、万象原来的第一句一起比，分最高的放第一句，原来的第一句跟在后面，
别的整句去掉。做法、参数和评测数字见 `wotype_nnlm.cc` 开头的注释。

- `nnlm_model.h`：推理，照 WowType 的 `core/src/nnlm.rs`（MIT OR Apache-2.0，https://github.com/Gloridust/WowType ）改写，
  只读 WTNN 版本 1；矩阵乘用 Accelerate。和 Rust 原版的打分差在 2e-4 以内。
- `wotype_nnlm.cc`：滤镜。
- `include/rime/build_config.h`：librime 生成的头文件的替身（不开日志），同 `engine/nova/lm/include`。

编译：`scripts/build-nnlm.sh` → `build/nnlm/librime-wotype-nnlm.dylib`，打包时 `scripts/engines/wanxiang/engine.sh` 放进 `Frameworks/rime-plugins/`。
模型：`scripts/fetch-nnlm.sh` → `data/nnlm/nnlm.bin`，打包进 `Resources/Data/rime/nnlm/`；更新的放 Rime 用户目录的 `nnlm/`（`WanxiangNnlmModel`）。
补丁（`WanxiangProfile.nnlmPatch`）里的配置：`wotype_nnlm/model`（必填）、`beta`（0.5）、`gamma`（1）、`word_bonus`（−2.4764）、
`min_syllables`（5）、`debug`（会话属性 `wotype_nnlm` 里写每键选了第几句、用了几毫秒）。
