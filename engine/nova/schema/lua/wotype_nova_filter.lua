-- WoType：去掉 nova_sentences 在首选后面补的几条整句。
-- 那几条是给 GPT-2 插件（nova_lm_filter）打分用的，插件之后就用不着了；WoType 的候选窗照万象的样子：
-- 首选整句，后面是词。首选本身可能也是整句（type 为 sentence），只去掉后面的。
-- 同样的字只留第一个：GPT-2 换了首选的字（你明天 + hui：会 → 回）时，换上的字后面词库里还有一个。
local function filter(input, env)
    local first, seen = true, {}
    for cand in input:iter() do
        if (first or cand.type ~= "sentence") and not seen[cand.text] then
            seen[cand.text] = true
            yield(cand)
        end
        first = false
    end
end

return filter
