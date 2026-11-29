# Nova（librime + Nova 方案 + GPT-2 插件）：只带方案、Lua、码表；词库和 GPT-2 模型用户在 App 里下载（NovaData）
DATA_DIR=nova
USES_LIBRIME=1

copy_data() {
  local dest=$1 licenses=$2
  scripts/fetch-nova.sh >/dev/null
  mkdir -p "$dest"
  rsync -a --delete --delete-excluded --exclude '*.dict.yaml' --exclude nova_lm --exclude build --exclude .dict data/rime/nova/ "$dest/"
  # 方案、Lua、GPT-2 插件（GPL-3.0）；词库是万象的（CC BY 4.0）
  {
    echo "Nova 星语输入法的引擎 nova-macos（https://github.com/nova-ime/nova-macos），许可证 GPL-3.0（全文见 GPL-3.0.txt）。"
    echo "WoType 用了它的输入方案和 Lua 脚本、GPT-2 插件 nova_lm（源码在 WoType 仓库 engine/nova/，改动逐条记在 engine/nova/UPSTREAM.md）。"
    echo "插件里静态链接了 ggml（https://github.com/ggml-org/ggml，MIT）。"
    echo "不随 App 分发、由用户在设置里下载的："
    echo "  GPT-2 模型 gpt2.gguf、字表 charmap.tsv 来自 nova-model（https://github.com/nova-ime/nova-model），GPL-3.0；"
    echo "  词库下载自万象拼音正式发布的 rime-wanxiang-zrm-fuzhu.zip（https://github.com/amzxyz/rime-wanxiang，CC BY 4.0），"
    echo "  在本机转成 Nova 的编码（WoType 的 NovaLexicon.swift，照 Nova 的 wx2nova.py）。"
    echo "punctuation.yaml、key_bindings.yaml 来自 rime-prelude（https://github.com/rime/rime-prelude），LGPL-3.0。"
  } > "$licenses/nova-engine-GPL-3.0.txt"
  # 插件还没编过时 ggml 的源码还没下载
  scripts/build-nova-lm.sh >/dev/null
  cp build/nova-deps/ggml-*/LICENSE "$licenses/ggml-MIT.txt"
  cp build/nova-deps/dl/prelude/LICENSE "$licenses/rime-prelude-LGPL-3.0.txt"
}

# GPT-2 插件：输入没变就跳过编译
embed_plugins() {
  scripts/build-nova-lm.sh >/dev/null
  rsync -a build/nova-lm/librime-nova-lm.dylib "$1/"
}
