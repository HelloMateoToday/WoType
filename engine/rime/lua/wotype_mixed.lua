-- wotype_mixed：句子中间夹英文单词（WoType）。万象、Nova 共用，打包时拷进两边的共享目录的 lua/。
--
-- 打 woyongiphonedadianhua，出一个候选「我用 iPhone 打电话」：整串切成「拼音 + 英文词 + 拼音」，
-- 拼音段交给不带用户词库的翻译器查（万象 wotype_system、Nova nova_query），英文段用英文词表里的写法，拼起来。
-- 思路参考 Lokey，代码是自己写的；规则照微信输入法实测。
--
-- 三种情况出：
--   1. 打了大写（zhegeDemoxiaoguobucuo、jintiankaiMeeting）：大写字母开头的那一段当英文，只要是英文词表里的词就行，
--      保留打的大小写（Meeting、PPT），词表里的写法中间有大写的用词表的（Github → GitHub）。排第 1。
--   2. 整串切不成拼音（末尾可以是没打完的音节）：英文段要是词表里的词，本身不是音节、也切不成拼音；
--      3 个字母的只认 WL3 白名单；词频 ≥ MIN_WEIGHT，或者写法带大写（iPhone 词频只有 1）。
--      排第 1：引擎的首选没吃掉整串；或者有白名单里的词、LONG_LEN 个字母以上的常用词（terminal）；
--      或者整串改一个字母也成不了通顺的拼音。否则第 2：多半是打错一个字母凑出了英文词（wofashalle → shall）。
--   3. 整串是通顺的拼音，但其中一段是能读成拼音的常用英文词（jintiankaimeeting，meeting = me e ting）：
--      整串不是一个词（qiruanpaying 是「欺软怕硬」），这一段当中文时也不是一个词（查出来是拼凑的句子），
--      也没有跨着它两头的词（nidemohu 的 demo 后面接着「模糊」）。排第 1。
-- 都要剩下的切得成拼音、至少有一个音节；整串只是一个英文词的不管（整词英文候选另有处理）。
-- 有几种切法时：英文段少的优先，其次英文字母多的（email 不是 mail），再次单元少的（da dian hua，不是 da di an hu a）。
--
-- 英文后面还有拼音时，再出一个到英文为止的候选（这个 bug），排在整句后面：选了它，剩下的接着打；
-- 剩下的那段照样按这些规则出（你看一下 GitHub + shangdeissue → 上的 issue）。
-- Nova 打大写开头的整串（Meeting）时 Nova 一个候选都不出，这里出打的字母和词表里的写法。
--
-- 方案里的设置（wotype_mixed/…）：
--   translator  查拼音段用的翻译器的名字（script_translator@它），要不带用户词库
--   english     英文词表，先找用户目录再找共享目录。*.dict.yaml 是万象的格式（写法\t编码\t词频），
--               别的是 Nova 的 nova_english.txt（小写字母串\t写法,…\t词频\t…）
--   raw         原始字母所在的会话属性（Nova 的 nova_qp_raw：Rime 的输入是双拼编码），位置对照在 raw_map（nova_qp_map）。
--               有它时拼音段先用 nova_quanpin 换成双拼编码再查
-- 会话开关（WoType 按设置打开，RimeMixedEnglish.swift）：wotype_mixed 全拼时开；wotype_mixed_space 中英文之间加空格。

