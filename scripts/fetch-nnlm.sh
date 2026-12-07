#!/usr/bin/env bash
# 下载 WowType 的整句增强模型 nnlm.bin（CC BY-SA 4.0），解到 data/nnlm/nnlm.bin，打包时拷进 App 的 Data/rime/nnlm/。
# 万象的插件 wotype_nnlm_filter 用它给整句重排；用户可以在设置里更新到 WowType 新发布的版本（WanxiangNnlmModel）。
#
#   scripts/fetch-nnlm.sh
#
# 版本和校验值（解压后的 sha256，写在 WowType 的发布说明里）写死在下面，升级时一起改。已经有、校验对就跳过。
set -euo pipefail
cd "$(dirname "$0")/.."

TAG=nnlm-2026.11.17
SHA256=d50289dfd10c8a4a0da49fc412bdc61a37c6f63ef1a1cbec4bdb74bf5bb7b52b
URL="https://github.com/Gloridust/WowType/releases/download/$TAG/nnlm.bin.xz"
DEST=data/nnlm/nnlm.bin

if [[ -f "$DEST" ]] && echo "$SHA256  $DEST" | shasum -a 256 -c - >/dev/null 2>&1; then
  echo "整句模型 $TAG 已在 $DEST"
  exit 0
fi

# curl 不读系统代理：没设 https_proxy 时用系统设置里的 HTTPS 代理（同 fetch-librime.sh）
if [ -z "${https_proxy:-}${HTTPS_PROXY:-}" ]; then
  proxy=$(scutil --proxy | awk '/HTTPSEnable : 1/{on=1} /HTTPSProxy :/{h=$3} /HTTPSPort :/{p=$3} END{if (on && h && p) print "http://" h ":" p}')
  if [ -n "$proxy" ]; then
    export https_proxy=$proxy http_proxy=$proxy
  fi
fi

mkdir -p "$(dirname "$DEST")"
echo "下载 $URL"
curl -fL --retry 3 -o "$DEST.xz.part" "$URL"
xz -dc "$DEST.xz.part" >"$DEST.part"
rm "$DEST.xz.part"
echo "$SHA256  $DEST.part" | shasum -a 256 -c - >/dev/null || { rm -f "$DEST.part"; echo "error: nnlm.bin 校验不对" >&2; exit 1; }
mv "$DEST.part" "$DEST"
echo "整句模型 $TAG → $DEST"
