-- WoType：整词英文候选，照微信输入法的规则排。万象和 Nova 共用，
-- 打包时拷进两边的共享目录的 lua/。
--
-- 表（EnglishTable.swift 写的）：
--   小写的字母串 \t 写法（逗号隔开，按显示顺序）\t 英文词频 \t 拼音对得上的最常用中文词 \t 它的词频
-- Nova 的是装词库时生成的 dict/nova_english.txt（NovaLexicon），万象的是 WoType 用万象现在的词库生成的 wotype_english.txt（WanxiangEnglish）。
--
-- 整串正好是英文单词时：
--   1. 拼音解不通（要纠错，或者有切不成音节的字母：nova、hello、github；一个音节都切不出来的，如 ok 被当成 o 加符号类别）→ 英文第 1
--   2. 只有一个音节（long、fan、she）→ 第 10 个以后
--   3. 有拼音对得上的中文词，词频 ≥ 英文的 1/10 → 中文在前：没比英文常用 10 倍以上时英文第 2（hand），否则第 6（women）
--   4. 其他 → 英文第 1（english、main、china）
-- 打到一半（没有正好的词）：补全一个（词频 ≥ 1000，词频除以「多出的字母数 + 1」的平方，挑最大的：
-- 不让长词占便宜，appl 补 apply 不补 application）。拼音解不通时（3 个字母以上）第 1（pla → player、comp → company）；
-- 拼音通顺时 5 个字母以上才补、第 3（engli → English），wom、chan 这种打拼音打到一半的不补（微信也不补）。
-- 写法：表里的第一种（English、GitHub），打的小写和它不一样时再给一个小写的；最多 2 个。
-- 出了英文时，后面的候选里同样文字的去掉（万象自带的英文翻译器也会出这个词，只留按规则排的这个）。
--
-- 方案里的设置（wotype_english/…）：
--   table  表文件，用户目录下的相对路径（Nova：dict/nova_english.txt，万象：wotype_english.txt）
--   raw    原始字母所在的会话属性（Nova 的 nova_qp_raw：Rime 的输入是双拼编码）。不设时用输入本身，
--          这时只在会话开关 wotype_mixed 开着（全拼，RimeMixedEnglish.swift）时出
--   parse  音节信息所在的会话属性（Nova 的 nova_qp_parse：「切出几个音节（含只打声母的）,解得通是 1」）。不设时这里自己切

local COMPLETE_MIN = 1000
local COMPLETE_SCAN = 5000

-- 全拼音节和声母（自己切音节时用，和 wotype_mixed.lua 的音节表一样）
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
local INITIALS = "b p m f d t n l g k h j q x zh ch sh r z c s y w"
local SYL, INI = {}, {}
for s in SYLLABLES:gmatch("%a+") do SYL[s] = true end
for s in INITIALS:gmatch("%a+") do INI[s] = true end

-- 自己切音节（没有 parse 属性时）：切成完整音节和只打声母的，单元最少（一样多时只打声母的少），
-- 切不成的字母算解不通。返回和 nova_qp_parse 一样的「音节数,解得通是 1」
local function parse_raw(s)
    local n = #s
    local best = { [0] = { units = 0, initials = 0, bad = 0 } }
    local function better(a, b)
        if not b then return true end
        if a.bad ~= b.bad then return a.bad < b.bad end
        if a.units ~= b.units then return a.units < b.units end
        return a.initials < b.initials
    end
    for i = 0, n - 1 do
        local from = best[i]
        if from then
            for l = 1, math.min(6, n - i) do
                local t = s:sub(i + 1, i + l)
                local kind = SYL[t] and "s" or (INI[t] and "j") or (l == 1 and "g") or nil
                if kind then
                    local to = { units = from.units + (kind == "g" and 0 or 1),
                                 initials = from.initials + (kind == "j" and 1 or 0),
                                 bad = from.bad + (kind == "g" and 1 or 0) }
                    if better(to, best[i + l]) then best[i + l] = to end
                end
            end
        end
    end
    local last = best[n]
    return last.units .. "," .. (last.bad == 0 and 1 or 0)
end

-- 表：路径 → { keys = { 排好序的字母串 }, rows = { 字母串 → { forms, weight, rival } }, stamp }，所有会话共用
local TABLES = {}

