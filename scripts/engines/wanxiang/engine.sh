# 万象（librime + 万象方案）：scripts/prebuild-rime.sh 预编译到 build/rime/wanxiang/，是 librime 的共享目录
DATA_DIR=rime
USES_LIBRIME=1

copy_data() {
  local dest=$1 licenses=$2
  scripts/prebuild-rime.sh
  mkdir -p "$dest"
  rsync -a --delete build/rime/wanxiang/ "$dest/"
  # 万象方案（CC BY 4.0）：出处、版本、改了什么和许可证全文放在一起
  local wanxiang_version wanxiang_asset wanxiang_date
  read -r wanxiang_version wanxiang_asset wanxiang_date < data/rime/wanxiang/.release
  {
    echo "万象拼音方案 rime-wanxiang（https://github.com/amzxyz/rime-wanxiang），作者 amzxyz，许可证 CC BY 4.0（全文见下）。"
    echo "版本：${wanxiang_version}（${wanxiang_date} 发布的 ${wanxiang_asset}，标准版）。"
    echo "WoType 的改动：去掉九键方案、小狼毫配置、示例配置和说明（scripts/fetch-wanxiang.sh、scripts/prebuild-rime.sh），"
    echo "打包时用 librime 预编译词库；设置写成 *.custom.yaml 补丁放在用户目录，不改方案文件。"
    echo "改了一行 Lua：lua/wanxiang/auto_phrase.lua 建好 Memory 后断开它自带的事件连接（删候选时不再多删一个）。"
    echo "在线更新的词库下载自 rime-wanxiang-data（https://github.com/amzxyz/rime-wanxiang-data），语法模型"
    echo "wanxiang-lts-zh-hans.gram 下载自 RIME-LMDG（https://github.com/amzxyz/RIME-LMDG），都是 CC BY 4.0，不随 App 分发。"
    echo
    cat licenses/CC-BY-4.0.txt
  } > "$licenses/rime-wanxiang-scheme-CC-BY-4.0.txt"
}

# 万象只用 librime 官方包自带的插件
embed_plugins() { :; }