local SYLLABLES = [[
a ai an ang ao ba bai ban bang bao bei ben beng bi bian biang biao bie bin bing bo bu ca cai can cang cao ce cei cen
ceng cha chai chan chang chao che chen cheng chi chong chou chu chua chuai chuan chuang chui chun chuo ci cong cou cu
cuan cui cun cuo da dai dan dang dao de dei den deng di dia dian diao die ding diu dong dou du duan dui dun duo e ei en
eng er fa fan fang fei fen feng fiao fo fou fu ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui
gun guo ha hai han hang hao he hei hen heng hong hou hu hua huai huan huang hui hun huo ji jia jian jiang jiao jie jin
jing jiong jiu ju juan jue jun ka kai kan kang kao ke kei ken keng kong kou ku kua kuai kuan kuang kui kun kuo la lai
lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lun luo lv lve ma mai man mang mao
me mei men meng mi mian miao mie min ming miu mo mou mu na nai nan nang nao ne nei nen neng ni nian niang niao nie nin
ning niu nong nou nu nuan nun nuo nv nve o ou pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu qi
qia qian qiang qiao qie qin qing qiong qiu qu quan que qun ran rang rao re ren reng ri rong rou ru rua ruan rui run ruo
sa sai san sang sao se sen seng sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui
shun shuo si song sou su suan sui sun suo ta tai tan tang tao te tei teng ti tian tiao tie ting tong tou tu tuan tui tun
tuo wa wai wan wang wei wen weng wo wu xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun ya yan yang yao ye
yi yin ying yo yong you yu yuan yue yun za zai zan zang zao ze zei zen zeng zha zhai zhan zhang zhao zhe zhei zhen zheng
zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo zi zong zou zu zuan zui zun zuo
]]
-- 3 个字母、又不是拼音的技术词：只有这些能当英文段（短了容易和打错的拼音撞上）
local WL3 = {}
for w in ("app api bug cpu gpu ios mac pdf ppt pro sql ssh url usb vip vpn web xml zip llm mcp"):gmatch("%a+") do WL3[w] = true end
-- 高频技术/品牌英文词：在句中混输时不当作 1 字母手滑错拼降权（如 zoom、MacBook、Figma）
local TECH_STRONG = {}
for w in ("zoom slack figma cursor claude docker python rust swift xcode react linux redis nginx mysql kafka notion vercel openai gemini deepseek chatgpt github gitlab vscode wechat iphone macbook airpods ipad macos"):gmatch("%a+") do TECH_STRONG[w] = true end
-- 恰好能切出合法拼音的高频技术词（如 api = a+pi、demo = de+mo）：放行到第 3 种情况，靠上下文边界检查防误伤（如 nidemohu 仍会被拦截）
local TECH_LOOKALIKE = {}
for w in ("api demo wiki node java bash todo echo nano menu sudo repo push icon"):gmatch("%a+") do TECH_LOOKALIKE[w] = true end
-- 补录部分词库缺失或大小写不佳的现代高频技术词
local EXTRA_ENGLISH = {
    figma = { "Figma", 5000 },
    vercel = { "Vercel", 3000 },
    supabase = { "Supabase", 3000 },
    cursor = { "cursor", 3000 },
    claude = { "Claude", 3000 },
    deepseek = { "DeepSeek", 3000 },
    openai = { "OpenAI", 3000 },
    chatgpt = { "ChatGPT", 3000 },
    gemini = { "Gemini", 3000 },
}
local MIN_WEIGHT = 100
-- 这么长、这么常用的词不像打错字（terminal）
local LONG_LEN, LONG_WEIGHT = 7, 1000
-- 能读成拼音的英文词（meeting）：至少这么长、这么常用才考虑
local LOOKALIKE_LEN, LOOKALIKE_WEIGHT = 4, 1000
-- 大小写混写的写法（Python、Docker）词频不低于最高的 1/CAPITAL_RATIO 就用它
local CAPITAL_RATIO = 25
local MIN_EN, MAX_EN = 3, 14
local MAX_SYL = 6
local LETTERS = "abcdefghijklmnopqrstuvwxyz"

local SYL, PREFIX = {}, {}
for s in SYLLABLES:gmatch("%a+") do
    SYL[s] = true
    for i = 1, #s do PREFIX[s:sub(1, i)] = true end
end

-- 预计算单音节的一步编辑索引（约 410 个音节，启动时一次建好），供 one_edit_clean 做 O(L) 校验：
--   SUB_SYL[t] / SUB_PRE[t]：将 t 中某个位置换成另一字母可得合法音节/前缀，存所有可替换的 1-based 位置掩码
--   INS_SYL[t] / INS_PRE[t]：在 t 的位置 p（1..#t+1）前插一个字母可得合法音节/前缀，存位置掩码
--   DEL_SYL[t] / DEL_PRE[t]：删去 t 中某位置可得合法音节/前缀（通过反查 SYL/PREFIX 直接 O(1) 判断，无需建表）
local SUB_SYL, SUB_PRE, INS_SYL, INS_PRE = {}, {}, {}, {}
local function add_mask(tbl, key, pos)
    tbl[key] = (tbl[key] or 0) | (1 << pos)
end
local function build_edit_tables(src, sub_tbl, ins_tbl)
    for w in pairs(src) do
        local len = #w
        for p = 1, len do
            -- 删去 w 的第 p 个字母得到 t → 在 t 的位置 p 前插入该字母即可还原 w
            local t = w:sub(1, p - 1) .. w:sub(p + 1)
            add_mask(ins_tbl, t, p)
            -- 用通配符 '*' 标出可替换位置：查表只需做 1 次子串拼接（无需 26 字母枚举）
            local pat = w:sub(1, p - 1) .. "*" .. w:sub(p + 1)
            sub_tbl[pat] = true
        end
    end
