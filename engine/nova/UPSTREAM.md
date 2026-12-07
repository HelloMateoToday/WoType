# Nova 星语引擎（上游代码）

来源：[nova-ime/nova-macos](https://github.com/nova-ime/nova-macos) 提交 `821e685`（1.0.4，2026-11-27），GPL-3.0（`LICENSE`）。
模型来自 [nova-ime/nova-model](https://github.com/nova-ime/nova-model) v1（GPL-3.0），不进版本库，`scripts/fetch-nova.sh` 下载。

| 这里 | 上游 |
|---|---|
| `lm/` | `nova-lm/`（GPT-2 插件 `nova_lm_filter`，去掉了 `build.sh`、`build-win.cmake`、`tools/`） |
| `schema/` | `nova-schema/`（方案、Lua、码表） |
| `tools/` | `scripts/wanxiang/*.py`、`scripts/shuangpin_table.py`（生成词库和码表） |

WoType 只用引擎：鼠须管外壳、Nova 的面板（`sources/`、`nova-ui/`）不要。为什么、怎么接

## WoType 的改动

第一次提交是上游原样；之后每处改动记在这里。

| 文件 | 改动 | 为什么 |
|---|---|---|
| `lm/nova_lm.cc` | 新开关 `nova_lm/repick_single`（默认关）：整串只是一个词、又没有上文时，GPT-2 不改首选 | 单打一个词时 GPT-2 爱把词改成不成词的两个字（干部 → 敢不）：词级首选 66.1% → 71.9%，整句不变 |
| `lm/nova_lm.cc` | `nova_lm_history`（上文）平时也读，不只在调试开关下 | WoType 把光标前的文字交给 GPT-2 |
| `schema/nova.schema.yaml` | 拿掉 `lua_processor@*nova_tree_keys`；GPT-2 插件后面加 `lua_filter@*wotype_nova_filter` | 不用 Nova 的词块面板，按键交给 librime；去掉给 GPT-2 打分用的几条整句 |
| `schema/lua/wotype_nova_filter.lua` | 新文件 | 同上 |
| `schema/lua/nova_quanpin.lua` | 末尾单独的声母、没打完的音节都按声母当简拼 | 首选盖住整串：`nih` 首选「你好」、空格整串上屏（上游留着不解码） |
| `schema/lua/nova_quanpin.lua` | 选词确认了前半段后，后面打的字母照样转全拼，不动确认过的部分；退格退到确认段、方向键、Delete 交给 librime | 上游这时直接交给 librime，字母被当成自然码（我先 + qushangban → 桑安沟安） |
| `schema/lua/nova_phrases.lua` | 短语的拼音编码照全拼的切法另存一份双拼编码 | 全拼时 Rime 的输入是双拼编码，自定义短语对不上 |
| `lm/nova_lm.cc` | 模块结束（librime finalize）时放掉模型；那时还在后台载入的模型不留 | 上游模型留到进程结束；WoType 换到别的引擎时要放掉这约 300 MB |
| `schema/lua/nova_phrases.lua` | 短语文字里的 `\n`、`\t`、`[[\]]` 照 Rime 自定义短语的写法转回来 | WoType 的多行快捷短语（`RimeCustom.escape`） |
| `schema/nova.schema.yaml`、`schema/nova_algebra.yaml`（新） | `speller/algebra` 挪到 `nova_algebra.yaml` 的 `base` 组（原样），方案里改成 `__patch: [nova_algebra:/base]`；加 13 组模糊音 `fuzzy_*`，写在双拼编码上 | WoType 的模糊音设置：`nova.custom.yaml` 把开着的组排在 `base` 前面（照万象的 `wanxiang_algebra`） |
| `schema/lua/nova_quanpin.lua` | 全拼纠错读方案的 `nova_quanpin/correction`（没写是开） | WoType 的「按错键自动纠正」开关 |
| `schema/lua/nova_quanpin.lua` | 交给 Rime 之前先写 `nova_qp_raw`（上游在 update 通知里写，出候选时读到的是上一键的）；另写 `nova_qp_parse`（音节数、解得通不通） | 英文候选要这一键的原始字母和拼音解得怎么样 |
| `schema/lua/wotype_english.lua`（新）、`schema/nova.schema.yaml` | 英文候选的过滤器，接在 `wotype_nova_filter` 后面 | 照微信输入法排英文 |
| `schema/nova.schema.yaml` | 接上 `lua_filter@*wotype_mixed`（`engine/rime/lua/wotype_mixed.lua`，和万象共用，`fetch-nova.sh` 拷进来）和它的设置 `wotype_mixed` | 句子中间夹英文 |
| `schema/nova.schema.yaml`、`schema/lua/nova_sentences.lua` | 查词的翻译器改用新命名空间 `nova_query`（`translator` 的设置、不带用户词库），上游用 `translator` | librime 给每个带用户词库的翻译器接一份删词事件，⇧⌫ 删一次处理两遍，第二遍删掉刷新后排在同一位置的词 |
| `schema/lua/nova_sentences.lua` | 看到 `wotype_reopen` 时设 `nova_flush`、`nova_open_from`（段头）和一个对不上音节的 `nova_redecode` | ⇧⌫ 删完刷新时整段重新解码，删掉的词不再挂在首选上，GPT-2 也不把它带回来 |
| `schema/lua/nova_quanpin.lua` | → 到拼音末尾就清掉 `nova_cursor`（上游在光标原本不在末尾时还留着） | WoType 里到末尾后要多按一下 → 才去移候选高亮 |
| `lm/nova_lm.cc` | 首选里从用户词库来的字（整词 `Phrase` 的 `commit_count > 0`，整句 `Sentence` 逐个看组成的词）所在的块当成用户选过的：GPT-2 不重选、整句搜索按这几个字；GPT-2 改过字的首选类型改成 `sentence` | 学到的词被 GPT-2 换掉（dazile 学了「打字了」却出「大致了」），换掉后的首选还带着学到的类型，⇧⌫ 删的是改过的字、词库里的「打字了」删不掉 |
| `lm/nova_lm.cc`、`schema/lua/wotype_nova_filter.lua` | GPT-2 改了首选的字时，原来的首选留在第二位（上游直接改写第一个候选）；过滤器里同样的字只留第一个 | 只打一个词时这个词从候选里消失：你明天 + hui，会 → 回，候选是「回 回 惠…」找不到「会」（上游没有上文打 hui 也是这样）。已反馈给上游 |
