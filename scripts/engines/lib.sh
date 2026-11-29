# copy-data.sh、embed-librime.sh 共用：读 engines.list。在仓库根目录下 source
ENGINES=()
while read -r line; do
  line=${line%%#*}
  line=${line//[[:space:]]/}
  [[ -n "$line" ]] && ENGINES+=("$line")
done < engines.list
if [[ ${#ENGINES[@]} -eq 0 ]]; then
  echo "error: engines.list 里没有引擎" >&2
  exit 1
fi
for id in "${ENGINES[@]}"; do
  if [[ ! -f "scripts/engines/$id/engine.sh" ]]; then
    echo "error: engines.list 里的 $id 没有 scripts/engines/$id/engine.sh" >&2
    exit 1
  fi
done

# 在子 shell 里载入一个引擎的 engine.sh 再执行命令：各引擎的变量、函数互不影响
#   with_engine <id> '<命令>'
with_engine() {
  ( DATA_DIR=; USES_LIBRIME=0; embed_plugins() { :; }
    source "scripts/engines/$1/engine.sh"; eval "$2" )
}
