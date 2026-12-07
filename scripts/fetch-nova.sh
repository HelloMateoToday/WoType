#!/usr/bin/env bash
# 准备 Nova 引擎的数据，放到 data/rime/nova/（librime 的共享数据目录）：
#   - 方案、Lua、码表：从 engine/nova/schema/ 拷（每次都拷，改了马上生效），加上 rime-prelude 的两个文件。
#     App 里只带这些（copy-data.sh）
#   - 加 --data 时（开发、测试用，不在 App 里下载时备好词库和模型）：词库（万象 zrm-fuzhu 版，CC-BY-4.0，
#     用 engine/nova/tools/wx2nova.py 转成 Nova 的「自然码;辅助码」编码）和 GPT-2 模型（nova-ime/nova-model，GPL-3.0，放 nova_lm/）。
#     用户的词库和模型在 App 里下载（NovaData），不随 App 分发
#
#   scripts/fetch-nova.sh [--data]
#
# 版本和校验值写死在下面，升级时一起改。下载的文件缓存在 build/nova-deps/dl/。词库和模型版本没变就不重做。
set -euo pipefail
cd "$(dirname "$0")/.."

# 词库：Nova 上游用的版本（scripts/wanxiang/setup-wanxiang.sh 的 DICT_TAG）
WANXIANG_VERSION=v18.1.8
WANXIANG_SHA256=cd4ce8e745fbedd5a269f80e92023a7f88e8a994e8ded26b2192e8e0a4e5e644
WANXIANG_TABLES="zi.pro jichu.pro cuoyin.pro duoyin.pro diming.pro mingren.pro yiren.pro"
# 模型：发布里的 SHA256SUMS 本身的校验值；两个文件再按它校验
MODEL_VERSION=v1
MODEL_SUMS_SHA256=95118ad5a92d41c3547866b494dd9d8660446afe633316d619b5ba0a96919113

DL=build/nova-deps/dl
DEST=data/rime/nova

if [ -z "${https_proxy:-}${HTTPS_PROXY:-}" ]; then
  proxy=$(scutil --proxy | awk '/HTTPSEnable : 1/{on=1} /HTTPSProxy :/{h=$3} /HTTPSPort :/{p=$3} END{if (on && h && p) print "http://" h ":" p}')
  if [ -n "$proxy" ]; then
    export https_proxy=$proxy http_proxy=$proxy
  fi
fi

fetch() {
  local file="$DL/$1"
  mkdir -p "$(dirname "$file")"
  if [[ ! -f "$file" ]] || ! echo "$3  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "下载 $2"
    curl -fL --retry 3 -o "$file.part" "$2"
    mv "$file.part" "$file"
    echo "$3  $file" | shasum -a 256 -c - >/dev/null || { echo "error: $1 校验不对" >&2; exit 1; }
  fi
}

mkdir -p "$DEST"

# 方案、Lua、码表
rsync -a --delete engine/nova/schema/lua/ "$DEST/lua/"
# 和万象共用的 Lua：句中英文
cp engine/rime/lua/*.lua "$DEST/lua/"
cp engine/nova/schema/*.yaml engine/nova/schema/*.txt "$DEST/"

# Nova 的 default.yaml 引用 Rime 基础包（rime-prelude，LGPL-3.0）的两个文件，鼠须管自带、WoType 没有
PRELUDE=082425ea0684bca36474415d4a0e8db9b016487e
fetch prelude/punctuation.yaml "https://raw.githubusercontent.com/rime/rime-prelude/$PRELUDE/punctuation.yaml" \
  d6f89592149098f0a2d0ed3e5c83f49adb6226cdf1d967b0bc0d293f4e5c496a
fetch prelude/key_bindings.yaml "https://raw.githubusercontent.com/rime/rime-prelude/$PRELUDE/key_bindings.yaml" \
  ee2476598b4cae89068b823868196eb07b5f72007a600814fe5804b39008b3ed
fetch prelude/LICENSE "https://raw.githubusercontent.com/rime/rime-prelude/$PRELUDE/LICENSE" \
  da7eabb7bafdf7d3ae5e9f223aa5bdc1eece45ac569dc21b3b037520b4464768
cp "$DL/prelude/punctuation.yaml" "$DL/prelude/key_bindings.yaml" "$DEST/"

if [[ "${1:-}" != "--data" ]]; then
  echo "Nova 方案 → $DEST"
  exit 0
fi

# 词库
dict_stamp="$WANXIANG_VERSION $(shasum -a 256 engine/nova/tools/wx2nova.py | cut -c1-16)"
if [[ ! -f "$DEST/nova_wx.dict.yaml" || "$(cat "$DEST/.dict" 2>/dev/null)" != "$dict_stamp" ]]; then
  zip="rime-wanxiang-zrm-fuzhu-$WANXIANG_VERSION.zip"
  fetch "$zip" "https://github.com/amzxyz/rime-wanxiang/releases/download/$WANXIANG_VERSION/rime-wanxiang-zrm-fuzhu.zip" "$WANXIANG_SHA256"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  unzip -q "$DL/$zip" 'dicts/*' -d "$tmp"
  echo "转换万象词库 → Nova 编码"
  # shellcheck disable=SC2086
  python3 -I engine/nova/tools/wx2nova.py "$tmp/dicts" "$DEST/nova_wx.dict.yaml" nova_wx $WANXIANG_TABLES
  echo "$dict_stamp" >"$DEST/.dict"
fi

# 模型
if [[ "$(cat "$DEST/nova_lm/.version" 2>/dev/null)" != "$MODEL_VERSION" ]]; then
  base="https://github.com/nova-ime/nova-model/releases/download/$MODEL_VERSION"
  fetch "model-$MODEL_VERSION/SHA256SUMS" "$base/SHA256SUMS" "$MODEL_SUMS_SHA256"
  for f in gpt2.gguf charmap.tsv; do
    sum=$(awk -v f="$f" '$2 == f {print $1}' "$DL/model-$MODEL_VERSION/SHA256SUMS")
    [[ -n "$sum" ]] || { echo "error: SHA256SUMS 里没有 $f" >&2; exit 1; }
    fetch "model-$MODEL_VERSION/$f" "$base/$f" "$sum"
  done
  mkdir -p "$DEST/nova_lm"
  cp "$DL/model-$MODEL_VERSION/gpt2.gguf" "$DL/model-$MODEL_VERSION/charmap.tsv" "$DEST/nova_lm/"
  echo "$MODEL_VERSION" >"$DEST/nova_lm/.version"
fi

echo "Nova 数据 → ${DEST}（$(du -sh "$DEST" | cut -f1)）"
