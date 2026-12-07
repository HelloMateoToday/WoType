# 万象（librime + 万象方案）：scripts/prebuild-rime.sh 预编译到 build/rime/wanxiang/，是 librime 的共享目录。
# 整句用 WowType 的整句增强模型：模型 data/nnlm/nnlm.bin 放共享目录的 nnlm/，插件 librime-wotype-nnlm.dylib 放 rime-plugins/
DATA_DIR=rime
USES_LIBRIME=1

copy_data() {
  local dest=$1 licenses=$2
  scripts/prebuild-rime.sh
  mkdir -p "$dest"
  rsync -a --delete build/rime/wanxiang/ "$dest/"
  scripts/fetch-nnlm.sh >/dev/null
  mkdir -p "$dest/nnlm"
  cp data/nnlm/nnlm.bin "$dest/nnlm/nnlm.bin"
  # 万象方案（CC BY 4.0）：出处、版本、改了什么和许可证全文放在一起
  local wanxiang_version wanxiang_asset wanxiang_date
  read -r wanxiang_version wanxiang_asset wanxiang_date < data/rime/wanxiang/.release
  {
    echo "万象拼音方案 rime-wanxiang（https://github.com/amzxyz/rime-wanxiang），作者 amzxyz，许可证 CC BY 4.0（全文见下）。"
    echo "版本：${wanxiang_version}（${wanxiang_date} 发布的 ${wanxiang_asset}，标准版）。"
    echo "WoType 的改动：去掉九键方案、小狼毫配置、示例配置和说明（scripts/fetch-wanxiang.sh、scripts/prebuild-rime.sh），"
    echo "打包时用 librime 预编译词库；设置写成 *.custom.yaml 补丁放在用户目录，不改方案文件。"
    echo "改了一行 Lua：lua/wanxiang/auto_phrase.lua 建好 Memory 后断开它自带的事件连接（删候选时不再多删一个）。"
    echo "在线更新的词库下载自 rime-wanxiang-data（https://github.com/amzxyz/rime-wanxiang-data），CC BY 4.0，不随 App 分发。"
    echo
    cat licenses/CC-BY-4.0.txt
  } > "$licenses/rime-wanxiang-scheme-CC-BY-4.0.txt"
  # WowType 的整句增强模型（CC BY-SA 4.0）
  {
    echo "整句增强模型 nnlm.bin 来自 WowType（https://github.com/Gloridust/WowType），发布 nnlm-2026.11.17，"
    echo "用 LCCC（https://huggingface.co/datasets/thu-coai/lccc，MIT）和中文维基百科（CC BY-SA 4.0）训练，许可证 CC BY-SA 4.0（全文见下）。"
    echo "WoType 没有改动模型文件，原样随 App 分发；设置里更新时从 WowType 的发布下载新版。"
    echo "跑模型的代码（WoType 仓库 engine/nnlm/nnlm_model.h）照 WowType 的 core/src/nnlm.rs 改写，原代码许可 MIT OR Apache-2.0。"
    echo
    cat licenses/CC-BY-SA-4.0.txt
  } > "$licenses/wowtype-nnlm-CC-BY-SA-4.0.txt"
}

# librime 官方包自带的插件之外，加上整句模型插件：输入没变就跳过编译
embed_plugins() {
  scripts/build-nnlm.sh >/dev/null
  rsync -a build/nnlm/librime-wotype-nnlm.dylib "$1/"
}
