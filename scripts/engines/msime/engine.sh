# 水杉：词库和逐键小模型由 scripts/fetch-msime-data.sh 下载到 data/msime/resources/
DATA_DIR=msime
USES_LIBRIME=0

copy_data() {
  local dest=$1
  [[ -f data/msime/resources/msime-pinyin.db ]] || scripts/fetch-msime-data.sh
  # 目录要和水杉的资源锁一一对应，所以整个同步
  mkdir -p "$dest/resources"
  rsync -a --delete data/msime/resources/ "$dest/resources/"
}
