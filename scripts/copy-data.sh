#!/usr/bin/env bash
# 把只读数据和许可证拷进 App 包（Xcode 的「Copy lexicon data」脚本阶段调用）。
#
#   scripts/copy-data.sh <App 包里的 Resources/Data 目录>
#
# 带哪几个拼音引擎照仓库根目录的 engines.list，每个引擎的数据由它的 scripts/engines/<id>/engine.sh 拷。
# engines.list 也拷进去（Data/engines.list）：App 只显示打包了的引擎。
set -euo pipefail
cd "$(dirname "$0")/.."

DEST=${1:?用法：copy-data.sh <目标目录>}
mkdir -p "$DEST"

source scripts/engines/lib.sh
# 每个引擎的数据目录；不在里面的（去掉了的引擎、旧版本的数据）删掉
DIRS=()
for id in "${ENGINES[@]}"; do DIRS+=("$(with_engine "$id" 'echo "$DATA_DIR"')"); done
for path in "$DEST"/* "$DEST"/.[!.]*; do
  [[ -e "$path" ]] || continue
  name=$(basename "$path")
  [[ "$name" == engines.list ]] && continue
  [[ " ${DIRS[*]} " == *" $name "* ]] || rm -rf "$path"
done
printf '%s\n' "${ENGINES[@]}" > "$DEST/engines.list"

# 许可证放在 Resources/Licenses（scripts/build-rust.sh 收集的）
if [[ ! -f build/rust/Licenses/GPL-3.0.txt ]]; then
  echo "error: 没有 build/rust/Licenses，请先运行 scripts/build-rust.sh" >&2
  exit 1
fi
mkdir -p "$DEST/../Licenses"
rsync -a --delete build/rust/Licenses/ "$DEST/../Licenses/"
# 引擎自己的数据和许可证（上面整个同步过，去掉了的引擎的许可证不会留着）
for id in "${ENGINES[@]}"; do
  with_engine "$id" 'copy_data "$DEST/$DATA_DIR" "$DEST/../Licenses"'
done
