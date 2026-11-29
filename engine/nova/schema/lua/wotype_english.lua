-- WoType：英文候选，照微信输入法的规则排。
--
-- 表是用户目录的 dict/nova_english.txt（WoType 装 Nova 词库时生成，NovaLexicon.swift）：
--   小写的字母串 \t 写法（逗号隔开，按显示顺序）\t 英文词频 \t 拼音对得上的最常用中文词 \t 它的词频
-- 打的是原始字母（nova_qp_raw，nova_quanpin.lua 在交给 Rime 之前写好；Rime 的输入是双拼编码，不能用）。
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

local FILE = "dict/nova_english.txt"
local COMPLETE_MIN = 1000
local COMPLETE_SCAN = 5000

local T          -- { keys = { 排好序的字母串 }, rows = { 字母串 → { forms, weight, rival } } }，所有会话共用
local loaded_at  -- 表文件的修改标记（大小），词库更新后重新读

local function stamp(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local size = file:seek("end")
    file:close()
    return size
end

local function load()
    local path = rime_api.get_user_data_dir() .. "/" .. FILE
    local now = stamp(path)
    if T and now == loaded_at then return T end
    T, loaded_at = { keys = {}, rows = {} }, now
    if not now then return T end
    for line in io.lines(path) do
        if line:sub(1, 1) ~= "#" then
            local key, forms, weight, _, rival = line:match("^([a-z]+)\t([^\t]*)\t(%d+)\t([^\t]*)\t(%d+)$")
            if key then
                local list = {}
                for form in forms:gmatch("[^,]+") do list[#list + 1] = form end
                T.keys[#T.keys + 1] = key
                T.rows[key] = { forms = list, weight = tonumber(weight), rival = tonumber(rival) }
            end
        end
    end
    return T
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
local function english(raw, parse)
    local t = load()
    if #t.keys == 0 then return nil end
    local syllables, clean = parse:match("^(%d+),(%d)$")
    syllables, clean = tonumber(syllables) or 0, clean ~= "0"
    local row = t.rows[raw]
    if not row then
        local plain = clean and syllables > 0
        if #raw < (plain and 5 or 3) then return nil end
        local best = complete(t, raw)
        if not best then return nil end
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

local function filter(input, env)
    local ctx = env.engine.context
    local raw = ctx:get_property("nova_qp_raw") or ""
    local seg = ctx.composition:back()
    local words, position
    -- 只在一整串都是小写字母、还没选过词时出（选了前半段的不出）
    if #raw >= 2 and raw:match("^[a-z]+$") and seg and seg._start == 0 and seg:has_tag("abc") then
        local ok, w, p = pcall(english, raw, ctx:get_property("nova_qp_parse") or "")
        if ok then
            words, position = w, p
        else
            log.error("wotype_english: " .. tostring(w))
        end
    end
    if not words then
        for cand in input:iter() do yield(cand) end
        return
    end
    local function emit()
        for _, word in ipairs(words) do yield(Candidate("english", seg.start, seg._end, word, "")) end
    end
    local index, done = 0, false
    for cand in input:iter() do
        index = index + 1
        if not done and index == position then
            emit()
            done = true
        end
        yield(cand)
    end
    if not done then emit() end
end

return filter