local function stamp(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local size = file:seek("end")
    file:close()
    return size
end

-- 实机对照补充的高频现代词与大小写修正（万象/Nova 共用）：
-- figma 词库缺失、ux 被 uxorious 占住、pr 首选成了元素符号 Pr、mac 被「马刺」抢占
local OVERRIDES = {
    figma = { forms = { "Figma", "figma" }, weight = 5000, rival = 0 },
    ux = { forms = { "UX", "ux" }, weight = 5000, rival = 0 },
    pr = { forms = { "PR", "pr" }, weight = 5000, rival = 0 },
    mac = { forms = { "mac", "Mac" }, weight = 5000, rival = 0 },
    vercel = { forms = { "Vercel", "vercel" }, weight = 3000, rival = 0 },
    supabase = { forms = { "Supabase", "supabase" }, weight = 3000, rival = 0 },
}

-- 文件变了（大小变了：词库更新后重新生成）就重读
local function load(file)
    local path = rime_api.get_user_data_dir() .. "/" .. file
    local now = stamp(path)
    local t = TABLES[path]
    if t and t.stamp == now then return t end
    t = { keys = {}, rows = {}, stamp = now }
    TABLES[path] = t
    if not now then return t end
    for line in io.lines(path) do
        if line:sub(1, 1) ~= "#" then
            local key, forms, weight, _, rival = line:match("^([a-z]+)\t([^\t]*)\t(%d+)\t([^\t]*)\t(%d+)$")
            if key then
                local list = {}
                for form in forms:gmatch("[^,]+") do list[#list + 1] = form end
                t.keys[#t.keys + 1] = key
                t.rows[key] = { forms = list, weight = tonumber(weight), rival = tonumber(rival) }
            end
        end
    end
    local added = false
    for key, spec in pairs(OVERRIDES) do
        if not t.rows[key] then
            t.keys[#t.keys + 1] = key
            added = true
        end
        t.rows[key] = { forms = spec.forms, weight = spec.weight, rival = spec.rival }
    end
    if added then table.sort(t.keys) end
    return t
end

-- 以 prefix 开头的、最合适的那个（不含 prefix 本身，见文件头）；没有或不够常用是 nil
local function complete(t, prefix)
    local lo, hi = 1, #t.keys + 1
    while lo < hi do
        local mid = (lo + hi) // 2
        if t.keys[mid] < prefix then lo = mid + 1 else hi = mid end
    end
    local best, best_score
    for i = lo, math.min(#t.keys, lo + COMPLETE_SCAN) do
        local key = t.keys[i]
        if key:sub(1, #prefix) ~= prefix then break end
        local row = t.rows[key]
        if key ~= prefix and row.weight >= COMPLETE_MIN then
            local score = row.weight / (#key - #prefix + 1) ^ 2
            if not best or score > best_score then best, best_score = row, score end
        end
    end
    return best
end

-- 要出的英文和排第几；不出是 nil
local function english(t, raw, parse)
    if #t.keys == 0 then return nil end
    local syllables, clean = parse:match("^(%d+),(%d)$")
    syllables, clean = tonumber(syllables) or 0, clean ~= "0"
    local row = t.rows[raw]
    if not row then
        local plain = clean and syllables > 0
        if #raw < (plain and 5 or 3) then return nil end
        local best = complete(t, raw)
        if not best then
            -- 拼音解不通且词表里无补全项（未登录英文词，长度 ≤ 14）：标记为兜底，仅在上游（如 wotype_mixed）未覆盖整串时出
            if not plain and #raw <= 14 then return { raw }, 1, true end
            return nil
        end
        return { best.forms[1] }, plain and 3 or 1
    end
    local words = { row.forms[1] }
    if raw ~= row.forms[1] then words[2] = raw end
    local position
    if not clean or syllables == 0 then
        position = 1
    elseif syllables == 1 then
        position = 10
    elseif row.rival > 0 and row.rival * 10 >= row.weight then
        position = row.rival <= row.weight * 10 and 2 or 6
    else
        position = 1
    end
    return words, position
end

local function init(env)
    local config = env.engine.schema.config
    env.table = config:get_string("wotype_english/table") or ""
    env.raw = config:get_string("wotype_english/raw") or ""
    env.parse = config:get_string("wotype_english/parse") or ""
    -- 启动阶段在后台线程预热整词英文表，消除首键 100 ms 冷启动卡顿
    if env.table ~= "" then load(env.table) end
end

local function func(input, env)
    local ctx = env.engine.context
    local raw
    if env.raw ~= "" then
        raw = ctx:get_property(env.raw) or ""
    elseif ctx:get_option("wotype_mixed") then
        raw = ctx.input
    else
        raw = ""
    end
    local seg = ctx.composition:back()
    local words, position, fallback
    -- 只在一整串都是小写字母、还没选过词时出（选了前半段的不出）
    if env.table ~= "" and #raw >= 2 and raw:match("^[a-z]+$") and seg and seg._start == 0 and seg:has_tag("abc") then
        local ok, w, p, fb = pcall(function()
            local parse = env.parse ~= "" and (ctx:get_property(env.parse) or "") or parse_raw(raw)
            return english(load(env.table), raw, parse)
        end)
        if ok then
            words, position, fallback = w, p, fb
        else
            log.error("wotype_english: " .. tostring(w))
        end
    end
    if not words then
        for cand in input:iter() do yield(cand) end
        return
    end
    local emitted = {}
    for _, word in ipairs(words) do emitted[word] = true end
    local function emit()
        for _, word in ipairs(words) do yield(Candidate("english", seg.start, seg._end, word, "")) end
    end
    local index, done = 0, false
    for cand in input:iter() do
        if fallback and index == 0 and cand.start == seg.start and cand._end >= seg._end then
            -- 上游（如 wotype_mixed 或整词）已经覆盖整串，不插兜底原样英文
            done = true
        end
        if not emitted[cand.text] then
            index = index + 1
            if not done and index == position then
                emit()
                done = true
            end
            yield(cand)
        end
    end
    if not done then emit() end
end

return { init = init, func = func }
