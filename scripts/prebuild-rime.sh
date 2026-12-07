#!/usr/bin/env bash
# 预先编译万象方案的词库，产物在 build/rime/wanxiang/（方案文件 + build/），copy-data.sh 拷进 App 包。
# 加 --nova 时只编 Nova 的（build/rime/nova/，开发、测试用）。
#
#   scripts/prebuild-rime.sh
#
# 在输入法进程里从头编译要 9 秒、峰值 1.1 GB 内存，所以打包时用 librime 的 rime_deployer 编好；
# App 里 librime 发现共享目录的 build/ 是最新的就直接用（首次启动 0.2 秒）。
# 万象和 librime 的版本都没变就跳过。
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -f build/librime/VERSION ]] || scripts/fetch-librime.sh
[[ -f data/rime/wanxiang/.release ]] || scripts/fetch-wanxiang.sh

# Nova：--nova 是开发、测试用的（不在 App 里下载，直接把预编译好的词库装进用户目录），App 里不带 Nova 的词库。
# 方案、词库、模型在 data/rime/nova/（scripts/fetch-nova.sh --data），编好放 build/rime/nova/。
# 词库、方案、librime 都没变就跳过（11 秒、峰值 1.9 GB）；Lua、码表、模型每次照拷
prebuild_nova() {
  scripts/fetch-nova.sh --data >/dev/null
  local out=build/rime/nova src=data/rime/nova
  local stamp
  stamp="$(cat "$src/.dict") / $(cat build/librime/VERSION) / $(cat "$src"/*.yaml | shasum -a 256 | cut -c1-16)"
  if [[ ! -f "$out/.prebuilt" || "$(cat "$out/.prebuilt")" != "$stamp" ]]; then
    echo "预编译 Nova 词库（约 10 秒）"
    rm -rf "$out"
    mkdir -p "$out"
    rsync -a "$src/" "$out/"
    local user
    user=$(mktemp -d)
    build/librime/bin/rime_deployer --build "$user" "$out" "$out/build" >"$user/deployer.log" 2>&1 || {
      echo "error: rime_deployer 编译 Nova 方案失败：" >&2
      tail -20 "$user/deployer.log" >&2
      rm -rf "$user"
      exit 1
    }
    rm -rf "$user"
    [[ -f "$out/build/nova_wx.table.bin" ]] || { echo "error: 预编译结果里没有 nova_wx.table.bin" >&2; exit 1; }
    rm -f "$out"/*.dict.yaml
    echo "$stamp" >"$out/.prebuilt"
    echo "Nova 预编译好了 → ${out}（$(du -sh "$out" | cut -f1)）"
  fi
  rsync -a --delete "$src/lua/" "$out/lua/"
  rsync -a --delete "$src/nova_lm/" "$out/nova_lm/"
  cp "$src"/*.txt "$out/"
}
if [[ "${1:-}" == "--nova" ]]; then
  prebuild_nova
  exit 0
fi

OUT=build/rime/wanxiang
stamp="$(cat data/rime/wanxiang/.release) / $(cat build/librime/VERSION)"
if [[ -f "$OUT/.prebuilt" && "$(cat "$OUT/.prebuilt")" == "$stamp" ]]; then
  # Lua 不编译，每次照拷：fetch-wanxiang.sh 的修补改了也能带上
  rsync -a --delete data/rime/wanxiang/lua/ "$OUT/lua/"
  # 和 Nova 共用的 Lua：句中英文
  cp engine/rime/lua/*.lua "$OUT/lua/"
  exit 0
fi

echo "预编译万象方案（约 10 秒）"
rm -rf "$OUT"
mkdir -p "$OUT"
# 用不上的：示例配置和图片、说明
rsync -a --exclude custom --exclude README.md data/rime/wanxiang/ "$OUT/"
user=$(mktemp -d)
trap 'rm -rf "$user"' EXIT
build/librime/bin/rime_deployer --build "$user" "$OUT" "$OUT/build" >"$user/deployer.log" 2>&1 || {
  echo "error: rime_deployer 编译万象方案失败：" >&2
  tail -20 "$user/deployer.log" >&2
  exit 1
}
[[ -f "$OUT/build/wanxiang.table.bin" ]] || { echo "error: 预编译结果里没有 wanxiang.table.bin" >&2; exit 1; }
cp engine/rime/lua/*.lua "$OUT/lua/"
echo "$stamp" >"$OUT/.prebuilt"
echo "万象方案预编译好了 → ${OUT}（$(du -sh "$OUT" | cut -f1)）"
