#!/usr/bin/env bash
# 编万象的整句模型插件 librime-wotype-nnlm.dylib（engine/nnlm/），产物在 build/nnlm/。
#
#   scripts/build-nnlm.sh
#
# 和 Nova 的插件一样（scripts/build-nova-lm.sh）：插件用 librime 的 C++ 内部类（Filter、Sentence……），类的内存布局要和
# App 里的 librime 一模一样，所以头文件用和官方包同一版本的 librime 源码（1.17.0），boost 用官方包编译时的版本（1.89.0），
# build_config.h 用 engine/nnlm/include 里的替身（不开日志）。源码包和 Nova 的插件共用 build/nova-deps/ 里的缓存。
# 推理只用系统的 Accelerate，不依赖别的库。只编 arm64（WoType 只支持 Apple 芯片）。
#
# 版本和校验值写死在下面，升级 librime 时和 build-nova-lm.sh 一起改。输入没变就跳过。
set -euo pipefail
cd "$(dirname "$0")/.."

LIBRIME_VERSION=1.17.0
LIBRIME_SHA256=a60274da5d8b8a7187e6c7e9ba5023334ed7bdd182535e93c4e96de8cf188377
BOOST_VERSION=1.89.0
BOOST_SHA256=85a33fa22621b4f314f8e85e1a5e2a9363d22e4f4992925d4bb3bc631b5a0c7a

DEPS=build/nova-deps
OUT=build/nnlm
PLUGIN=$OUT/librime-wotype-nnlm.dylib
B_=${BOOST_VERSION//./_}

[[ -f build/librime/VERSION ]] || scripts/fetch-librime.sh

stamp="librime $LIBRIME_VERSION / boost $BOOST_VERSION / $(cat engine/nnlm/wotype_nnlm.cc engine/nnlm/nnlm_model.h engine/nnlm/include/rime/build_config.h "$0" | shasum -a 256 | cut -c1-16)"
if [[ -f "$PLUGIN" && -f "$OUT/.stamp" && "$(cat "$OUT/.stamp")" == "$stamp" ]]; then
  echo "整句模型插件已是最新：$PLUGIN"
  exit 0
fi

# curl 不读系统代理：没设 https_proxy 时用系统设置里的 HTTPS 代理（同 fetch-librime.sh）
if [ -z "${https_proxy:-}${HTTPS_PROXY:-}" ]; then
  proxy=$(scutil --proxy | awk '/HTTPSEnable : 1/{on=1} /HTTPSProxy :/{h=$3} /HTTPSPort :/{p=$3} END{if (on && h && p) print "http://" h ":" p}')
  if [ -n "$proxy" ]; then
    export https_proxy=$proxy http_proxy=$proxy
  fi
fi

# fetch <文件名> <地址> <sha256>：下载到 $DEPS/dl/，已经有、校验对就不再下
fetch() {
  local file="$DEPS/dl/$1"
  mkdir -p "$DEPS/dl"
  if [[ ! -f "$file" ]] || ! echo "$3  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "下载 $2"
    curl -fL --retry 3 -o "$file.part" "$2"
    mv "$file.part" "$file"
    echo "$3  $file" | shasum -a 256 -c - >/dev/null || { echo "error: $1 校验不对" >&2; exit 1; }
  fi
}

fetch "librime-$LIBRIME_VERSION.tar.gz" "https://github.com/rime/librime/archive/refs/tags/$LIBRIME_VERSION.tar.gz" "$LIBRIME_SHA256"
fetch "boost_$B_.tar.bz2" "https://archives.boost.io/release/$BOOST_VERSION/source/boost_$B_.tar.bz2" "$BOOST_SHA256"
if [[ ! -d "$DEPS/librime-$LIBRIME_VERSION/src" ]]; then
  tar -xzf "$DEPS/dl/librime-$LIBRIME_VERSION.tar.gz" -C "$DEPS"
fi
if [[ ! -d "$DEPS/boost_$B_/boost" ]]; then
  echo "解 boost 头文件（约 1 分钟）"
  tar -xjf "$DEPS/dl/boost_$B_.tar.bz2" -C "$DEPS" "boost_$B_/boost"
fi

echo "编 librime-wotype-nnlm.dylib"
mkdir -p "$OUT"
# 替身 build_config.h 放在最前面，盖住 librime 源码里没有生成的那个
clang++ -O3 -std=c++17 -arch arm64 -mmacosx-version-min=14.0 -dynamiclib -fPIC -Wno-deprecated-declarations \
  -I engine/nnlm/include -I engine/nnlm -I "$DEPS/librime-$LIBRIME_VERSION/src" -I "$DEPS/boost_$B_" \
  engine/nnlm/wotype_nnlm.cc -o "$PLUGIN.tmp" \
  -install_name @rpath/librime-wotype-nnlm.dylib -Wl,-dead_strip \
  build/librime/lib/librime.1.dylib -framework Accelerate
mv "$PLUGIN.tmp" "$PLUGIN"
codesign --force --sign - "$PLUGIN"
echo "$stamp" >"$OUT/.stamp"
echo "整句模型插件 → ${PLUGIN}（$(du -h "$PLUGIN" | cut -f1)）"
