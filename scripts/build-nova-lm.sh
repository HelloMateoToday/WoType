#!/usr/bin/env bash
# 编 Nova 的 GPT-2 插件 librime-nova-lm.dylib（engine/nova/lm/），产物在 build/nova-lm/。
#
#   scripts/build-nova-lm.sh
#
# 插件用 librime 的 C++ 内部类（Context、Filter……），类的内存布局要和 App 里的 librime 一模一样，所以：
#   - 头文件用和官方包同一版本的 librime 源码（1.17.0，官方包 build/librime 就是它）；
#   - boost 用官方包编译时的版本（librime 1.17.0 的 install-boost.sh：1.89.0），Context 里的 signals2、unordered_map 布局跟着它；
#   - build_config.h 用 engine/nova/lm/include 里的替身：不开日志，LOG() 编成空，不影响任何类的布局。
# ggml（v1.0.0，Nova 的评测数字用的这个版本）从源码静态编进插件：不依赖 Homebrew，也不在运行时 dlopen CPU 后端
# （Hardened Runtime 下动态库要同一个签名，少一个库少一件事）。不用 OpenMP，ggml 用自己的线程池，App 里不用带 libomp。
# 只编 arm64（WoType 只支持 Apple 芯片）；CPU 指令集按 M1 定（dotprod、fp16），新芯片照样能跑。
#
# 版本和校验值写死在下面，升级时一起改。源码包缓存在 build/nova-deps/dl/。输入没变就跳过。
set -euo pipefail
cd "$(dirname "$0")/.."

LIBRIME_VERSION=1.17.0
LIBRIME_SHA256=a60274da5d8b8a7187e6c7e9ba5023334ed7bdd182535e93c4e96de8cf188377
BOOST_VERSION=1.89.0
BOOST_SHA256=85a33fa22621b4f314f8e85e1a5e2a9363d22e4f4992925d4bb3bc631b5a0c7a
GGML_VERSION=1.0.0
GGML_SHA256=27de4df871da091112a1e4ea0e13be70f364af5da666c1246fb26fde2b21fac0

DEPS=build/nova-deps
OUT=build/nova-lm
PLUGIN=$OUT/librime-nova-lm.dylib
B_=${BOOST_VERSION//./_}

[[ -f build/librime/VERSION ]] || scripts/fetch-librime.sh

stamp="librime $LIBRIME_VERSION / boost $BOOST_VERSION / ggml $GGML_VERSION / $(cat engine/nova/lm/nova_lm.cc engine/nova/lm/tree_lm.h engine/nova/lm/include/rime/build_config.h "$0" | shasum -a 256 | cut -c1-16)"
if [[ -f "$PLUGIN" && -f "$OUT/.stamp" && "$(cat "$OUT/.stamp")" == "$stamp" ]]; then
  echo "Nova 插件已是最新：$PLUGIN"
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
fetch "ggml-$GGML_VERSION.tar.gz" "https://github.com/ggml-org/ggml/archive/refs/tags/v$GGML_VERSION.tar.gz" "$GGML_SHA256"

# 解压（解过的目录在就不再解）。boost 只要头文件
if [[ ! -d "$DEPS/librime-$LIBRIME_VERSION/src" ]]; then
  tar -xzf "$DEPS/dl/librime-$LIBRIME_VERSION.tar.gz" -C "$DEPS"
fi
if [[ ! -d "$DEPS/boost_$B_/boost" ]]; then
  echo "解 boost 头文件（约 1 分钟）"
  tar -xjf "$DEPS/dl/boost_$B_.tar.bz2" -C "$DEPS" "boost_$B_/boost"
fi
if [[ ! -d "$DEPS/ggml-$GGML_VERSION/src" ]]; then
  tar -xzf "$DEPS/dl/ggml-$GGML_VERSION.tar.gz" -C "$DEPS"
fi

# ggml：静态库，只要 CPU 后端
GGML_SRC="$DEPS/ggml-$GGML_VERSION"
GGML_BUILD="$DEPS/ggml-build"
if [[ ! -f "$GGML_BUILD/.done-$GGML_VERSION" ]]; then
  echo "编 ggml $GGML_VERSION"
  rm -rf "$GGML_BUILD"
  cmake -S "$GGML_SRC" -B "$GGML_BUILD" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DBUILD_SHARED_LIBS=OFF -DGGML_BACKEND_DL=OFF -DGGML_METAL=OFF -DGGML_BLAS=OFF \
    -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF -DGGML_CPU_ARM_ARCH=armv8.2-a+dotprod+fp16 \
    -DGGML_BUILD_TESTS=OFF -DGGML_BUILD_EXAMPLES=OFF >"$DEPS/ggml-cmake.log"
  cmake --build "$GGML_BUILD" -j 4 >"$DEPS/ggml-build.log" || { tail -30 "$DEPS/ggml-build.log" >&2; exit 1; }
  touch "$GGML_BUILD/.done-$GGML_VERSION"
fi
GGML_LIBS=()
while IFS= read -r lib; do GGML_LIBS+=("$lib"); done < <(find "$GGML_BUILD" -name 'libggml*.a' | sort)
[[ ${#GGML_LIBS[@]} -gt 0 ]] || { echo "error: 没编出 ggml 的静态库" >&2; exit 1; }

echo "编 librime-nova-lm.dylib"
mkdir -p "$OUT"
# 替身 build_config.h 放在最前面，盖住 librime 源码里没有生成的那个
clang++ -O3 -std=c++17 -arch arm64 -mmacosx-version-min=14.0 -dynamiclib -fPIC -Wno-deprecated-declarations \
  -I engine/nova/lm/include -I "$DEPS/librime-$LIBRIME_VERSION/src" -I "$DEPS/boost_$B_" -I "$GGML_SRC/include" \
  engine/nova/lm/nova_lm.cc -o "$PLUGIN.tmp" \
  -install_name @rpath/librime-nova-lm.dylib -Wl,-dead_strip \
  build/librime/lib/librime.1.dylib "${GGML_LIBS[@]}" -framework Accelerate
mv "$PLUGIN.tmp" "$PLUGIN"
codesign --force --sign - "$PLUGIN"
echo "$stamp" >"$OUT/.stamp"
echo "Nova 插件 → ${PLUGIN}（$(du -h "$PLUGIN" | cut -f1)）"
