# 引擎的打包步骤

每个拼音引擎一个文件夹，里面一个 `engine.sh`，由 `scripts/copy-data.sh`、`scripts/embed-librime.sh` 照仓库根目录的 `engines.list` 逐个载入：

| 变量、函数 | 意思 |
|---|---|
| `DATA_DIR` | 只读数据放在 App 包 `Resources/Data/` 下的哪个目录 |
| `USES_LIBRIME` | `1`：这个引擎用 librime，要把 librime 放进 App |
| `copy_data <目标目录> <许可证目录>` | 下载、预编译、拷数据到 `<目标目录>`（就是 `Data/$DATA_DIR`），许可证写进 `<许可证目录>` |
| `embed_plugins <插件目录>` | 用 librime 的引擎：自己的 librime 插件拷进 `Contents/Frameworks/rime-plugins/`（可以没有） |

脚本在仓库根目录下执行。下载、预编译的脚本还是放在 `scripts/` 下（`fetch-msime-data.sh`、`fetch-wanxiang.sh`、`prebuild-rime.sh`、`fetch-nova.sh`、`build-nova-lm.sh`）。
