-- 万象拼音 · 用户自定义短语置顶
-- @amzxyz https://github.com/amzxyz/rime-wanxiang
-- 由自定义短语词典和对应 prism 还原原始编码，保留词条对象。

local M = {}

local function passthrough(input)
    for cand in input:iter() do yield(cand) end
end

local function whole_phrase(cand, input_end)
    if cand.type == "sentence" or cand.start ~= 0 or cand._end ~= input_end
        or cand.text == "" then
        return nil
    end
    local source = cand:get_genuine() or cand
    if source.type == "sentence" then return nil end
    return source
end

local function original_preedit(cand, source)
    local comment = source.comment
    if comment and comment ~= "" then return comment end
    local preedit = cand.preedit
    if preedit and preedit ~= "" then return preedit end
    return source.preedit or ""
end

local function prepare_candidate(cand, source)
    local preedit = original_preedit(cand, source)
    source.type = "custom_phrase"
    source.preedit = preedit
    source.comment = ""
    cand.type = "custom_phrase"
    cand.preedit = preedit
    cand.comment = ""
    return cand
end

function M.init(env)
    env.custom_translator = Component.Translator(env.engine, "custom_phrase", "script_translator")
end

function M.func(input, env)
    local context = env.engine.context
    local code = context.input or ""
    local composition = context.composition
    if code == "" or not composition or composition:empty() then
        passthrough(input)
        return
    end
    local seg = composition:back()
    local input_end = #code
    if not seg or seg.start ~= 0 or seg._end ~= input_end then
        passthrough(input)
        return
    end

    local reserved = {}
    local custom = {}

    local custom_translation = env.custom_translator and env.custom_translator:query(code, seg)
    if custom_translation then
        for cand in custom_translation:iter() do
            local source = whole_phrase(cand, input_end)
            if source and cand.text and cand.text ~= "" and not reserved[cand.text] then
                reserved[cand.text] = true
                custom[#custom + 1] = prepare_candidate(cand, source)
            end
        end
    end

    for i = 1, #custom do yield(custom[i]) end
    for cand in input:iter() do
        if not reserved[cand.text] then yield(cand) end
    end
end

function M.fini(env)
    if env.custom_translator then
        env.custom_translator:disconnect()
        env.custom_translator = nil
    end
end

return M