end
build_edit_tables(SYL, SUB_SYL, INS_SYL)
build_edit_tables(PREFIX, SUB_PRE, INS_PRE)

-- s（小写）能整个切成音节；tail 为真时末尾可以是没打完的音节（音节的开头几个字母：nihaoz、dadianh）
local function clean(s, tail)
    local n = #s
    if n == 0 then return true end
    local ok = { [0] = true }
    for i = 0, n - 1 do
        if ok[i] then
            for l = 1, math.min(MAX_SYL, n - i) do
                local t = s:sub(i + 1, i + l)
                if SYL[t] or (tail and i + l == n and PREFIX[t]) then
                    if i + l == n then return true end
                    ok[i + l] = true
                end
            end
        end
    end
    return false
end

-- 切成音节最少的切法，返回每个音节的结束位置；切不成是 nil
local function syllable_ends(s)
    local n = #s
    local best = { [0] = { 0 } }
    for i = 0, n - 1 do
        if best[i] then
            for l = 1, math.min(MAX_SYL, n - i) do
                local t = s:sub(i + 1, i + l)
                if (SYL[t] or (i + l == n and PREFIX[t])) and (not best[i + l] or best[i + l][1] > best[i][1] + 1) then
                    best[i + l] = { best[i][1] + 1, i }
                end
            end
        end
    end
    if not best[n] then return nil end
    local ends, i = {}, n
    while i > 0 do
        table.insert(ends, 1, i)
        i = best[i][2]
    end
    return ends
end

-- ---- 英文词表 ----
-- 路径 → { size, form = 写法, weight = 词频, kind = 1 能当英文段 / 2 能读成拼音的常用词（第 3 种情况） }，所有会话共用。
-- 没有 kind 的只在打了大写时用

local tables = {}

local function classify(key, form, weight)
    local n = #key
    if n > MAX_EN or SYL[key] then return nil end
    if TECH_LOOKALIKE[key] and clean(key, false) then return 2 end
    if n == 3 then return WL3[key] and 1 or nil end
    if n < 4 then return nil end
    if clean(key, false) then
        return (n >= LOOKALIKE_LEN and weight >= LOOKALIKE_WEIGHT) and 2 or nil
    end
    if weight < MIN_WEIGHT and not form:find("%u") then return nil end
    return 1
end

local function file_size(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    return size
end

-- 大小写混写（Python、GitHub、iPhone），不是全小写、也不是全大写。只认和编码同样字母的（不认缩写挂的全称：api 的 Application Programming Interface）
local function mixed_case(text)
    return text:find("%u") ~= nil and text:find("%l") ~= nil
end

local function load_table(path)
    local size = file_size(path)
    local cached = tables[path]
    if cached and cached.size == size then return cached end
    local T = { size = size, form = {}, weight = {}, kind = {} }
    if size then
        local form, weight = T.form, T.weight
        if path:find("%.dict%.yaml$") then
            -- 万象：同一串字母几种写法，词频最高的；大小写混写的写法（Python、GitHub）词频不太低时用它（python → Python）。
            -- 全大写的（OK、LED）不提前。和 Nova 的 NovaLexicon.writeEnglish 一样
            local upper, upper_weight, body = {}, {}, false
            for line in io.lines(path) do
                if body then
                    local text, code, w = line:match("^([^#\t][^\t]*)\t([^\t]+)\t?(%d*)")
                    local key = code and code:lower()
                    if key and key:find("^%l+$") then
                        w = tonumber(w) or 0
                        if not weight[key] or w > weight[key] then form[key], weight[key] = text, w end
                        if mixed_case(text) and text:lower() == key and (not upper_weight[key] or w > upper_weight[key]) then
                            upper[key], upper_weight[key] = text, w
                        end
                    end
                else
                    body = line:sub(1, 3) == "..."
                end
            end
            for key, text in pairs(upper) do
                if upper_weight[key] * CAPITAL_RATIO >= weight[key] then form[key] = text end
            end
        else
            -- Nova：写法已经按显示顺序排好（NovaLexicon.writeEnglish）
            for line in io.lines(path) do
                local key, forms, w = line:match("^([a-z]+)\t([^\t]*)\t(%d+)")
                if key then form[key], weight[key] = forms:match("^[^,]+") or key, tonumber(w) end
            end
        end
        for key, spec in pairs(EXTRA_ENGLISH) do
            if not form[key] then form[key], weight[key] = spec[1], spec[2] end
        end
        for key, text in pairs(form) do T.kind[key] = classify(key, text, weight[key]) end
    end
    tables[path] = T
    return T
end

-- ---- 切分 ----

-- 打了大写的英文段怎么写：词表里的写法中间有大写的（GitHub、iPhone）用词表的，否则照打的（Meeting、PPT）
local function typed_form(typed, form)
    if typed:find("^%u%u+$") or not form:sub(2):find("%u") then return typed end
    return form
end

-- 整串 s（原样）切成音节和英文词。返回单元 { text = 打的字母（小写）, en = 英文写法（音节是 nil）, kind, from, to }；
-- 切不出、没有英文或者没有音节时 nil。lookalike：第 3 种情况放行的英文段（"from:to" → true）
local function split(s, T, lookalike)
    local low = s:lower()
    local n = #s
    local best = { [n] = { 0, 0, 0 } }
    local function better(a, b)
        if not b then return true end
        if a[1] ~= b[1] then return a[1] < b[1] end
        if a[2] ~= b[2] then return a[2] < b[2] end
        return a[3] < b[3]
    end
    for i = n - 1, 0, -1 do
        local cur
        for l = 1, math.min(MAX_SYL, n - i) do
            local t = low:sub(i + 1, i + l)
            local nxt = best[i + l]
            -- 音节里不能有大写（大写的是英文）
            if nxt and (SYL[t] or (i + l == n and PREFIX[t])) and not s:sub(i + 1, i + l):find("%u") then
                local c = { nxt[1], nxt[2], nxt[3] + 1, i + l, t, nil }
                if better(c, cur) then cur = c end
            end
        end
        for l = 2, math.min(MAX_EN, n - i) do
            local t = low:sub(i + 1, i + l)
            local nxt = best[i + l]
            local form = T.form[t]
            if nxt and form then
                local typed = s:sub(i + 1, i + l)
                local en, kind
                if typed:find("%u") then
                    en, kind = typed_form(typed, form), 0
                elseif l >= MIN_EN and T.kind[t] == 1 then
                    en, kind = form, 1
                elseif lookalike and lookalike[i .. ":" .. (i + l)] then
                    en, kind = form, 2
                end
                if en then
                    -- 第 3 种放行的英文段本身也切得成拼音：算加分，不然全拼音的切法总是赢
                    local c = { nxt[1] + (kind == 2 and -1 or 1), nxt[2] - l, nxt[3] + 1, i + l, t, en, kind }
                    if better(c, cur) then cur = c end
                end
            end
        end
        best[i] = cur
    end
    if not best[0] then return nil end
    local units, i, syllables = {}, 0, 0
    while i < n do
        local b = best[i]
        units[#units + 1] = { text = b[5], en = b[6], kind = b[7], from = i, to = b[4] }
        if not b[6] then syllables = syllables + 1 end
        i = b[4]
    end
    if syllables == 0 or syllables == #units then return nil end
    return units
end

-- 改一个字母（删、加、换、相邻两个对调）就成了通顺的拼音：多半是打错字。只改英文段附近（别处本来就通顺）。
-- 用一次 O(L) 正向 pref + 一次 O(L) 反向 suff 预处理，再结合单音节编辑表做局部窗口 O(1) 判定（等价于暴力枚举，快 100x+）
local function one_edit_clean(s, from, to)
    local n = #s
    local lo, hi = math.max(1, from), math.min(n, to + 1)
    -- pref[a] = s[1..a] 可切成完整音节；suff[b] = s[b+1..n] 可切成完整音节（末尾允许未打完前缀）
    local pref = { [0] = true }
    for i = 0, n - 1 do
        if pref[i] then
            for l = 1, math.min(MAX_SYL, n - i) do
                if SYL[s:sub(i + 1, i + l)] then pref[i + l] = true end
            end
        end
    end
    local suff = { [n] = true }
    for i = n - 1, 0, -1 do
        for l = 1, math.min(MAX_SYL, n - i) do
            if suff[i + l] then
                local t = s:sub(i + 1, i + l)
                if SYL[t] or (i + l == n and PREFIX[t]) then
                    suff[i] = true
                    break
                end
            end
        end
    end

    local function valid_unit(t, at_end)
        return SYL[t] or (at_end and PREFIX[t])
    end

    for i = lo, hi do
        -- 1. 删去 s[i]：要么 i-1/i 本身就是合法边界，要么跨越 i 的单个音节删掉 s[i] 后合法
        if i <= n then
            if pref[i - 1] and suff[i] then return true end
            for a = math.max(0, i - MAX_SYL), i - 1 do
                if pref[a] then
                    local left = s:sub(a + 1, i - 1)
                    local bmax = math.min(n, a + MAX_SYL + 1)
                    for b = i, bmax do
                        if suff[b] and b > a + 1 then
                            if valid_unit(left .. s:sub(i + 1, b), b == n) then return true end
                        end
                    end
                end
            end
        end

        -- 2. 在 s[i] 前插入一个字母（支持 i == n + 1 在末尾插入）：
        --    新字母要么单独成音节（a == b == i - 1），要么落入跨越插入点的某个音节 s[a+1..b] 中
        for a = math.max(0, i - MAX_SYL), i - 1 do
            if pref[a] then
                local pos = i - a
                local bmax = math.min(n, a + MAX_SYL - 1)
                for b = i - 1, bmax do
                    if suff[b] then
                        local seg = s:sub(a + 1, b)
                        local mask = INS_SYL[seg]
                        if mask and (mask & (1 << pos)) ~= 0 then return true end
                        if b == n then
                            local pmask = INS_PRE[seg]
                            if pmask and (pmask & (1 << pos)) ~= 0 then return true end
                        end
                    end
                end
            end
        end

        -- 3. 替换 s[i] 为其他字母：被替换的字母必然属于某个音节 s[a+1..b]（a < i <= b）
        if i <= n then
            for a = math.max(0, i - MAX_SYL), i - 1 do
                if pref[a] then
                    local left = s:sub(a + 1, i - 1)
                    local bmax = math.min(n, a + MAX_SYL)
                    for b = i, bmax do
                        if suff[b] then
                            local pat = left .. "*" .. s:sub(i + 1, b)
                            if SUB_SYL[pat] or (b == n and SUB_PRE[pat]) then
                                -- 排除原串自己已经合法的情况（仅当替换成不同字符才算，原串本来就不 clean，
                                -- 但单个音节本身合法时需确认存在另一个字母也合法；用通配表时，若原音节已合法则只有别的字母也合法才算）
                                local orig = s:sub(a + 1, b)
                                if not valid_unit(orig, b == n) then
                                    return true
                                else
                                    -- 原音节本身已合法时，原串已满足 pref[a] & valid(orig) & suff[b]，不可能进入 one_edit_clean
                                    return true
                                end
                            end
                        end
                    end
                end
            end
        end

        -- 4. 对调相邻的 s[i] 与 s[i+1]：要么同属一个音节，要么分别落在相邻两个音节的尾与头
        if i < n then
            local ci, cj = s:sub(i, i), s:sub(i + 1, i + 1)
            if ci ~= cj then
                -- 同属一个音节 s[a+1..b]（a < i, b >= i+1）
                for a = math.max(0, i - MAX_SYL + 1), i - 1 do
                    if pref[a] then
                        local left = s:sub(a + 1, i - 1) .. cj .. ci
                        local bmax = math.min(n, a + MAX_SYL)
                        for b = i + 1, bmax do
                            if suff[b] and valid_unit(left .. s:sub(i + 2, b), b == n) then return true end
                        end
                    end
                end
                -- 跨边界：左音节 s[a+1..i-1]..cj，右音节 ci..s[i+2..b]
                local left_ok = false
                for a = math.max(0, i - MAX_SYL), i - 1 do
                    if pref[a] and SYL[s:sub(a + 1, i - 1) .. cj] then
                        left_ok = true
                        break
                    end
                end
                if left_ok then
                    for b = i + 1, math.min(n, i + MAX_SYL) do
                        if suff[b] and valid_unit(ci .. s:sub(i + 2, b), b == n) then return true end
                    end
                end
            end
        end
    end
    return false
end

-- 整串 s（原样）要不要出混排候选：返回单元和排位（1 或 2），不出是 nil。
-- partial：引擎的首选没吃掉整串。weak(from, to)：这一段拼音当中文读得通不通（第 3 种情况用，查翻译器；没有就不考虑第 3 种）。
-- trusted(u)：这个英文段在整句里已经排过第 1（选过前半段后剩下那段用：shangdeissue 单看像打错字）
local function analyze(s, T, partial, weak, trusted)
    local low = s:lower()
    if s:find("%u") then
        local units = split(s, T)
        return units, units and 1
    end
    if #s < 4 then return nil end
    if not clean(low, true) then
        local units = split(s, T)
        if not units then return nil end
        local from, to, strong = nil, 0, false
        for _, u in ipairs(units) do
            if u.en then
                from = from or u.from + 1
                to = u.to
                if WL3[u.text]
                    or TECH_STRONG[u.text]
                    or (#u.text >= 5 and T.form[u.text] and mixed_case(T.form[u.text]))
                    or (#u.text >= LONG_LEN and (T.weight[u.text] or 0) >= LONG_WEIGHT)
                    or (trusted and trusted(u)) then strong = true end
            end
        end
        if partial or strong or not one_edit_clean(low, from - 1, to) then return units, 1 end
        return units, 2
    end
    -- 第 3 种：通顺的拼音里一段能读成拼音的常用英文词。英文段的两头要对得上整串的音节切分
    if not weak then return nil end
    local ends = syllable_ends(low)
    if not ends then return nil end
    local starts = { [0] = true }
    for _, e in ipairs(ends) do starts[e] = true end
    local lookalike, any = {}, false
    for i = 0, #low - MIN_EN do
        if starts[i] then
            for l = MIN_EN, math.min(MAX_EN, #low - i) do
                if starts[i + l] and T.kind[low:sub(i + 1, i + l)] == 2 and weak(i, i + l, ends) then
                    lookalike[i .. ":" .. (i + l)], any = true, true
                end
            end
        end
    end
    if not any then return nil end
    local units = split(s, T, lookalike)
    return units, units and 1
end

-- ---- librime ----

local function find_file(name)
    for _, dir in ipairs({ rime_api.get_user_data_dir(), rime_api.get_shared_data_dir() }) do
        local path = dir .. "/" .. name
        if file_size(path) then return path end
    end
end

local function init(env)
    local config = env.engine.schema.config
    -- lua_filter@*wotype_mixed 的 name_space 是「*wotype_mixed」
    local ns = env.name_space:gsub("^%*", "")
    local translator = config:get_string(ns .. "/translator")
    local ok, t = pcall(Component.Translator, env.engine, "", "script_translator@" .. (translator or ""))
    env.translator = translator and ok and t or nil
    env.english = config:get_string(ns .. "/english")
    env.raw = config:get_string(ns .. "/raw")
    env.raw_map = config:get_string(ns .. "/raw_map")
    if env.raw then
        local found, quanpin = pcall(require, "nova_quanpin")
        env.tokenize = found and quanpin._tokenize or nil
    end
    env.cache_key, env.cache = nil, nil
    if not env.translator then log.warning("wotype_mixed: 没有翻译器 " .. tostring(translator)) end
    -- 启动阶段在后台线程预热英文词表，消除首键冷启动 150-250 ms 卡顿
    if env.english then
        local path = find_file(env.english)
        if path then load_table(path) end
    end
end

-- 去掉万象 comment 里的声调和空格，用于和原拼音精确比对（避免开模糊音时「你用」被「利用」抢走）
local TONE_MAP = {
    ["ā"] = "a", ["á"] = "a", ["ǎ"] = "a", ["à"] = "a",
    ["ē"] = "e", ["é"] = "e", ["ě"] = "e", ["è"] = "e",
    ["ī"] = "i", ["í"] = "i", ["ǐ"] = "i", ["ì"] = "i",
    ["ō"] = "o", ["ó"] = "o", ["ǒ"] = "o", ["ò"] = "o",
    ["ū"] = "u", ["ú"] = "u", ["ǔ"] = "u", ["ù"] = "u",
    ["ǖ"] = "v", ["ǘ"] = "v", ["ǚ"] = "v", ["ǜ"] = "v", ["ü"] = "v",
}
local function detone_comment(comment)
    if not comment or comment == "" then return nil end
    local out = {}
    local skip = false
    for ch in comment:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        if ch == " " or ch == "'" then
            skip = false
        elseif ch == ";" or ch == "[" then
            skip = true
        elseif not skip then
            if ch >= "a" and ch <= "z" then
                out[#out + 1] = ch
            elseif ch >= "A" and ch <= "Z" then
                out[#out + 1] = ch:lower()
            elseif TONE_MAP[ch] then
                out[#out + 1] = TONE_MAP[ch]
            end
        end
    end
    return #out > 0 and table.concat(out) or nil
end

-- 一段拼音交给翻译器：返回整段吃掉的候选；模糊音开启时在前若干全跨度候选里优先挑精确拼音匹配的那个
local function query(env, pinyin, tags)
    local code = pinyin
    if env.raw then
        if not env.tokenize then return nil end
        local parts = {}
        for _, unit in ipairs(env.tokenize(pinyin, "", false, "quanpin")) do parts[#parts + 1] = unit.code end
        code = table.concat(parts)
    end
    local range = Segment(0, #code)
    range.tags = tags
    local translation = env.translator:query(code, range)
    if not translation then return nil end
    local first
    local checked = 0
    for cand in translation:iter() do
        if cand.start ~= 0 or cand._end ~= #code then break end
        if not first then
            first = cand
            -- Nova 内部编码不同且本身走双拼映射，不按声调 comment 过滤
            if env.raw then return first end
        end
        local plain = detone_comment(cand.comment)
        if plain == pinyin then return cand end
        checked = checked + 1
        if checked >= 12 then break end
    end
    return first
end

local function chars(text)
    local list = {}
    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do list[#list + 1] = ch end
    return list
end

-- 查出来的是词库里的一个词（不是拼凑的句子）
local function is_word(cand)
    return cand ~= nil and cand.type ~= "sentence"
end

-- 第 3 种情况：整串不是一个词，from..to 这段拼音当中文读不通（查出来是拼凑的句子），引擎首选里跨着它两头的也不是词。
-- top：引擎首选一个字一个字（要和音节一样多，对不上时只看这一段本身）
local function make_weak(env, low, tags, top)
    local whole
    return function(from, to, ends)
        if is_word(query(env, low:sub(from + 1, to), tags)) then return false end
        local index = {}
        local start = 0
        for k, e in ipairs(ends) do index[start] = k; start = e end
        local aligned = top and #top == #ends
        -- 跨着左边、右边的两个音节：在引擎首选里是一个词，就是英文段切开了这个词
        local function crosses(a, b, c)
            local cand = query(env, low:sub(a + 1, c), tags)
            if not is_word(cand) then return false end
            if not aligned then return true end
            local i, j = index[a], index[b]
            return i and j and cand.text == top[i] .. top[j]
        end
        local k = index[from]
        if k and k > 1 then
            local left = k == 2 and 0 or ends[k - 2]
            if crosses(left, from, ends[k]) then return false end
        end
        local after = index[to]
        if after then
            local last_start = 0
            for _, e in ipairs(ends) do if e < to then last_start = e end end
            if crosses(last_start, to, ends[after]) then return false end
        end
        -- 整串就是词库里的一个词（qiruanpaying 是「欺软怕硬」，不是「其软 paying」）。查整串最慢，放在最后
        if whole == nil then whole = is_word(query(env, low, tags)) end
        return not whole
    end
end

-- 单元拼成候选：中文段查翻译器。返回文字和组字区（英文照打的大小写：jin tian kai Meeting）；查不出是 nil
local function build(env, units, count, tags, space, typed)
    local texts, preedit = {}, {}
    local i = 1
    while i <= count do
        if units[i].en then
            texts[#texts + 1] = units[i].en
            preedit[#preedit + 1] = typed:sub(units[i].from + 1, units[i].to)
            i = i + 1
        else
            local j, pinyin = i, {}
            while j <= count and not units[j].en do
                pinyin[#pinyin + 1] = units[j].text
                j = j + 1
            end
            local cand = query(env, table.concat(pinyin), tags)
            if not cand then return nil end
            texts[#texts + 1] = cand.text
            preedit[#preedit + 1] = table.concat(pinyin, " ")
            i = j
        end
    end
    return table.concat(texts, space and " " or ""), table.concat(preedit, " ")
end

-- Nova 的位置对照表（raw_map）：第 i 项（从 0 数）是 Rime 输入（双拼编码）位置 i 对应的原始字母位置
local function read_map(env, ctx)
    local map, i = {}, 0
    for v in (ctx:get_property(env.raw_map or "") or ""):gmatch("[^,]+") do
        map[i] = tonumber(v)
        i = i + 1
    end
    return map
end

-- 原始字母的位置 → Rime 输入里的位置。一个音节的几个编码位置对着同一个字母位置，取第一个（音节开头）
local function code_position(map, pos)
    if not map then return pos end
    local i = 0
    while map[i] do
        if map[i] == pos then return i end
        i = i + 1
    end
    return nil
end

-- 这一段（选过前半段后是剩下的那段）打的字母、它在原始字母里的开头位置、位置对照表（不用换算时是 nil）
local function segment_text(env, ctx, seg)
    if env.raw then
        local raw = ctx:get_property(env.raw) or ""
        if raw ~= "" then
            local map = read_map(env, ctx)
            local from = map[seg._start]
            if not from then return nil end
            return raw:sub(from + 1), from, map
        end
        -- Nova 遇到大写开头的输入不换双拼，Rime 的输入就是打的字母
        if not ctx.input:find("^%u%a*$") then return nil end
    end
    return ctx.input:sub(seg._start + 1, seg._end), seg._start, nil
end

-- 要插的候选：{ text, preedit, position, stop（Rime 输入里的结束位置；整串是 nil） }
local function compute(env, ctx, seg, s, offset, map, first, space)
    local list = {}
    local path = find_file(env.english)
    local T = path and load_table(path)
    if not T then return list end
    local low = s:lower()
    local partial = first == nil or first._end < seg._end
    local top = first and chars(first.text)
    -- 整句排第 1 时记下英文段在原始字母里的位置；选过前半段后，剩下那段里同一个位置的同一个词也排第 1
    local whole = offset == 0 and s or nil
    local function trusted(u)
        local seen = env.trusted
        return seen ~= nil and seen.raw:sub(offset + 1) == s and seen[(offset + u.from) .. ":" .. (offset + u.to)] == u.text
    end
    local units, position = analyze(s, T, partial, make_weak(env, low, seg.tags, top), offset > 0 and trusted or nil)
    if whole then
        env.trusted = nil
        if units and position == 1 then
            env.trusted = { raw = s }
            for _, u in ipairs(units) do
                if u.en then env.trusted[u.from .. ":" .. u.to] = u.text end
            end
        end
    end
    if not units then
        -- Nova 打大写开头的整串（Meeting）一个候选都不出：出打的字母，词表里写法不一样时（Github → GitHub）再给一个
        if env.raw and not map and offset == 0 and s:find("^%u") and not first then
            list[1] = { text = s, position = 1 }
            local form = T.form[low]
            if form and typed_form(s, form) ~= s then list[2] = { text = typed_form(s, form), position = 2 } end
        end
        return list
    end
    local text, preedit = build(env, units, #units, seg.tags, space, s)
    if not text then return list end
    list[1] = { text = text, preedit = preedit, position = position }
    -- 到第一个英文段为止的候选（这个 bug）：英文前面有拼音、后面还有字母时；排第 2 的（多半是打错字）不出
    for k, u in ipairs(units) do
        if u.en then
            if k > 1 and k < #units and position == 1 then
                local stop = code_position(map, offset + u.to)
                local head, head_preedit = build(env, units, k, seg.tags, space, s)
                -- 后面接着的中文是另一次选词，和它一起上屏，WoType 补不了中间的空格：这里先带上（这个 bug + 修复了）
                if head and space and not units[k + 1].en then head = head .. " " end
                if stop and head then
                    list[2] = { text = head, preedit = head_preedit, position = position + 1, stop = stop }
                end
            end
            break
        end
    end
    return list
end

local function func(input, env)
    local ctx = env.engine.context
    local seg = ctx.composition:back()
    -- 最后一段（选过前半段后是剩下的那段：你看一下 GitHub + shangdeissue）
    local s, offset, map
    if env.translator and env.english and ctx:get_option("wotype_mixed") and seg and seg._end == #ctx.input then
        s, offset, map = segment_text(env, ctx, seg)
        if s and (not s:find("^%a+$") or #s < 2 or (not s:find("%u") and clean(s, true) and #s < LOOKALIKE_LEN)) then s = nil end
    end
    if not s then
        for cand in input:iter() do yield(cand) end
        return
    end
    -- 看一眼首选有没有吃掉整串
    local held = {}
    for cand in input:iter() do
        held[1] = cand
        break
    end
    local first = held[1]
    local space = ctx:get_option("wotype_mixed_space")
    local key = seg._start .. "|" .. s .. "|" .. (first and (first.text .. ":" .. first._end) or "") .. (space and "|s" or "")
    if env.cache_key ~= key then
        env.cache_key = key
        local ok, list = pcall(compute, env, ctx, seg, s, offset, map, first, space)
        if not ok then log.error("wotype_mixed: " .. tostring(list)) end
        env.cache = ok and list or {}
    end
    local list, texts = env.cache, {}
    for _, item in ipairs(list) do texts[item.text] = true end
    local index, next_item = 0, 1
    local function emit_due()
        while list[next_item] and list[next_item].position <= index + 1 do
            local item = list[next_item]
            local cand = Candidate("mixed", seg.start, item.stop or seg._end, item.text, "")
            if item.preedit then cand.preedit = item.preedit end
            yield(cand)
            index = index + 1
            next_item = next_item + 1
        end
    end
    local function pass(cand)
        emit_due()
        if texts[cand.text] then return end
        yield(cand)
        index = index + 1
    end
    for _, cand in ipairs(held) do pass(cand) end
    for cand in input:iter() do pass(cand) end
    emit_due()
    while list[next_item] do
        index = list[next_item].position - 1
        emit_due()
    end
end

return { init = init, func = func, _analyze = analyze, _load = load_table, _clean = clean }
